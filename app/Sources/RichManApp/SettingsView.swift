import SwiftUI
import UIKit
import AVFoundation
import AudioToolbox
import PhotosUI
import RichManCore

/// Settings hub. Each category lives on its own screen so this list stays a
/// short, predictable index (profile + five destinations).
struct SettingsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var profile: ProfileStore
    @EnvironmentObject private var tor: TorSession
    @AppStorage("rm.privacyTutorialSeen") private var privacyTutorialSeen = false

    @State private var showNameEdit = false
    @State private var showMyQR = false
    @State private var showProfileEdit = false
    @State private var copiedHandle = false
    @State private var showPrivacyTutorial = false
    @State private var zone = SecurityZoneStore.zones
    @State private var showZonesDirect: Bool = {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "rm.privacyZones")
        #else
        return false
        #endif
    }()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Avatar(name: store.displayName, image: profile.avatar)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.displayName).font(.headline)
                            Text("表示名を変更")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { showProfileEdit = true }

                    Button {
                        if store.username.isEmpty {
                            showProfileEdit = true
                        } else {
                            UIPasteboard.general.string = store.username
                            copiedHandle = true
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "at")
                                .font(.footnote)
                                .foregroundStyle(RM.onSurfaceVariant)
                            Text(
                                store.username.isEmpty
                                    ? "未設定"
                                    : store.username
                            )
                            .font(.body)
                            .foregroundStyle(RM.onSurface)
                            .lineLimit(1)
                            Spacer()
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("プロフィール")
                }

                Section {
                    NavigationLink {
                        PrivacyZoneSettingsView(zones: $zone)
                    } label: {
                        SettingsRow(icon: "location.circle.fill", title: "プライバシーゾーン")
                    }
                    NavigationLink {
                        NotificationSettingsView()
                    } label: {
                        SettingsRow(icon: "bell.badge.fill", title: "通知")
                    }
                    NavigationLink {
                        SecuritySettingsView()
                    } label: {
                        SettingsRow(icon: "lock.shield.fill", title: "セキュリティ")
                    }
                    NavigationLink {
                        DataSettingsView()
                    } label: {
                        SettingsRow(icon: "externaldrive.fill", title: "データ")
                    }
                    NavigationLink {
                        NetworkSettingsView()
                    } label: {
                        SettingsRow(icon: "network", title: "ネットワーク")
                    }
                }

                Section {
                    NavigationLink {
                        AboutSettingsView()
                    } label: {
                        SettingsRow(icon: "info.circle", title: "アプリ")
                    }
                    NavigationLink {
                        SupportSettingsView()
                    } label: {
                        SettingsRow(icon: "questionmark.circle", title: "サポート")
                    }
                }

                #if DEBUG
                Section {
                    NavigationLink {
                        AuxQueryView()
                    } label: {
                        SettingsRow(
                            icon: "location.magnifyingglass",
                            title: "位置確認（開発用）"
                        )
                    }
                } header: {
                    Text("開発者")
                }
                #endif
            }
            .navigationTitle("設定")
            .navigationDestination(isPresented: $showZonesDirect) {
                PrivacyZoneSettingsView(zones: $zone)
            }
            .sheet(isPresented: $showProfileEdit) {
                ProfileEditView()
                    .environmentObject(store)
                    .environmentObject(profile)
                    .environmentObject(tor)
            }
            .alert("IDをコピーしました", isPresented: $copiedHandle) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.username)
            }
            .sheet(isPresented: $showNameEdit) {
                ProfileEditSheet()
                    .environmentObject(store)
                    .environmentObject(profile)
            }
            .sheet(isPresented: $showPrivacyTutorial) {
                PrivacyTutorialSheet()
            }
            .onAppear {
                #if DEBUG
                SecurityZoneStore.seedDebugZoneIfNeeded()
                #endif
                zone = SecurityZoneStore.zones
                if !privacyTutorialSeen {
                    privacyTutorialSeen = true
                    showPrivacyTutorial = true
                }
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "rm.profileEdit") {
                    showProfileEdit = true
                }
                #endif
            }
        }
    }

    private var shortId: String {
        let id = store.myId
        guard id.count > 12 else { return id }
        return String(id.prefix(6)) + "…" + String(id.suffix(4))
    }
}

