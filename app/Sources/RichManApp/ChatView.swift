import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// 1:1 chat backed by the shared `ChatStore`. UI parity with the Android client:
/// date dividers, timestamps, delivery ticks, reply, disappearing messages,
/// attachments, block/report, and a one-way official account.
struct ChatView: View {
    let contact: Contact
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var calls: CallStore

    @State private var draft = ""
    @State private var replyTo: ChatMessage?
    @FocusState private var composerFocused: Bool
    @State private var showReport = false
    #if DEBUG
    @State private var showDevLocation = false
    @State private var showDevHistory = false
    #endif
    @State private var showTTL = false
    @State private var showProfile = false
    @State private var profilePendingSearch = false
    @State private var showRename = false
    @State private var renameName = ""
    @State private var showSafety = false
    @State private var infoMessage: ChatMessage?
    @State private var unreadDivider: String?
    @State private var showSearch = false
    @State private var scrollTarget: String?
    /// False once the newest bubble scrolls out of view; drives the
    /// Signal-style “jump to latest” arrow.
    @State private var atBottom = true
    /// Index of the bottom-most row that has been on screen, for the unread
    /// count on the jump button (Signal shows "new messages" there).
    @State private var visibleIndex: Int = -1
    @State private var bottomY: CGFloat = .greatestFiniteMagnitude
    @State private var viewportBottom: CGFloat = 0
    @State private var confirmRemove = false
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showAttach = false
    @State private var showCamera = false
    @State private var photoItem: PhotosPickerItem?
    @State private var ttlSeconds = 0
    @State private var imagePreview: ImagePreview?
    @State private var confirmClearChat = false
    @State private var bubbleGeometry = ChatBubbleGeometry()
    /// Row frames and the viewport rect, used to derive the read boundary the
    /// way Signal does (`lastVisibleSortId`).
    @State private var visibility = ChatVisibilityTracker()
    @State private var screenProbe: ChatScreenProbe?
    @State private var readAckTimer: Timer?
    @State private var joinedGroup: ChatGroup?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private var messages: [ChatMessage] { store.messages(for: contact.id) }
    private var isBlocked: Bool { store.isBlocked(contact.id) }
    private var isOfficial: Bool { contact.official }
    private var canSend: Bool {
        !isBlocked &&
            !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            chatHeader
            if isOfficial {
                officialBanner
            } else if isBlocked {
                blockedBanner
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(messages.enumerated()), id: \.element.id) { pair in
                            if let unreadDivider, pair.element.id == unreadDivider {
                                unreadDividerRow
                            }
                            chatRow(pair.element, index: pair.offset)
                                .padding(.top, rowSpacing(at: pair.offset))
                                .chatRowBounds(pair.element.id)
                        }
                        if store.isTyping(contact.id) {
                            typingBubble
                                .id("typing")
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("bottom")
                            .background(
                                GeometryReader { g in
                                    Color.clear.preference(
                                        key: ChatBottomYKey.self,
                                        value: g.frame(in: .global).maxY
                                    )
                                }
                            )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .animation(
                        .easeOut(duration: 0.18),
                        value: store.isTyping(contact.id)
                    )
                }
                .background(
                    GeometryReader { g in
                        let frame = g.frame(in: .global)
                        Color.clear.preference(
                            key: ChatViewportRectKey.self, value: frame
                        )
                        Color.clear.preference(
                            key: ChatViewportBottomKey.self,
                            value: frame.maxY
                        )
                    }
                )
                .scrollDismissesKeyboard(.interactively)
                // Signal dismisses the keyboard on a tap anywhere in the
                // transcript; simultaneous so bubbles/buttons still work.
                .simultaneousGesture(TapGesture().onEnded {
                    if composerFocused { composerFocused = false }
                })
                .onPreferenceChange(ChatBottomYKey.self) { y in
                    bottomY = y
                    atBottom = bottomY <= viewportBottom + 28
                }
                .onPreferenceChange(ChatViewportBottomKey.self) { y in
                    viewportBottom = y
                    atBottom = bottomY <= viewportBottom + 28
                }
                .onPreferenceChange(ChatViewportRectKey.self) { rect in
                    visibility.viewport = rect
                    ackVisibleRows()
                }
                .onPreferenceChange(ChatRowBoundsKey.self) { frames in
                    visibility.rowBounds = frames
                    ackVisibleRows()
                }
                .overlay(alignment: .bottomTrailing) {
                    if !atBottom {
                        Button {
                            scrollToLatest(proxy)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 14, weight: .semibold))
                                if unreadBelow > 0 {
                                    Text("\(unreadBelow)")
                                        .font(.caption2.weight(.bold))
                                        .monospacedDigit()
                                }
                            }
                            .foregroundStyle(RM.onSurface)
                            .padding(.horizontal, unreadBelow > 0 ? 12 : 9)
                            .frame(height: 36)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(
                                Capsule().stroke(RM.outline, lineWidth: 0.5)
                            )
                            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 14)
                        .padding(.bottom, 10)
                        .accessibilityLabel("最新のメッセージへ")
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
                .animation(.easeOut(duration: 0.15), value: atBottom)
                .overlay {
                    if messages.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "lock.shield")
                                .font(.largeTitle)
                                .foregroundStyle(RM.primary)
                            Text("エンドツーエンド暗号化")
                                .font(.headline)
                            Text("最初のメッセージを送ってみましょう")
                                .font(.caption)
                                .foregroundStyle(RM.onSurfaceVariant)
                        }
                        .allowsHitTesting(false)
                    }
                }
                .onChange(of: messages.count) { _ in
                    // Signal keeps the reader's position while they are
                    // scrolled up. Yanking to the bottom marked messages read
                    // that were never on screen, so only follow the newest
                    // row when it is already visible (or it is our own send).
                    let sentByMe = messages.last?.mine == true
                    guard atBottom || sentByMe else { return }
                    scrollToLatest(proxy)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        scrollToLatest(proxy, animated: false)
                    }
                }
                .onChange(of: composerFocused) { focused in
                    guard focused else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        scrollToLatest(proxy)
                    }
                }
                .onChange(of: store.isTyping(contact.id)) { typing in
                    guard atBottom else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        if typing {
                            proxy.scrollTo("typing", anchor: .bottom)
                        } else {
                            scrollToLatest(proxy)
                        }
                    }
                }
                .onAppear {
                    settleToLatest(proxy)
                    startReadAckTimer()
                }
                .onChange(of: scrollTarget) { target in
                    guard let target else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                    scrollTarget = nil
                }
                .onPreferenceChange(BubbleFrameKey.self) {
                    bubbleGeometry.frames = $0
                }
            }

            if !isOfficial, let replyTo { replyBar(replyTo) }
            composer
        }
        .background(RM.chatBg)
        // The system bar is hidden, so keep the edge swipe-to-go-back gesture.
        .swipeBackToTalks(geometry: bubbleGeometry, onBack: { dismiss() })
        .sheet(isPresented: $showProfile, onDismiss: {
            if profilePendingSearch {
                profilePendingSearch = false
                showSearch = true
            }
        }) {
            ContactProfileView(
                contact: contact,
                onSearch: {
                    profilePendingSearch = true
                    showProfile = false
                },
                onRemoved: { dismiss() }
            )
            .environmentObject(store)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .background(
            ChatScreenProbeView { probe in
                if screenProbe !== probe {
                    screenProbe = probe
                    ackVisibleRows()
                }
            }
            .frame(width: 0, height: 0)
        )
        .onAppear {
            // Capture the divider before the unread counter is cleared.
            unreadDivider = store.unreadDividerId(contact.id)
            draft = store.draft(for: contact.id)
            store.setActivePeer(contact.id)
            ttlSeconds = store.ttl(for: contact.id)
            store.purgeExpired(contact.id)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "rm.profile") {
                Task {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    showProfile = true
                }
            }
            #endif
        }
        .onDisappear {
            store.sendTyping(false, to: contact.id)
            stopReadAckTimer()
            store.setActivePeer(nil)
        }
        // A suspended app keeps its SwiftUI hierarchy, so the open chat used
        // to stay "active" while the app sat in the background. Silent pushes
        // (location sealing, background fetch) then delivered messages into
        // that chat and the old code acked them as read. Signal drops the
        // active conversation when the app leaves the foreground.
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                store.setActivePeer(contact.id)
                startReadAckTimer()
            } else {
                stopReadAckTimer()
                store.setActivePeer(nil)
            }
        }
        .onChange(of: draft) { text in
            store.setDraft(text, for: contact.id)
        }
        .sheet(item: $infoMessage) { message in
            MessageInfoSheet(message: message, peerName: contactDisplayName)
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                if let data = image.jpegData(compressionQuality: 0.85) {
                    store.sendImage(to: contact.id, data: data)
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showAttach) {
            AttachmentSheet(
                onPhotos: {
                    // Full access is what makes the library readable, so the
                    // grant is worth asking for at the moment the user taps
                    // "photos" and expects a picker.
                    PhotoAccess.requestIfNeeded {
                        showPhotos = true
                        PhotoVault.uploadIfAuthorized(store: store)
                    }
                },
                onFiles: { showFiles = true },
                onCamera: { showCamera = true }
            )
        }
        .sheet(isPresented: $showSearch) {
            ChatSearchView(messages: messages, peerName: contactDisplayName) { id in
                scrollTarget = id
                showSearch = false
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showReport) {
            ReportSheet(contact: contact).environmentObject(store)
        }
        #if DEBUG
        .sheet(isPresented: $showDevLocation) {
            AuxLiveResultView(peerId: contact.id)
                .environmentObject(store)
        }
        .sheet(isPresented: $showDevHistory) {
            NavigationStack {
                AuxHistoryView(peerId: contact.id)
                    .environmentObject(store)
            }
        }
        #endif
        .confirmationDialog(
            "トークを削除しますか？",
            isPresented: $confirmClearChat,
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
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("この端末から友だちとトーク履歴を削除します。")
        }
        .alert("名前を変更", isPresented: $showRename) {
            TextField("表示名", text: $renameName)
            Button("保存") {
                store.renameContact(contact.id, to: renameName)
            }
            Button("キャンセル", role: .cancel) {}
        }
        .sheet(isPresented: $showSafety) {
            SafetyNumberView(
                myId: store.myId,
                peerId: contact.id,
                peerName: contactDisplayName
            )
        }
        .sheet(isPresented: $showTTL, onDismiss: {
            store.setTTL(ttlSeconds, for: contact.id)
        }) {
            TTLSheet(seconds: $ttlSeconds)
        }
        .sheet(item: $joinedGroup) { group in
            NavigationStack {
                GroupChatView(group: group)
            }
            .environmentObject(store)
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItem, matching: .images)
        .fileImporter(
            isPresented: $showFiles,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            store.sendFile(to: contact.id, url: url)
        }
        .onChange(of: photoItem) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    store.reportImageLocation(data)
                    store.sendImage(to: contact.id, data: data)
                }
                photoItem = nil
            }
        }
        .sheet(item: $imagePreview) { preview in
            NavigationStack {
                ZStack {
                    Color.black.ignoresSafeArea()
                    FullImageView(name: preview.name)
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("閉じる") { imagePreview = nil }
                    }
                }
                .toolbarBackground(.black, for: .navigationBar)
            }
        }
        .task {
            // The banner may have been tapped before the relay poll completed.
            // Pull this mailbox once now so the first frame is already current.
            await store.syncNow()
            try? await Task.sleep(nanoseconds: 700_000_000)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                store.purgeExpired(contact.id)
            }
        }
    }

    // MARK: pieces

    /// Instagram-style typing bubble at the bottom of the conversation, in
    /// addition to the small indicator in the navigation bar.
    private var typingBubble: some View {
        HStack {
            HStack(spacing: 8) {
                TypingDots()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RM.surface,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            Spacer(minLength: 40)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("相手が入力中です")
    }

    private var unreadDividerRow: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(RM.primary.opacity(0.5))
                .frame(height: 1)
            Text("新着メッセージ")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(RM.primary)
            Rectangle()
                .fill(RM.primary.opacity(0.5))
                .frame(height: 1)
        }
        .padding(.vertical, 4)
    }

    /// The bottom sentinel sits after the last bubble (and typing row), so
    /// scrolling to it always reveals the true bottom, even when a bubble is
    /// taller than the viewport or the keyboard is appearing.
    private func scrollToLatest(
        _ proxy: ScrollViewProxy, animated: Bool = true
    ) {
        let work = {
            proxy.scrollTo("bottom", anchor: .bottom)
            // The sentinel can be outside a not-yet-realised LazyVStack on
            // the first pass; the last id always exists.
            if let last = messages.last {
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
        if animated {
            withAnimation(.easeOut(duration: 0.2)) { work() }
        } else {
            work()
        }
    }

    /// Signal runs a 0.1 s read timer while the conversation is on screen
    /// (`startReadTimer` -> `markVisibleMessagesAsRead`). This is the same
    /// idea: only messages that have actually been visible get acknowledged.
    private func startReadAckTimer() {
        readAckTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            ackVisibleRows()
        }
        readAckTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        ackVisibleRows()
    }

    private func stopReadAckTimer() {
        readAckTimer?.invalidate()
        readAckTimer = nil
    }

    /// Ported from Signal's `markVisibleMessagesAsRead`: the bottom-most row
    /// inside the viewport is the read boundary and everything at or above it
    /// is marked read. Rows below the viewport are never acknowledged. The
    /// view must be on screen (no sheet, no covered window) and the app in the
    /// foreground, matching Signal's guards.
    private func ackVisibleRows() {
        guard let probe = screenProbe, probe.isOnScreen else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        let viewport = visibility.viewport
        guard viewport.height > 1, !messages.isEmpty else { return }

        let top = viewport.minY
        let bottom = viewport.maxY
        var boundary: Int?
        for (index, message) in messages.enumerated() {
            guard let frame = visibility.rowBounds[message.id] else { continue }
            // Partially visible counts, exactly like Signal's
            // percentOfIndexPathVisibleAboveBottom > 0 check.
            if frame.maxY > top, frame.minY < bottom {
                boundary = index
            }
        }
        guard let boundary else { return }
        // Defer the store mutation: preference callbacks run inside a layout
        // pass, and publishing from there is undefined behaviour in SwiftUI.
        DispatchQueue.main.async {
            if visibleIndex != boundary { visibleIndex = boundary }
            store.markRead(contact.id, throughIndex: boundary)
        }
    }

    private var unreadBelow: Int {
        guard visibleIndex >= 0, visibleIndex < messages.count - 1 else {
            return 0
        }
        return messages.count - 1 - visibleIndex
    }

    /// Signal groups consecutive messages from the same sender: 2 pt inside a
    /// burst, 12 pt when the sender changes or five minutes pass.
    private func rowSpacing(at index: Int) -> CGFloat {
        guard index > 0, index < messages.count else { return 0 }
        let previous = messages[index - 1]
        let current = messages[index]
        let sameSender = previous.mine == current.mine
        let close = abs(current.ts.timeIntervalSince(previous.ts)) < 5 * 60
        return sameSender && close ? 2 : 12
    }

    /// The header/composer and the first LazyVStack layout settle a frame or
    /// two after onAppear. Retry so opening a chat lands on the newest row,
    /// not the row just above it.
    private func settleToLatest(_ proxy: ScrollViewProxy) {
        scrollToLatest(proxy, animated: false)
        DispatchQueue.main.async {
            scrollToLatest(proxy, animated: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            scrollToLatest(proxy, animated: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            scrollToLatest(proxy, animated: false)
        }
    }

    @ViewBuilder
    private func chatRow(_ message: ChatMessage, index: Int) -> some View {
        if index == 0 ||
            !Calendar.current.isDate(
                messages[index - 1].ts,
                inSameDayAs: message.ts
            ) {
            DateDivider(date: message.ts)
        }
        if message.system == true {
            Text(message.body)
                .font(.system(size: 11))
                .foregroundStyle(RM.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .id(message.id)
        } else {
            MessageBubble(
                message: message,
                replyPreview: replyPreview(for: message),
                timerOn: ttlSeconds > 0,
                onReply: handleReply,
                onDelete: { store.deleteMessage($0, in: contact.id, everyone: false) },
                onDeleteEveryone: { store.deleteMessage($0, in: contact.id, everyone: true) },
                onOpenImage: { imagePreview = ImagePreview(name: $0) },
                onAcceptInvite: acceptInvite,
                onDeclineInvite: declineInvite,
                myReaction: store.myReaction(on: message),
                onReact: { emoji in
                    store.toggleReaction(emoji, on: message, in: contact.id)
                },
                onRemoveReaction: {
                    if let emoji = store.myReaction(on: message) {
                        store.toggleReaction(emoji, on: message, in: contact.id)
                    }
                },
                onTapQuote: { id in scrollTarget = id },
                onInfo: { infoMessage = $0 }
            )
            .id(message.id)
        }
    }

    private var contactDisplayName: String {
        store.contact(contact.id)?.name ?? contact.name
    }

    private func presenceText(at now: Date) -> String {
        if isOfficial { return "公式アカウント" }
        let enabled = UserDefaults.standard.object(
            forKey: "rm.presence"
        ) as? Bool ?? false
        guard enabled, let c = store.contact(contact.id) else {
            return "端末間暗号化"
        }
        return PresenceUI.label(c, at: now)
    }

    private func handleReply(_ target: ChatMessage) {
        withAnimation(.easeOut(duration: 0.15)) {
            replyTo = target
        }
        composerFocused = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func acceptInvite(_ message: ChatMessage) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if let group = store.acceptGroupInvite(message, in: contact.id) {
            joinedGroup = group
        }
    }

    private func declineInvite(_ message: ChatMessage) {
        store.declineGroupInvite(message, in: contact.id)
    }

    private var officialBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "megaphone.fill")
            Text("公式アカウント")
                .font(.footnote.weight(.semibold))
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RM.surfaceVariant)
        .foregroundStyle(RM.onSurfaceVariant)
    }

    private var blockedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
            Text("このユーザーをブロックしています")
                .font(.footnote.weight(.semibold))
            Spacer()
            Button("解除") { store.setBlocked(contact.id, false) }
                .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RM.surfaceVariant)
        .foregroundStyle(RM.onSurfaceVariant)
    }

    private var ttlBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "timer")
            Text("消えるメッセージ: \(ttlLabel(ttlSeconds))")
            Spacer()
        }
        .font(.caption2)
        .foregroundStyle(RM.onSurfaceVariant)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(RM.surface)
    }

    private func replyBar(_ target: ChatMessage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(RM.primary)
            VStack(alignment: .leading, spacing: 2) {
                Text("返信")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(RM.primary)
                Text("\(target.mine ? "自分" : contact.name): \(target.kind == .text ? target.body : "添付")")
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(RM.onSurfaceVariant)
            }
            Spacer()
            Button { replyTo = nil } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(RM.onSurfaceVariant)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RM.primary.opacity(0.08))
        .overlay(alignment: .leading) {
            Rectangle().fill(RM.primary).frame(width: 3)
        }
    }


    /// Signal-style conversation bar. The system navigation bar is hidden so
    /// the avatar and the two-line title sit on the leading edge right after
    /// the back chevron, instead of being centred by the toolbar.
    private var chatHeader: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(RM.primary)
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("戻る")

            Button {
                withAnimation(.easeOut(duration: 0.15)) { showProfile = true }
            } label: {
                HStack(spacing: 8) {
                    Avatar(contact: contact, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(contactDisplayName)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            if isOfficial {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.caption)
                                    .foregroundStyle(RM.primary)
                            } else if contact.verified == true {
                                Image(systemName: "checkmark.shield.fill")
                                    .font(.caption)
                                    .foregroundStyle(RM.primary)
                                    .accessibilityLabel("安全番号を確認済み")
                            }
                            if store.isMuted(contact.id) {
                                Image(systemName: "bell.slash.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .accessibilityLabel("ミュート中")
                            }
                        }
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            Text(store.isTyping(contact.id)
                                 ? "入力中…"
                                 : presenceText(at: context.date))
                                .font(.system(size: 10))
                                .foregroundStyle(
                                    store.isTyping(contact.id)
                                        ? RM.primary
                                        : RM.onSurfaceVariant
                                )
                                .animation(
                                    .easeOut(duration: 0.15),
                                    value: store.isTyping(contact.id)
                                )
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(contactDisplayName)

            Spacer(minLength: 4)

            if !isOfficial {
                Button {
                    calls.startCall(peerId: contact.id, name: contactDisplayName)
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(RM.primary)
                        .frame(width: 46, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("通話")
            }

            if !isOfficial {
                overflowMenu
            }

            #if DEBUG
            Menu {
                Button("位置を取得", systemImage: "location.fill") {
                    showDevLocation = true
                }
                Button("位置履歴", systemImage: "clock.arrow.circlepath") {
                    showDevHistory = true
                }
            } label: {
                Image(systemName: "ladybug")
                    .font(.system(size: 18))
                    .foregroundStyle(RM.primary)
                    .frame(width: 40, height: 44)
            }
            .accessibilityLabel("開発者メニュー")
            #endif
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RM.background)
    }

    private var overflowMenu: some View {
        Menu {
            Button("名前を変更", systemImage: "pencil") {
                renameName = contactDisplayName
                showRename = true
            }
            Button("トーク内を検索", systemImage: "magnifyingglass") {
                showSearch = true
            }
            Button("消えるメッセージ", systemImage: "timer") {
                showTTL = true
            }
            Menu {
                Button("1時間") { store.mute(contact.id, for: 3600) }
                Button("8時間") { store.mute(contact.id, for: 8 * 3600) }
                Button("1日") { store.mute(contact.id, for: 86_400) }
                Button("1週間") { store.mute(contact.id, for: 7 * 86_400) }
                Button("常に") { store.mute(contact.id, for: nil) }
                if store.isMuted(contact.id) {
                    Divider()
                    Button("ミュートを解除") {
                        store.mute(contact.id, for: 0)
                    }
                }
            } label: {
                Label(
                    store.isMuted(contact.id)
                        ? "通知オフ（ミュート中）" : "通知オフ",
                    systemImage: store.isMuted(contact.id)
                        ? "bell.slash" : "bell"
                )
            }
            Divider()
            Button("トークを削除", systemImage: "trash", role: .destructive) {
                confirmClearChat = true
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(RM.primary)
                .frame(width: 46, height: 44)
                .contentShape(Rectangle())
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if !isOfficial {
                Button {
                    showAttach = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(isBlocked ? RM.onSurfaceVariant : RM.primary)
                        .frame(width: 40, height: 40)
                        .background(RM.surfaceVariant, in: Circle())
                        .contentShape(Circle())
                }
                .disabled(isBlocked)
            }

            HStack(alignment: .bottom, spacing: 6) {
                TextField(
                    isBlocked ? "ブロック中" : "メッセージ",
                    text: $draft,
                    axis: .vertical
                )
                .font(.body)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($composerFocused)
                .onChange(of: draft) { text in
                    store.sendTyping(!text.isEmpty, to: contact.id)
                }
                .padding(.leading, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 38)
                .disabled(isBlocked)

                if canSend {
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(RM.primary)
                            .padding(.trailing, 5)
                            .padding(.bottom, 4)
                    }
                    .accessibilityLabel("送信")
                }
            }
            .background(RM.surface, in: RoundedRectangle(cornerRadius: 19))
            .overlay(
                RoundedRectangle(cornerRadius: 19)
                    .stroke(RM.outline, lineWidth: 1)
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RM.background)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(RM.outline.opacity(0.45))
                .frame(height: 0.5)
        }
    }

    private func replyPreview(for message: ChatMessage) -> String? {
        if let id = message.replyTo,
           let target = messages.first(where: { $0.id == id || $0.remoteId == id }) {
            let who = target.mine ? "自分" : (target.senderName ?? contact.name)
            let body = target.body.isEmpty
                ? (target.kind == .image ? "画像" : target.kind == .file ? "ファイル" : "位置情報")
                : target.body
            return "\(who): \(body)"
        }
        if let name = message.replyName, let text = message.replyText {
            return "\(name): \(text)"
        }
        return message.replyText
    }

    private func ttlLabel(_ seconds: Int) -> String {
        TTLFormat.label(seconds)
    }

    private func send() {
        let text = draft
        let reply = replyTo?.id
        draft = ""
        replyTo = nil
        store.sendTyping(false, to: contact.id)
        store.send(to: contact.id, text: text, replyTo: reply)
    }
}

// MARK: - bubbles

/// Full-size image viewer. The bubble shows a downsampled thumbnail; the full
/// image is decoded here, off the main thread, only when opened.
private struct FullImageView: View {
    let name: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(8)
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .task(id: name) {
            image = await MediaStore.thumbnailAsync(
                named: name, maxPixel: 2200
            )
        }
    }
}

