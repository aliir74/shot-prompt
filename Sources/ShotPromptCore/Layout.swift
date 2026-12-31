import CoreGraphics
import Foundation

// Keeps a window of this size inside the visible screen, margin points from each edge.
public func clamp(origin: CGPoint, size: CGSize, in visible: CGRect, margin: CGFloat = 8) -> CGPoint {
    CGPoint(
        x: min(max(origin.x, visible.minX + margin), visible.maxX - size.width - margin),
        y: min(max(origin.y, visible.minY + margin), visible.maxY - size.height - margin))
}

public let iconSize: CGFloat = 64

// The icon sits just inside the capture's top-left corner (screen coordinates,
// y up). Without the capture's region, it sits just past the mouse, which is
// where the capture region ended.
public func iconOrigin(capture: CGRect?, mouse: CGPoint, visible: CGRect) -> CGPoint {
    let origin =
        capture.map { CGPoint(x: $0.minX + 8, y: $0.maxY - iconSize - 8) }
        ?? CGPoint(x: mouse.x + 8, y: mouse.y - iconSize - 8)
    return clamp(origin: origin, size: CGSize(width: iconSize, height: iconSize), in: visible)
}

public enum PanelMetrics {
    public static let width: CGFloat = 480
    public static let thumb: CGFloat = 64
    // Space above the prompt (the transparent title bar) and below it (the status row).
    public static let top: CGFloat = 16
    public static let bottom: CGFloat = 42
    public static let footerHeight: CGFloat = 46
    public static let composeBottom: CGFloat = footerHeight + 20
    public static let minHeight: CGFloat = composeBottom + top + 44
    public static let sendSize: CGFloat = 30
    public static let sendSpace: CGFloat = sendSize + 10
    // Where the prompt, its chips and the status line start. Beside the
    // thumbnail when composing; in a reply panel the thumbnail is in the
    // header, so they line up with the reply's left edge.
    public static func inputX(mirroring: Bool) -> CGFloat { mirroring ? 12 : thumb + 28 }
}

// A capture's thumbnail fills its box only as far as its shape allows, so
// the frame and hairline drawn around it hug the image instead of a square
// with empty bands. It keeps to the box's top edge (the prompt beside it
// starts there), or its middle, and is never thinner than `minSide`.
public func thumbFrame(image: CGSize, in box: CGRect, alignTop: Bool, minSide: CGFloat = 12) -> CGRect {
    guard image.width > 0, image.height > 0 else { return box }
    let scale = min(box.width / image.width, box.height / image.height)
    let w = min(max(round(image.width * scale), minSide), box.width)
    let h = min(max(round(image.height * scale), minSide), box.height)
    let x = box.minX + round((box.width - w) / 2)
    let y = alignTop ? box.maxY - h : box.minY + round((box.height - h) / 2)
    return CGRect(x: x, y: y, width: w, height: h)
}

// The panel opens with its top edge where the icon's top edge was.
public func panelOrigin(iconFrame: CGRect, panelHeight: CGFloat, visible: CGRect) -> CGPoint {
    clamp(
        origin: CGPoint(x: iconFrame.minX, y: iconFrame.maxY - panelHeight),
        size: CGSize(width: PanelMetrics.width, height: panelHeight), in: visible)
}

public struct PromptFit: Equatable {
    // The prompt's height.
    public let height: CGFloat
    // Past the line cap: show a scroller and let the view scroll.
    public let scrolls: Bool
    // The panel's height for that prompt.
    public let panelHeight: CGFloat
    // The minimum panel height can leave extra room below a short prompt.
    public var promptY: CGFloat { panelHeight - PanelMetrics.top - height }
}

// The prompt grows to fit the text, at least one line and at most maxLines;
// past that it scrolls. `chips` is the height of the context chips under it.
public func fitPrompt(
    usedHeight: CGFloat, lineHeight: CGFloat, maxLines: CGFloat,
    chips: CGFloat = 0, destinationRow: CGFloat = 0
) -> PromptFit {
    let line = ceil(lineHeight)
    let used = ceil(usedHeight)
    let cap = line * maxLines
    let h = min(max(used, line), cap)
    let height = max(PanelMetrics.minHeight, PanelMetrics.composeBottom + chips + h + PanelMetrics.top)
    return PromptFit(height: h, scrolls: used > cap, panelHeight: height + destinationRow)
}