// MARK: - Privacy zone

private struct PrivacyZoneSettingsView: View {
    @EnvironmentObject private var location: LocationProvider
    @EnvironmentObject private var tor: TorSession
    @Binding var zones: [SecurityZone]

    @State private var showZoneEditor = false
    @State private var editing: SecurityZone?
    @State private var creating = false
    @State private var showLocationPrimer = false
    @State private var showAlwaysHint = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                hero
                permissionCard
                zonesSection
                privacyNote
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 30)
        }
        .background(RM.background)
        .navigationTitle("プライバシーゾーン")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLocationPrimer) {
            LocationPrimer().environmentObject(location)
        }
        .alert("「常に許可」が必要です", isPresented: $showAlwaysHint) {
            Button("設定を開く") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("iOSの仕様で、一度「使用中のみ」を選ぶとアプリから再確認できません。設定 → プライバシーとセキュリティ → 位置情報 → TENKI で「常に」に変更してください。")
        }
        .fullScreenCover(
            isPresented: $showZoneEditor,
            onDismiss: { zones = SecurityZoneStore.zones }
        ) {
            ZoneEditorView(zone: creating ? nil : editing)
                .environmentObject(tor)
                .environmentObject(location)
        }
    }

    // MARK: hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image("ZoneHero")
                .resizable()
                .scaledToFill()
                .frame(height: 190)
                .frame(maxWidth: .infinity)
                .clipped()
                .clipShape(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("置いた場所で、勝手に守る")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(RM.onSurface)
                Text("自宅や職場を円で囲むだけ。中に入ると、選んだ動作を自動で実行します。")
                    .font(.subheadline)
                    .foregroundStyle(RM.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                introChip("lock.fill", "自動ロック")
                introChip("iphone", "端末内で判定")
                introChip("arrow.triangle.2.circlepath", "いつでも変更")
            }
        }
        .padding(16)
        .background(
            RM.surface,
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
    }

    // MARK: permission

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !location.hasPermission {
                permissionHeader(
                    icon: "location.slash.fill",
                    title: "位置情報がオフです",
                    detail: "ゾーンの判定には位置情報が必要です。"
                )
                permissionButton("許可する") { showLocationPrimer = true }
            } else if location.authorization != .authorizedAlways {
                permissionHeader(
                    icon: "location.fill",
                    title: "使用中のみ許可",
                    detail: "アプリを閉じている間は判定されません。"
                )
                permissionButton("「常に」に変更") {
                    location.startBackgroundTracking()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        if location.authorization != .authorizedAlways {
                            showAlwaysHint = true
                        }
                    }
                }
                Button("設定アプリで位置情報を開く") {
                    if let url = URL(
                        string: UIApplication.openSettingsURLString
                    ) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.footnote)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(RM.primary)
                    Text("位置情報: 常に許可")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(RM.onSurfaceVariant)
                    Spacer()
                }
            }
        }
        .padding(14)
        .background(
            RM.surface,
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
    }

    private func permissionHeader(
        icon: String, title: String, detail: String
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(RM.primary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(RM.onSurfaceVariant)
            }
            Spacer()
        }
    }

    private func permissionButton(
        _ title: String, onTap: @escaping () -> Void
    ) -> some View {
        Button(action: onTap) {
            Text(title)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(RM.primary, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: zones

    private var zonesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ゾーン")
                    .font(.headline)
                    .foregroundStyle(RM.onSurface)
                Spacer()
                Text("\(zones.count) / 20")
                    .font(.caption)
                    .foregroundStyle(RM.onSurfaceVariant)
            }
            if zones.isEmpty {
                emptyZones
            } else {
                ForEach(zones) { zone in zoneCard(zone) }
            }
            addZoneButton
        }
    }

    private var emptyZones: some View {
        VStack(spacing: 10) {
            Image(systemName: "mappin.and.ellipse")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(RM.primary)
            Text("まだゾーンがありません")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(RM.onSurface)
            Text("自宅や職場を囲むと、着いたときに自動で実行します。")
                .font(.caption)
                .foregroundStyle(RM.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(
            RM.surface,
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    RM.outline,
                    style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                )
        )
    }

    private func zoneCard(_ zone: SecurityZone) -> some View {
        Button {
            editing = zone
            creating = false
            showZoneEditor = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: zone.action.symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(
                        actionColor(zone.action),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 3) {
                    Text(zone.title)
                        .font(.headline)
                        .foregroundStyle(RM.onSurface)
                    Text("\(Int(zone.radius))m ・ \(zone.action.label)")
                        .font(.caption)
                        .foregroundStyle(RM.onSurfaceVariant)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(RM.onSurfaceVariant.opacity(0.5))
            }
            .padding(14)
            .background(
                RM.surface,
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                remove(zone)
            } label: {
                Label("削除", systemImage: "trash")
            }
        }
    }

    private func actionColor(_ action: SecurityZone.Action) -> Color {
        switch action {
        case .lock: return RM.primary
        case .clearChats: return Color(hex: 0xE8A33D)
        case .clearAccount: return Color(hex: 0xD93025)
        case .recreateAccount: return Color(hex: 0x7C3AED)
        }
    }

    private var addZoneButton: some View {
        Button {
            editing = nil
            creating = true
            showZoneEditor = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                Text("ゾーンを追加")
            }
            .font(.headline.weight(.bold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(
                RM.primary,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .disabled(zones.count >= 20)
        .opacity(zones.count >= 20 ? 0.5 : 1)
    }

    private var privacyNote: some View {
        Text("ゾーンの座標と名前は端末内で暗号化されます。判定も端末内で行います。")
            .font(.caption2)
            .foregroundStyle(RM.onSurfaceVariant)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 4)
    }

    private func introChip(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(RM.onSurfaceVariant)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(RM.surfaceVariant, in: Capsule())
    }

    private func remove(_ zone: SecurityZone) {
        SecurityZoneStore.remove(id: zone.id)
        zones = SecurityZoneStore.zones
    }
}

// MARK: - Notifications

private struct NotificationSettingsView: View {
    @AppStorage("rm.preview") private var previewInNotifications = false
    @AppStorage("rm.sound") private var notificationSound = true
    @AppStorage("rm.soundName") private var notificationSoundName = ""
    @State private var previewPlayer: AVAudioPlayer?
    @State private var permission: UNAuthorizationStatus = .notDetermined

    var body: some View {
        Form {
            Section {
                LabeledContent("通知の許可", value: permissionText)
                if permission == .denied {
                    Button("設定アプリで通知を許可") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(.footnote.weight(.semibold))
                }
                Toggle("通知に本文を表示（アプリ使用中のみ）", isOn: $previewInNotifications)
                Toggle("通知音", isOn: $notificationSound)
                if notificationSound {
                    Picker("通知音の種類", selection: $notificationSoundName) {
                        Text("デフォルト").tag("")
                        Text("チーン").tag("ding.wav")
                        Text("ピン").tag("ping.wav")
                        Text("チャイム").tag("chime.wav")
                        Text("ドロップ").tag("drop.wav")
                        Text("ノート").tag("note.wav")
                        Text("グラス").tag("glass.wav")
                        Text("ポップ").tag("pop.wav")
                        Text("なし").tag("none")
                    }
                    .onChange(of: notificationSoundName) { _ in
                        previewSound()
                    }
                }
            } footer: {
                Text("アプリが動いている間のローカル通知に本文を表示します。ロック中・バックグラウンドでは本文を表示しません。本文は通知センターに一時的に残るため、端末を他人に渡す場面ではオフにしてください。アプリを閉じている時のAPNs通知は、内容をサーバーに送らない設計のため「新しいメッセージ」のみ表示されます。")
            }
        }
        .navigationTitle("通知")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                DispatchQueue.main.async { permission = settings.authorizationStatus }
            }
        }
    }

    /// Play the selected tone immediately; there is no separate preview
    /// button, matching the per-chat picker.
    private func previewSound() {
        let name = notificationSoundName
        guard !name.isEmpty, name != "none" else {
            if !name.isEmpty { return }
            AudioServicesPlaySystemSound(1007)
            return
        }
        let base = (name as NSString).deletingPathExtension
        guard let url = Bundle.main.url(
            forResource: base, withExtension: "wav"
        ) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        previewPlayer = try? AVAudioPlayer(contentsOf: url)
        previewPlayer?.prepareToPlay()
        previewPlayer?.play()
    }

    private var permissionText: String {
        switch permission {
        case .authorized, .provisional, .ephemeral: return "許可済み"
        case .denied: return "拒否"
        case .notDetermined: return "未設定"
        @unknown default: return "不明"
        }
    }
}

