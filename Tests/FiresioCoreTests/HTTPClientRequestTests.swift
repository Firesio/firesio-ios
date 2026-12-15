@testable import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

@Suite("FiresioHTTPClient requests")
struct HTTPClientRequestTests {
    private struct Body: Encodable { let name: String }

    @Test("sends the bearer token, version, build, system version, language and idempotency key")
    func headers() async throws {
        let server = FakeServer { _ in FakeResponse(status: 204) }
        let client = server.client(tokens: FakeTokens(current: "tok-1", next: nil), acceptLanguage: { "vi-VN, en;q=0.9" }, osVersion: { "iOS 18.2.1" })
        var request = try FiresioRequest.json(.post, path: "/api/v1/things", body: Body(name: "a"), idempotencyKey: "key-7")
        request.headers = ["Authorization": "Bearer forged", "X-Extra": "1"]
        let response = try await client.send(request)
        #expect(response.status == 204)

        let sent = try #require(server.requests.first)
        #expect(sent.method == "POST")
        #expect(sent.path == "/api/v1/things")
        #expect(sent.header("Authorization") == "Bearer tok-1")
        #expect(sent.header("X-App-Version") == "1.4.0")
        #expect(sent.header("X-App-Build") == "42")
        #expect(sent.header("Accept-Language") == "vi-VN, en;q=0.9")
        #expect(sent.header("X-OS-Version") == "iOS 18.2.1")
        #expect(sent.header("Accept") == "application/json")
        #expect(sent.header("Idempotency-Key") == "key-7")
        #expect(sent.header("Content-Type") == "application/json")
        #expect(sent.header("X-Extra") == "1")
        #expect(sent.jsonBody?["name"] as? String == "a")
    }

    @Test("a public request carries no Authorization and needs no token")
    func publicRequest() async throws {
        let server = FakeServer { _ in .json(200, #"{"challenge":"c","expiresAt":1}"#) }
        _ = try await server.client().send(FiresioRequest(.post, path: "api/v1/auth/challenge", requiresAuth: false))
        let sent = try #require(server.requests.first)
        #expect(sent.header("Authorization") == nil)
        #expect(sent.header("Idempotency-Key") == nil)
        #expect(sent.header("X-App-Build") == "42")
    }

    @Test("joins a base URL with a path and keeps the query")
    func urlJoin() async throws {
        let server = FakeServer { _ in .json(200, "{}") }
        let client = FiresioHTTPClient(
            configuration: FiresioConfiguration(baseURL: server.baseURL.appending(path: "base"), appVersion: "1", appBuild: "2"),
            events: FiresioEvents(),
            session: server.session
        )
        let request = FiresioRequest(path: "api/v1/support/tickets", query: [URLQueryItem(name: "limit", value: "5")], requiresAuth: false)
        _ = try await client.send(request)
        let sent = try #require(server.requests.first)
        #expect(sent.path == "/base/api/v1/support/tickets")
        #expect(sent.query == "limit=5")
    }

    @Test("the default Accept-Language lists the preferred languages with weights")
    func defaultAcceptLanguage() {
        let value = FiresioHTTPClient.preferredAcceptLanguage()
        #expect(!value.isEmpty)
        #expect(!value.hasPrefix(","))
    }

    @Test("the default X-OS-Version names the system and its version")
    func defaultOSVersion() {
        let value = FiresioHTTPClient.currentOSVersion()
        let parts = value.split(separator: " ")
        #expect(parts.count == 2)
        #expect(parts.last?.split(separator: ".").allSatisfy { Int($0) != nil } == true)
    }
}

@Suite("FiresioConfiguration")
struct FiresioConfigurationTests {
    @Test("a Debug build takes the environment override first")
    func environmentWins() {
        let url = FiresioConfiguration.resolveBaseURL(
            infoValue: "https://api.example.com",
            environmentValue: "http://192.168.1.5:8787",
            isDebug: true,
            isSimulator: true
        )
        #expect(url?.absoluteString == "http://192.168.1.5:8787")
    }

    @Test("a Debug build on the simulator defaults to the local Worker")
    func simulatorDefault() {
        let url = FiresioConfiguration.resolveBaseURL(infoValue: "https://api.example.com", environmentValue: nil, isDebug: true, isSimulator: true)
        #expect(url == FiresioConfiguration.simulatorDefaultBaseURL)
        #expect(url?.absoluteString == "http://localhost:8787")
    }

    @Test("a Debug build on a device and a Release build read Info.plist")
    func infoPlist() {
        let device = FiresioConfiguration.resolveBaseURL(infoValue: "https://api.example.com", environmentValue: nil, isDebug: true, isSimulator: false)
        #expect(device?.absoluteString == "https://api.example.com")
        let release = FiresioConfiguration.resolveBaseURL(infoValue: " https://api.example.com ", environmentValue: "http://x:1", isDebug: false, isSimulator: true)
        #expect(release?.absoluteString == "https://api.example.com")
    }

    @Test("a missing or relative value gives no URL")
    func invalid() {
        #expect(FiresioConfiguration.resolveBaseURL(infoValue: nil, environmentValue: nil, isDebug: false, isSimulator: false) == nil)
        #expect(FiresioConfiguration.resolveBaseURL(infoValue: "api.example.com", environmentValue: nil, isDebug: false, isSimulator: false) == nil)
        #expect(FiresioConfiguration.resolveBaseURL(infoValue: "", environmentValue: "nope", isDebug: true, isSimulator: false) == nil)
    }

    @Test("fromBundle names the missing key (on the simulator a Debug build falls back to the local Worker)")
    func missingKey() throws {
        #if DEBUG && targetEnvironment(simulator)
        let configuration = try FiresioConfiguration.fromBundle(Bundle(for: BundleMarker.self), baseURLKey: "NoSuchKey")
        #expect(configuration.baseURL == FiresioConfiguration.simulatorDefaultBaseURL)
        #else
        #expect(throws: FiresioConfiguration.Failure.missingBaseURL(infoPlistKey: "NoSuchKey")) {
            try FiresioConfiguration.fromBundle(Bundle(for: BundleMarker.self), baseURLKey: "NoSuchKey")
        }
        #endif
    }

    @Test("the build number reads as an integer")
    func buildNumber() {
        #expect(FiresioConfiguration(baseURL: FiresioConfiguration.simulatorDefaultBaseURL, appVersion: "1.0", appBuild: "57").buildNumber == 57)
        #expect(FiresioConfiguration(baseURL: FiresioConfiguration.simulatorDefaultBaseURL, appVersion: "1.0", appBuild: "1.2").buildNumber == nil)
    }
}

private final class BundleMarker {}