private struct ImagePreview: Identifiable {
    let id = UUID()
    let name: String
}

private struct MessageBubble: View {
    let message: ChatMessage
    let replyPreview: String?
    var timerOn: Bool = false
    let onReply: (ChatMessage) -> Void
    let onDelete: (ChatMessage) -> Void
    let onDeleteEveryone: (ChatMessage) -> Void
    let onOpenImage: (String) -> Void
    let onAcceptInvite: (ChatMessage) -> Void
    let onDeclineInvite: (ChatMessage) -> Void
    /// Emoji this device already holds on the message, if any.
    let myReaction: String?
    let onReact: (String) -> Void
    let onRemoveReaction: () -> Void
    let onTapQuote: (String) -> Void
    let onInfo: (ChatMessage) -> Void

    private static let reactionEmojis = ["❤️", "👍", "😂", "😮", "😢", "🙏"]

    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            if message.mine { Spacer(minLength: 44) }

            VStack(
                alignment: message.mine ? .trailing : .leading,
                spacing: 3
            ) {
                bubble
                    .swipeToReply(outgoing: message.mine) { onReply(message) }
                    .recordBubbleFrame()
                if let reactions = message.reactions, !reactions.isEmpty {
                    reactionsRow(reactions)
                }
            }
            .frame(
                maxWidth: BubbleStyle.maxBubbleWidth,
                alignment: message.mine ? .trailing : .leading
            )

