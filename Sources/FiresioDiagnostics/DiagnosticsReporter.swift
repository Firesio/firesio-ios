import FiresioCore
import Foundation
import os

/// How long to wait after a failed send: `base`, doubled after each failure in a row, at most `max`.
/// A `retry-after` from the server (429, 503) wins, up to a day.
public struct DiagnosticsBackoff: Sendable, Equatable {
    public var base: TimeInterval
    public var max: TimeInterval

    public init(base: TimeInterval = 30, max: TimeInterval = 3600) {
        self.base = base
        self.max = max
    }

    /// The wait after `failures` failures in a row (1 or more).
    public func delay(afterFailures failures: Int) -> TimeInterval {
        let exponent = Double(Swift.max(0, Swift.min(failures - 1, 30)))
        return Swift.min(max, base * pow(2, exponent))
    }

    /// The longest `retry-after` honoured.
    public static let maxRetryAfter: TimeInterval = 24 * 60 * 60
}

/// What a flush ended with.
public enum DiagnosticsFlushResult: Sendable, Equatable {
    /// Every report was sent (or refused as it is and dropped); the queue is empty.
    case drained
    /// The server could not take them now: the rest waits until this time.
    case waiting(until: Date)
    /// There is no session: the rest waits for the next flush (a report never makes an account).
    case waitingForSession
    /// Another flush is running.
    case busy
}