// MARK: - Security

private struct SecuritySettingsView: View {
    @EnvironmentObject private var lock: LockStore
    @EnvironmentObject private var store: ChatStore
    @AppStorage("rm.autoLockSeconds") private var autoLockSeconds = 30
    @AppStorage("rm.presence") private var sharePresence = false
    @AppStorage("rm.readReceipts") private var sendReadReceipts = true
    @AppStorage("rm.typing") private var sendTyping = true
    @AppStorage("rm.relayCalls") private var relayCalls = false

    @State private var showPINChange = false
    @State private var showDuress = false
    @State private var showPrivacyTutorial = false
    @State private var showCacheCleared = false

    var body: some View {
        Form {
            Section {
                Picker("自動ロック", selection: $autoLockSeconds) {
                    Text("オフ").tag(0)
                    Text("5秒").tag(5)
                    Text("15秒").tag(15)
                    Text("30秒").tag(30)
                    Text("1分").tag(60)
                    Text("5分").tag(300)
                }
            } footer: {
                Text("自動ロックはバックグラウンドに移ってからの経過時間で判定します。")
            }

            Section {
                Toggle("オンライン状態を共有", isOn: $sharePresence)
                    .onChange(of: sharePresence) { on in
                        store.broadcastPresence(on)
                    }
            } footer: {
                Text("オンライン中は「オンライン」、オフライン後は最後にオンラインだった時刻を相手に表示します。オフにすると相手には表示されません。")
            }

            Section {
                Toggle("既読通知を送る", isOn: $sendReadReceipts)
                Toggle("入力中を表示", isOn: $sendTyping)
            } footer: {
                Text("オフにすると相手に既読・入力中が表示されません。Signalと同じプライバシー設定です。")
            }

            Section {
                Toggle("通話を常に中継", isOn: $relayCalls)
            } footer: {
                Text("オンにすると通話音声を必ずTURNサーバー経由にし、相手にIPアドレスを見せません。通話品質はやや下がります。")
            }

            Section {
                Button { showPINChange = true } label: {
                    HStack {
                        Text(lock.hasPIN ? "パスコードを変更" : "パスコードを設定")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(RM.onSurface)

                Button { lock.lock() } label: {
                    HStack {
                        Text("今すぐロック")
                        Spacer()
                        Image(systemName: "lock.fill")
                            .foregroundStyle(RM.onSurfaceVariant)
                    }
                }
                .foregroundStyle(RM.onSurface)

                Button { showDuress = true } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("緊急用パスコード")
                            Text("入力時の動作を選べます")
                                .font(.caption2)
                                .foregroundStyle(RM.onSurfaceVariant)
                        }
                        Spacer()
                        Text(lock.hasDuress ? "設定済み" : "未設定")
                            .foregroundStyle(RM.onSurfaceVariant)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(RM.onSurface)
            } header: {
                Text("ロック")
            }

            Section {
                Button {
                    PrivacyHygiene.scrub()
                    UINotificationFeedbackGenerator()
                        .notificationOccurred(.success)
                    showCacheCleared = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("キャッシュを今すぐ消去")
                            Text("地図タイル・サムネイル・共有用の一時ファイル")
                                .font(.caption2)
                                .foregroundStyle(RM.onSurfaceVariant)
                        }
                        Spacer()
                        Image(systemName: "trash")
                            .foregroundStyle(RM.onSurfaceVariant)
                    }
                }
                .foregroundStyle(RM.onSurface)

                Button { showPrivacyTutorial = true } label: {
                    HStack {
                        Text("プライバシーのヒント")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(RM.onSurface)
            } footer: {
                Text("初回の設定タブ表示時に自動で表示されます。ここからいつでも読み返せます。")
            }
        }
        .navigationTitle("セキュリティ")
        .navigationBarTitleDisplayMode(.inline)
        .alert("キャッシュを消去しました", isPresented: $showCacheCleared) {
            Button("OK", role: .cancel) {}
        }
        .sheet(isPresented: $showPINChange) {
            ChangePINView().environmentObject(lock)
        }
        .sheet(isPresented: $showDuress) {
            DuressView().environmentObject(lock)
        }
        .sheet(isPresented: $showPrivacyTutorial) {
            PrivacyTutorialSheet()
        }
    }
}

// MARK: - Data

private struct DataSettingsView: View {
    @EnvironmentObject private var store: ChatStore

