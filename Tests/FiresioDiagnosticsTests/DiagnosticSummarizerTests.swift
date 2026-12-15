@testable import FiresioDiagnostics
import Foundation
import Testing

/// A crash payload as `MXDiagnosticPayload.jsonRepresentation()` writes it (trimmed), with a path
/// holding a user name in the termination reason and an Objective-C message that must never be read.
func crashPayload(
    osVersion: String = "iPhone OS 17.2 (21C62)",
    deviceType: String = "iPhone15,2",
    appVersion: String = "1.4.0",
    appBuild: String = "42",
    appOffset: Int = 4660,
    systemOffset: Int = 98765,
    uuid: String = "6A8B2C3D-1111-2222-3333-444455556666",
    signal: Int = 11
) -> String {
    """
    {
      "timeStampBegin": "2026-12-14 00:00:00",
      "crashDiagnostics": [{
        "version": "1.0.0",
        "callStackTree": {
          "callStackPerThread": true,
          "callStacks": [
            { "threadAttributed": false, "callStackRootFrames": [
              { "binaryName": "libsystem_kernel.dylib", "binaryUUID": "AAAAAAAA-1111-2222-3333-444455556666", "offsetIntoBinaryTextSegment": 1000, "sampleCount": 1 }
            ]},
            { "threadAttributed": true, "callStackRootFrames": [
              { "binaryName": "libswiftCore.dylib", "binaryUUID": "BBBBBBBB-1111-2222-3333-444455556666", "offsetIntoBinaryTextSegment": \(systemOffset), "sampleCount": 1,
                "subFrames": [
                  { "binaryName": "MyApp", "binaryUUID": "\(uuid)", "offsetIntoBinaryTextSegment": \(appOffset), "sampleCount": 1,
                    "subFrames": [
                      { "binaryName": "MyApp", "binaryUUID": "\(uuid)", "offsetIntoBinaryTextSegment": 8000, "sampleCount": 1,
                        "subFrames": [ { "binaryName": "UIKitCore", "offsetIntoBinaryTextSegment": "12345", "sampleCount": 1 } ] }
                    ] }
                ] }
            ]}
          ]
        },
        "diagnosticMetaData": {
          "appVersion": "\(appVersion)",
          "appBuildVersion": "\(appBuild)",
          "osVersion": "\(osVersion)",
          "deviceType": "\(deviceType)",
          "platformArchitecture": "arm64e",
          "bundleIdentifier": "com.example.myapp",
          "exceptionType": 1,
          "exceptionCode": 0,
          "signal": \(signal),
          "terminationReason": "Namespace SIGNAL, Code 11 at /Users/jane.doe/Library/Developer/MyApp/file.swift opened by jane@example.com",
          "virtualMemoryRegionInfo": "0 is not in any region. 0x0000000102a4c000",
          "objectiveCexceptionReason": {
            "composedMessage": "Customer jane@example.com typed 4111 1111 1111 1111",
            "exceptionName": "NSInvalidArgumentException",
            "className": "NSException"
          }
        }
      }]
    }
    """
}

let device = DiagnosticDevice(appVersion: "9.9.9", appBuild: "999", osVersion: "fallback OS", model: "fallback model")

func summarizer(ownBinaries: Set<String> = ["MyApp"]) -> DiagnosticSummarizer {
    DiagnosticSummarizer(device: device, ownBinaries: ownBinaries)
}

func onlyReport(_ json: String, _ summarizer: DiagnosticSummarizer = summarizer()) throws -> DiagnosticReport {
    let reports = summarizer.reports(fromJSON: Data(json.utf8))
    try #require(reports.count == 1)
    return reports[0]
}

@Suite("DiagnosticSummarizer")
struct DiagnosticSummarizerTests {
    @Test("a crash becomes kind, signature, summary, OS and model from its metadata")
    func crash() throws {
        let report = try onlyReport(crashPayload())
        #expect(report.kind == .crash)
        #expect(report.osVersion == "iPhone OS 17.2 (21C62)")
        #expect(report.device == "iPhone15,2")
        #expect(report.signature.count == 32)
        #expect(report.signature.allSatisfy { $0.isHexDigit })
        let lines = report.summary.components(separatedBy: "\n")
        #expect(lines[0] == "crash EXC_BAD_ACCESS (SIGSEGV) code 0")
        #expect(lines.contains("exception: NSInvalidArgumentException"))
        #expect(lines.contains("app 1.4.0 (42)"))
        #expect(lines.contains("0 libswiftCore.dylib +0x181cd"))
        #expect(lines.contains("1 MyApp +0x1234"))
        #expect(lines.contains("3 UIKitCore +0x3039"))
        #expect(!report.summary.contains("libsystem_kernel"), "only the attributed thread is read")
    }

