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
    @State private var mode = 0
    @State private var cameraDenied = false
    @State private var busy = false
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
            ZStack {
                if mode == 1 {
                    scanView
                } else {
                    ScrollView {
                        VStack(spacing: 18) {
                            Picker("", selection: $mode) {
                                Text("コード").tag(0)
                                Text("スキャン").tag(1)
                            }
                            .pickerStyle(.segmented)

                            qrCard
                            actions
                            resetButton
                            myIdRow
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
                }
            }
            .toolbar(
                mode == 1 ? .hidden : .visible, for: .navigationBar
            )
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
            .onChange(of: tor.phase) { phase in
                if phase == .ready, qr == nil, !generating {
                    Task { await makeInvite(regenerate: true) }
                }
            }
            .onChange(of: pickedItem) { item in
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

    /// The QR screen stays focused: it only shows your own ID with copy, the
    /// search-with-ID flow lives in the friends list.
    private var myIdRow: some View {
        HStack(spacing: 10) {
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
        .padding(14)
        .background(RM.surface, in: RoundedRectangle(cornerRadius: 14))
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

    private var displayId: String {
        store.username.isEmpty ? store.myId : "@" + store.username
    }

    private var qrCard: some View {
        VStack(spacing: 18) {
            if let qr {
                Image(uiImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(18)
                    .background(
                        Color.white,
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .frame(width: 280, height: 280)
            } else if generating {
                ProgressView()
                    .frame(width: 280, height: 280)
                    .background(
                        Color.white.opacity(0.15),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
            } else {
                Image(systemName: "qrcode")
                    .font(.largeTitle)
                    .foregroundStyle(.white)
                    .frame(width: 280, height: 280)
            }
            Button {
                UIPasteboard.general.string = displayId
                info = "IDをコピーしました"
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.doc")
                    Text(displayId)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(26)
        .frame(maxWidth: .infinity)
        .background(
            RM.primary,
            in: RoundedRectangle(cornerRadius: 28, style: .continuous)
        )
    }

    private var resetButton: some View {
        Button {
            Task { await resetInvite() }
        } label: {
            Text("リセット")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 22)
                .padding(.vertical, 9)
                .background(RM.surfaceVariant, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy || generating)
    }

    private var scanView: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if cameraDenied {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.7))
                    Text("カメラが許可されていません。設定アプリで許可するか、画像から読み取ってください。")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
            } else {
                QRScannerView { code in
                    scanned = code
                    Task { await add() }
                }
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Picker("", selection: $mode) {
                        Text("コード").tag(0)
                        Text("スキャン").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 300)

                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 46)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                Text("相手の端末の QR コードをスキャンしてください。")
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .padding(.top, 16)

                Spacer()

                ViewfinderCorners()
                    .stroke(
                        Color.white,
                        style: StrokeStyle(lineWidth: 5, lineCap: .round)
                    )
                    .frame(width: 262, height: 262)

                Spacer()

                PhotosPicker(selection: $pickedItem, matching: .images) {
                    Image(systemName: "photo")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 58, height: 58)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .padding(.bottom, 34)
            }
        }
        .onAppear(perform: requestCameraIfNeeded)
    }

    private func requestCameraIfNeeded() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraDenied = false
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { cameraDenied = !granted }
            }
        default:
            cameraDenied = true
        }
    }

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

        var transport = tor.readyTransport
        if transport == nil, tor.supportsTor {
            info = "接続中…"
            for _ in 0..<30 {
                if let ready = tor.readyTransport {
                    transport = ready
                    break
                }
                if case .failed = tor.phase { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            info = nil
        }
        guard let transport else {
            error = "リレーに接続できませんでした。少し待って再試行してください。"
            return
        }
        guard let raw = try? await store.permanentInvite(using: transport) else {
            error = "QRコードを作成できませんでした。"
            return
        }
        myInvite = raw
        guard let payload = InviteLink.compactPayload(for: raw),
              let image = QRCode.image(from: payload, size: 720) else {
            error = "QRを表示できませんでした。"
            return
        }
        qr = image
        renderCard(qr: image)
    }

    private func resetInvite() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if let transport = tor.readyTransport {
            try? await store.resetPermanentInvite(using: transport)
        }
        myInvite = ""
        qr = nil
        cardImage = nil
        info = "QRをリセットしました"
        await makeInvite(regenerate: true)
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
        case .expired:
            return "QRコードの有効期限が切れています（15分）。新しいQRを読み取ってください。"
        }
    }
}


/// Four rounded L brackets, like Signal's scanner overlay.
struct ViewfinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let length = min(rect.width, rect.height) * 0.24
        let radius: CGFloat = 16

        func corner(_ x: CGFloat, _ y: CGFloat, _ dx: CGFloat, _ dy: CGFloat) {
            path.move(to: CGPoint(x: x, y: y + dy * length))
            path.addLine(to: CGPoint(x: x, y: y + dy * radius))
            path.addQuadCurve(
                to: CGPoint(x: x + dx * radius, y: y),
                control: CGPoint(x: x, y: y)
            )
            path.addLine(to: CGPoint(x: x + dx * length, y: y))
        }

        corner(rect.minX, rect.minY, 1, 1)
        corner(rect.maxX, rect.minY, -1, 1)
        corner(rect.minX, rect.maxY, 1, -1)
        corner(rect.maxX, rect.maxY, -1, -1)
        return path
    }
}
