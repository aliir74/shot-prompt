import AppKit
import ShotPromptCore

// A layer cornerRadius leaves the blur's square corners drawn as white; a
// mask image clips the material itself and the window shadow follows it. The
// corners are cap insets, so the mask stretches when the window resizes.
package func roundedMask(size: NSSize, radius: CGFloat) -> NSImage {
    let image = NSImage(size: size, flipped: false) { r in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
        return true
    }
    image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
    image.resizingMode = .stretch
    return image
}

// The keys the status line names, drawn as keycaps.
let statusKeys: Set<String> = ["\u{21A9}", "\u{21E5}", "esc"]

// A key drawn as a keycap: its glyph in a small rounded box. The image draws
// at display time, so it follows light and dark mode.
func keycap(_ glyph: String, beside font: NSFont) -> NSAttributedString {
    let glyphFont = NSFont.systemFont(ofSize: glyph.count > 1 ? 9 : 10, weight: .medium)
    let width = ceil(NSAttributedString(string: glyph, attributes: [.font: glyphFont]).size().width)
    let size = NSSize(width: max(16, width + 8), height: 14)
    let image = NSImage(size: size, flipped: false) { r in
        let box = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        box.fill()
        NSColor.labelColor.withAlphaComponent(0.28).setStroke()
        box.lineWidth = 0.5
        box.stroke()
        let text = NSAttributedString(
            string: glyph,
            attributes: [
                .font: glyphFont, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.8),
            ])
        let t = text.size()
        text.draw(at: NSPoint(x: (r.width - t.width) / 2, y: (r.height - t.height) / 2 + 0.5))
        return true
    }
    let pic = NSTextAttachment()
    pic.image = image
    pic.bounds = NSRect(x: 0, y: round((font.capHeight - size.height) / 2), width: size.width, height: size.height)
    return NSAttributedString(attachment: pic)
}

// An SF Symbol inline in a line of text, in one colour.
package func inlineSymbol(
    _ name: String, color: NSColor, beside font: NSFont, size: CGFloat? = nil,
    weight: NSFont.Weight = .semibold
) -> NSAttributedString {
    guard
        let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: size ?? font.pointSize, weight: weight)
                    .applying(.init(paletteColors: [color])))
    else { return NSAttributedString() }
    let pic = NSTextAttachment()
    pic.image = symbol
    pic.bounds = NSRect(
        x: 0, y: round((font.capHeight - symbol.size.height) / 2),
        width: symbol.size.width, height: symbol.size.height)
    return NSAttributedString(attachment: pic)
}

// The status line as shown. Core writes it as plain text ("↩ new thread ·
// ⇥ change", "T3 isn't running · ↩ retry"); here each named key becomes a
// keycap with its action after it ("New thread"), and a problem gets a
// coloured sign in front while its words stay in the normal text colour.
package func styledStatus(_ text: String, tone: StatusTone, font: NSFont) -> NSAttributedString {
    let out = NSMutableAttributedString()
    let color: NSColor = tone == .normal ? .secondaryLabelColor : .labelColor
    let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    switch tone {
    case .error: out.append(inlineSymbol("exclamationmark.triangle.fill", color: .systemRed, beside: font))
    case .attention: out.append(inlineSymbol("exclamationmark.circle.fill", color: .systemOrange, beside: font))
    case .normal: break
    }
    if tone != .normal { out.append(NSAttributedString(string: " ", attributes: plain)) }
    let parts = text.components(separatedBy: " \u{00B7} ")
    for (i, part) in parts.enumerated() {
        let words = part.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        if i > 0 {
            // A key after text gets a gap, not a dot: the keycap separates them.
            let next = statusKeys.contains(String(part.prefix { $0 != " " }))
            out.append(NSAttributedString(string: next ? "   " : " \u{00B7} ", attributes: plain))
        }
        var capitalizeNext = false
        for (j, w) in words.enumerated() {
            if j > 0 { out.append(NSAttributedString(string: " ", attributes: plain)) }
            if statusKeys.contains(w) {
                out.append(keycap(w, beside: font))
                capitalizeNext = j == 0
                continue
            }
            // An action after its key, and the line's first word, start with a capital.
            let first = i == 0 && j == 0
            let shown = capitalizeNext || first ? w.prefix(1).uppercased() + w.dropFirst() : w
            capitalizeNext = false
            out.append(NSAttributedString(string: shown, attributes: plain))
        }
    }
    let para = NSMutableParagraphStyle()
    para.lineBreakMode = .byTruncatingTail
    out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
    return out
}

// The status as VoiceOver reads it: the keys by name.
package func spokenStatus(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{21A9}", with: "Return")
        .replacingOccurrences(of: "\u{21E5}", with: "Tab")
        .replacingOccurrences(of: "esc ", with: "Escape ")
}

// The destination selector's title. Core names it "+ project" for a new
// thread or "→ title · project" for an open one; here the sign becomes a
// folder or a speech bubble, the project is quieter than the thread, and a
// chevron says it opens a list.
package func destinationTitle(_ label: String, font: NSFont, wraps: Bool = false) -> NSAttributedString {
    var text = label
    var symbol = "folder"
    var tint = NSColor.secondaryLabelColor
    if text.hasPrefix("\u{2192} ") {
        text.removeFirst(2)
        symbol = "bubble.left.fill"
        tint = .controlAccentColor
    } else if text.hasPrefix("+ ") {
        text.removeFirst(2)
    }
    let para = NSMutableParagraphStyle()
    para.alignment = wraps ? .left : .center
    para.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
    if wraps {
        para.firstLineHeadIndent = TargetChipMetrics.padding / 2
        para.headIndent = TargetChipMetrics.padding / 2
        para.tailIndent = -TargetChipMetrics.padding / 2
    }
    let main: [NSAttributedString.Key: Any] = [
        .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: para,
    ]
    let quiet: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: font.pointSize),
        .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para,
    ]
    let out = NSMutableAttributedString()
    out.append(inlineSymbol(symbol, color: tint, beside: font, size: font.pointSize - 1, weight: .regular))
    out.append(NSAttributedString(string: " ", attributes: main))
    if let dot = text.range(of: " \u{00B7} ", options: .backwards) {
        out.append(NSAttributedString(string: String(text[..<dot.lowerBound]), attributes: main))
        out.append(NSAttributedString(string: String(text[dot.lowerBound...]), attributes: quiet))
    } else {
        out.append(NSAttributedString(string: text, attributes: main))
    }
    out.append(NSAttributedString(string: "  ", attributes: main))
    out.append(
        inlineSymbol(
            "chevron.up.chevron.down", color: .secondaryLabelColor, beside: font,
            size: font.pointSize - 3, weight: .semibold))
    out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
    return out
}

// The panel's one button style: a small push button. The failure's action,
// Open in T3, Copy and Settle all use it.
package func panelButtonStyle(_ b: NSButton) {
    b.isBordered = true
    b.bezelStyle = .push
    b.controlSize = .small
    b.font = .systemFont(ofSize: 11)
}