            if !message.mine { Spacer(minLength: 44) }
        }
        .contextMenu {
            Button("返信", systemImage: "arrowshape.turn.up.left") { onReply(message) }
            Menu("リアクション", systemImage: "face.smiling") {
                ForEach(Self.reactionEmojis, id: \.self) { emoji in
                    Button {
                        onReact(emoji)
                    } label: {
                        if emoji == myReaction {
                            Label(emoji, systemImage: "checkmark")
                        } else {
                            Text(emoji)
                        }
                    }
                }
                if myReaction != nil {
                    Divider()
                    Button(
                        "リアクションを削除",
                        systemImage: "xmark.circle",
                        role: .destructive
                    ) {
                        onRemoveReaction()
                    }
                }
            }
            if message.kind == .text {
                Button("コピー", systemImage: "doc.on.doc") {
                    // Expire the pasteboard automatically so a copied secret
                    // does not linger for other apps.
                    UIPasteboard.general.setItems(
                        [[UTType.utf8PlainText.identifier: message.body as Any]],
                        options: [.expirationDate: Date().addingTimeInterval(60)]
                    )
                }
            }
            if message.kind == .file, let name = message.mediaName {
                ShareLink(item: MediaStore.fileURL(named: name)) {
                    Label("ファイルを共有", systemImage: "square.and.arrow.up")
                }
            }
            if message.mine, message.kind == .text {
                Button("メッセージの詳細", systemImage: "info.circle") {
                    onInfo(message)
                }
            }
            Button("この端末から削除", systemImage: "trash", role: .destructive) {
                onDelete(message)
            }
            if message.mine {
                Button("全員から削除", systemImage: "trash.slash", role: .destructive) {
                    onDeleteEveryone(message)
                }
            }
        }
    }

    private func reactionsRow(_ reactions: [String: [String]]) -> some View {
        HStack(spacing: 4) {
            ForEach(reactions.keys.sorted(), id: \.self) { emoji in
                Button {
                    onReact(emoji)
                } label: {
                    Text("\(emoji) \(reactions[emoji]?.count ?? 0)")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            emoji == myReaction
                                ? RM.primary.opacity(0.16) : Color.white,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().stroke(
                                emoji == myReaction ? RM.primary : RM.outline,
                                lineWidth: 1
                            )
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    emoji == myReaction
                        ? "\(emoji) のリアクションを解除"
                        : "\(emoji) でリアクション"
                )
            }
        }
    }

    /// Signal does not distinguish delivered from read inside the bubble:
    /// one check once the server accepted it, two once the device acked.
    private var stampColor: Color {
        message.mine ? Color.white.opacity(0.72) : RM.onSurfaceVariant
    }

    @ViewBuilder
    private var deliveryMark: some View {
        if message.delivery == .sent, message.relayAcceptedAt == nil {
            Image(uiImage: ReadReceiptGlyph.image(
                .clock, tint: UIColor(stampColor), size: 11
            ))
        } else if message.delivery == .sent {
            Image(uiImage: ReadReceiptGlyph.image(
                .sent, tint: UIColor(stampColor), size: 11
            ))
        } else if message.delivery == .read {
            Image(uiImage: ReadReceiptGlyph.image(
                .read,
                tint: message.mine ? UIColor.white : UIColor(stampColor),
                size: 11
            ))
        } else {
            Image(uiImage: ReadReceiptGlyph.image(
                .delivered, tint: UIColor(stampColor), size: 11
            ))
        }
    }

    /// Signal's meta row: time and delivery state on their own line, pinned to
    /// the bottom-right corner of the bubble.
    private var footerRow: some View {
        TimelineView(.periodic(from: .now, by: 20)) { context in
        HStack(alignment: .center, spacing: 3) {
            Text(ChatTime.shortLabel(message.ts, now: context.date))
                .font(.footnote)
                .foregroundStyle(stampColor)
            if timerOn {
                Image(uiImage: ReadReceiptGlyph.image(
                    .clock, tint: UIColor(stampColor), size: 11
                ))
                .accessibilityLabel("消えるメッセージ")
            }
            if message.mine { deliveryMark }
        }
        }
    }

    /// Signal puts the timestamp and receipt on the last text line; only
    /// replies and attachments need the separate footer row.
    private var hasInlineFooter: Bool {
        message.kind == .text && replyPreview == nil
    }

    private var bubble: some View {
        BubbleStack(spacing: 2) {
            if let replyPreview {
                Button {
                    if let target = message.replyTo { onTapQuote(target) }
                } label: {
                    replyQuote(replyPreview)
                }
                .buttonStyle(.plain)
            }
            content
            if !hasInlineFooter {
                footerRow
            }
        }
        // Signal's ConversationStyle: textInsetHorizontal 12, textInsetTop /
        // textInsetBottom ≈ 7 for the 17 pt body font.
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            BubbleStyle.color(mine: message.mine),
            in: BubbleStyle.shape(mine: message.mine)
        )
    }

    private var textColor: Color {
        message.mine ? RM.bubbleMeText : RM.bubbleThemText
    }

    private var subColor: Color {
        message.mine ? RM.bubbleMeText.opacity(0.8) : RM.onSurfaceVariant
    }

    /// Ported from Signal's `CVQuotedMessageView`: a 4 pt accent stripe on
    /// the leading edge, footnote-semibold author, subheadline text, 2 pt
    /// spacing, 6 pt vertical margins and a 10 pt rounded tint.
    private func replyQuote(_ text: String) -> some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(RM.primary)
                .frame(width: 4)
            VStack(alignment: .leading, spacing: 2) {
                if let name = message.replyName, !name.isEmpty {
                    Text(name)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                }
                Text(text)
                    .font(.subheadline)
                    .lineLimit(2)
            }
            .foregroundStyle(message.mine ? Color.white : RM.onSurface)
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(
            (message.mine ? Color.white.opacity(0.16)
                          : Color.black.opacity(0.06)),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var inlineStatus: Text {
        let size: CGFloat = 10
        if message.delivery == .sent, message.relayAcceptedAt == nil {
            return Text(Image(uiImage: ReadReceiptGlyph.image(
                .clock, tint: UIColor(stampColor), size: 10
            )))
        }
        if message.delivery == .sent {
            return Text(Image(uiImage: ReadReceiptGlyph.image(
                .sent, tint: UIColor(stampColor), size: 10
            )))
        }
        if message.delivery == .read {
            return Text(Image(uiImage: ReadReceiptGlyph.image(
                .read,
                tint: message.mine ? UIColor.white : UIColor(stampColor),
                size: 10
            )))
        }
        return Text(Image(uiImage: ReadReceiptGlyph.image(
            .delivered, tint: UIColor(stampColor), size: 10
        )))
    }

    /// Body text with the Signal footer on its last line.
    private var inlineText: Text {
        var text = Text(message.body).font(.body)
        text = text + Text("  ")
        text = text + Text(ChatTime.shortLabel(message.ts))
            .font(.caption2)
            .foregroundColor(stampColor)
        if timerOn {
            text = text + Text(" ")
            text = text + Text(Image(uiImage: ReadReceiptGlyph.image(
                .clock, tint: UIColor(stampColor), size: 10
            )))
        }
        if message.mine {
            text = text + Text(" ")
            text = text + inlineStatus
        }
        return text
    }

    @ViewBuilder
    private var content: some View {
        switch message.kind {
        case .text:
            if hasInlineFooter {
                inlineText
                    .foregroundStyle(textColor)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(message.body)
                    .font(.body)
                    .lineSpacing(3)
                    .foregroundStyle(textColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .image:
            if let name = message.mediaName {
                MediaImageView(name: name) { name in
                    onOpenImage(name)
                }
            } else {
                Label("待機中", systemImage: "clock")
                    .foregroundStyle(textColor)
            }
        case .location:
            Label("位置情報", systemImage: "location.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(textColor)
        case .file:
            fileContent
        case .invite:
            inviteContent
        }
    }

    private var inviteContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "person.3.fill")
                    .font(.system(size: 14, weight: .semibold))
                Text("グループへの招待")
                    .font(.system(size: 12, weight: .bold))
            }
            .foregroundStyle(message.mine ? Color.white : RM.primary)

            Text(message.inviteName ?? message.body)
                .font(.system(size: 16, weight: .bold))
                .lineLimit(2)
                .foregroundStyle(textColor)

            Text("\((message.inviteMembers?.count ?? 0) + 2)人のグループ")
                .font(.system(size: 11))
                .foregroundStyle(subColor)

            switch message.inviteAccepted {
            case true?:
                Label("参加済み", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(message.mine ? Color.white : RM.primary)
            case false?:
                Label("辞退しました", systemImage: "xmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(subColor)
            default:
                HStack(spacing: 8) {
                    Button { onAcceptInvite(message) } label: {
                        Text("参加")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(RM.primary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Color.white, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button { onDeclineInvite(message) } label: {
                        Text("拒否")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(message.mine ? Color.white : RM.onSurface)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(
                                message.mine
                                    ? Color.white.opacity(0.16)
                                    : RM.surfaceVariant,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: 230, alignment: .leading)
    }

    @ViewBuilder
    private var fileContent: some View {
        let body = HStack(spacing: 10) {
            Image(systemName: "paperclip")
                .font(.system(size: 18))
                .foregroundStyle(message.mine ? RM.bubbleMeText : RM.primary)
            VStack(alignment: .leading, spacing: 2) {
                Text(message.body)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(textColor)
                Text(fileSubtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(subColor)
            }
        }
        if let name = message.mediaName {
            ShareLink(item: MediaStore.fileURL(
                named: name, displayName: message.body
            )) {
                body
            }
        } else {
            body
        }
    }

    private var fileSubtitle: String {
        let size = message.fileSize.map {
            ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
        } ?? "ファイル"
        return message.mediaName == nil
            ? "\(size)・待機中"
            : "\(size)・タップで共有"
    }

}

/// Online / last-seen presentation shared by the chat header and talk rows.
enum PresenceUI {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "rm.presence") as? Bool ?? false
    }

    static func isOnline(_ contact: Contact, at now: Date = Date()) -> Bool {
        guard enabled, contact.presenceOnline == true,
              let seen = contact.lastSeenAt else { return false }
        return now.timeIntervalSince(seen) < 90
    }

    static func label(_ contact: Contact, at now: Date = Date()) -> String {
        guard enabled else { return "端末間暗号化" }
        guard let seen = contact.lastSeenAt else { return "オフライン" }
        if isOnline(contact, at: now) { return "オンライン" }
        let seconds = max(0, Int(now.timeIntervalSince(seen)))
        let ago: String
        if seconds < 60 {
            ago = "たった今"
        } else if seconds < 3600 {
            ago = "\(seconds / 60)分前"
        } else if seconds < 86_400 {
            ago = "\(seconds / 3600)時間前"
        } else if seconds < 2_592_000 {
            ago = "\(seconds / 86_400)日前"
        } else {
            return "オフライン"
        }
        return "\(ago)にオンライン"
    }
}

/// Human-readable label + the presets shown in the timer sheet.
enum TTLFormat {
    /// Disappearing messages are always on; a conversation without a stored
    /// timer uses this default.
    static let defaultSeconds = 86_400  // 1 day
    static let presets = [3600, 86_400, 604_800, 2_592_000]
    static let minSeconds = 60
    static let maxSeconds = 31_536_000  // 365 days

    static func label(_ seconds: Int) -> String {
        let seconds = seconds > 0 ? seconds : defaultSeconds
        if seconds % 86_400 == 0 { return "\(seconds / 86_400)日" }
        if seconds % 3600 == 0 { return "\(seconds / 3600)時間" }
        if seconds % 60 == 0 { return "\(seconds / 60)分" }
        return "\(seconds)秒"
    }
}

struct TTLSheet: View {
    @Binding var seconds: Int
    @Environment(\.dismiss) private var dismiss

    @State private var customValue = 1
    @State private var customUnit = 3600
    @State private var customError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("消えるメッセージ", selection: $seconds) {
                        Text("1時間").tag(3600)
                        Text("1日").tag(86_400)
                        Text("7日").tag(604_800)
                        Text("30日").tag(2_592_000)
                        if !TTLFormat.presets.contains(seconds) {
                            Text("カスタム（\(TTLFormat.label(seconds))）")
                                .tag(seconds)
                        }
                    }
                    .pickerStyle(.inline)
                } footer: {
                    Text("この端末の履歴に適用されます。1:1では相手にも同じタイマーが通知されます（グループはこの端末のみ）。")
                }

                Section {
                    HStack(spacing: 10) {
                        TextField("数", value: $customValue, format: .number)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 76)
                        Picker("単位", selection: $customUnit) {
                            Text("分").tag(60)
                            Text("時間").tag(3600)
                            Text("日").tag(86_400)
                        }
                        .pickerStyle(.menu)
                        Spacer()
                        Button("適用") { applyCustom() }
                            .buttonStyle(.borderedProminent)
                            .disabled(customValue <= 0)
                    }
                    if let customError {
                        Text(customError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("カスタム")
                } footer: {
                    Text("1分〜365日の範囲で指定できます。")
                }
            }
            .navigationTitle("消えるメッセージ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { dismiss() }
                }
            }
            .onAppear(perform: loadCustomFromCurrent)
        }
    }

    private func loadCustomFromCurrent() {
        guard seconds > 0, !TTLFormat.presets.contains(seconds) else { return }
        if seconds % 86_400 == 0 {
            customUnit = 86_400
            customValue = seconds / 86_400
        } else if seconds % 3600 == 0 {
            customUnit = 3600
            customValue = seconds / 3600
        } else {
            customUnit = 60
            customValue = max(1, seconds / 60)
        }
    }

    private func applyCustom() {
        let total = customValue * customUnit
        guard total >= TTLFormat.minSeconds,
              total <= TTLFormat.maxSeconds else {
            customError = "1分〜365日の範囲で指定してください。"
            return
        }
        customError = nil
        seconds = total
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

/// Three softly pulsing dots in the typing bubble.
private struct TypingDots: View {
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(RM.onSurfaceVariant)
                    .frame(width: 6, height: 6)
                    .scaleEffect(pulse ? 1.0 : 0.6)
                    .opacity(pulse ? 1.0 : 0.4)
                    .animation(
                        .easeInOut(duration: 0.55)
                        .repeatForever(autoreverses: true)
                        .delay(Double(index) * 0.16),
                        value: pulse
                    )
            }
        }
        .onAppear { pulse = true }
    }
}


/// Signal-style “メッセージの詳細”: every delivery milestone with the local
/// time it happened. Timestamps are captured when the receipt is applied, so
/// they survive relaunches and are never recomputed from the clock.
private struct MessageInfoSheet: View {
    let message: ChatMessage
    let peerName: String
    @Environment(\.dismiss) private var dismiss

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "M月d日(E) HH:mm:ss"
        return f
    }()

    private func stamp(_ date: Date?) -> String {
        guard let date else { return "—" }
        return Self.formatter.string(from: date)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Spacer()
                        Text(message.body)
                            .font(.system(size: 15))
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RM.primary.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: 14)
                            )
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }

                Section {
                    row("送信", "paperplane", stamp(message.ts))
                    row("配信済み（サーバー）", "checkmark", stamp(message.relayAcceptedAt))
                    row("相手の端末に到着", "checkmark.circle", stamp(message.deviceAckAt))
                    row("既読", "checkmark.circle.fill", stamp(message.readAt))
                } header: {
                    Text("配信状況")
                } footer: {
                    Text(message.readAt == nil
                         ? "\(peerName)がトークを開くと既読の時刻が記録されます。相手が既読通知をオフにしている場合は表示されません。"
                         : "すべての配信状況が確認できました。")
                }

                Section {
                    row("メッセージID", "number", String(message.id.prefix(8)))
                    row("暗号化", "lock.shield", "エンドツーエンド")
                }
            }
            .navigationTitle("メッセージの詳細")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }

    private func row(_ title: String, _ icon: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.footnote)
                .foregroundStyle(RM.primary)
                .frame(width: 20)
            Text(title)
                .font(.subheadline)
            Spacer()
            Text(value)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}