// The panel grows downward from its top edge, but not below the visible screen.
public func grownFrame(_ frame: CGRect, height: CGFloat, visible: CGRect?) -> CGRect {
    var f = frame
    f.origin.y = frame.maxY - height
    f.size.height = height
    if let vis = visible, f.minY < vis.minY + 8 { f.origin.y = vis.minY + 8 }
    return f
}

public enum PopupMetrics {
    public static let rowHeight: CGFloat = 34
    public static let headerHeight: CGFloat = 28
    public static func height(of row: PopupRow) -> CGFloat {
        if case .header = row { return headerHeight }
        if case .item(let item) = row, case .thread = item.target { return 48 }
        return rowHeight
    }
    public static let searchHeight: CGFloat = 54
    // Keep the search field visible while scrolling long result lists.
    public static let maxListHeight: CGFloat = 452
    public static let padding: CGFloat = 8
    // Space between the panel and the popup.
    public static let gap: CGFloat = 4
}

// The search field, the rows (scrolling past maxListHeight) and padding.
public func popupHeight(_ rows: [PopupRow]) -> CGFloat {
    let list = rows.reduce(CGFloat(0)) { sum, row in
        sum + PopupMetrics.height(of: row)
    }
    return PopupMetrics.searchHeight + min(list, PopupMetrics.maxListHeight) + PopupMetrics.padding
}

// The popup hangs under the panel, as wide as it; above it when there is no
// room below; always kept on the screen.
public func popupFrame(panel: CGRect, height: CGFloat, visible: CGRect) -> CGRect {
    var y = panel.minY - PopupMetrics.gap - height
    if y < visible.minY + 8 { y = panel.maxY + PopupMetrics.gap }
    let size = CGSize(width: panel.width, height: height)
    return CGRect(origin: clamp(origin: CGPoint(x: panel.minX, y: y), size: size, in: visible), size: size)
}

public enum TargetChipMetrics {
    public static let height: CGFloat = 26
    // Room around the label inside the chip.
    public static let padding: CGFloat = 16
    public static let minWidth: CGFloat = 60
    // Space between the hint and the chip.
    public static let gap: CGFloat = 8
}

public struct TargetLayout: Equatable {
    public let chipFrame: CGRect
    public let hintWidth: CGFloat
}

// The target chip sits at the right edge of the status row, as wide as its
// label; the hint keeps its full width first, so a long message shrinks the
// chip, down to minWidth. The hint gets what is left, never less than 0.
public func targetLayout(
    containerWidth: CGFloat, labelWidth: CGFloat, hintMinX: CGFloat,
    hintWidth: CGFloat
) -> TargetLayout {
    let right = containerWidth - 12
    let want = ceil(labelWidth) + TargetChipMetrics.padding
    let room = right - hintMinX - ceil(hintWidth) - TargetChipMetrics.gap
    let w = min(want, max(room, TargetChipMetrics.minWidth))
    return TargetLayout(
        chipFrame: CGRect(x: right - w, y: 10, width: w, height: TargetChipMetrics.height),
        hintWidth: max(right - w - hintMinX - TargetChipMetrics.gap, 0))
}

public struct Fade: Equatable {
    // Fade the top edge: text is hidden above.
    public let top: Bool
    // Fade the bottom edge: text is hidden below.
    public let bottom: Bool
    // How far in from each edge the fade reaches, as a fraction of the height.
    public let edge: Double
}

// Once the prompt scrolls, the text fades into whichever edge hides more.
public func fade(visible: CGRect, documentHeight: CGFloat, scrolls: Bool) -> Fade {
    Fade(
        top: scrolls && visible.minY > 0.5,
        bottom: scrolls && visible.maxY < documentHeight - 0.5,
        edge: Double(min(24 / max(visible.height, 1), 0.5)))
}

public enum ChipMetrics {
    public static let height: CGFloat = 18
    public static let gap: CGFloat = 4
    // A long window title is cut to this width; its tooltip has all of it.
    public static let maxWidth: CGFloat = 150
}

