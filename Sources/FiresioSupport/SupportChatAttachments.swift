import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct MessageDayGroup: Identifiable {
    let date: Date
    var messages: [SupportMessage]
    var id: Date { date }
}

struct LightboxPayload: Identifiable {
    let id = UUID()
    let data: Data
    let filename: String
}

struct ChatAttachmentThumb: View {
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

struct AttachmentLightboxView: View {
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
