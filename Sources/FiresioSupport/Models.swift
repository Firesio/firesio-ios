import FiresioCore
import FiresioNotifications
import Foundation
import SwiftUI

/// What a ticket or attachment id may be made of: letters, digits, `-` and `_`, 1 to 100 of them
/// (the server's are UUIDs). Anything else is not an id: an id is put in a request path, and a
/// deep link is a URL any app on the phone can open, so `..`, `/`, `?` or `%2F` never reach a path.
public enum SupportIdentifier {
    /// The longest id.
    public static let maxLength = 100

    /// Whether `id` is made only of the characters an id has.
    public static func isValid(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= maxLength else { return false }
        return id.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D || byte == 0x5F
        }
    }
}

/// Categories supported by `@firesio/app/server/support` (`POST /api/v1/support/tickets`).
public enum SupportCategory: String, CaseIterable, Identifiable, Codable, Sendable {
    case bug
    case question
    case featureRequest = "feature_request"
    case billing

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .featureRequest: SupportStrings.text("category.feature_request.title")
        case .bug: SupportStrings.text("category.bug.title")
        case .question: SupportStrings.text("category.question.title")
        case .billing: SupportStrings.text("category.billing.title")
        }
    }

    public var subtitle: String {
        switch self {
        case .featureRequest: SupportStrings.text("category.feature_request.subtitle")
        case .bug: SupportStrings.text("category.bug.subtitle")
        case .question: SupportStrings.text("category.question.subtitle")
        case .billing: SupportStrings.text("category.billing.subtitle")
        }
    }

    public var subjectPlaceholder: String {
        switch self {
        case .featureRequest: SupportStrings.text("category.feature_request.subject")
        case .bug: SupportStrings.text("category.bug.subject")
        case .question: SupportStrings.text("category.question.subject")
        case .billing: SupportStrings.text("category.billing.subject")
        }
    }

    public var bodyPlaceholder: String {
        switch self {
        case .featureRequest: SupportStrings.text("category.feature_request.body")
        case .bug: SupportStrings.text("category.bug.body")
        case .question: SupportStrings.text("category.question.body")
        case .billing: SupportStrings.text("category.billing.body")
        }
    }

    public var symbolName: String {
        switch self {
        case .featureRequest: "sparkles"
        case .bug: "ladybug"
        case .question: "bubble.left.and.bubble.right"
        case .billing: "creditcard"
        }
    }
}

/// Summary row returned by `GET /api/v1/support/tickets`.
public struct SupportTicketSummary: Equatable, Identifiable, Codable, Sendable {
    public let id: String
    public let subject: String
    public let category: String?
    public let lastAuthor: String
    public let closedAt: Double?
    public let lastMessageAt: Double
    public let merchantLastReadAt: Double?
    public let messageCount: Int

    public init(
        id: String,
        subject: String,
        category: String? = nil,
        lastAuthor: String,
        closedAt: Double?,
        lastMessageAt: Double,
        merchantLastReadAt: Double?,
        messageCount: Int
    ) {
        self.id = id
        self.subject = subject
        self.category = category
        self.lastAuthor = lastAuthor
        self.closedAt = closedAt
        self.lastMessageAt = lastMessageAt
        self.merchantLastReadAt = merchantLastReadAt
        self.messageCount = messageCount
    }

    public var hasUnreadReply: Bool {
        lastAuthor == "staff" && (merchantLastReadAt ?? 0) < lastMessageAt
    }

    public var isClosed: Bool { closedAt != nil }

    public var lastActivityDate: Date {
        Date(timeIntervalSince1970: lastMessageAt / 1000)
    }

    public var resolvedCategory: SupportCategory? {
        category.flatMap(SupportCategory.init(rawValue:))
    }
}

public struct SupportTicketPage: Equatable, Codable, Sendable {
    public let tickets: [SupportTicketSummary]
    public let nextCursor: String?
    public let unreadCount: Int?

    public init(tickets: [SupportTicketSummary], nextCursor: String? = nil, unreadCount: Int? = nil) {
        self.tickets = tickets
        self.nextCursor = nextCursor
        self.unreadCount = unreadCount
    }
}

public struct SupportMessage: Equatable, Identifiable, Codable, Sendable {
    public let id: String
    public let author: String
    public let authorName: String
    public let body: String
    public let createdAt: Double

    public init(id: String, author: String, authorName: String, body: String, createdAt: Double) {
        self.id = id
        self.author = author
        self.authorName = authorName
        self.body = body
        self.createdAt = createdAt
    }

    public var isFromStaff: Bool { author == "staff" }
    public var date: Date { Date(timeIntervalSince1970: createdAt / 1000) }
}

public struct SupportAttachment: Equatable, Identifiable, Codable, Sendable {
    public let id: String
    public let messageId: String
    public let filename: String
    public let contentType: String
    public let sizeBytes: Int

    public init(id: String, messageId: String, filename: String, contentType: String, sizeBytes: Int) {
        self.id = id
        self.messageId = messageId
        self.filename = filename
        self.contentType = contentType
        self.sizeBytes = sizeBytes
    }

    public var isImage: Bool { contentType.lowercased().hasPrefix("image/") }
}

