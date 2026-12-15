#if os(iOS) && canImport(MetricKit)
import Foundation
import MetricKit

/// Subscribes to MetricKit (`MXMetricManager`) and hands each day's crash, hang, CPU and disk-write
/// diagnostics, summarised on the device, to a `DiagnosticsReporter`. iOS only.
///
/// MetricKit delivers whether or not the person shares analytics with Apple, about once a day, on a
/// queue of its own; nothing here blocks launch.
public final class MetricKitDiagnostics: NSObject, MXMetricManagerSubscriber, Sendable {
    private let reporter: DiagnosticsReporter
    private let summarizer: DiagnosticSummarizer

    /// - Parameters:
    ///   - reporter: the queue and its delivery.
    ///   - summarizer: how a diagnostic becomes a report (the app's binaries, limits).
    public init(reporter: DiagnosticsReporter, summarizer: DiagnosticSummarizer = DiagnosticSummarizer()) {
        self.reporter = reporter
        self.summarizer = summarizer
    }

    /// Subscribes (MetricKit keeps its subscribers for the process) and sends what an earlier launch kept.
    public func start() {
        MXMetricManager.shared.add(self)
        let reporter = reporter
        Task.detached(priority: .utility) { await reporter.flush() }
    }

    /// Unsubscribes.
    public func stop() {
        MXMetricManager.shared.remove(self)
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let reports = payloads.flatMap { summarizer.reports(fromJSON: $0.jsonRepresentation()) }
        guard !reports.isEmpty else { return }
        let reporter = reporter
        Task.detached(priority: .utility) { await reporter.submit(reports) }
    }
}
#endif