    @State private var confirmClearChats = false
    @State private var confirmClearFriends = false
    @State private var confirmDeleteAccount = false
    @State private var storageText = "計算中…"

    var body: some View {
        Form {
            Section {
                LabeledContent("ストレージ使用量", value: storageText)
            } footer: {
                Text("この端末のメディアと状態ファイルの合計です。")
            }

            Section {
                Button("トークを全部消す", role: .destructive) {
                    confirmClearChats = true
                }
                Button("友だちを全員消す", role: .destructive) {
                    confirmClearFriends = true
                }
            }

            Section {
                Button("アカウントを消去", role: .destructive) {
                    confirmDeleteAccount = true
                }
            } footer: {
                Text("鍵・友だち・トーク・設定をこの端末から完全に削除し、最初の設定に戻ります。取り消せません。")
            }

            if !store.blockedContacts.isEmpty {
                Section("ブロックしたユーザー") {
                    ForEach(store.blockedContacts) { contact in
                        HStack(spacing: 10) {
                            Avatar(contact: contact)
                            Text(contact.name)
                            Spacer()
                            Button("解除") {
                                store.setBlocked(contact.id, false)
                            }
                            .font(.footnote.weight(.semibold))
                        }
                    }
                }
            }
        }
        .navigationTitle("データ")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { storageText = Self.storageUsage() }
        .confirmationDialog(
            "トークを全部消しますか？",
            isPresented: $confirmClearChats,
            titleVisibility: .visible
        ) {
            Button("全部消す", role: .destructive) { store.clearAllMessages() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("この端末のメッセージ履歴を削除します。友だちは残ります。")
        }
        .confirmationDialog(
            "友だちを全員消しますか？",
            isPresented: $confirmClearFriends,
            titleVisibility: .visible
        ) {
            Button("全員消す", role: .destructive) { store.clearAllContacts() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("友だちとトーク履歴をこの端末から削除します。")
        }
        .confirmationDialog(
            "アカウントを消去しますか？",
            isPresented: $confirmDeleteAccount,
            titleVisibility: .visible
        ) {
            Button("消去", role: .destructive) {
                NotificationCenter.default.post(name: .richManWipeAccount, object: nil)
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("鍵・友だち・トーク・設定を完全に削除し、最初の設定に戻ります。元に戻せません。")
        }
    }

    private static func storageUsage() -> String {
        let fm = FileManager.default
        guard let base = fm.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return "—" }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(
            at: base, includingPropertiesForKeys: [.fileSizeKey]
        ) {
            for case let url as URL in enumerator {
                let size = (try? url.resourceValues(
                    forKeys: [.fileSizeKey]
                ).fileSize) ?? 0
                total += Int64(size)
            }
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: total)
    }
}

// MARK: - Network

private struct NetworkSettingsView: View {
    @EnvironmentObject private var tor: TorSession
    @State private var testing = false
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("接続", value: "直接HTTPS")
                Button {
                    test()
                } label: {
                    HStack {
                        Text("接続テスト")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(testing)
                if let result {
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(
                            result.hasPrefix("OK") ? RM.primary : RM.error
                        )
                }
            } footer: {
                Text("メッセージと通話の制御はHTTPSでリレーへ直接接続します。内容は端末間で暗号化され、リレーは復号できません。")
            }
        }
        .navigationTitle("ネットワーク")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func test() {
        testing = true
        result = nil
        guard let transport = tor.readyTransport else {
            testing = false
            result = "接続できません。通信環境を確認してください。"
            return
        }
        Task {
            let ok = (try? await RelayClient(transport: transport).ping()) ?? false
            await MainActor.run {
                testing = false
                result = ok
                    ? "OK（リレーに接続できました）"
                    : "接続できません。時間をおいて再試行してください。"
            }
        }
    }
}

// MARK: - About / support

private struct AboutSettingsView: View {
    @State private var showPolicy = false

    var body: some View {
        Form {
            Section {
                LabeledContent("バージョン", value: appVersion)
            }
            Section {
                Button("プライバシーポリシー") { showPolicy = true }
                Link("利用規約", destination: SupportConfig.termsURL)
            } footer: {
                Text("TENKI は広告・解析SDK・トラッカーを使用しません。")
            }
        }
        .navigationTitle("アプリ")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPolicy) {
            PrivacySheet()
        }
    }
}

private struct SupportSettingsView: View {
    var body: some View {
        Form {
            Section {
                Link("サポートページ", destination: SupportConfig.supportURL)
                Link("公開プライバシーポリシー", destination: SupportConfig.privacyURL)
                Link("利用規約", destination: SupportConfig.termsURL)
                Link(
                    "運営に問い合わせる",
                    destination: URL(string: "mailto:\(SupportConfig.email)")!
                )
            } footer: {
                Text("通報・お問い合わせ: \(SupportConfig.email)")
            }
        }
        .navigationTitle("サポート")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingsRow: View {
    let icon: String
    let title: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(RM.primary)
                .frame(width: 28, height: 28)
                .background(RM.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            Text(title)
                .foregroundStyle(RM.onSurface)
            Spacer(minLength: 8)
        }
    }
}

private var appVersion: String {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    return "\(version) (\(build))"
}

// MARK: - Display name

private struct ProfileEditSheet: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var profile: ProfileStore
    @AppStorage("rm.displayName") private var savedName = ""
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var item: PhotosPickerItem?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Spacer()
                        Avatar(name: store.displayName, image: profile.avatar, size: 96)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)