/// The small queue on disk the reports wait in, and their delivery to `POST /api/v1/diagnostics`
/// (ticket 60, section 2.4): one report a request, oldest first, the newest `capacity` kept when it
/// is full, an exponential backoff after a failure and the server's `retry-after` honoured.
///
/// Each report carries its own `Idempotency-Key`, minted when it is queued and kept with it on
/// disk, so a report the server took but whose answer was lost is counted once when sent again.
/// A report the server refuses as it is (400, 413, 409 `idempotency_key_reused`) is dropped: it
/// would be refused again.
///
/// A report never makes an account: a send asks the provider for the token of the session there is
/// (`FiresioRequest.createsSession` is false), so with `AuthSession` and no session yet, nothing is
/// sent, nothing is lost, and no App Attest runs because of a crash. `enqueue`, `clear` and a full
/// queue may run while a send is in flight: the report that was sent is removed by its key, never
/// by its place, so a different unsent report is never the one removed.
public actor DiagnosticsReporter {
    /// The queue in Application Support, kept out of backups.
    public static var defaultFileURL: URL {
        URL.applicationSupportDirectory.appending(path: "Firesio", directoryHint: .isDirectory).appending(path: "diagnostics-queue.json")
    }

    /// A queued report and the `Idempotency-Key` every send of it carries.
    private struct Entry: Codable {
        let report: DiagnosticReport
        let key: String
    }

    private struct Stored: Codable {
        var entries: [Entry] = []
        var failures = 0
        var notBefore: Date?
    }

    private let http: FiresioHTTPClient
    private let fileURL: URL
    private let capacity: Int
    private let path: String
    private let backoff: DiagnosticsBackoff
    private let autoRetry: Bool
    private let now: @Sendable () -> Date
    private let logger: Logger

    private var stored: Stored
    private var flushing = false
    private var retryTask: Task<Void, Never>?

    /// - Parameters:
    ///   - http: the app's shared client (the call needs a session).
    ///   - fileURL: where the queue is kept; one reporter per file.
    ///   - capacity: the most reports kept; the oldest go first.
    ///   - path: the endpoint, `api/v1/diagnostics` unless the server mounts it elsewhere.
    ///   - backoff: the waits after a failure.
    ///   - autoRetry: whether a failed flush tries again by itself when its wait is over.
    ///   - now: the clock (tests pass their own).
    public init(
        http: FiresioHTTPClient,
        fileURL: URL = DiagnosticsReporter.defaultFileURL,
        capacity: Int = 30,
        path: String = "api/v1/diagnostics",
        backoff: DiagnosticsBackoff = DiagnosticsBackoff(),
        autoRetry: Bool = true,
        now: @escaping @Sendable () -> Date = { Date() },
        logger: Logger = FiresioLog.logger(category: "diagnostics")
    ) {
        self.http = http
        self.fileURL = fileURL
        self.capacity = max(1, capacity)
        self.path = path
        self.backoff = backoff
        self.autoRetry = autoRetry
        self.now = now
        self.logger = logger
        self.stored = Self.read(fileURL)
    }

    deinit {
        retryTask?.cancel()
    }

    /// The reports waiting, oldest first.
    public var pending: [DiagnosticReport] { stored.entries.map(\.report) }

    /// When the next send may happen after a failure; `nil` when nothing holds it back.
    public var nextAttemptAt: Date? { stored.notBefore }

    /// Adds reports to the queue (kept on disk) and sends what waits.
    @discardableResult
    public func submit(_ reports: [DiagnosticReport]) async -> DiagnosticsFlushResult {
        enqueue(reports)
        return await flush()
    }

    /// Adds reports to the queue without sending.
    public func enqueue(_ reports: [DiagnosticReport]) {
        guard !reports.isEmpty else { return }
        let added = reports.map { Entry(report: $0, key: "diag-\(UUID().uuidString.lowercased())") }
        stored.entries = Array((stored.entries + added).suffix(capacity))
        persist()
    }

    /// Sends what waits, oldest first, unless a failure's wait is not over. Call at launch and when
    /// the app comes back to the foreground; never blocks anything on the person's path.
    @discardableResult
    public func flush() async -> DiagnosticsFlushResult {
        guard !flushing else { return .busy }
        if let notBefore = stored.notBefore, now() < notBefore { return .waiting(until: notBefore) }
        flushing = true
        defer { flushing = false }
        while let entry = stored.entries.first {
            let outcome = await send(entry)
            // The queue may have changed while the request was in flight (`clear()`, a full queue that
            // evicted this very report): what is true of this report is applied only if it is still there.
            let stillQueued = stored.entries.contains { $0.key == entry.key }
            switch outcome {
            case .sent, .refused:
                stored.entries.removeAll { $0.key == entry.key }
                stored.failures = 0
                stored.notBefore = nil
                persist()
            case .noSession:
                return .waitingForSession
            case .later where !stillQueued:
                continue
            case .later(let retryAfter):
                stored.failures += 1
                let wait = retryAfter.map { min($0, DiagnosticsBackoff.maxRetryAfter) } ?? backoff.delay(afterFailures: stored.failures)
                let until = now().addingTimeInterval(wait)
                stored.notBefore = until
                persist()
                scheduleRetry(after: wait)
                return .waiting(until: until)
            }
        }
        return .drained
    }

    /// Empties the queue (for example when the person turns diagnostics off).
    public func clear() {
        stored = Stored()
        retryTask?.cancel()
        retryTask = nil
        persist()
    }

    // MARK: - Sending

    private enum Outcome {
        case sent
        case refused
        case noSession
        case later(retryAfter: TimeInterval?)
    }

    private func send(_ entry: Entry) async -> Outcome {
        do {
            _ = try await http.send(try FiresioRequest.json(.post, path: path, body: entry.report, idempotencyKey: entry.key, createsSession: false))
            return .sent
        } catch {
            return outcome(of: error)
        }
    }

    private func outcome(of error: FiresioError) -> Outcome {
        switch error {
        case .notAuthenticated:
            return .noSession
        case .encoding:
            return .refused
        case .api(let api) where api.status == 400 || api.status == 413 || api.code == "idempotency_key_reused":
            logger.notice("A diagnostic was refused (\(api.code, privacy: .public)); dropped")
            return .refused
        case .api(let api):
            return .later(retryAfter: api.retryAfter)
        default:
            return .later(retryAfter: nil)
        }
    }

    private func scheduleRetry(after wait: TimeInterval) {
        guard autoRetry else { return }
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    // MARK: - File

    private static func read(_ url: URL) -> Stored {
        guard let data = try? Data(contentsOf: url) else { return Stored() }
        return (try? JSONDecoder().decode(Stored.self, from: data)) ?? Stored()
    }

    private func persist() {
        if stored.entries.isEmpty && stored.notBefore == nil {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        var directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        do {
            try data.write(to: fileURL, options: options)
        } catch {
            logger.error("Could not keep the diagnostics queue")
        }
    }
}
