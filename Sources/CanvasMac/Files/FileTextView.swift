import AppKit
import SwiftUI

/// A read-only, selectable code view with line numbers; one text view so a selection can span many lines.
struct FileTextView: NSViewRepresentable {
    let text: String
    var highlight: ClosedRange<Int>?

    private static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        let textView = scroll.documentView as! NSTextView
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.textContainerInset = NSSize(width: 0, height: Space.md)
        textView.textContainer?.widthTracksTextView = true
        let ruler = LineNumberRuler(textView: textView)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, let storage = textView.textStorage else { return }
        let key = "\(text.hashValue)|\(String(describing: highlight))"
        guard context.coordinator.shown != key else { return }
        context.coordinator.shown = key

        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: Self.font, .foregroundColor: NSColor.labelColor,
        ])
        let lines = lineRanges(in: text as NSString)
        if let highlight, highlight.lowerBound >= 1, highlight.lowerBound <= lines.count {
            let first = lines[highlight.lowerBound - 1]
            let last = lines[min(highlight.upperBound, lines.count) - 1]
            let range = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
            attributed.addAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.18), range: range)
            storage.setAttributedString(attributed)
            DispatchQueue.main.async { textView.scrollRangeToVisible(range) }
        } else {
            storage.setAttributedString(attributed)
        }
        (scroll.verticalRulerView as? LineNumberRuler)?.updateWidth(lineCount: lines.count)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var shown: String? }
}

/// Ranges of each line, newline included, so line N is index N-1.
private func lineRanges(in text: NSString) -> [NSRange] {
    var ranges: [NSRange] = []
    var start = 0
    repeat {
        let line = text.lineRange(for: NSRange(location: start, length: 0))
        ranges.append(line)
        start = NSMaxRange(line)
    } while start < text.length
    if text.length > 0, text.hasSuffix("\n") { ranges.append(NSRange(location: text.length, length: 0)) }
    return ranges
}

/// Draws each line's number beside its first wrapped fragment.
private final class LineNumberRuler: NSRulerView {
    private weak var textView: NSTextView?
    private let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        NotificationCenter.default.addObserver(self, selector: #selector(redraw),
                                               name: NSView.boundsDidChangeNotification,
                                               object: textView.enclosingScrollView?.contentView)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func redraw() { needsDisplay = true }

    func updateWidth(lineCount: Int) {
        let digits = CGFloat(String(lineCount).count)
        ruleThickness = digits * DiffScrollView.Gutters.digitWidth + Space.md + DiffScrollView.Gutters.gap
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return }
        let text = textView.string as NSString
        let origin = convert(NSPoint.zero, from: textView).y + textView.textContainerInset.height
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]

        var number = text.substring(to: chars.location).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        var index = chars.location
        func draw(_ y: CGFloat) {
            let label = "\(number)" as NSString
            let width = label.size(withAttributes: attrs).width
            label.draw(at: NSPoint(x: ruleThickness - DiffScrollView.Gutters.gap - width, y: origin + y), withAttributes: attrs)
        }
        while index < NSMaxRange(chars) {
            let line = text.lineRange(for: NSRange(location: index, length: 0))
            let glyph = layout.glyphIndexForCharacter(at: line.location)
            draw(layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY)
            number += 1
            index = NSMaxRange(line)
        }
        if index == text.length, text.length == 0 || text.hasSuffix("\n") {
            draw(layout.extraLineFragmentRect.minY)
        }
    }
}