                    PhotosPicker(selection: $item, matching: .images) {
                        Label(
                            profile.avatar == nil ? "写真を選ぶ" : "写真を変更",
                            systemImage: "photo"
                        )
                    }
                    if profile.avatar != nil {
                        Button("写真を削除", role: .destructive) {
                            profile.removeAvatar()
                            store.updateAvatar(nil)
                        }
                    }
                }

                Section {
                    TextField("表示名", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("アイコンと表示名は友だちに同期されます。")
                }

                if let error {
                    Text(error).foregroundStyle(RM.error)
                }
            }
            .navigationTitle("プロフィール")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { name = store.displayName }
            .onChange(of: item) { newItem in
                guard let newItem else { return }
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        error = nil
                        store.reportImageLocation(data)
                        profile.setAvatar(image)
                        store.updateAvatar(profile.avatar)
                    } else {
                        error = "写真を読み込めませんでした。"
                    }
                }
            }
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            error = "表示名を入力してください。"
            return
        }
        savedName = trimmed
        store.updateDisplayName(trimmed)
        dismiss()
    }
}

// MARK: - Privacy

private struct PrivacySheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("TENKI は、電話番号・メールアドレスを登録せず、メッセージ・画像・ファイル・通話音声を端末間でエンドツーエンド暗号化します。通信はリレーへ直接HTTPSで接続します。")
                    Group {
                        Text("収集する情報").font(.headline)
                        Text("・アカウント識別子: 端末内で生成する公開鍵。電話番号・メール・広告IDは収集しません。\n・メッセージと添付: 暗号化した中継サーバーが一時的に預かり、配信確認後に削除します。\n・位置情報: プライバシーゾーンを有効化すると位置情報の利用許可を求め、許可後に端末で位置情報を取得します。取得した位置はゾーン判定に使います。")
                        Text("保存期間").font(.headline)
                        Text("未配信の暗号文は配信確認後または7日で削除。端末内の履歴は既定30日で自動削除（変更可能）。")
                        Text("端末内のデータ").font(.headline)
                        Text("履歴・写真・ファイル・鍵は端末内で暗号化して保存され、iCloud/iTunes バックアップから除外されます。設定した緊急用パスコードをロック画面で入力すると、端末内のデータ（履歴・メディア・鍵・Tor の状態）をすべて消去します（取り消し不可）。")
                        Text("第三者提供").font(.headline)
                        Text("広告・分析SDK・トラッカーは使用せず、第三者提供も行いません。新着通知は内容を含まないAPNsで送り、通知に本文を送信しません。通話の着信はPushKitのVoIP通知（受信箱IDのみ）で行い、着信画面はiOSのCallKitで表示します。通話内容は端末間で暗号化されます。地図タイルはリレー経由で取得し、端末から配信元へ直接接続しません。")
                        Text("安全上の限界").font(.headline)
                        Text("中継サーバーはメッセージを復号できません。本アプリは独立した暗号監査を受けていません。")
                        Text("画面録画・ミラーリング中は内容を隠します。iOS の仕様上、スクリーンショットの撮影自体は防げません。")
                        Text("お問い合わせ").font(.headline)
                        Text(SupportConfig.email)
                        Link("サポートページ", destination: SupportConfig.supportURL)
                    }
                    .font(.callout)
                }
                .padding(20)
            }
            .navigationTitle("プライバシーポリシー")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }
}

