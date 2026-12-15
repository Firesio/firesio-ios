import CryptoKit
import Foundation

/// The four kinds the server takes (ticket 60, section 2.4).
public enum DiagnosticKind: String, Sendable, Equatable, Codable, CaseIterable {
    case crash
    case hang
    /// A CPU exception (the process used too much CPU for too long).
    case cpu
    /// A disk-write exception (the process wrote too much).
    case disk
}

/// One report, as `POST /api/v1/diagnostics` takes it: already summarised on the device, with
/// nothing the person saved or typed, no file path, no account.
public struct DiagnosticReport: Sendable, Equatable, Codable {
    public let kind: DiagnosticKind
    /// A stable hash of the top frames of the attributed thread: the same crash on every device of
    /// one build gives the same signature, so the server groups by it.
    public let signature: String
    /// Plain text for a person: the exception, the reason, the build and the top frames (binary and offset).
    public let summary: String
    /// `iPhone OS 17.2 (21C62)`.
    public let osVersion: String
    /// The model identifier (`iPhone15,2`), never the device's name.
    public let device: String

    public init(kind: DiagnosticKind, signature: String, summary: String, osVersion: String, device: String) {
        self.kind = kind
        self.signature = signature
        self.summary = summary
        self.osVersion = osVersion
        self.device = device
    }
}

/// The facts of this app and device a diagnostic's own metadata may lack.
public struct DiagnosticDevice: Sendable, Equatable {
    public var appVersion: String
    public var appBuild: String
    public var osVersion: String
    public var model: String

    public init(appVersion: String, appBuild: String, osVersion: String, model: String) {
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.osVersion = osVersion
        self.model = model
    }

    /// This process: the bundle's version and build, the OS version and the model identifier.
    public static func current(bundle: Bundle = .main) -> DiagnosticDevice {
        DiagnosticDevice(
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            appBuild: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            model: modelIdentifier()
        )
    }

    private static func modelIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// Turns MetricKit's diagnostics into `DiagnosticReport`s on the device (ticket 61, step 61.6).
///
/// It reads the stack of the thread the problem is attributed to (the first when none is marked),
/// from its top down the path with the most samples, and the system's codes. It never reads an
/// Objective-C exception's message, memory regions or anything the app logged; every text it keeps
/// is cleaned of file paths and addresses.
public struct DiagnosticSummarizer: Sendable {
    /// The facts used when a diagnostic's metadata lacks them.
    public var device: DiagnosticDevice
    /// The app's own binaries (its executable, its frameworks). Their frames keep their offset in the
    /// signature; a system frame keeps only its binary, so an OS update does not change a signature.
    /// Empty: every frame keeps its offset.
    public var ownBinaries: Set<String>
    /// How many top frames make the signature.
    public var signatureFrames: Int
    /// How many frames the summary lists.
    public var summaryFrames: Int
    /// The longest summary sent, in characters.
    public var maxSummaryLength: Int

    /// - Parameters:
    ///   - device: this app and device (`DiagnosticDevice.current()`).
    ///   - ownBinaries: the app's binaries; by default the bundle's executable.
    public init(
        device: DiagnosticDevice = .current(),
        ownBinaries: Set<String>? = nil,
        signatureFrames: Int = 8,
        summaryFrames: Int = 24,
        maxSummaryLength: Int = 2000
    ) {
        self.device = device
        self.ownBinaries = ownBinaries ?? Set([Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String].compactMap { $0 })
        self.signatureFrames = signatureFrames
        self.summaryFrames = summaryFrames
        self.maxSummaryLength = maxSummaryLength
    }

    /// The reports of a payload's JSON (`MXDiagnosticPayload.jsonRepresentation()`); none when it is not one.
    public func reports(fromJSON data: Data) -> [DiagnosticReport] {
        MetricKitPayload.decode(data).map(reports(from:)) ?? []
    }

    /// The reports of a payload: crashes, hangs, CPU and disk-write exceptions. A diagnostic with no
    /// stack is left out (nothing to name it by).
    public func reports(from payload: MetricKitPayload) -> [DiagnosticReport] {
        let kinds: [(DiagnosticKind, [MetricKitDiagnostic]?)] = [
            (.crash, payload.crashDiagnostics),
            (.hang, payload.hangDiagnostics),
            (.cpu, payload.cpuExceptionDiagnostics),
            (.disk, payload.diskWriteExceptionDiagnostics),
        ]
        return kinds.flatMap { kind, diagnostics in
            (diagnostics ?? []).compactMap { report(kind, $0) }
        }
    }

    /// One diagnostic's report, or `nil` when it has no stack.
    public func report(_ kind: DiagnosticKind, _ diagnostic: MetricKitDiagnostic) -> DiagnosticReport? {
        let frames = Self.topFrames(diagnostic.callStackTree, limit: max(signatureFrames, summaryFrames))
        guard !frames.isEmpty else { return nil }
        let meta = diagnostic.diagnosticMetaData ?? MetricKitMetaData()
        return DiagnosticReport(
            kind: kind,
            signature: signature(kind: kind, meta: meta, frames: frames),
            summary: summary(kind: kind, meta: meta, frames: frames),
            osVersion: Self.clean(meta.osVersion, limit: 64) ?? Self.clean(device.osVersion, limit: 64) ?? "unknown",
            device: Self.clean(meta.deviceType, limit: 32) ?? Self.clean(device.model, limit: 32) ?? "unknown"
        )
    }