public struct ChipLayout: Equatable {
    // Each chip's frame, with y counted down from the top of the chip area.
    public let frames: [CGRect]
    // The chip area's height, a gap under the prompt included; 0 with no chips.
    public let height: CGFloat
}

// Chips flow left to right from x, wrapping onto a new row at maxX. Each is
// as wide as its content, at most ChipMetrics.maxWidth.
public func chipLayout(widths: [CGFloat], x: CGFloat, maxX: CGFloat) -> ChipLayout {
    var frames: [CGRect] = []
    var cx = x
    var row: CGFloat = 0
    for raw in widths {
        let w = min(ceil(raw), ChipMetrics.maxWidth, maxX - x)
        if cx > x && cx + w > maxX {
            cx = x
            row += 1
        }
        frames.append(
            CGRect(x: cx, y: row * (ChipMetrics.height + ChipMetrics.gap), width: w, height: ChipMetrics.height))
        cx += w + ChipMetrics.gap
    }
    let height = frames.isEmpty ? 0 : (row + 1) * (ChipMetrics.height + ChipMetrics.gap) + 2
    return ChipLayout(frames: frames, height: height)
}

public enum MirrorMetrics {
    // The header row at the top of a reply panel: a small thumbnail, then the
    // prompt as sent, then ✕. The reply starts right under it.
    public static let thumbWidth: CGFloat = 44
    public static let thumbHeight: CGFloat = 30
    public static let header: CGFloat = 10 + thumbHeight + 8
    public static let gap: CGFloat = 8
    // The follow-up box: room above and below the prompt inside its rounded field.
    public static let fieldInset: CGFloat = 6
    // Small, so a short reply (or the working spinner alone) leaves no empty band.
    public static let minReply: CGFloat = 20
    public static let maxReply: CGFloat = 420
    // How close to the bottom counts as "at the bottom" for following new text.
    public static let followSlack: CGFloat = 24
}

public struct MirrorFit: Equatable {
    // The reply view's bottom edge, from the panel's bottom.
    public let replyY: CGFloat
    public let replyHeight: CGFloat
    // The reply is taller than its view: show a scroller.
    public let scrolls: Bool
    public let panelHeight: CGFloat
}

// A reply panel, bottom to top: the status row, the chips, the follow-up
// prompt in its field, the reply, the thumbnail row. The reply grows to its content, from
// minReply up to maxReply or what the screen has room for, then scrolls.
public func fitMirror(replyContent: CGFloat, promptHeight: CGFloat, chips: CGFloat, visibleHeight: CGFloat) -> MirrorFit
{
    let replyY = PanelMetrics.bottom + chips + promptHeight + 2 * MirrorMetrics.fieldInset + MirrorMetrics.gap
    let room = visibleHeight - 16 - replyY - MirrorMetrics.gap - MirrorMetrics.header
    let cap = max(MirrorMetrics.minReply, min(MirrorMetrics.maxReply, room))
    let content = ceil(replyContent)
    let height = min(max(content, MirrorMetrics.minReply), cap)
    return MirrorFit(
        replyY: replyY, replyHeight: height, scrolls: content > cap,
        panelHeight: replyY + height + MirrorMetrics.gap + MirrorMetrics.header)
}

// New text keeps the reply scrolled to the bottom only while you are there;
// scroll up to read and it stays put.
public func followsBottom(visibleMaxY: CGFloat, documentHeight: CGFloat) -> Bool {
    documentHeight - visibleMaxY <= MirrorMetrics.followSlack
}

// The x of each button under a reply, laid right to left from `right` with
// `gap` between those that show; a hidden one gets nil. Returns the x where
// the status line must end too.
public func replyButtonsX(widths: [CGFloat], shown: [Bool], right: CGFloat, gap: CGFloat = 8)
    -> (xs: [CGFloat?], statusRight: CGFloat)
{
    var edge = right
    var xs: [CGFloat?] = []
    for (w, show) in zip(widths, shown) {
        guard show else {
            xs.append(nil)
            continue
        }
        xs.append(edge - w)
        edge -= w + gap
    }
    return (xs, edge)
}