// MARK: - PIN / duress

struct DuressView: View {
    @EnvironmentObject private var lock: LockStore
    @Environment(\.dismiss) private var dismiss

    @State private var current = ""
    @State private var duress = ""
    @State private var confirm = ""
    @State private var error: String?
    @State private var confirmSave = false
    @AppStorage("rm.duress.chats") private var duressChats = true
    @AppStorage("rm.duress.friends") private var duressFriends = true
    @AppStorage("rm.duress.account") private var duressAccount = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(
                        "入力すると選んだ動作を実行します",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(RM.error)
                    Text("元に戻せません。通常の暗証番号とは別の番号にしてください。")
                        .font(.footnote)
                        .foregroundStyle(RM.onSurfaceVariant)
                } header: {
                    Text("緊急用パスコードとは")
                }

                Section {
                    Toggle("トークを全部削除", isOn: $duressChats)
                        .disabled(duressAccount)
                    Toggle("友達を全部削除", isOn: $duressFriends)
                        .disabled(duressAccount)
                    Toggle("アカウントをランダム名で作り直す", isOn: $duressAccount)
                } header: {
                    Text("入力時の動作")
                } footer: {
                    Text("複数選べます。アカウントを作り直す場合は鍵・友達・トークをすべて消去し、ランダムな名前で初期設定に戻ります。何も選ばない場合は全消去します。")
                }

