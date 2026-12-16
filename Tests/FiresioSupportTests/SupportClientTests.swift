import FiresioCore
import FiresioSupport
import FiresioTestSupport
import Foundation
import SwiftUI
import Testing

@Suite("FiresioSupportClient over FiresioHTTPClient")
struct SupportClientTests {
    private func client(_ server: FakeServer, token: String? = "tok") -> FiresioSupportClient {
        FiresioSupportClient(config: SupportClientConfig(
            http: server.client(tokens: FakeTokens(current: token, next: nil)),
            context: { ["screen": "settings"] },
            locale: { "vi" }
        ))
    }

    @Test("openTicket keeps its path, body and idempotency key")
    func openTicket() async throws {
        let server = FakeServer { _ in .json(201, #"{"id":"t-1","created":true}"#) }
        let draft = SupportDraft(category: .billing, subject: " Refund ", body: "Please", email: "a@b.co", submissionKey: "sub-1", uploadIDs: ["u1"])
        #expect(try await client(server).openTicket(draft).get() == "t-1")

        let sent = try #require(server.requests.first)
        #expect(sent.method == "POST")
        #expect(sent.path == "/api/v1/support/tickets")
        #expect(sent.header("Idempotency-Key") == "sub-1")
        #expect(sent.header("Authorization") == "Bearer tok")
        #expect(sent.header("X-App-Build") == "42")
        let body = try #require(sent.jsonBody)
        #expect(body["category"] as? String == "billing")
        #expect(body["subject"] as? String == "Refund")
        #expect(body["body"] as? String == "Please")
        #expect(body["submissionKey"] as? String == "sub-1")
        #expect(body["email"] as? String == "a@b.co")
        #expect(body["locale"] as? String == "vi")
        #expect(body["uploadIds"] as? [String] == ["u1"])
        #expect((body["context"] as? [String: String])?["screen"] == "settings")
    }

    @Test("list, unread, thread and reply keep their paths")
    func paths() async throws {
        let server = FakeServer { request in
            switch request.path {
            case "/api/v1/support/tickets": .json(200, #"{"tickets":[],"nextCursor":null,"unreadCount":0}"#)
            case "/api/v1/support/unread": .json(200, #"{"unreadCount":3}"#)
            case "/api/v1/support/tickets/t-1/messages": .json(201, #"{"messageId":"m-1"}"#)
            default: .json(404, #"{"code":"not_found","requestId":"r"}"#)
            }
        }
        let support = client(server)
        _ = try await support.listTickets(cursor: "c-2", limit: 80).get()
        #expect(try await support.unreadCount().get() == 3)
        #expect(try await support.reply(to: "t-1", body: "hi", submissionKey: "k-2").get() == "m-1")
        #expect(await support.thread("missing") == .failure(.rejected))

        let requests = server.requests
        #expect(requests[0].query == "limit=50&cursor=c-2")
        #expect(requests[2].header("Idempotency-Key") == "k-2")
        #expect(requests[2].jsonBody?["body"] as? String == "hi")
        #expect(requests[3].path == "/api/v1/support/tickets/missing")
    }

    @Test("uploadImage sends the JPEG with its content type and filename")
    func upload() async throws {
        let server = FakeServer { _ in .json(201, #"{"id":"up-1"}"#) }
        #expect(try await client(server).uploadImage(Data([1, 2, 3]), ticketId: "t-1").get() == "up-1")
        let sent = try #require(server.requests.first)
        #expect(sent.path == "/api/v1/support/uploads")
        #expect(sent.query == "ticket=t-1")
        #expect(sent.header("Content-Type") == "image/jpeg")
        #expect(sent.header("X-Filename") == "screenshot.jpg")
        #expect(sent.body == Data([1, 2, 3]))
    }

    @Test("maps failures as 1.x did")
    func failures() async {
        let cases: [(Int, SupportFailure)] = [(401, .unavailable), (403, .unavailable), (429, .rateLimited), (400, .rejected), (500, .rejected)]
        for (status, expected) in cases {
            let server = FakeServer { _ in .json(status, #"{"code":"x","requestId":"r"}"#) }
            #expect(await client(server).unreadCount() == .failure(expected))
        }
        let server = FakeServer { _ in .json(200, "{}") }
        #expect(await client(server, token: nil).unreadCount() == .failure(.unavailable))
        #expect(server.requests.isEmpty)
    }

    @Test("SupportTheme reads the app's FiresioTheme and hands it to the notification views")
    func theme() {
        let base = FiresioDefaultTheme(accent: .orange, onAccent: .black)
        let theme = SupportTheme(appName: "DropNook", colors: base)
        #expect(theme.accent == .orange)
        #expect(theme.outgoingBubble == .orange)
        #expect(theme.outgoingText == .black)
        #expect(theme.notificationTheme.accent == .orange)
        #expect(theme.notificationTheme.onAccent == .black)
        #expect(!theme.teamName.isEmpty)
    }

    @Test("an id that is not made of what ids are made of never reaches a request path")
    func idsAreValidated() async throws {
        let server = FakeServer { _ in .json(200, "{}") }
        let support = client(server)
        for bad in ["../x", "a/b", "a?b=1", "a%2Fb", "", "t 1", String(repeating: "a", count: 101)] {
            #expect(await support.thread(bad) == .failure(.rejected))
            #expect(await support.reply(to: bad, body: "hi").failureValue == .rejected)
            #expect(await support.attachmentData(ticketId: bad, attachmentId: "u1") == nil)
            #expect(await support.attachmentData(ticketId: "t-1", attachmentId: bad) == nil)
        }
        #expect(server.requests.isEmpty)
        #expect(SupportIdentifier.isValid("3f1b6c1e-8a52-4d0e-9a3c-5b1f2a7d9e40"))
        #expect(SupportIdentifier.isValid("ticket_42"))
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
