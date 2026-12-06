import SwiftUI
import UIKit
import CoreText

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
    static func shape(mine: Bool) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 16,
            bottomLeadingRadius: mine ? 16 : 4,
            bottomTrailingRadius: mine ? 4 : 16,
            topTrailingRadius: 16,
            style: .continuous
        )
    }

    static func color(mine: Bool, mentioned: Bool = false) -> Color {
        if mine { return RM.bubbleMe }
        if mentioned { return RM.primary.opacity(0.16) }
        return RM.bubbleThem
    }
}

/// Signal reserves the right-hand side of a bubble's **last line** for the
/// timestamp, so the text wraps earlier instead of pushing the stamp onto an
/// empty line. SwiftUI's Text cannot inset a single line, so we measure the
/// real breaks with CoreText and re-break the final line: the tail moves to a
/// new line together with the stamp, which is exactly what Signal shows.
enum StampFitter {
    private static let cache = NSCache<NSString, NSString>()

    static func textWidth(_ text: String, font: UIFont) -> CGFloat {
        let attr = NSAttributedString(
            string: text, attributes: [.font: font]
        )
        let line = CTLineCreateWithAttributedString(attr)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    static func fitted(
        _ text: String,
        font: UIFont,
        maxWidth: CGFloat,
        stampWidth: CGFloat
    ) -> String {
        guard maxWidth > 80, stampWidth > 0, !text.isEmpty else { return text }
        let key = "\(Int(maxWidth))|\(font.pointSize)|\(Int(stampWidth))|\(text)"
            as NSString
        if let hit = cache.object(forKey: key) { return hit as String }
        let out = compute(
            text, font: font, maxWidth: maxWidth, stampWidth: stampWidth
        )
        cache.setObject(out as NSString, forKey: key)
        return out
    }

    private static func compute(
        _ text: String,
        font: UIFont,
        maxWidth: CGFloat,
        stampWidth: CGFloat
    ) -> String {
        let ns = text as NSString
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let path = CGPath(
            rect: CGRect(x: 0, y: 0, width: maxWidth, height: 20_000),
            transform: nil
        )
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0), path, nil
        )
        guard let lines = CTFrameGetLines(frame) as? [CTLine],
              let last = lines.last else { return text }
        let lastWidth = CGFloat(CTLineGetTypographicBounds(last, nil, nil, nil))
        // The stamp already fits on the final line.
        guard lastWidth + stampWidth + 12 > maxWidth else { return text }

        let range = CTLineGetStringRange(last)
        guard range.length > 1,
              range.location >= 0,
              range.location + range.length <= ns.length else { return text }
        let lineText = ns.substring(
            with: NSRange(location: range.location, length: range.length)
        )
        guard lineText.count > 1 else { return text }

        // Grow the moved tail from the end until it leaves room for the stamp.
        var cut: Int?
        var index = lineText.count - 1
        while index > 0 {
            let start = lineText.index(lineText.startIndex, offsetBy: index)
            let tail = String(lineText[start...])
            let first = tail.first
            if first != " ", first != "\n", first != "\t" {
                let width = textWidth(tail, font: font)
                if width + stampWidth <= maxWidth - 12 {
                    cut = index
                    break
                }
            }
            index -= 1
        }
        guard let cut else { return text }
        let start = lineText.index(lineText.startIndex, offsetBy: cut)
        let head = String(lineText[lineText.startIndex..<start])
        let tail = String(lineText[start...])
        let prefix = ns.substring(to: range.location)
        return prefix + head + "\n" + tail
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
                        .onChange(of: proxy.size.width) { _, new in width = new }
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
