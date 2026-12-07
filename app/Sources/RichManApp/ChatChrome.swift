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
        RoundedCornerShape(
            topLeading: 20,
            bottomLeading: mine ? 20 : 6,
            bottomTrailing: mine ? 6 : 20,
            topTrailing: 20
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
