import CryptoKit
import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

/// The folder `scripts/sync-fixtures.sh` copies the server's samples into, and its lock.
enum FixtureFiles {
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures")
    static let tree = root.appending(path: "server-api", directoryHint: .isDirectory)
    static let lock = root.appending(path: "fixtures.lock")

    /// Every file of the copied tree, as `group/name.json` (and `README.md`), sorted.
    static func relativePaths() -> [String] {
        guard let walker = FileManager.default.enumerator(at: tree, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        let base = tree.standardizedFileURL.path(percentEncoded: false)
        var paths: [String] = []
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            let full = url.standardizedFileURL.path(percentEncoded: false)
            guard full.hasPrefix(base), url.lastPathComponent != ".DS_Store" else { continue }
            paths.append(String(full.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }
        return paths.sorted()
    }

    static func sha256(of path: String) throws -> String {
        let data = try Data(contentsOf: tree.appending(path: path))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// `Tests/Fixtures/fixtures.lock` as the script writes it.
struct FixtureLock: Decodable {
    let package: String
    let version: String
    let source: String
    let commit: String?
    let files: [String: String]

    static func read() throws -> FixtureLock {
        try JSONDecoder().decode(FixtureLock.self, from: Data(contentsOf: FixtureFiles.lock))
    }
}

/// One sample of the phone API (`<group>/<name>.json`, format in its README).
struct Fixture: Sendable, CustomTestStringConvertible {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: FiresioJSONValue?
        let bodyText: String?
    }

    struct Response: Sendable {
        let status: Int
        let headers: [String: String]
        let body: FiresioJSONValue?
        /// The body as the server sends it (JSON text), empty for none.
        let bodyData: Data
    }

    /// `group/name`, without `.json`.
    let name: String
    let description: String
    let request: Request?
    let response: Response
    let ignore: [String]

    var testDescription: String { name }
    var group: String { String(name.split(separator: "/")[0]) }

    /// The answer the fake server gives for this sample: its status, headers and body as written.
    var answer: FakeResponse {
        FakeResponse(status: response.status, headers: response.headers, body: response.bodyData)
    }

    /// A key of the response body (`body.code`), `nil` when absent.
    func bodyValue(_ key: String) -> FiresioJSONValue? {
        guard case .object(let object) = response.body else { return nil }
        return object[key]
    }

    /// The JSON text of a key of the response body, to give the fake server a part of a sample.
    func bodyData(_ key: String) throws -> Data {
        try FiresioJSON.makeEncoder().encode(try #require(bodyValue(key)))
    }

    /// Whether the sample says a path's value varies between runs (`ignore`).
    func ignores(_ path: String) -> Bool {
        ignore.contains { pattern in
            let want = pattern.split(separator: ".")
            let have = path.split(separator: ".")
            return want.count == have.count && zip(want, have).allSatisfy { $0 == "*" || $0 == $1 }
        }
    }
}

enum Fixtures {
    /// Every `*.json` sample of the copied tree, loaded once.
    static let all: [Fixture] = FixtureFiles.relativePaths().filter { $0.hasSuffix(".json") }.compactMap { path in
        let data = (try? Data(contentsOf: FixtureFiles.tree.appending(path: path))) ?? Data()
        return Fixture(path: path, data: data)
    }

    static func named(_ name: String) throws -> Fixture {
        try #require(all.first { $0.name == name }, "no sample \(name)")
    }
}

extension Fixture {
    /// Reads a sample file; `nil` when it does not follow the format (the coverage test then fails).
    init?(path: String, data: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let response = root["response"] as? [String: Any],
              let status = response["status"] as? Int else { return nil }
        name = String(path.dropLast(".json".count))
        description = root["description"] as? String ?? ""
        ignore = root["ignore"] as? [String] ?? []
        let responseBody = response["body"]
        self.response = Response(
            status: status,
            headers: response["headers"] as? [String: String] ?? [:],
            body: responseBody.flatMap(Self.value),
            bodyData: responseBody.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) } ?? Data()
        )
        if let request = root["request"] as? [String: Any] {
            self.request = Request(
                method: request["method"] as? String ?? "GET",
                path: request["path"] as? String ?? "",
                headers: request["headers"] as? [String: String] ?? [:],
                body: request["body"].flatMap(Self.value),
                bodyText: request["bodyText"] as? String
            )
        } else {
            self.request = nil
        }
    }

    private static func value(_ any: Any) -> FiresioJSONValue? {
        guard let data = try? JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed]) else { return nil }
        return try? JSONDecoder().decode(FiresioJSONValue.self, from: data)
    }
}
