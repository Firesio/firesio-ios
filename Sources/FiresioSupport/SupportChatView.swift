import PhotosUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Full two-way chat view for a single support ticket: day-grouped bubbles, inline screenshots with
/// full-screen lightbox, contextual push priming, closed-ticket reopen hint, and sticky composer bar.
public struct SupportChatView: View {
    private let controller: SupportController
    public let ticketId: String
    private let initialSubject: String

    @Environment(\.scenePhase) private var scenePhase
    @State private var thread: SupportThread?
    @State private var loadError = false
    @State private var draft = ""
    @State private var pendingSubmissionKey = UUID().uuidString.lowercased()
    @State private var pickerItem: PhotosPickerItem?
    @State private var pendingPhoto: Data?
    @State private var sending = false
    @State private var sendError: SupportFailure?
    @State private var showPushPriming = false
    @State private var lightboxImage: LightboxPayload?

    public init(controller: SupportController, ticketId: String, initialSubject: String = "") {
        self.controller = controller
        self.ticketId = ticketId
        self.initialSubject = initialSubject
    }

    private var navTitle: String {
        let title = thread?.ticket.subject ?? initialSubject
        return title.isEmpty ? SupportStrings.text("chat.default_title") : title
    }

    private var canSend: Bool {
        !sending && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if showPushPriming {
                        pushPrimingBanner
                    }
                    if let thread {
                        if let category = thread.ticket.resolvedCategory {
                            topicBanner(category: category, isClosed: thread.ticket.isClosed)
                        }
                        ForEach(groupedMessages(thread.messages)) { group in
                            dayDivider(group.date)
                            ForEach(group.messages) { message in
                                messageRow(message, attachments: thread.attachments(for: message.id))
                                    .id(message.id)
                            }
                        }
                        if thread.ticket.isClosed {
                            closedNotice
                        }
                    } else if loadError {
                        VStack(spacing: 8) {
                            Text(SupportStrings.text("chat.load_failed"))
                                .font(.subheadline)
                                .foregroundStyle(controller.theme.secondaryText)
                            Button(SupportStrings.text("common.retry")) { Task { await load() } }
                                .font(.subheadline.weight(.semibold))
                                .tint(controller.theme.accent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.top, 48)
                    }
                    Color.clear.frame(height: 8).id("bottom-anchor")
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
            }
            .background(controller.theme.canvas.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerBar
            }
            .onChange(of: thread?.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
            }
        }
        .navigationTitle(navTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { controller.activeTicketId = ticketId }
        .onDisappear {
            if controller.activeTicketId == ticketId { controller.activeTicketId = nil }
        }
        .task {
            await load()
            await evaluatePushPriming()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await load() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .firesioSupportDidReceiveReply)) { note in
            let incomingId = note.userInfo?[SupportDeepLink.ticketIdUserInfoKey] as? String
            if incomingId == nil || incomingId == ticketId {
                Task { await load() }
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    pendingPhoto = data
                }
                pickerItem = nil
            }
        }
        .sheet(item: $lightboxImage) { payload in
            AttachmentLightboxView(data: payload.data, filename: payload.filename)
        }
    }

    private var pushPrimingBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.badge.fill")
                .foregroundStyle(controller.theme.accent)
            Text(SupportStrings.text("chat.push_prompt"))
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(SupportStrings.text("chat.push_enable")) {
                Task {
                    guard let requestPush = controller.onRequestPushPermission else { return }
                    _ = await requestPush()
                    await evaluatePushPriming()
                }
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(controller.theme.accent, in: Capsule())
            .foregroundStyle(controller.theme.outgoingText)
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(controller.theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(controller.theme.accent.opacity(0.25), lineWidth: 1)
        )
    }

    private func topicBanner(category: SupportCategory, isClosed: Bool) -> some View {
        HStack(spacing: 8) {
            Label(category.title, systemImage: category.symbolName)
                .font(.caption.weight(.medium))
                .foregroundStyle(controller.theme.secondaryText)
            Spacer()
            Text(isClosed ? SupportStrings.text("status.closed") : SupportStrings.text("status.open"))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (isClosed ? controller.theme.secondaryText : controller.theme.accent).opacity(0.14),
                    in: Capsule()
                )
                .foregroundStyle(isClosed ? controller.theme.secondaryText : controller.theme.accent)
        }
        .padding(.horizontal, 4)
    }

    private func dayDivider(_ date: Date) -> some View {
        HStack {
            Spacer()
            Text(date, format: .dateTime.month(.abbreviated).day().year())
                .font(.caption2.weight(.medium))
                .foregroundStyle(controller.theme.secondaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(controller.theme.incomingBubble.opacity(0.65), in: Capsule())
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private func messageRow(_ message: SupportMessage, attachments: [SupportAttachment]) -> some View {
        HStack(alignment: .bottom) {
            if !message.isFromStaff { Spacer(minLength: 42) }
            VStack(alignment: message.isFromStaff ? .leading : .trailing, spacing: 4) {
                Text(message.isFromStaff ? controller.theme.teamName : SupportStrings.text("chat.you"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(controller.theme.secondaryText)
                    .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 8) {
                    if !message.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(message.body)
                            .font(.subheadline)
                            .foregroundStyle(message.isFromStaff ? controller.theme.incomingText : controller.theme.outgoingText)
                            .textSelection(.enabled)
                    }
                    if !attachments.isEmpty {
                        ForEach(attachments.filter(\.isImage)) { file in
                            ChatAttachmentThumb(
                                client: controller.client,
                                ticketId: ticketId,
                                attachment: file
                            ) { data in
                                lightboxImage = LightboxPayload(data: data, filename: file.filename)
                            }
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(
                    message.isFromStaff ? controller.theme.incomingBubble : controller.theme.outgoingBubble,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )

                Text(message.date, format: .dateTime.hour().minute())
                    .font(.caption2)
                    .foregroundStyle(controller.theme.secondaryText)
                    .padding(.horizontal, 4)
            }
            if message.isFromStaff { Spacer(minLength: 42) }
        }
    }

    private var closedNotice: some View {
        Text(SupportStrings.text("chat.closed_reopen_hint"))
            .font(.caption)
            .foregroundStyle(controller.theme.secondaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
    }

    private var composerBar: some View {
        VStack(spacing: 6) {
            if let sendError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(sendError == .offline ? SupportStrings.text("error.offline") : SupportStrings.text("error.rejected"))
                    Spacer()
                    Button(SupportStrings.text("common.retry")) { Task { await sendReply() } }
                        .fontWeight(.semibold)
                }
                .font(.caption)
                .foregroundStyle(controller.theme.danger)
                .padding(.horizontal, 14)
                .padding(.top, 6)
            }

            if let pendingPhoto {
                HStack {
                    #if canImport(UIKit)
                    if let uiImage = UIImage(data: pendingPhoto) {
                        ZStack(alignment: .topTrailing) {
                            Image(uiImage: uiImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Button {
                                self.pendingPhoto = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color.black.opacity(0.8))
                            }
                            .buttonStyle(.plain)
                            .offset(x: 4, y: -4)
                        }
                    }
                    #endif
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 4)
            }

            HStack(alignment: .bottom, spacing: 8) {
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.title3)
                        .foregroundStyle(controller.theme.secondaryText)
                        .frame(width: 34, height: 34)
                }
                .disabled(sending)

                TextField(SupportStrings.text("chat.reply_placeholder"), text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(controller.theme.incomingBubble.opacity(0.75), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                Button {
                    Task { await sendReply() }
                } label: {
                    Group {
                        if sending {
                            ProgressView().tint(controller.theme.outgoingText)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(controller.theme.outgoingText)
                        }
                    }
                    .frame(width: 34, height: 34)
                    .background(canSend ? controller.theme.accent : controller.theme.secondaryText.opacity(0.35), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(controller.theme.card)
        .overlay(alignment: .top) { Divider() }
    }

    private func load() async {
        switch await controller.client.thread(ticketId) {
        case .success(let loaded):
            thread = loaded
            loadError = false
            await controller.refreshUnread()
        case .failure:
            if thread == nil { loadError = true }
        }
    }

    private func evaluatePushPriming() async {
        guard controller.onRequestPushPermission != nil else {
            showPushPriming = false
            return
        }
        let status = await controller.notificationAuthorizationStatus()
        showPushPriming = status == .notDetermined
    }

    private func sendReply() async {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sending = true
        sendError = nil
        defer { sending = false }

        var uploadIDs: [String] = []
        if let photo = pendingPhoto {
            switch await controller.client.uploadImage(photo, ticketId: ticketId) {
            case .success(let id):
                uploadIDs = [id]
            case .failure(let error):
                sendError = error
                return
            }
        }

        switch await controller.client.reply(to: ticketId, body: trimmed, uploadIDs: uploadIDs, submissionKey: pendingSubmissionKey) {
        case .success:
            draft = ""
            pendingPhoto = nil
            pendingSubmissionKey = UUID().uuidString.lowercased()
            await load()
        case .failure(let error):
            sendError = error
        }
    }

    private func groupedMessages(_ messages: [SupportMessage]) -> [MessageDayGroup] {
        let calendar = Calendar.current
        var groups: [MessageDayGroup] = []
        for message in messages {
            let day = calendar.startOfDay(for: message.date)
            if let last = groups.last, last.date == day {
                groups[groups.count - 1].messages.append(message)
            } else {
                groups.append(MessageDayGroup(date: day, messages: [message]))
            }
        }
        return groups
    }
}

private struct MessageDayGroup: Identifiable {
    let date: Date
    var messages: [SupportMessage]
    var id: Date { date }
}

private struct LightboxPayload: Identifiable {
    let id = UUID()
    let data: Data
    let filename: String
}

private struct ChatAttachmentThumb: View {
    let client: FiresioSupportClient
    let ticketId: String
    let attachment: SupportAttachment
    let onTap: (Data) -> Void

    @State private var data: Data?

    var body: some View {
        Group {
            #if canImport(UIKit)
            if let data, let image = UIImage(data: data) {
                Button {
                    onTap(data)
                } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: 210, maxHeight: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.08))
                    .frame(width: 160, height: 110)
                    .overlay { ProgressView() }
            }
            #else
            Text(attachment.filename).font(.caption)
            #endif
        }
        .task(id: attachment.id) {
            data = await client.attachmentData(ticketId: ticketId, attachmentId: attachment.id)
        }
    }
}

private struct AttachmentLightboxView: View {
    let data: Data
    let filename: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                #if canImport(UIKit)
                if let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(12)
                }
                #endif
            }
            .navigationTitle(filename)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(SupportStrings.text("common.done")) { dismiss() }
                }
            }
        }
    }
}
