import PhotosUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Sheet for creating a new support ticket or feature request with up to 5 screenshots.
/// Calls `onCreated(ticketId, subject)` on success so the host jumps straight into `SupportChatView`.
public struct SupportComposeSheet: View {
    private let controller: SupportController
    private let onCreated: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: SupportDraft
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var pendingPhotos: [PendingPhoto] = []
    @State private var sending = false
    @State private var failure: SupportFailure?

    public init(
        controller: SupportController,
        initialCategory: SupportCategory = .featureRequest,
        onCreated: @escaping (String, String) -> Void
    ) {
        self.controller = controller
        self.onCreated = onCreated
        _draft = State(initialValue: SupportDraft(
            category: initialCategory,
            email: controller.client.config.defaultReplyEmail() ?? ""
        ))
    }

    private var canSend: Bool {
        !sending
            && !draft.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section(SupportStrings.text("compose.topic")) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(SupportCategory.allCases) { category in
                                let selected = draft.category == category
                                Button {
                                    draft.category = category
                                } label: {
                                    Label(category.title, systemImage: category.symbolName)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(
                                            selected ? controller.theme.accent : controller.theme.incomingBubble,
                                            in: Capsule()
                                        )
                                        .foregroundStyle(selected ? controller.theme.outgoingText : .primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }

                Section(SupportStrings.text("compose.details")) {
                    TextField(draft.category.subjectPlaceholder, text: $draft.subject)
                    TextField(draft.category.bodyPlaceholder, text: $draft.body, axis: .vertical)
                        .lineLimit(5...12)
                }

                Section {
                    if !pendingPhotos.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(pendingPhotos) { item in
                                    photoThumbnail(item)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    if pendingPhotos.count < 5 {
                        let addTitle = pendingPhotos.isEmpty
                            ? SupportStrings.text("compose.add_screenshots")
                            : SupportStrings.text("compose.add_more_screenshots")
                        PhotosPicker(
                            selection: $pickerItems,
                            maxSelectionCount: max(1, 5 - pendingPhotos.count),
                            matching: .images
                        ) {
                            Label(addTitle, systemImage: "photo.on.rectangle.angled")
                        }
                    }
                } header: {
                    Text(SupportStrings.text("compose.attachments"))
                }

                if controller.theme.showOptionalEmailField {
                    Section(SupportStrings.text("compose.email_header")) {
                        TextField(SupportStrings.text("compose.email_placeholder"), text: $draft.email)
                            #if os(iOS)
                            .textContentType(.emailAddress)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                    }
                }

                if let failure {
                    Section {
                        Text(errorText(failure))
                            .font(.footnote)
                            .foregroundStyle(controller.theme.danger)
                    }
                }

                Section {
                    Text(SupportStrings.text("compose.privacy_note"))
                        .font(.footnote)
                        .foregroundStyle(controller.theme.secondaryText)
                }
            }
            .navigationTitle(SupportStrings.text("compose.title"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(SupportStrings.text("common.cancel")) { dismiss() }
                        .disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sending {
                        ProgressView()
                    } else {
                        Button(SupportStrings.text("common.send")) {
                            Task { await submit() }
                        }
                        .fontWeight(.semibold)
                        .disabled(!canSend)
                    }
                }
            }
            .onChange(of: pickerItems) { _, items in
                guard !items.isEmpty else { return }
                Task {
                    await loadPickedPhotos(items)
                    pickerItems = []
                }
            }
        }
    }

    private func photoThumbnail(_ item: PendingPhoto) -> some View {
        ZStack(alignment: .topTrailing) {
            #if canImport(UIKit)
            if let uiImage = UIImage(data: item.data) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            #endif
            Button {
                pendingPhotos.removeAll { $0.id == item.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.callout)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.75))
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -4)
        }
        .padding(.top, 4)
        .padding(.trailing, 4)
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        for item in items where pendingPhotos.count < 5 {
            if let data = try? await item.loadTransferable(type: Data.self) {
                pendingPhotos.append(PendingPhoto(data: data))
            }
        }
    }

    private func submit() async {
        sending = true
        failure = nil
        defer { sending = false }

        var uploadedIds: [String] = []
        for photo in pendingPhotos {
            switch await controller.client.uploadImage(photo.data) {
            case .success(let id):
                uploadedIds.append(id)
            case .failure(let error):
                failure = error
                return
            }
        }
        var finalDraft = draft
        finalDraft.uploadIDs = uploadedIds
        switch await controller.client.openTicket(finalDraft) {
        case .success(let ticketId):
            let trimmedSubject = finalDraft.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            onCreated(ticketId, trimmedSubject)
        case .failure(let error):
            failure = error
        }
    }

    private func errorText(_ failure: SupportFailure) -> String {
        switch failure {
        case .offline: SupportStrings.text("error.offline")
        case .unavailable: SupportStrings.text("error.unavailable")
        case .rateLimited: SupportStrings.text("error.rate_limited")
        case .rejected: SupportStrings.text("error.rejected")
        }
    }
}

private struct PendingPhoto: Identifiable {
    let id = UUID()
    let data: Data
}
