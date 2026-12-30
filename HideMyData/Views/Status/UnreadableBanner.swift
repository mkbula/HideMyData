import SwiftUI

/// Says what detection could not read, with a link to each page. Stays until the user closes it.
struct UnreadableBanner: View {
    static let height: CGFloat = 40
    static let spacing: CGFloat = 10

    let text: String
    var pages: [Int] = []
    var onSelectPage: (Int) -> Void = { _ in }
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(text)
                .font(.callout)
                .foregroundStyle(.red)
                .lineLimit(1)
                .layoutPriority(1)
            if pages.isEmpty {
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(pages, id: \.self) { page in
                            Button("\(page)") { onSelectPage(page) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .monospacedDigit()
                                .help("Go to page \(page)")
                                .accessibilityLabel("Go to page \(page)")
                        }
                    }
                }
                .scrollIndicators(.never)
            }
            Button("Close", systemImage: "xmark", action: onDismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Close this warning")
        }
        .padding(.horizontal, 14)
        .frame(height: Self.height)
        .glassEffect(.regular.tint(.red.opacity(0.18)), in: .capsule)
    }
}

extension PDFRedactor {
    var showsWarning: Bool { !unreadablePages.isEmpty && !isWarningDismissed && phase != .detecting }
}

extension ImageRedactor {
    var showsWarning: Bool { unreadableReason != nil && !isWarningDismissed && phase != .detecting }
}
