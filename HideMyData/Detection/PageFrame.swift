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
