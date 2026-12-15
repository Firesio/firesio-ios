import Foundation

/// Apple's MetricKit diagnostics as plain values: the part of `MXDiagnosticPayload.jsonRepresentation()`
/// the summarizer reads. Decoded from JSON, so it builds and is tested on every platform (MetricKit
/// itself is only touched by `MetricKitDiagnostics` on iOS). Every field is optional and read leniently:
/// Apple adds keys and writes some numbers as text ("1.5 sec"), and a field this kit does not know is
/// ignored rather than failing the whole payload.
public struct MetricKitPayload: Decodable, Sendable, Equatable {
    public var crashDiagnostics: [MetricKitDiagnostic]?
    public var hangDiagnostics: [MetricKitDiagnostic]?
    public var cpuExceptionDiagnostics: [MetricKitDiagnostic]?
    public var diskWriteExceptionDiagnostics: [MetricKitDiagnostic]?

    public init(
        crashDiagnostics: [MetricKitDiagnostic]? = nil, hangDiagnostics: [MetricKitDiagnostic]? = nil, cpuExceptionDiagnostics: [MetricKitDiagnostic]? = nil,
        diskWriteExceptionDiagnostics: [MetricKitDiagnostic]? = nil
    ) {
        self.crashDiagnostics = crashDiagnostics
        self.hangDiagnostics = hangDiagnostics
        self.cpuExceptionDiagnostics = cpuExceptionDiagnostics
        self.diskWriteExceptionDiagnostics = diskWriteExceptionDiagnostics
    }

    /// The payload from MetricKit's JSON, or `nil` when it is not one.
    public static func decode(_ data: Data) -> MetricKitPayload? {
        try? JSONDecoder().decode(MetricKitPayload.self, from: data)
    }
}

/// One diagnostic: its stack and what the system said about it.
public struct MetricKitDiagnostic: Decodable, Sendable, Equatable {
    public var callStackTree: MetricKitCallStackTree?
    public var diagnosticMetaData: MetricKitMetaData?

    public init(callStackTree: MetricKitCallStackTree? = nil, diagnosticMetaData: MetricKitMetaData? = nil) {
        self.callStackTree = callStackTree
        self.diagnosticMetaData = diagnosticMetaData
    }
}

public struct MetricKitCallStackTree: Decodable, Sendable, Equatable {
    public var callStacks: [MetricKitCallStack]?

    public init(callStacks: [MetricKitCallStack]? = nil) {
        self.callStacks = callStacks
    }
}

/// A thread's stack (a crash), or the samples of the whole process (a hang, CPU or disk writes).
public struct MetricKitCallStack: Decodable, Sendable, Equatable {
    /// The thread the problem is attributed to (the one that crashed).
    public var threadAttributed: Bool?
    public var callStackRootFrames: [MetricKitFrame]?

    public init(threadAttributed: Bool? = nil, callStackRootFrames: [MetricKitFrame]? = nil) {
        self.threadAttributed = threadAttributed
        self.callStackRootFrames = callStackRootFrames
    }
}

/// One frame: the top of the stack first, the frames that called it under `subFrames`. MetricKit does not symbolicate: a frame is a binary and an offset into its code.
public struct MetricKitFrame: Decodable, Sendable, Equatable {
    public var binaryName: String?
    public var binaryUUID: String?
    public var offsetIntoBinaryTextSegment: Int?
    public var sampleCount: Int?
    public var subFrames: [MetricKitFrame]?

    public init(binaryName: String? = nil, binaryUUID: String? = nil, offsetIntoBinaryTextSegment: Int? = nil, sampleCount: Int? = nil, subFrames: [MetricKitFrame]? = nil) {
        self.binaryName = binaryName
        self.binaryUUID = binaryUUID
        self.offsetIntoBinaryTextSegment = offsetIntoBinaryTextSegment
        self.sampleCount = sampleCount
        self.subFrames = subFrames
    }

    private enum CodingKeys: String, CodingKey {
        case binaryName, binaryUUID, offsetIntoBinaryTextSegment, sampleCount, subFrames
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        binaryName = values.lenientText(.binaryName)
        binaryUUID = values.lenientText(.binaryUUID)
        offsetIntoBinaryTextSegment = values.lenientInt(.offsetIntoBinaryTextSegment)
        sampleCount = values.lenientInt(.sampleCount)
        subFrames = try? values.decodeIfPresent([MetricKitFrame].self, forKey: .subFrames)
    }
}

/// What the system said about a diagnostic. Only these keys are read: never `virtualMemoryRegionInfo` (addresses) nor an Objective-C exception's message (which can quote data).
public struct MetricKitMetaData: Decodable, Sendable, Equatable {
    public var appVersion: String?
    public var appBuildVersion: String?
    public var osVersion: String?
    public var deviceType: String?
    public var exceptionType: Int?
    public var exceptionCode: Int?
    public var signal: Int?
    public var terminationReason: String?
    public var exceptionName: String?
    /// How long or how much, whichever the kind says: `hangDuration`, `totalCPUTime` or `writesCaused`.
    public var detail: String?

    public init(
        appVersion: String? = nil, appBuildVersion: String? = nil, osVersion: String? = nil, deviceType: String? = nil, exceptionType: Int? = nil, exceptionCode: Int? = nil,
        signal: Int? = nil, terminationReason: String? = nil, exceptionName: String? = nil, detail: String? = nil
    ) {
        self.appVersion = appVersion
        self.appBuildVersion = appBuildVersion
        self.osVersion = osVersion
        self.deviceType = deviceType
        self.exceptionType = exceptionType
        self.exceptionCode = exceptionCode
        self.signal = signal
        self.terminationReason = terminationReason
        self.exceptionName = exceptionName
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey {
        case appVersion, appBuildVersion, osVersion, deviceType, exceptionType, exceptionCode, signal, terminationReason, objectiveCexceptionReason
        case hangDuration, totalCPUTime, writesCaused
    }

    private enum ObjectiveCKeys: String, CodingKey {
        case exceptionName
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        appVersion = values.lenientText(.appVersion)
        appBuildVersion = values.lenientText(.appBuildVersion)
        osVersion = values.lenientText(.osVersion)
        deviceType = values.lenientText(.deviceType)
        exceptionType = values.lenientInt(.exceptionType)
        exceptionCode = values.lenientInt(.exceptionCode)
        signal = values.lenientInt(.signal)
        terminationReason = values.lenientText(.terminationReason)
        exceptionName = (try? values.nestedContainer(keyedBy: ObjectiveCKeys.self, forKey: .objectiveCexceptionReason))?.lenientText(.exceptionName)
        detail = [CodingKeys.hangDuration, .totalCPUTime, .writesCaused].lazy.compactMap { values.lenientText($0) }.first
    }
}

extension KeyedDecodingContainer {
    /// A text, or a number written as text; `nil` when absent or neither.
    func lenientText(_ key: Key) -> String? {
        if let text = try? decodeIfPresent(String.self, forKey: key) { return text }
        if let whole = try? decodeIfPresent(Int.self, forKey: key) { return String(whole) }
        if let number = try? decodeIfPresent(Double.self, forKey: key) { return String(number) }
        return nil
    }

    /// A whole number, or one written as text (`"11"`); `nil` when absent or neither.
    func lenientInt(_ key: Key) -> Int? {
        if let whole = try? decodeIfPresent(Int.self, forKey: key) { return whole }
        if let number = try? decodeIfPresent(Double.self, forKey: key), number.rounded() == number, abs(number) < 9e15 { return Int(number) }
        if let text = try? decodeIfPresent(String.self, forKey: key) { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
}
