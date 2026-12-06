import SwiftUI
import UIKit
import Photos
import AVFoundation
import PhotosUI
import VisionKit
import RichManCore

/// Friend-add: a story-style invite card that can be saved or shared as an
/// image, plus scanning with the camera or from a photo. There is no invite
/// link; the QR itself carries the one-time token and seal key.
struct AddFriendView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var tor: TorSession
    @Environment(\.dismiss) private var dismiss

    @State private var myInvite = ""
    @State private var qr: UIImage?
    @State private var cardImage: UIImage?
    @State private var expiresAt: Date?
    @State private var scanned = ""
    @State private var showScanner = false
    @State private var pickedItem: PhotosPickerItem?
    @State private var busy = false
    @State private var userId = ""
    @State private var addingById = false
    @State private var generating = true
    @State private var info: String?
    @State private var error: String?
    /// Called with the new contact so the parent can open its chat.
    var onAdded: ((Contact) -> Void)?

    init(
        initialCode: String = "",
        onAdded: ((Contact) -> Void)? = nil
    ) {
        _scanned = State(initialValue: initialCode)
        self.onAdded = onAdded
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    cardPreview
                    expiry
                    actions
                    refreshButton
                    idSection
                    if let info {
                        Text(info)
                            .font(.caption)
                            .foregroundStyle(RM.primary)
                            .multilineTextAlignment(.center)
                    }
                    if let error {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(RM.error)
                            .multilineTextAlignment(.center)
                    }
                    Text("QRコードを読み取るか、保存した画像から追加できます。信頼できる相手にだけ共有してください。")
                        .font(.caption2)
                        .foregroundStyle(RM.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                }
                .padding(20)
            }
            .background(RM.background)
            .navigationTitle("友だちを追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { dismiss() }
                }
            }
            .task {
                if myInvite.isEmpty { await makeInvite() }
            }
            .onChange(of: tor.phase) { _, phase in
                if phase == .ready, qr == nil, !generating {
                    Task { await makeInvite(regenerate: true) }
                }
            }
            .onChange(of: pickedItem) { _, item in
                guard let item else { return }
                Task { await importImage(item) }
            }
            .sheet(isPresented: $showScanner) {
                ZStack(alignment: .topTrailing) {
                    QRScannerView { code in
                        showScanner = false
                        scanned = code
                        Task { await add() }
                    }
                    .ignoresSafeArea()

                    Button("閉じる") { showScanner = false }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding()
                }
            }
        }
    }

    // MARK: card

    private var cardPreview: some View {
        Group {
            if let cardImage {
                Image(uiImage: cardImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 270, height: 480)
                    .clipShape(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                    )
                    .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
            } else if generating {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(tor.phase == .starting ? "Tor接続中…" : "招待を作成中…")
                        .font(.caption2)
                        .foregroundStyle(RM.onSurfaceVariant)
                }
                .frame(width: 270, height: 480)
                .background(
                    RM.surface,
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous)
                )
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "qrcode")
                        .font(.largeTitle)
                        .foregroundStyle(RM.onSurfaceVariant)
                    Text("QRを生成できません")
                        .font(.caption2)
                        .foregroundStyle(RM.onSurfaceVariant)
                }
                .frame(width: 270, height: 480)
                .background(
                    RM.surface,
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous)
                )
            }
        }
    }

    private var expiry: some View {
        Group {
            if let expiresAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = max(0, expiresAt.timeIntervalSince(context.date))
                    Text(remaining > 0 ? "残り " + mmss(remaining) : "期限切れ")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(
                            remaining > 0 ? RM.onSurfaceVariant : RM.error
                        )
                }
            }
        }
    }

    // MARK: actions

    private var actions: some View {
        HStack(spacing: 14) {
            Button { saveCard() } label: {
                actionLabel("保存", "square.and.arrow.down")
            }
            .buttonStyle(.plain)

            if let cardImage {
                // Share the image itself so no temporary file exists while
                // the share sheet is open (the cache scrub would delete it).
                ShareLink(
                    item: Image(uiImage: cardImage),
                    preview: SharePreview(
                        "TENKI の招待",
                        image: Image(uiImage: cardImage)
                    )
                ) {
                    actionLabel("共有", "square.and.arrow.up")
                }
                .buttonStyle(.plain)
            } else {
                actionLabel("共有", "square.and.arrow.up")
                    .opacity(0.35)
            }

            Button { startScan() } label: {
                actionLabel("カメラ", "qrcode.viewfinder")
            }
            .buttonStyle(.plain)

            PhotosPicker(selection: $pickedItem, matching: .images) {
                actionLabel("画像から", "photo.on.rectangle")
            }
            .buttonStyle(.plain)
        }
        .disabled(busy || generating)
        .opacity(busy || generating ? 0.45 : 1)
    }

    private var refreshButton: some View {
        Button {
            Task { await makeInvite(regenerate: true) }
        } label: {
            Label("QRを更新", systemImage: "arrow.clockwise")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(RM.primary)
        }
        .buttonStyle(.plain)
        .disabled(busy || generating)
        .opacity(busy || generating ? 0.45 : 1)
    }

    private var idSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ユーザーIDで追加")
                .font(.headline)
            HStack(spacing: 8) {
                TextField("ユーザーID", text: $userId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Button("追加") { Task { await addById() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(userId.trimmingCharacters(in: .whitespaces).isEmpty
                              || addingById)
            }
            Text("相手の「自分のID」を貼り付けてください。QRやリンクが使えない時に使えます。")
                .font(.caption2)
                .foregroundStyle(RM.onSurfaceVariant)
            Divider()
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自分のID").font(.caption.weight(.semibold))
                    Text(store.myId)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(RM.onSurfaceVariant)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer()
                Button {
                    UIPasteboard.general.string = store.myId
                    info = "自分のIDをコピーしました"
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .foregroundStyle(RM.primary)
            }
        }
        .padding(14)
        .background(RM.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    private func addById() async {
        let id = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !addingById else { return }
        guard let transport = tor.readyTransport else {
            error = "接続の準備ができていません。少し待って再試行してください。"
            return
        }
        addingById = true
        error = nil
        info = nil
        defer { addingById = false }
        do {
            let contact = try await store.addFriend(byId: id, using: transport)
            info = "\(contact.name) さんを追加しました"
            userId = ""
            onAdded?(contact)
        } catch {
            self.error = "このIDのユーザーが見つかりません。IDを確認してください。"
        }
    }

    private func actionLabel(_ title: String, _ icon: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.title3)
            Text(title)
                .font(.caption2)
        }
        .frame(width: 70, height: 56)
        .foregroundStyle(RM.primary)
    }

    // MARK: invite

    private func makeInvite(regenerate: Bool = false) async {
        if regenerate {
            myInvite = ""
            qr = nil
            cardImage = nil
        }
        error = nil
        info = nil
        generating = true
        busy = true
        defer {
            generating = false
            busy = false
        }

        var raw: String?
        raw = store.takeWarmInvite(using: tor.readyTransport)

        if raw == nil {
            for attempt in 0..<30 {
                if let transport = tor.readyTransport,
                   let remote = try? await store.makeRelayInvite(using: transport) {
                    raw = remote
                    break
                }
                if !tor.supportsTor { break }
                if case .failed = tor.phase { break }
                if attempt < 29 {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
        if raw != nil {
            store.prewarmInvite(using: tor.readyTransport)
        }
        if raw == nil {
            raw = try? store.makeInvite()
        }
        guard let raw else {
            error = "招待コードを作成できませんでした。しばらく待って再試行してください。"
            return
        }

        myInvite = raw
        guard let payload = InviteLink.compactPayload(for: raw),
              let image = QRCode.image(from: payload, size: 720) else {
            error = "QRを表示できませんでした。「QRを更新」を押してください。"
            return
        }
        qr = image
        expiresAt = Date().addingTimeInterval(15 * 60)
        renderCard(qr: image)
    }

    private func renderCard(qr: UIImage) {
        guard let card = InviteCardRenderer.render(
            name: store.displayName, qr: qr
        ) else { return }
        cardImage = card
    }

    private func saveCard() {
        guard let cardImage else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    error = "写真への保存が許可されていません。"
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: cardImage)
            } completionHandler: { ok, _ in
                DispatchQueue.main.async {
                    if ok { info = "画像を保存しました。" }
                    else { error = "画像を保存できませんでした。" }
                }
            }
        }
    }

    private func importImage(_ item: PhotosPickerItem) async {
        defer { pickedItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            error = "画像を読み込めませんでした。"
            return
        }
        guard let code = await QRCodeReader.decode(image) else {
            error = "画像からQRコードを読み取れませんでした。"
            return
        }
        scanned = code
        await add()
    }

    private func startScan() {
        guard DataScannerViewController.isSupported else {
            error = "この端末ではカメラのQR読み取りを利用できません。画像から読み取ってください。"
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted:
            error = "カメラが許可されていません。設定アプリで許可するか、画像から読み取ってください。"
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted {
                        showScanner = true
                    } else {
                        error = "カメラが許可されていません。画像から読み取ってください。"
                    }
                }
            }
        default:
            showScanner = true
        }
    }

    private func add() async {
        error = nil
        info = nil
        guard let raw = InviteLink.normalize(scanned) else {
            error = "QRコードを読み取れませんでした。"
            return
        }
        busy = true
        defer { busy = false }
        var transport = tor.readyTransport
        if transport == nil, tor.supportsTor {
            info = "Tor接続中…"
            for _ in 0..<30 {
                if let ready = tor.readyTransport {
                    transport = ready
                    break
                }
                if case .failed = tor.phase { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard transport != nil else {
                info = nil
                error = "Torに接続できませんでした。少し待って再試行してください。"
                return
            }
            info = nil
        }
        do {
            let contact = try await store.addFriend(
                inviteText: raw,
                using: transport
            )
            info = "追加しました。"
            scanned = ""
            onAdded?(contact)
            dismiss()
        } catch let e as InviteError {
            error = message(for: e)
        } catch {
            self.error = "追加できませんでした。"
        }
    }

    private func mmss(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.up))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func message(for e: InviteError) -> String {
        switch e {
        case .malformed:           return "招待コードを読み取れませんでした。"
        case .unsupportedVersion:  return "未対応の招待コードです。"
        case .selfAdd:             return "自分自身は追加できません。"
        case .mismatchedIdentity, .mismatchedRouting, .mismatchedMailbox:
            return "招待コードが一致しません。"
        }
    }
}