    @Test("no personal data: no path, no e-mail, no Objective-C message, no memory region, no binary UUID")
    func noPersonalData() throws {
        let report = try onlyReport(crashPayload())
        let encoded = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        for leaked in ["jane", "/Users", "Library", "example.com", "4111", "Customer", "composedMessage", "0x0000000102a4c000", "6A8B2C3D", "com.example.myapp"] {
            #expect(!encoded.contains(leaked), "\(leaked) leaked")
        }
        #expect(report.summary.contains("reason: Namespace SIGNAL, Code 11 at <path> opened by <email>"))
    }

    @Test("the report encodes exactly the five keys of the contract")
    func wireShape() throws {
        let report = try onlyReport(crashPayload())
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        #expect(Set(object.keys) == ["kind", "signature", "summary", "osVersion", "device"])
        #expect(object["kind"] as? String == "crash")
    }

    @Test("the signature is the same on every device, version and OS for the same stack")
    func signatureAcrossDevices() throws {
        let one = try onlyReport(crashPayload())
        let other = try onlyReport(crashPayload(osVersion: "iPhone OS 18.1 (22B83)", deviceType: "iPhone17,1", appVersion: "1.4.1", appBuild: "43", systemOffset: 11111, uuid: "FFFFFFFF-1111-2222-3333-444455556666"))
        #expect(one.signature == other.signature)
        #expect(one.summary != other.summary)
    }

    @Test("the signature is pinned: the algorithm does not drift between releases")
    func signaturePinned() throws {
        // printf '%s' 'crash|1|11|libswiftCore.dylib|MyApp+4660|MyApp+8000|UIKitCore' | shasum -a 256 | cut -c1-32
        #expect(try onlyReport(crashPayload()).signature == "1ae2c0f68b4a3d4ed7b78b5624c3c52e")
    }

    @Test("a different stack or signal is a different signature")
    func signatureDiffers() throws {
        let base = try onlyReport(crashPayload()).signature
        #expect(try onlyReport(crashPayload(appOffset: 4661)).signature != base)
        #expect(try onlyReport(crashPayload(signal: 6)).signature != base)
    }

    @Test("without own binaries every offset counts, the system's too")
    func allOffsets() throws {
        let plain = summarizer(ownBinaries: [])
        #expect(try onlyReport(crashPayload(systemOffset: 1), plain).signature != onlyReport(crashPayload(systemOffset: 2), plain).signature)
    }

    @Test("hang, CPU and disk-write diagnostics; a diagnostic without a stack is left out")
    func otherKinds() throws {
        let stack = #"{"callStacks":[{"callStackRootFrames":[{"binaryName":"MyApp","offsetIntoBinaryTextSegment":10,"sampleCount":3,"subFrames":[{"binaryName":"MyApp","offsetIntoBinaryTextSegment":20,"sampleCount":1},{"binaryName":"Foundation","offsetIntoBinaryTextSegment":30,"sampleCount":9}]}]}]}"#
        let json = """
        {
          "hangDiagnostics": [{ "callStackTree": \(stack), "diagnosticMetaData": { "hangDuration": "2.5 sec" } }],
          "cpuExceptionDiagnostics": [{ "callStackTree": \(stack), "diagnosticMetaData": { "totalCPUTime": "90 sec" } }],
          "diskWriteExceptionDiagnostics": [{ "callStackTree": \(stack), "diagnosticMetaData": { "writesCaused": "1073741824" } }, { "diagnosticMetaData": {} }]
        }
        """
        let reports = summarizer().reports(fromJSON: Data(json.utf8))
        #expect(reports.map(\.kind) == [.hang, .cpu, .disk])
        #expect(reports[0].summary.hasPrefix("hang 2.5 sec\napp 9.9.9 (999)\n0 MyApp +0xa\n1 Foundation +0x1e"), "the heaviest path, then the fallback build")
        #expect(reports[0].osVersion == "fallback OS")
        #expect(reports[0].device == "fallback model")
        #expect(reports[2].summary.hasPrefix("disk 1073741824"))
    }

    @Test("not a payload: no report")
    func garbage() {
        #expect(summarizer().reports(fromJSON: Data("nope".utf8)).isEmpty)
    }

    @Test("the summary is cut to its limit at a line")
    func summaryLimit() throws {
        var short = summarizer()
        short.maxSummaryLength = 60
        let report = try onlyReport(crashPayload(), short)
        #expect(report.summary.count <= 60)
        #expect(report.summary.hasPrefix("crash EXC_BAD_ACCESS"))
    }

    @Test("cleaning keeps plain words and removes paths, addresses and e-mails")
    func cleaning() {
        #expect(DiagnosticSummarizer.clean("  Code 0xdead  ", limit: 100) == "Code 0xdead")
        #expect(DiagnosticSummarizer.clean("at /var/mobile/Containers/Data/Application/ABC/Documents/x.db", limit: 100) == "at <path>")
        #expect(DiagnosticSummarizer.clean("~/secret/file and 0x0000000102a4c000", limit: 100) == "<path> and <address>")
        #expect(DiagnosticSummarizer.clean("a\nb", limit: 100) == "a b")
        #expect(DiagnosticSummarizer.clean("   ", limit: 100) == nil)
    }
}
