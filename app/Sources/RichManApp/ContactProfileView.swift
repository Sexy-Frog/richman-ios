import SwiftUI
import UIKit

/// Signal-style contact profile, opened from the conversation header.
/// Big avatar, mute/search pills, an encryption card, shared media, help and
/// the destructive actions.
struct ContactProfileView: View {
    let contact: Contact
    var onSearch: () -> Void = {}
    var onRemoved: () -> Void = {}

    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss

    @State private var showRename = false
    @State private var renameName = ""
    @State private var showReport = false
    @State private var confirmClear = false
    @State private var confirmRemove = false
    @State private var showTTL = false
    @State private var ttlSeconds = 0
    @State private var showSafety = false
    @State private var showAllMedia = false

    private var liveContact: Contact { store.contact(contact.id) ?? contact }
    private var name: String { liveContact.name }
    private var muted: Bool { store.isMuted(contact.id) }

    private var media: [ChatMessage] {
        store.messages(for: contact.id)
            .filter { $0.kind == .image || $0.kind == .file }
            .reversed()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    header
                    pills
                    infoCard
                    chatSettingsCard
                    mediaSection
                    sharedGroupsSection
                    helpSection
                    actionsCard
                    dangerCard
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }
            .background(RM.background)
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(RM.onSurface)
                            .frame(width: 36, height: 36)
                            .background(RM.surfaceVariant, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("閉じる")
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .background(RM.background)
            }
            .alert("名前を変更", isPresented: $showRename) {
                TextField("表示名", text: $renameName)
                Button("保存") {
                    store.renameContact(contact.id, to: renameName)
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("この端末だけで表示される名前です。")
            }
            .sheet(isPresented: $showReport) {
                ReportSheet(contact: contact).environmentObject(store)
            }
            .sheet(isPresented: $showTTL, onDismiss: {
                store.setTTL(ttlSeconds, for: contact.id)
            }) {
                TTLSheet(seconds: $ttlSeconds)
            }
            .sheet(isPresented: $showSafety) {
                SafetyNumberView(
                    myId: store.myId,
                    peerId: contact.id,
                    peerName: name
                )
                .environmentObject(store)
            }
            .sheet(isPresented: $showAllMedia) {
                AllMediaSheet(messages: media)
            }
            .confirmationDialog(
                "トークを削除しますか？",
                isPresented: $confirmClear,
                titleVisibility: .visible
            ) {
                Button("削除", role: .destructive) {
                    store.clearChat(contact.id)
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("この端末からメッセージ履歴を削除します。友だちは残ります。")
            }
            .confirmationDialog(
                "友だちを削除しますか？",
                isPresented: $confirmRemove,
                titleVisibility: .visible
            ) {
                Button("削除", role: .destructive) {
                    store.removeContact(contact.id)
                    dismiss()
                    onRemoved()
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("この端末から友だちとトーク履歴を削除します。")
            }
        }
    }

    // MARK: header

    private var header: some View {
        VStack(spacing: 12) {
            Avatar(contact: liveContact, size: 112)
                .padding(.top, 8)
            HStack(spacing: 6) {
                Text(name)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(RM.onSurface)
                    .multilineTextAlignment(.center)
                if liveContact.verified == true {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title3)
                        .foregroundStyle(RM.primary)
                        .accessibilityLabel("安全番号を確認済み")
                }
            }
            if let bio = liveContact.bio, !bio.isEmpty {
                Text(bio)
                    .font(.subheadline)
                    .foregroundStyle(RM.onSurface)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
            Text(shortId)
                .font(.caption.monospaced())
                .foregroundStyle(RM.onSurfaceVariant)
        }
        .frame(maxWidth: .infinity)
    }

    private var shortId: String {
        let id = contact.id
        guard id.count > 18 else { return id }
        return String(id.prefix(8)) + "…" + String(id.suffix(6))
    }

    private var pills: some View {
        HStack(spacing: 28) {
            pill(
                muted ? "ミュート中" : "ミュート",
                muted ? "bell.slash.fill" : "bell.slash"
            ) {
                if muted {
                    store.mute(contact.id, for: 0)
                } else {
                    store.mute(contact.id, for: nil)
                }
            }
            pill("検索", "magnifyingglass") {
                dismiss()
                onSearch()
            }
        }
    }

    private func pill(
        _ title: String,
        _ icon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(RM.onSurface)
                    .frame(width: 64, height: 52)
                    .background(RM.surfaceVariant, in: Capsule())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(RM.onSurfaceVariant)
            }
        }
        .buttonStyle(.plain)
    }

    private var infoCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(RM.onSurfaceVariant)
                Text("TENKI の暗号化されたトークです")
                    .font(.subheadline)
            }
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "bell")
                    .foregroundStyle(RM.onSurfaceVariant)
                Text("メッセージは端末間で暗号化され、サーバーには平文が残りません。")
                    .font(.subheadline)
                    .foregroundStyle(RM.onSurfaceVariant)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RM.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var chatSettingsCard: some View {
        VStack(spacing: 0) {
            Button {
                ttlSeconds = store.ttl(for: contact.id)
                showTTL = true
            } label: {
                rowLabel(
                    "消えるメッセージ",
                    "timer",
                    detail: ttlLabel(store.ttl(for: contact.id)),
                    chevron: true
                )
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 54)

            Button {
                renameName = name
                showRename = true
            } label: {
                rowLabel("ニックネーム", "pencil", chevron: true)
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 54)

            Menu {
                Button("1時間") { store.mute(contact.id, for: 3600) }
                Button("8時間") { store.mute(contact.id, for: 8 * 3600) }
                Button("1日") { store.mute(contact.id, for: 86_400) }
                Button("1週間") { store.mute(contact.id, for: 7 * 86_400) }
                Button("常に") { store.mute(contact.id, for: nil) }
                if muted {
                    Divider()
                    Button("ミュートを解除") { store.mute(contact.id, for: 0) }
                }
            } label: {
                rowLabel(
                    "音と通知",
                    "speaker.wave.2",
                    detail: muted ? "ミュート中" : nil,
                    chevron: true
                )
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 54)

            Button {
                showSafety = true
            } label: {
                rowLabel("安全番号の検証", "checkmark.shield", chevron: true)
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 54)

            HStack(spacing: 14) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(RM.onSurfaceVariant)
                    .frame(width: 24)
                Text("通知音")
                    .font(.body)
                    .foregroundStyle(RM.onSurface)
                Spacer(minLength: 8)
                Toggle(
                    "",
                    isOn: Binding(
                        get: { store.notificationSound(for: contact.id) },
                        set: { store.setNotificationSound($0, for: contact.id) }
                    )
                )
                .labelsHidden()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(RM.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func ttlLabel(_ seconds: Int) -> String {
        seconds <= 0 ? "オフ" : TTLFormat.label(seconds)
    }

    private var mediaSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("すべてのメディア")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(RM.onSurfaceVariant)
                .padding(.leading, 4)
            if media.isEmpty {
                Text("まだ写真やファイルはありません")
                    .font(.footnote)
                    .foregroundStyle(RM.onSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(
                        RM.surface,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(media.prefix(12))) { message in
                            mediaTile(message)
                        }
                    }
                    .padding(8)
                }
                .background(
                    RM.surface,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                Button {
                    showAllMedia = true
                } label: {
                    Text("すべて表示")
                        .font(.body)
                        .foregroundStyle(RM.onSurface)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func mediaTile(_ message: ChatMessage) -> some View {
        if message.kind == .image, let name = message.mediaName {
            MediaImageView(name: name, maxWidth: 84, maxHeight: 84)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "doc.fill")
                    .font(.title3)
                Text(message.body)
                    .font(.system(size: 9))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(RM.onSurfaceVariant)
            .frame(width: 84, height: 84)
            .background(
                RM.surfaceVariant,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
    }

    private var sharedGroupsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("共通のグループ")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(RM.onSurfaceVariant)
                .padding(.leading, 4)
            if sharedGroups.isEmpty {
                Text("共通のグループはありません")
                    .font(.footnote)
                    .foregroundStyle(RM.onSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(
                        RM.surface,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
            } else {
                VStack(spacing: 0) {
                    ForEach(sharedGroups) { group in
                        HStack(spacing: 12) {
                            Image(systemName: "person.3.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(Brand.signalBlue, in: Circle())
                            Text(group.name)
                                .font(.body)
                                .foregroundStyle(RM.onSurface)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }
                .background(
                    RM.surface,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
            }
        }
    }

    private var sharedGroups: [ChatGroup] {
        store.groups.filter { $0.memberIds.contains(contact.id) }
    }

    private var dangerCard: some View {
        VStack(spacing: 0) {
            Button {
                store.setBlocked(contact.id, !store.isBlocked(contact.id))
            } label: {
                rowLabel(
                    store.isBlocked(contact.id)
                        ? "ブロックを解除" : "ユーザーをブロック",
                    "nosign",
                    tint: RM.error,
                    iconColor: RM.error,
                    chevron: false
                )
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 54)
            Button {
                showReport = true
            } label: {
                rowLabel(
                    "スパムとして報告",
                    "exclamationmark.circle",
                    tint: RM.error,
                    iconColor: RM.error,
                    chevron: false
                )
            }
            .buttonStyle(.plain)
        }
        .background(RM.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var helpSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ヘルプ")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(RM.onSurfaceVariant)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                Link(destination: URL(string: "https://kelvins.works/richman/support.html")!) {
                    rowLabel("サポートセンター", "questionmark.circle", chevron: true)
                }
                Divider().padding(.leading, 54)
                Link(destination: URL(string: "mailto:support@kelvins.works")!) {
                    rowLabel("お問い合わせ", "envelope", chevron: true)
                }
            }
            .background(
                RM.surface,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
    }

    private var actionsCard: some View {
        VStack(spacing: 0) {
            Button {
                confirmClear = true
            } label: {
                rowLabel("トークを削除", "trash", tint: RM.error, iconColor: RM.error, chevron: false)
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 54)

            Button {
                confirmRemove = true
            } label: {
                rowLabel("友だちを削除", "person.badge.minus", tint: RM.error, iconColor: RM.error, chevron: false)
            }
            .buttonStyle(.plain)
        }
        .background(RM.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func rowLabel(
        _ title: String,
        _ icon: String,
        detail: String? = nil,
        tint: Color = RM.onSurface,
        iconColor: Color? = nil,
        chevron: Bool
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(iconColor ?? RM.onSurfaceVariant)
                .frame(width: 24)
            Text(title)
                .font(.body)
                .foregroundStyle(tint)
            Spacer(minLength: 8)
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(RM.onSurfaceVariant)
            }
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}


/// Full "すべてのメディア" grid for a conversation.
struct AllMediaSheet: View {
    let messages: [ChatMessage]
    @Environment(\.dismiss) private var dismiss

    private let columns = [
        GridItem(.adaptive(minimum: 96), spacing: 6),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                if messages.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.largeTitle)
                            .foregroundStyle(RM.onSurfaceVariant)
                        Text("メディアがありません")
                            .font(.headline)
                        Text("このトークで送受信した写真やファイルがここに表示されます。")
                            .font(.footnote)
                            .foregroundStyle(RM.onSurfaceVariant)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(28)
                } else {
                    LazyVGrid(columns: columns, spacing: 6) {
                        ForEach(messages) { message in
                            tile(message)
                        }
                    }
                    .padding(12)
                }
            }
            .background(RM.background)
            .navigationTitle("すべてのメディア")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func tile(_ message: ChatMessage) -> some View {
        if message.kind == .image, let name = message.mediaName {
            MediaImageView(name: name, maxWidth: 120, maxHeight: 120)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "doc.fill")
                    .font(.title3)
                Text(message.body)
                    .font(.system(size: 10))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(RM.onSurfaceVariant)
            .frame(width: 96, height: 96)
            .background(
                RM.surfaceVariant,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
    }
}
