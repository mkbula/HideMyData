import AppKit
import PDFKit

/// Converts between a PDF page's own coordinates and "display" fractions: 0...1 from the
/// bottom left of the page as the reader sees it, after rotation.
struct PageFrame {
    let bounds: CGRect
    let rotation: Int

    init(bounds: CGRect, rotation: Int) {
        self.bounds = bounds
        self.rotation = ((rotation % 360) + 360) % 360
    }

    private static let ciContext = CIContext()

    @MainActor
    init(_ page: PDFPage) {
        self.init(bounds: page.bounds(for: .cropBox), rotation: page.rotation)
    }

    /// The frame in which text reads left to right, given the direction words run in this one.
    /// Pages are often scanned sideways without being marked as rotated.
    func uprighted(for directions: [CGVector]) -> PageFrame {
        var votes = [0: 0, 90: 0, 180: 0, 270: 0]
        for d in directions {
            let turn = abs(d.dx) >= abs(d.dy) ? (d.dx >= 0 ? 0 : 180) : (d.dy >= 0 ? 90 : 270)
            votes[turn, default: 0] += 1
        }
        guard let turn = votes.max(by: { $0.value < $1.value }), turn.key != 0, turn.value * 2 > directions.count else { return self }
        return PageFrame(bounds: bounds, rotation: rotation + turn.key)
    }

    func pageRect(fromDisplay r: CGRect) -> CGRect {
        let unit: CGRect = switch rotation {
        case 90: CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width)
        case 180: CGRect(x: 1 - r.maxX, y: 1 - r.maxY, width: r.width, height: r.height)
        case 270: CGRect(x: r.minY, y: 1 - r.maxX, width: r.height, height: r.width)
        default: r
        }
        return CGRect(
            x: bounds.minX + unit.minX * bounds.width, y: bounds.minY + unit.minY * bounds.height,
            width: unit.width * bounds.width, height: unit.height * bounds.height
        )
    }

    func displayRect(fromPage p: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let u = CGRect(
            x: (p.minX - bounds.minX) / bounds.width, y: (p.minY - bounds.minY) / bounds.height,
            width: p.width / bounds.width, height: p.height / bounds.height
        )
        return switch rotation {
        case 90: CGRect(x: u.minY, y: 1 - u.maxX, width: u.height, height: u.width)
        case 180: CGRect(x: 1 - u.maxX, y: 1 - u.maxY, width: u.width, height: u.height)
        case 270: CGRect(x: 1 - u.maxY, y: u.minX, width: u.height, height: u.width)
        default: u
        }
    }

    /// Turns an image of the unrotated page upright, the way the reader sees it.
    func upright(_ image: CGImage) -> CGImage? {
        let orientation: CGImagePropertyOrientation
        switch rotation {
        case 90: orientation = .right
        case 180: orientation = .down
        case 270: orientation = .left
        default: return image
        }
        let turned = CIImage(cgImage: image).oriented(orientation)
        return Self.ciContext.createCGImage(turned, from: turned.extent)
    }
}
