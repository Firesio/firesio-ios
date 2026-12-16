@testable import FiresioCore
import Foundation
import Testing

@Suite("Base URL and Retry-After")
struct ReleaseSafetyTests {
    @Test("outside Debug an http base URL is refused (the tokens would travel in clear); in Debug it is allowed")
    func httpOnlyInDebug() {
        let release = FiresioConfiguration.resolveBaseURL(infoValue: "http://api.example.com", environmentValue: nil, isDebug: false, isSimulator: false)
        #expect(release == nil)
        let debug = FiresioConfiguration.resolveBaseURL(infoValue: "http://192.168.1.5:8787", environmentValue: nil, isDebug: true, isSimulator: false)
        #expect(debug?.absoluteString == "http://192.168.1.5:8787")
        let secure = FiresioConfiguration.resolveBaseURL(infoValue: "HTTPS://api.example.com", environmentValue: nil, isDebug: false, isSimulator: false)
        #expect(secure?.host == "api.example.com")
    }

    @Test("Retry-After in seconds, as an HTTP date (three formats), a date in the past, and garbage")
    func retryAfter() throws {
        let now = Date(timeIntervalSince1970: 1_792_567_680) // Wed, 21 Oct 2026 07:28:00 GMT
        #expect(FiresioAPIError.retryAfterSeconds("120", now: now) == 120)
        #expect(FiresioAPIError.retryAfterSeconds(" 5 ", now: now) == 5)
        #expect(FiresioAPIError.retryAfterSeconds("Wed, 21 Oct 2026 07:30:00 GMT", now: now) == 120)
        #expect(FiresioAPIError.retryAfterSeconds("Wednesday, 21-Oct-26 07:30:00 GMT", now: now) == 120)
        #expect(FiresioAPIError.retryAfterSeconds("Wed Oct 21 07:30:00 2026", now: now) == 120)
        #expect(FiresioAPIError.retryAfterSeconds("Wed, 21 Oct 2026 07:00:00 GMT", now: now) == 0)
        #expect(FiresioAPIError.retryAfterSeconds("-5", now: now) == nil)
        #expect(FiresioAPIError.retryAfterSeconds("soon", now: now) == nil)
    }

    @Test("a 503 whose Retry-After is a date carries the seconds")
    func decodedFromTheHeader() {
        let now = Date(timeIntervalSince1970: 1_792_567_680)
        let error = FiresioAPIError.decode(status: 503, body: Data(), headers: ["Retry-After": "Wed, 21 Oct 2026 07:31:00 GMT"], now: now)
        #expect(error.retryAfter == 180)
        #expect(FiresioAPIError.decode(status: 429, body: Data(), headers: ["retry-after": "30"], now: now).retryAfter == 30)
    }
}