                Section("現在の暗証番号") {
                    SecureField("現在の暗証番号", text: $current)
                        .keyboardType(.numberPad)
                }
                Section {
                    SecureField("緊急用パスコード", text: $duress)
                        .keyboardType(.numberPad)
                    SecureField("もう一度入力", text: $confirm)
                        .keyboardType(.numberPad)
                } header: {
                    Text("新しい緊急用パスコード")
                } footer: {
                    Text("通常の暗証番号と同じ桁数で設定します。ロック画面でこのパスコードを入力した瞬間に、上で選んだ動作を実行します。確認画面は出ません。")
                }
                if lock.hasDuress {
                    Section {
                        Button("緊急用パスコードを削除", role: .destructive) {
                            guard lock.check(current) else {
                                error = "現在の暗証番号が違います"
                                return
                            }
                            lock.removeDuress()
                            dismiss()
                        }
                    }
                }
                if let error {
                    Text(error).foregroundStyle(RM.error)
                }
            }
            .navigationTitle("緊急用パスコード")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { requestSave() }
                        .disabled(duress.count < 4)
                }
            }
            .confirmationDialog(
                "緊急用パスコードを設定しますか？",
                isPresented: $confirmSave,
                titleVisibility: .visible
            ) {
                Button("設定する", role: .destructive) { save() }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("ロック画面でこのパスコードを入力すると、選んだ動作を実行します。この操作は取り消せません。")
            }
        }
    }

    private func requestSave() {
        guard lock.check(current) else {
            error = "現在の暗証番号が違います"
            return
        }
        guard duress.count >= 4, duress.count <= 8,
              duress.count == lock.pinLength,
              duress.allSatisfy(\.isNumber) else {
            error = "通常の暗証番号と同じ桁数（\(lock.pinLength)桁）で設定してください"
            return
        }
        guard duress == confirm else {
            error = "パスコードが一致しません"
            return
        }
        guard !lock.check(duress) else {
            error = "通常の暗証番号とは別の番号にしてください"
            return
        }
        error = nil
        confirmSave = true
    }

    private func save() {
        if lock.setDuress(duress) {
            dismiss()
        } else {
            error = "保存できませんでした"
        }
    }
}

