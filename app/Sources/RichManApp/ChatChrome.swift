import SwiftUI
import UIKit

/// Shared geometry for the chat screens. Bubble frames are published in the
/// window space so the swipe-back gesture can tell an empty area from a
/// message bubble. The frames live in a plain reference type so scrolling and
/// reply swipes do not trigger a SwiftUI re-render.
final class ChatBubbleGeometry {
    var frames: [CGRect] = []
}

enum BubbleStyle {
    /// Android's bubbleShape: rounded everywhere except a 4pt corner on the
    /// sender's side.
    static func shape(mine: Bool) -> RoundedCornerShape {
        // Reference design: no tail, the same generous radius on every corner.
        RoundedCornerShape(
            topLeading: 26,
            bottomLeading: 26,
            bottomTrailing: 26,
            topTrailing: 26
        )
    }

    /// Signal sizes bubbles relative to the transcript width (about 78%).
    /// A fixed 300 pt cap looked cramped on the Pro Max and wasted space on
    /// smaller phones.
    static var maxBubbleWidth: CGFloat {
        let screen = UIScreen.main.bounds.width
        return min(360, max(260, screen * 0.78))
    }

    static func color(mine: Bool, mentioned: Bool = false) -> Color {
        if mine { return RM.bubbleMe }
        if mentioned { return RM.primary.opacity(0.16) }
        return RM.bubbleThem
    }
}


/// Signal's bubble geometry: the bubble is as wide as its widest row, the body
/// is left-aligned and the final row (time + status) hugs the right edge. A
/// plain VStack would either widen every short bubble to the 300 pt cap or
/// centre the text, so the two alignments are handled explicitly.
/// Signal's receipt assets, measured from the shipped PDFs:
///   sent       one outlined circle with a check (48x48)
///   delivered  two overlapping outlined circles, each with a check (72x48)
///   read       the same two circles filled, checks punched out (72x48)
///   clock      the disappearing-message timer, drawn on the same grid so it
///              sits on exactly the same line as the receipts (48x48)
enum ReadReceiptGlyph {
    enum Variant { case sent, delivered, read, clock }

    static func image(
        _ variant: Variant, tint: UIColor, size: CGFloat = 16
    ) -> UIImage {
        let height = size
        let isDouble = variant == .delivered || variant == .read
        let width = isDouble ? height * 1.5 : height
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = UIScreen.main.scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height), format: format
        )
        return renderer.image { context in
            let ctx = context.cgContext
            let stroke = height * 0.072
            let diameter = height - stroke
            let firstX = stroke / 2 + diameter / 2
            let centers: [CGPoint] = isDouble
                ? [CGPoint(x: firstX, y: height / 2),
                   CGPoint(x: firstX + diameter / 2, y: height / 2)]
                : [CGPoint(x: width / 2, y: height / 2)]

            func circleRect(_ center: CGPoint, grow: CGFloat = 0) -> CGRect {
                CGRect(
                    x: center.x - diameter / 2 - grow,
                    y: center.y - diameter / 2 - grow,
                    width: diameter + grow * 2,
                    height: diameter + grow * 2
                )
            }

            func drawCircle(_ center: CGPoint) {
                let circle = UIBezierPath(ovalIn: circleRect(center))
                circle.lineWidth = stroke
                if variant == .read {
                    tint.setFill()
                    circle.fill()
                } else {
                    tint.setStroke()
                    circle.stroke()
                }
            }

            func drawCheck(_ center: CGPoint) {
                let d = diameter
                let check = UIBezierPath()
                check.move(to: CGPoint(
                    x: center.x - d * 0.24, y: center.y + d * 0.04
                ))
                check.addLine(to: CGPoint(
                    x: center.x - d * 0.06, y: center.y + d * 0.20
                ))
                check.addLine(to: CGPoint(
                    x: center.x + d * 0.28, y: center.y - d * 0.24
                ))
                check.lineWidth = stroke
                check.lineCapStyle = .round
                check.lineJoinStyle = .round
                if variant == .read {
                    ctx.setBlendMode(.clear)
                    UIColor.black.setStroke()
                    check.stroke()
                    ctx.setBlendMode(.normal)
                } else {
                    tint.setStroke()
                    check.stroke()
                }
            }

            if variant == .clock {
                // Same circle, stroke and optical centre as a receipt, with
                // hands instead of a check.
                let center = CGPoint(x: width / 2, y: height / 2)
                let circle = UIBezierPath(ovalIn: circleRect(center))
                circle.lineWidth = stroke
                tint.setStroke()
                circle.stroke()

                let radius = diameter / 2
                let hands = UIBezierPath()
                hands.move(to: center)
                hands.addLine(to: CGPoint(
                    x: center.x, y: center.y - radius * 0.58
                ))
                hands.move(to: center)
                hands.addLine(to: CGPoint(
                    x: center.x + radius * 0.44, y: center.y
                ))
                hands.lineWidth = stroke
                hands.lineCapStyle = .round
                hands.stroke()
                return
            }

            if let back = centers.first, centers.count == 2 {
                // Back glyph.
                drawCircle(back)
                drawCheck(back)
                // The front circle must occlude the back one: erase everything
                // under the front's outer edge, then draw the front on top.
                let front = centers[1]
                ctx.setBlendMode(.clear)
                UIColor.black.setFill()
                UIBezierPath(ovalIn: circleRect(front, grow: stroke)).fill()
                ctx.setBlendMode(.normal)
                drawCircle(front)
                drawCheck(front)
            } else if let center = centers.first {
                drawCircle(center)
                drawCheck(center)
            }
        }
    }
}