    // MARK: - Signature

    /// SHA-256 (first 32 hex characters) of the kind, the exception type and signal, and the top
    /// `signatureFrames` frames. Nothing that differs between devices goes in (no UUID, no version,
    /// no model).
    func signature(kind: DiagnosticKind, meta: MetricKitMetaData, frames: [Frame]) -> String {
        let top = frames.prefix(signatureFrames).map { frame in
            ownBinaries.isEmpty || ownBinaries.contains(frame.binary) ? "\(frame.binary)+\(frame.offset)" : frame.binary
        }
        let parts = [kind.rawValue, meta.exceptionType.map(String.init) ?? "-", meta.signal.map(String.init) ?? "-"] + top
        let digest = SHA256.hash(data: Data(parts.joined(separator: "|").utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Summary

    func summary(kind: DiagnosticKind, meta: MetricKitMetaData, frames: [Frame]) -> String {
        var lines: [String] = []
        var headline = kind.rawValue
        if let type = meta.exceptionType { headline += " \(Self.exceptionName(type))" }
        if let signal = meta.signal { headline += " (\(Self.signalName(signal)))" }
        if let code = meta.exceptionCode { headline += " code \(code)" }
        if let detail = Self.clean(meta.detail, limit: 64) { headline += " \(detail)" }
        lines.append(headline)
        if let name = Self.clean(meta.exceptionName, limit: 100) { lines.append("exception: \(name)") }
        if let reason = Self.clean(meta.terminationReason, limit: 200) { lines.append("reason: \(reason)") }
        let version = Self.clean(meta.appVersion, limit: 32) ?? device.appVersion
        let build = Self.clean(meta.appBuildVersion, limit: 32) ?? device.appBuild
        lines.append("app \(version) (\(build))")
        for (index, frame) in frames.prefix(summaryFrames).enumerated() {
            lines.append("\(index) \(frame.binary) +0x\(String(frame.offset, radix: 16))")
        }
        var text = ""
        for line in lines {
            let next = text.isEmpty ? line : text + "\n" + line
            if next.count > maxSummaryLength { break }
            text = next
        }
        return text.isEmpty ? String(lines[0].prefix(maxSummaryLength)) : text
    }

    // MARK: - Frames

    struct Frame: Equatable {
        let binary: String
        let offset: Int
    }

    /// The attributed thread's stack (the first when none is marked), from its top frame down the
    /// heaviest path: at each level the frame with the most samples, the first of equals.
    static func topFrames(_ tree: MetricKitCallStackTree?, limit: Int) -> [Frame] {
        let stacks = tree?.callStacks ?? []
        guard let stack = stacks.first(where: { $0.threadAttributed == true }) ?? stacks.first else { return [] }
        var frames: [Frame] = []
        var level = stack.callStackRootFrames ?? []
        while frames.count < limit, let frame = heaviest(level) {
            if let binary = clean(frame.binaryName, limit: 100), let offset = frame.offsetIntoBinaryTextSegment, offset >= 0 {
                frames.append(Frame(binary: binary, offset: offset))
            }
            level = frame.subFrames ?? []
        }
        return frames
    }

    private static func heaviest(_ frames: [MetricKitFrame]) -> MetricKitFrame? {
        var best: MetricKitFrame?
        for frame in frames where best == nil || (frame.sampleCount ?? 0) > (best?.sampleCount ?? 0) {
            best = frame
        }
        return best
    }

    // MARK: - Cleaning

    /// The text on one line, cleaned of absolute paths (they can hold a user name), e-mail addresses
    /// and long hex addresses, trimmed and cut to `limit`; `nil` when nothing is left.
    static func clean(_ text: String?, limit: Int) -> String? {
        guard var value = text else { return nil }
        value = value.replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
        value = value.replacingOccurrences(of: #"(?:file://)?(?:~|/)[^\s'"`,;()\[\]]*/[^\s'"`,;()\[\]]*"#, with: "<path>", options: .regularExpression)
        value = value.replacingOccurrences(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, with: "<email>", options: .regularExpression)
        value = value.replacingOccurrences(of: #"0x[0-9a-fA-F]{9,}"#, with: "<address>", options: .regularExpression)
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }

    static func exceptionName(_ type: Int) -> String {
        let names = [
            1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION", 5: "EXC_SOFTWARE",
            6: "EXC_BREAKPOINT", 10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD", 13: "EXC_CORPSE_NOTIFY",
        ]
        return names[type] ?? "exception \(type)"
    }

    static func signalName(_ signal: Int) -> String {
        let names = [
            1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 7: "SIGEMT", 8: "SIGFPE",
            9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS", 13: "SIGPIPE", 14: "SIGALRM", 15: "SIGTERM",
        ]
        return names[signal] ?? "signal \(signal)"
    }
}
