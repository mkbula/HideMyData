import CoreGraphics
import Foundation

/// Applies the position-based rules to one reading of a page and records confirmed identifiers.
enum RunScanner {
    static func rects(in runs: [TextRun], tracer: inout IdentifierTracer) -> [CGRect] {
        let joined = TextRun.joiningSplitDigits(runs)
        var rects: [CGRect] = []

        // Whole runs are already covered by the page-text pass; joined ones only exist here.
        for run in joined {
            for span in PatternMatcher.detect(run.text) {
                rects.append(run.rect(for: span.start..<span.end))
                tracer.confirm(span)
            }
        }
        for hit in LabelRules.hits(in: runs + joined) {
            rects.append(hit.rect)
            if hit.kind.isTraceable { tracer.confirm(hit.value) }
        }
        return rects
    }
}

extension IdentifierTracer {
    /// Confirms a detected span if it is the kind of value that is safe to search for elsewhere.
    mutating func confirm(_ span: DetectedSpan) {
        guard span.confidence >= 0.8, ["secret", "account_number", "private_phone"].contains(span.category) else { return }
        let value = span.text.filter { $0.isLetter || $0.isNumber }
        guard (9...34).contains(value.count) else { return }
        confirm(value)
    }
}

extension DetectedSpan {
    var isConfidentName: Bool { category == "private_person" && confidence >= 0.7 }
}