struct BubbleStack: Layout {
    var spacing: CGFloat = 3

    private func measure(_ subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        if ideal.width <= maxWidth { return ideal }
        return subview.sizeThatFits(
            ProposedViewSize(width: maxWidth, height: nil)
        )
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var width: CGFloat = 0
        var height: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let size = measure(subview, maxWidth: maxWidth)
            width = max(width, size.width)
            height += size.height
            if index > 0 { height += spacing }
        }
        return CGSize(width: min(width, maxWidth), height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let size = measure(subview, maxWidth: bounds.width)
            let isLast = index == subviews.count - 1
            let x = isLast ? bounds.maxX - size.width : bounds.minX
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            y += size.height + spacing
        }
    }
}

/// Per-corner radius without `UnevenRoundedRectangle` (iOS 17 only).
/// Uses quad curves, which is visually close to continuous corners.
struct RoundedCornerShape: Shape {
    var topLeading: CGFloat = 20
    var bottomLeading: CGFloat = 20
    var bottomTrailing: CGFloat = 20
    var topTrailing: CGFloat = 20

    func path(in rect: CGRect) -> Path {
        let limit = min(rect.width, rect.height) / 2
        let tl = min(topLeading, limit)
        let tr = min(topTrailing, limit)
        let bl = min(bottomLeading, limit)
        let br = min(bottomTrailing, limit)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + tr),
            control: CGPoint(x: rect.maxX, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - br, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - bl),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + tl, y: rect.minY),
            control: CGPoint(x: rect.minX, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }
}

enum ChatTime {
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let weekday: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "EEEE"
        return formatter
    }()

    private static let fullDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter
    }()

    /// Signal renders only the clock inside a bubble; the calendar context
    /// comes from the day dividers.
    static func label(_ date: Date) -> String {
        clock.string(from: date)
    }

    /// Fresh messages read like Signal: "たった今" / "N分前" and then fall back
    /// to the normal clock. Callers re-render through a TimelineView so the
    /// wording advances in real time.
    static func shortLabel(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "たった今" }
        if seconds < 3600 { return "\(Int(seconds / 60))分前" }
        return label(date)
    }

    /// Signal's divider wording: 今日 / 昨日 / weekday / full date.
    static func dayLabel(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今日" }
        if calendar.isDateInYesterday(date) { return "昨日" }
        let days = calendar.dateComponents(
            [.day], from: date, to: Date()
        ).day ?? 99
        if days < 6 { return weekday.string(from: date) }
        return fullDate.string(from: date)
    }
}

/// Global Y of the bottom sentinel, used to decide whether the latest
/// message is visible (onAppear on a 1px sentinel is unreliable in a
/// LazyVStack because it can be created before it scrolls into view).
struct ChatBottomYKey: PreferenceKey {
    static var defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

struct ChatViewportBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Per-row bounds in the scroll view, so a receipt is only sent for messages
/// that have actually been on screen. Signal uses the same idea: the bottom
/// most visible row (`lastVisibleSortId`) is the read boundary.
struct ChatRowBoundsKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(
        value: inout [String: CGRect], nextValue: () -> [String: CGRect]
    ) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// The scroll view's own frame: the area in which a row counts as visible.
struct ChatViewportRectKey: PreferenceKey {
    static var defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0 || next.height > 0 { value = next }
    }
}

