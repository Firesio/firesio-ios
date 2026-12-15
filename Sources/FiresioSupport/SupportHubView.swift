import SwiftUI

/// Entry screen for in-app Support: early-access founder banner, 2x2 quick-topic grid,
/// and the customer's live conversation history with unread indicators.
public struct SupportHubView: View {
    private let controller: SupportController
    @State private var tickets: [SupportTicketSummary]?
    @State private var loadFailed = false
    @State private var composeCategory: SupportCategory?
    @State private var openedTicket: OpenedTicketRoute?

    public init(controller: SupportController) {
        self.controller = controller
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let banner = controller.theme.earlyAccessBanner {
                    earlyAccessCard(banner)
                }
                quickTopicSection
                conversationsSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(controller.theme.canvas.ignoresSafeArea())
        .navigationTitle(SupportStrings.text("hub.title"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await load() }
        .refreshable { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .firesioSupportDidReceiveReply)) { _ in
            Task { await load() }
        }
        .sheet(item: $composeCategory) { category in
            SupportComposeSheet(controller: controller, initialCategory: category) { ticketId, subject in
                composeCategory = nil
                Task { await load() }
                openedTicket = OpenedTicketRoute(id: ticketId, subject: subject)
            }
        }
        .navigationDestination(item: $openedTicket) { route in
            SupportChatView(controller: controller, ticketId: route.id, initialSubject: route.subject)
        }
    }

    private func earlyAccessCard(_ banner: SupportBannerConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(controller.theme.accent)
                Text(banner.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
            }
            Text(banner.body)
                .font(.subheadline)
                .foregroundStyle(controller.theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                composeCategory = .featureRequest
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.bubble.fill")
                    Text(banner.ctaTitle)
                        .fontWeight(.semibold)
                }
                .font(.subheadline)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(controller.theme.accent, in: Capsule())
                .foregroundStyle(controller.theme.outgoingText)
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(controller.theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(controller.theme.accent.opacity(0.22), lineWidth: 1)
        )
    }

    private var quickTopicSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(SupportStrings.text("hub.topics.header"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(controller.theme.secondaryText)
                .textCase(.uppercase)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(SupportCategory.allCases) { category in
                    Button {
                        composeCategory = category
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: category.symbolName)
                                .font(.title3)
                                .foregroundStyle(controller.theme.accent)
                            Text(category.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(category.subtitle)
                                .font(.caption)
                                .foregroundStyle(controller.theme.secondaryText)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
                        .padding(12)
                        .background(controller.theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var conversationsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(SupportStrings.text("hub.conversations.header"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(controller.theme.secondaryText)
                .textCase(.uppercase)

            if loadFailed && tickets == nil {
                VStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.title2)
                        .foregroundStyle(controller.theme.secondaryText)
                    Text(SupportStrings.text("hub.unavailable"))
                        .font(.subheadline)
                        .foregroundStyle(controller.theme.secondaryText)
                        .multilineTextAlignment(.center)
                    Button(SupportStrings.text("common.retry")) { Task { await load() } }
                        .font(.subheadline.weight(.semibold))
                        .tint(controller.theme.accent)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                .background(controller.theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let tickets, tickets.isEmpty {
                VStack(spacing: 6) {
                    Text(SupportStrings.text("hub.empty.title"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(SupportStrings.text("hub.empty.subtitle"))
                        .font(.caption)
                        .foregroundStyle(controller.theme.secondaryText)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                .background(controller.theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let tickets {
                VStack(spacing: 0) {
                    ForEach(Array(tickets.enumerated()), id: \.element.id) { index, ticket in
                        NavigationLink {
                            SupportChatView(controller: controller, ticketId: ticket.id, initialSubject: ticket.subject)
                        } label: {
                            ticketRow(ticket)
                        }
                        .buttonStyle(.plain)
                        if index < tickets.count - 1 {
                            Divider().padding(.leading, 48)
                        }
                    }
                }
                .background(controller.theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                HStack {
                    Spacer()
                    ProgressView().padding(24)
                    Spacer()
                }
                .background(controller.theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func ticketRow(_ ticket: SupportTicketSummary) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(controller.theme.accent.opacity(0.12))
                    .frame(width: 34, height: 34)
                Image(systemName: ticket.resolvedCategory?.symbolName ?? "bubble.left.and.bubble.right")
                    .font(.subheadline)
                    .foregroundStyle(controller.theme.accent)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(ticket.subject)
                        .font(.subheadline.weight(ticket.hasUnreadReply ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(ticket.lastActivityDate, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(controller.theme.secondaryText)
                }
                HStack(spacing: 6) {
                    statusPill(for: ticket)
                    Text(String(format: SupportStrings.text("hub.message_count"), ticket.messageCount))
                        .font(.caption)
                        .foregroundStyle(controller.theme.secondaryText)
                }
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func statusPill(for ticket: SupportTicketSummary) -> some View {
        if ticket.hasUnreadReply {
            Text(SupportStrings.text("status.new_reply"))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(controller.theme.accent, in: Capsule())
                .foregroundStyle(controller.theme.outgoingText)
        } else if ticket.isClosed {
            Text(SupportStrings.text("status.closed"))
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(controller.theme.secondaryText.opacity(0.14), in: Capsule())
                .foregroundStyle(controller.theme.secondaryText)
        } else {
            Text(ticket.lastAuthor == "staff" ? SupportStrings.text("status.replied") : SupportStrings.text("status.waiting"))
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(controller.theme.accent.opacity(0.12), in: Capsule())
                .foregroundStyle(controller.theme.accent)
        }
    }

    private func load() async {
        switch await controller.client.listTickets() {
        case .success(let page):
            tickets = page.tickets
            loadFailed = false
            if let unread = page.unreadCount {
                controller.applyUnreadCount(unread)
            } else {
                controller.applyUnreadCount(page.tickets.filter(\.hasUnreadReply).count)
            }
        case .failure:
            loadFailed = true
        }
    }
}

private struct OpenedTicketRoute: Hashable {
    let id: String
    let subject: String
}