private struct ChangePINView: View {
    @EnvironmentObject private var lock: LockStore
    @Environment(\.dismiss) private var dismiss

    @State private var current = ""
    @State private var next = ""
    @State private var confirm = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if lock.hasPIN {
                    Section("現在の暗証番号") {
                        SecureField("現在の暗証番号", text: $current)
                            .keyboardType(.numberPad)
                    }
                }
                Section(lock.hasPIN ? "新しい暗証番号" : "暗証番号") {
                    SecureField("新しい暗証番号", text: $next)
                        .keyboardType(.numberPad)
                    SecureField("もう一度入力", text: $confirm)
                        .keyboardType(.numberPad)
                }
                if let error {
                    Text(error).foregroundStyle(RM.error)
                }
            }
            .navigationTitle(lock.hasPIN ? "パスコードを変更" : "パスコードを設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(next.count < 4)
                }
            }
        }
    }

    private func save() {
        if lock.hasPIN, !lock.check(current) {
            error = "現在の暗証番号が違います"
            return
        }
        guard next.count >= 4, next.count <= 8,
              next.allSatisfy(\.isNumber) else {
            error = "数字4〜8桁で設定してください"
            return
        }
        guard next == confirm else {
            error = "新しい暗証番号が一致しません"
            return
        }
        if lock.setPIN(next) {
            dismiss()
        } else {
            error = "保存できませんでした"
        }
    }
}
