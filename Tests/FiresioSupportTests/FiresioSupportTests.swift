import Foundation
import Testing
@testable import FiresioSupport

@Suite("FiresioSupport core")
struct FiresioSupportTests {
    @Test("decodes both legacy DropNook `id` and DetailDock `ticketId` open responses")
    func decodeOpenedTicketId() {
        #expect(FiresioSupportClient.decodeOpenedTicketId(from: Data(#"{"id":"t-1","created":true}"#.utf8)) == "t-1")
        #expect(FiresioSupportClient.decodeOpenedTicketId(from: Data(#"{"ticketId":"t-2","created":true}"#.utf8)) == "t-2")
        #expect(FiresioSupportClient.decodeOpenedTicketId(from: Data(#"{"id":"t-3","ticketId":"t-3"}"#.utf8)) == "t-3")
        #expect(FiresioSupportClient.decodeOpenedTicketId(from: Data(#"{}"#.utf8)) == nil)
    }

    @Test("parses support deep links from custom-scheme URLs and APNs userInfo")
    func parseDeepLinks() {
        #expect(SupportDeepLink.ticketId(from: "dropnook://support/abc-123") == "abc-123")
        #expect(SupportDeepLink.ticketId(from: "detaildock://support/ticket_42") == "ticket_42")
        #expect(SupportDeepLink.ticketId(from: "dropnook://item/abc") == nil)
        #expect(SupportDeepLink.ticketId(fromUserInfo: ["url": "dropnook://support/t-9"]) == "t-9")
        #expect(SupportDeepLink.ticketId(fromUserInfo: ["aps": ["url": "detaildock://support/t-10"]]) == "t-10")
        #expect(SupportDeepLink.ticketId(fromUserInfo: ["aps": ["alert": "hi"]]) == nil)
    }

    @Test("a deep link is a URL any app can open: only an id's own characters get through")
    func deepLinkIdsAreValidated() {
        #expect(SupportDeepLink.ticketId(from: "dropnook://support/..%2F..%2Fx") == nil)
        #expect(SupportDeepLink.ticketId(from: "dropnook://support/a%2Fb") == nil)
        #expect(SupportDeepLink.ticketId(from: "dropnook://support/a%3Fb%3D1") == nil)
        #expect(SupportDeepLink.ticketId(from: "dropnook://support/%20") == nil)
        #expect(SupportDeepLink.ticketId(from: "dropnook://support/\(String(repeating: "a", count: 101))") == nil)
        #expect(SupportDeepLink.ticketId(from: "dropnook://support/t%2D1") == "t-1")
        #expect(SupportDeepLink.ticketId(fromUserInfo: ["url": "dropnook://support/a%2Fb"]) == nil)
    }

    @Test("computes unread reply status accurately from lastAuthor and merchantLastReadAt")
    func unreadStatus() {
        let unread = SupportTicketSummary(id: "1", subject: "Bug", lastAuthor: "staff", closedAt: nil, lastMessageAt: 2000, merchantLastReadAt: 1000, messageCount: 2)
        let read = SupportTicketSummary(id: "2", subject: "Bug", lastAuthor: "staff", closedAt: nil, lastMessageAt: 2000, merchantLastReadAt: 2000, messageCount: 2)
        let mine = SupportTicketSummary(id: "3", subject: "Bug", lastAuthor: "merchant", closedAt: nil, lastMessageAt: 3000, merchantLastReadAt: 1000, messageCount: 1)
        #expect(unread.hasUnreadReply)
        #expect(!read.hasUnreadReply)
        #expect(!mine.hasUnreadReply)
    }

    @Test("resolves localized package strings from Bundle.module without em dashes")
    func localizationResolves() {
        let keys = [
            "hub.title", "banner.early.body", "row.subtitle",
            "compose.privacy_note", "chat.closed_reopen_hint",
        ]
        for key in keys {
            let value = SupportStrings.text(key)
            #expect(value != key)
            #expect(!value.contains("—"))
        }
        #expect(SupportCategory.featureRequest.title != "category.feature_request.title")
        #expect(SupportCategory.allCases == [.bug, .question, .featureRequest, .billing])
    }
}
