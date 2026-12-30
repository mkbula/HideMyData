import SwiftUI

struct DocumentSurface: View {
    @Bindable var redactor: PDFRedactor

    var body: some View {
        if let document = redactor.document {
            VStack(spacing: UnreadableBanner.spacing) {
                if redactor.showsWarning {
                    UnreadableBanner(
                        text: redactor.unreadablePages.count == 1
                            ? "Page not read in full. Check it before sharing:"
                            : "Pages not read in full. Check them before sharing:",
                        pages: redactor.unreadablePages,
                        onSelectPage: redactor.show(page:),
                        onDismiss: { redactor.isWarningDismissed = true }
                    )
                }
                PDFKitView(
                    document: document,
                    editingMode: redactor.editingMode,
                    redactor: redactor,
                    pageJump: redactor.pageJump
                )
                .clipShape(.rect(cornerRadius: 16))
                .shadow(color: .black.opacity(0.10), radius: 22, y: 6)
            }
            .padding(.horizontal, 18)
            .padding(.top, 84)
            .padding(.bottom, 18)
        }
    }
}