public struct SupportThreadHeader: Equatable, Codable, Sendable {
    public let id: String
    public let subject: String
    public let category: String?
    public let closedAt: Double?
    public let lastMessageAt: Double?
    public let lastAuthor: String?
    public let createdAt: Double?

    public var isClosed: Bool { closedAt != nil }
    public var resolvedCategory: SupportCategory? { category.flatMap(SupportCategory.init(rawValue:)) }
}

public struct SupportThread: Equatable, Codable, Sendable {
    public let ticket: SupportThreadHeader
    public let messages: [SupportMessage]
    public let attachments: [SupportAttachment]

    public init(ticket: SupportThreadHeader, messages: [SupportMessage], attachments: [SupportAttachment] = []) {
        self.ticket = ticket
        self.messages = messages
        self.attachments = attachments
    }

    public func attachments(for messageId: String) -> [SupportAttachment] {
        attachments.filter { $0.messageId == messageId }
    }
}

/// Why a support call failed, in the words the support views show.
public enum SupportFailure: Error, Equatable, Sendable {
    /// No session, or the server refused it (401, 403).
    case unavailable
    /// 429: too many requests.
    case rateLimited
    /// Any other refusal, or an answer that could not be read.
    case rejected
    /// The request never got an answer.
    case offline

    /// Maps a `FiresioHTTPClient` failure onto the cases the support views show.
    public init(_ error: FiresioError) {
        switch error {
        case .notAuthenticated:
            self = .unavailable
        case .transport, .invalidResponse:
            self = .offline
        case .api(let api):
            switch api.status {
            case 401, 403: self = .unavailable
            case 429: self = .rateLimited
            default: self = .rejected
            }
        case .decoding, .encoding, .invalidURL:
            self = .rejected
        }
    }
}

public struct SupportDraft: Equatable, Sendable {
    public var category: SupportCategory
    public var subject: String
    public var body: String
    public var email: String
    public var submissionKey: String
    public var uploadIDs: [String]

    public init(
        category: SupportCategory = .bug,
        subject: String = "",
        body: String = "",
        email: String = "",
        submissionKey: String = UUID().uuidString.lowercased(),
        uploadIDs: [String] = []
    ) {
        self.category = category
        self.subject = subject
        self.body = body
        self.email = email
        self.submissionKey = submissionKey
        self.uploadIDs = uploadIDs
    }
}

/// Customizable early-access / founder callout shown at the top of `SupportHubView` and in `SupportPromptCard`.
public struct SupportBannerConfig: Equatable, Sendable {
    public let title: String
    public let body: String
    public let ctaTitle: String

    public init(title: String, body: String, ctaTitle: String) {
        self.title = title
        self.body = body
        self.ctaTitle = ctaTitle
    }

    public static func earlyAccess(appName: String) -> SupportBannerConfig {
        SupportBannerConfig(
            title: String(format: SupportStrings.text("banner.early.title"), appName),
            body: String(format: SupportStrings.text("banner.early.body"), appName),
            ctaTitle: SupportStrings.text("banner.early.cta")
        )
    }
}

/// What the support views draw with: the app's `FiresioTheme` plus the support-only words and switches.
public struct SupportTheme: Sendable {
    public let appName: String
    public let teamName: String
    public let accent: Color
    public let onAccent: Color
    public let canvas: Color
    public let card: Color
    public let primaryText: Color
    public let incomingBubble: Color
    public let incomingText: Color
    public let outgoingBubble: Color
    public let outgoingText: Color
    public let secondaryText: Color
    public let danger: Color
    public let border: Color
    public let earlyAccessBanner: SupportBannerConfig?
    public let showOptionalEmailField: Bool
    /// The same colors for the notification views the support screens embed.
    public let notificationTheme: NotificationTheme

    /// - Parameters:
    ///   - appName: the app's name, used in the banner and the default team name.
    ///   - teamName: who answers in the chat; "<appName> Team" (localized) when `nil`.
    ///   - colors: the app's theme (`FiresioDefaultTheme` when none is given).
    ///   - earlyAccessBanner: the callout atop the hub; the early-access text when `nil`.
    ///   - showOptionalEmailField: whether the compose sheet asks for a reply address.
    public init(
        appName: String,
        teamName: String? = nil,
        colors: some FiresioTheme = FiresioDefaultTheme(),
        earlyAccessBanner: SupportBannerConfig? = nil,
        showOptionalEmailField: Bool = false
    ) {
        self.appName = appName
        self.teamName = teamName ?? String(format: SupportStrings.text("chat.team_name"), appName)
        self.accent = colors.accent
        self.onAccent = colors.onAccent
        self.canvas = colors.canvas
        self.card = colors.card
        self.primaryText = colors.primaryText
        self.incomingBubble = colors.incomingBubble
        self.incomingText = colors.incomingText
        self.outgoingBubble = colors.outgoingBubble
        self.outgoingText = colors.outgoingText
        self.secondaryText = colors.secondaryText
        self.danger = colors.danger
        self.border = colors.border
        self.earlyAccessBanner = earlyAccessBanner ?? .earlyAccess(appName: appName)
        self.showOptionalEmailField = showOptionalEmailField
        self.notificationTheme = NotificationTheme(colors)
    }
}