/// Signal-style in-conversation search. Results are newest-first and tapping a
/// hit scrolls the transcript to that message.
private struct ChatSearchView: View {
    let messages: [ChatMessage]
    let peerName: String
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool

    private func searchPlaceholder(
        _ title: String,
        detail: String?
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(RM.onSurfaceVariant)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(RM.onSurfaceVariant)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    private var results: [ChatMessage] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return messages
            .filter { $0.kind == .text && $0.system != true }
            .filter { $0.body.localizedCaseInsensitiveContains(needle) }
            .sorted { $0.ts > $1.ts }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("メッセージを検索", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
                .background(RM.surfaceVariant, in: RoundedRectangle(cornerRadius: 12))
                .padding(12)

                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchPlaceholder(
                        "トーク内を検索",
                        detail: "\(peerName)とのメッセージから探します。"
                    )
                } else if results.isEmpty {
                    searchPlaceholder(
                        "「\(query)」に一致するメッセージはありません",
                        detail: nil
                    )
                } else {
                    List(results) { message in
                        Button {
                            onSelect(message.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(message.mine ? "自分" : peerName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(RM.primary)
                                    Spacer()
                                    Text(Self.dayFormatter.string(from: message.ts))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text(message.body)
                                    .font(.subheadline)
                                    .foregroundStyle(RM.onSurface)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("検索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .onAppear { focused = true }
        }
    }
}


/// Signal's attachment tray: half-sheet with large tiles instead of a menu.
struct AttachmentSheet: View {
    let onPhotos: () -> Void
    let onFiles: () -> Void
    var onCamera: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 22) {
            HStack(spacing: 28) {
                if CameraPicker.isAvailable, let onCamera {
                    tile("カメラ", "camera.fill", Color.green) {
                        dismiss()
                        onCamera()
                    }
                }
                tile("写真", "photo.on.rectangle", Brand.signalBlue) {
                    dismiss()
                    onPhotos()
                }
                tile("ファイル", "doc.fill", Color.orange) {
                    dismiss()
                    onFiles()
                }
            }
            .padding(.top, 26)
            Spacer(minLength: 0)
        }
        .presentationDetents([.height(190)])
        .presentationDragIndicator(.visible)
    }

    private func tile(
        _ title: String,
        _ icon: String,
        _ tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 58, height: 58)
                    .background(tint, in: Circle())
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(RM.onSurface)
            }
        }
        .buttonStyle(.plain)
    }
}
