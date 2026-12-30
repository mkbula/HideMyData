import AppKit

struct ExportOptions {
    var removeMetadata = true
}

@MainActor
final class ExportOptionsAccessoryView: NSStackView {
    private let removeMetadataCheckbox: NSButton

    var options: ExportOptions {
        ExportOptions(removeMetadata: removeMetadataCheckbox.state == .on)
    }

    init() {
        removeMetadataCheckbox = NSButton(
            checkboxWithTitle: "Remove metadata",
            target: nil,
            action: nil
        )
        removeMetadataCheckbox.state = .on

        let note = NSTextField(labelWithString: "Strips EXIF, GPS, PDF document properties, annotations, links, forms, and hidden document data where possible.")
        note.font = .preferredFont(forTextStyle: .footnote)
        note.textColor = .secondaryLabelColor
        note.maximumNumberOfLines = 2
        note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = 360

        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 0, right: 0)
        addArrangedSubview(removeMetadataCheckbox)
        addArrangedSubview(note)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 360).isActive = true
    }

    required init?(coder: NSCoder) {
        nil
    }
}

@MainActor
enum ExportWarning {
    /// Asks before exporting something detection could not read. Returns whether to go ahead.
    static func confirm(_ problem: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = problem
        alert.informativeText = "Sensitive details there may not be covered. Check by eye and add boxes by hand before you share the file."
        alert.addButton(withTitle: "Go Back")
        alert.addButton(withTitle: "Export Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }
}