private struct ChatRowBoundsRecorder: ViewModifier {
    let id: String

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ChatRowBoundsKey.self,
                    value: [id: proxy.frame(in: .global)]
                )
            }
        )
    }
}

extension View {
    func chatRowBounds(_ id: String) -> some View {
        modifier(ChatRowBoundsRecorder(id: id))
    }
}

/// Live geometry for the read boundary. Kept out of `@State` so every
/// scroll tick does not invalidate the whole chat body, the same reason
/// `ChatBubbleGeometry` exists.
final class ChatVisibilityTracker {
    var rowBounds: [String: CGRect] = [:]
    var viewport: CGRect = .zero
}

/// Mirrors Signal's preconditions before a read receipt goes out: the
/// conversation must be attached to a window and nothing (sheet, full screen
/// cover, call UI) may be presented on top of it.
final class ChatScreenProbe: UIViewController {
    var isOnScreen: Bool {
        guard view.window != nil else { return false }
        var node: UIViewController? = self
        while let current = node {
            if current.presentedViewController != nil { return false }
            if current.isBeingDismissed || current.isMovingFromParent {
                return false
            }
            node = current.parent
        }
        return true
    }
}

struct ChatScreenProbeView: UIViewControllerRepresentable {
    let onResolve: (ChatScreenProbe?) -> Void

    func makeUIViewController(context: Context) -> ChatScreenProbe {
        let probe = ChatScreenProbe()
        probe.view.backgroundColor = .clear
        probe.view.isUserInteractionEnabled = false
        DispatchQueue.main.async { onResolve(probe) }
        return probe
    }

    func updateUIViewController(
        _ uiViewController: ChatScreenProbe, context: Context
    ) {
        DispatchQueue.main.async { onResolve(uiViewController) }
    }
}

struct BubbleFrameKey: PreferenceKey {
    static var defaultValue: [CGRect] = []

    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

private struct BubbleFrameRecorder: ViewModifier {
    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: BubbleFrameKey.self,
                    value: [proxy.frame(in: .global)]
                )
            }
        )
    }
}

extension View {
    func recordBubbleFrame() -> some View {
        modifier(BubbleFrameRecorder())
    }
}

struct DateDivider: View {
    let date: Date

    var body: some View {
        Text(ChatTime.dayLabel(date))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(RM.onSurfaceVariant)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
    }
}

/// Swipe right in the empty left half of the chat to go back to the talks list.
/// A drag that starts on a bubble is left to the swipe-to-reply gesture.
private struct SwipeBackToTalksModifier: ViewModifier {
    let geometry: ChatBubbleGeometry
    let onBack: () -> Void

    @State private var offset: CGFloat = 0
    @State private var engaged = false
    @State private var width: CGFloat = 393

    func body(content: Content) -> some View {
        content
            .offset(x: offset * 0.35)
            .overlay(alignment: .leading) {
                if offset > 8 {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                        Text("トーク一覧")
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(RM.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RM.surface, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    .padding(.leading, 14)
                    .opacity(Double(min(1, (offset - 8) / 56)))
                    .allowsHitTesting(false)
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { width = proxy.size.width }
                        .onChange(of: proxy.size.width) { new in width = new }
                }
            )
            .simultaneousGesture(gesture)
    }

    private var gesture: some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .onChanged { value in
                if !engaged {
                    guard candidate(value) else { return }
                    engaged = true
                }
                offset = max(0, value.translation.width)
            }
            .onEnded { value in
                let fire = engaged && value.translation.width >= 72
                engaged = false
                if fire {
                    offset = 0
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onBack()
                } else {
                    withAnimation(.easeOut(duration: 0.18)) { offset = 0 }
                }
            }
    }

    private func candidate(_ value: DragGesture.Value) -> Bool {
        let dx = value.translation.width
        let dy = value.translation.height
        guard dx > 0, abs(dx) > abs(dy) * 1.4 else { return false }
        let start = value.startLocation
        // Leave the left edge to the system interactive-pop gesture.
        guard start.x > 24, start.x < width * 0.5 else { return false }
        return !geometry.frames.contains {
            $0.insetBy(dx: -8, dy: -8).contains(start)
        }
    }
}

extension View {
    func swipeBackToTalks(
        geometry: ChatBubbleGeometry,
        onBack: @escaping () -> Void
    ) -> some View {
        modifier(SwipeBackToTalksModifier(geometry: geometry, onBack: onBack))
    }
}
