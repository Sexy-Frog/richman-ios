import SwiftUI
import UIKit

/// "What's New" shown once per version, after the passcode is entered (or on
/// launch when no passcode is set). Two presentations: a single card, or a
/// carousel that only lets the user close it from the last page.
struct WhatsNewPage: Identifiable {
    let id: Int
    let image: String
    let title: String
    let body: String
}

enum WhatsNew {
    /// Version string the user has already seen the notes for.
    static let seenKey = "rm.whatsNewSeen"

    static let pages: [WhatsNewPage] = [
        WhatsNewPage(
            id: 0,
            image: "ZoneHero",
            title: "置いた場所で、勝手に守る",
            body: "自宅や職場を円で囲むだけ。中に入ると、ロックやトーク消去など、選んだ動作を自動で実行します。"
        ),
        WhatsNewPage(
            id: 1,
            image: "WhatsNewZones",
            title: "円の大きさは自由",
            body: "100mから3kmまで。複数の場所を登録して、それぞれ別の動作を設定できます。"
        ),
        WhatsNewPage(
            id: 2,
            image: "WhatsNewShield",
            title: "判定は端末の中だけで",
            body: "ゾーンの座標と名前は端末内で暗号化。判定も端末の中だけで行います。"
        ),
    ]
}

struct WhatsNewView: View {
    enum Style {
        case single
        case carousel
    }

    let style: Style
    var onFinish: () -> Void

    @State private var index = 0

    private var pages: [WhatsNewPage] {
        style == .single ? Array(WhatsNew.pages.prefix(1)) : WhatsNew.pages
    }

    private var isLast: Bool { index >= pages.count - 1 }

    var body: some View {
        VStack(spacing: 0) {
            if style == .single {
                pageView(pages[0])
                Spacer(minLength: 0)
                closeButton(title: "閉じる")
            } else {
                TabView(selection: $index) {
                    ForEach(pages.indices, id: \.self) { offset in
                        pageView(pages[offset]).tag(offset)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))

                dots
                actionButton
            }
        }
        .background(
            RM.surface,
            in: RoundedRectangle(cornerRadius: 28, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(RM.outline, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 30, y: 12)
        .onAppear {
            if style == .single { index = 0 }
        }
    }

    private func pageView(_ page: WhatsNewPage) -> some View {
        VStack(spacing: 22) {
            Spacer(minLength: 12)
            Image(page.image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 420)
                .clipShape(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                )
                .padding(.horizontal, 24)
            VStack(spacing: 10) {
                Text(page.title)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(RM.onSurface)
                    .multilineTextAlignment(.center)
                Text(page.body)
                    .font(.subheadline)
                    .foregroundStyle(RM.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 32)
            Spacer(minLength: 12)
        }
    }

    private var dots: some View {
        HStack(spacing: 7) {
            ForEach(pages.indices, id: \.self) { i in
                Capsule()
                    .fill(i == index ? RM.primary : RM.onSurfaceVariant.opacity(0.25))
                    .frame(width: i == index ? 20 : 7, height: 7)
                    .animation(.easeOut(duration: 0.2), value: index)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    private var actionButton: some View {
        Button {
            if isLast {
                finish()
            } else {
                withAnimation(.easeOut(duration: 0.22)) { index += 1 }
            }
        } label: {
            Text(isLast ? "はじめる" : "次へ")
                .font(.headline.weight(.bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(RM.primary, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24)
        .padding(.bottom, 28)
        .accessibilityHint(
            isLast ? "アップデート内容を閉じます" : "次のページへ"
        )
    }

    private func closeButton(title: String) -> some View {
        Button { finish() } label: {
            Text(title)
                .font(.headline.weight(.bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(RM.primary, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24)
        .padding(.bottom, 28)
    }

    private func finish() {
        onFinish()
    }
}
