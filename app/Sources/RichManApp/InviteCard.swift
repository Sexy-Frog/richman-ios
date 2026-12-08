import SwiftUI
import UIKit

/// Instagram-story style invite card: deep blue night sky, stars, a full moon,
/// the QR in a white plate and the inviter's name underneath.
struct InviteCardView: View {
    let name: String
    let qr: UIImage
    /// Background gradient picked with the デザイン button.
    var colors: [Color] = [Color(hex: 0x0B1B4A), Color(hex: 0x2E63D8)]
    /// Night themes keep the stars, moon and cloud; the others stay clean.
    var night: Bool = true

    var body: some View {
        ZStack {
            LinearGradient(
                colors: colors,
                startPoint: .top,
                endPoint: .bottom
            )

            if night {
                // Stars.
                Canvas { context, size in
                    var seed: UInt64 = 0x9E3779B97F4A7C15
                    for _ in 0..<90 {
                        seed = seed &* 6364136223846793005 &+ 1442695040888963407
                        let x = CGFloat((seed >> 16) % 10000) / 10000 * size.width
                        seed = seed &* 6364136223846793005 &+ 1442695040888963407
                        let y = CGFloat((seed >> 16) % 10000) / 10000 * size.height * 0.62
                        let r = CGFloat(1 + Int((seed >> 8) % 3))
                        let alpha = 0.35 + Double((seed >> 4) % 50) / 100
                        context.fill(
                            Path(ellipseIn: CGRect(x: x, y: y, width: r, height: r)),
                            with: .color(.white.opacity(alpha))
                        )
                    }
                }

                // Moon.
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color(hex: 0xFFEBB8), Color(hex: 0xFFC96B)],
                            center: .topLeading,
                            startRadius: 10,
                            endRadius: 260
                        )
                    )
                    .frame(width: 260, height: 260)
                    .blur(radius: 0.6)
                    .shadow(color: Color(hex: 0xFFD98A).opacity(0.45), radius: 80)
                    .offset(x: 300, y: -620)

                // Cloud.
                CloudShape()
                    .fill(.white.opacity(0.10))
                    .frame(width: 560, height: 260)
                    .offset(x: -260, y: 700)
            }

            VStack(spacing: 40) {
                Spacer(minLength: 150)

                Text("友だち追加")
                    .font(.system(size: 40, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.72))

                ZStack {
                    RoundedRectangle(cornerRadius: 64, style: .continuous)
                        .fill(.white)
                        .shadow(color: .black.opacity(0.25), radius: 40, y: 20)
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(44)
                }
                // 808 = 720 qr + 44 padding each side, so the 720 px code is
                // drawn 1:1. A non-integer downscale aliases the modules and
                // makes the saved image fail to scan on some phones.
                .frame(width: 808, height: 808)

                VStack(spacing: 14) {
                    Text(name.isEmpty ? "TENKI" : name)
                        .font(.system(size: 60, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text("TENKI でスキャン")
                        .font(.system(size: 30, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.6))
                }

                Spacer(minLength: 150)

                Text("TENKI")
                    .font(.system(size: 34, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.bottom, 60)
            }
            .padding(.horizontal, 60)
        }
        .frame(width: 1080, height: 1920)
    }
}

private struct CloudShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width
        let h = rect.height
        path.addEllipse(
            in: CGRect(x: w * 0.05, y: h * 0.35, width: w * 0.42, height: h * 0.62)
        )
        path.addEllipse(
            in: CGRect(x: w * 0.28, y: h * 0.08, width: w * 0.5, height: h * 0.8)
        )
        path.addEllipse(
            in: CGRect(x: w * 0.55, y: h * 0.28, width: w * 0.42, height: h * 0.68)
        )
        path.addRoundedRect(
            in: CGRect(x: w * 0.08, y: h * 0.55, width: w * 0.86, height: h * 0.4),
            cornerSize: CGSize(width: h * 0.2, height: h * 0.2)
        )
        return path
    }
}

@MainActor
enum InviteCardRenderer {
    static func render(
        name: String,
        qr: UIImage,
        colors: [Color],
        night: Bool
    ) -> UIImage? {
        let renderer = ImageRenderer(
            content: InviteCardView(
                name: name, qr: qr, colors: colors, night: night
            )
        )
        renderer.scale = 1
        renderer.isOpaque = true
        return renderer.uiImage
    }
}
