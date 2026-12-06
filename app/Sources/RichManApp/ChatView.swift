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
    @State private var confirmRemove = false
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showAttach = false
    @State private var photoItem: PhotosPickerItem?
    @State private var ttlSeconds = 0
    @State private var imagePreview: ImagePreview?
    @State private var confirmClearChat = false
    @State private var bubbleGeometry = ChatBubbleGeometry()
    @State private var joinedGroup: ChatGroup?
    @Environment(\.dismiss) private var dismiss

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
            if ttlSeconds > 0 { ttlBanner }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(Array(messages.enumerated()), id: \.element.id) { pair in
                            if let unreadDivider, pair.element.id == unreadDivider {
                                unreadDividerRow
                            }
                            chatRow(pair.element, index: pair.offset)
                        }
                        if store.isTyping(contact.id) {
                            typingBubble
                                .id("typing")
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                        Color.clear
                            .frame(height: 1)
                            .onAppear { atBottom = true }
                            .onDisappear { atBottom = false }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .animation(
                        .easeOut(duration: 0.18),
                        value: store.isTyping(contact.id)
                    )
                }
                .overlay(alignment: .bottomTrailing) {
                    if !atBottom {
                        Button {
                            if let last = messages.last {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo(last.id, anchor: .bottom)
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(RM.onSurface)
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(
                                    Circle().stroke(RM.outline, lineWidth: 0.5)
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
                .onChange(of: messages.count) {
                    if let last = messages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                .onChange(of: store.isTyping(contact.id)) { _, typing in
                    withAnimation(.easeOut(duration: 0.2)) {
                        if typing {
                            proxy.scrollTo("typing", anchor: .bottom)
                        } else if let last = messages.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
                .onAppear {
                    if let last = messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
                .onChange(of: scrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                    scrollTarget = nil
                }
                .defaultScrollAnchor(.bottom)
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
        .overlay {
            if showProfile {
                profilePopup
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Capture the divider before the unread counter is cleared.
            unreadDivider = store.unreadDividerId(contact.id)
            draft = store.draft(for: contact.id)
            store.setActivePeer(contact.id)
            ttlSeconds = store.ttl(for: contact.id)
            store.purgeExpired(contact.id)
        }
        .onDisappear {
            store.sendTyping(false, to: contact.id)
            store.setActivePeer(nil)
        }
        .onChange(of: draft) { _, text in
            store.setDraft(text, for: contact.id)
        }
        .sheet(item: $infoMessage) { message in
            MessageInfoSheet(message: message, peerName: contactDisplayName)
        }
        .sheet(isPresented: $showAttach) {
            AttachmentSheet(
                onPhotos: { showPhotos = true },
                onFiles: { showFiles = true }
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
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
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
        ) as? Bool ?? true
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

    private var profilePopup: some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.15)) { showProfile = false }
                }

            VStack(spacing: 18) {
                Avatar(contact: contact, size: 76)
                Text(contactDisplayName)
                    .font(.title3.weight(.bold))
                    .lineLimit(1)

                HStack(spacing: 22) {
                    popupAction(
                        icon: store.isMuted(contact.id) ? "bell.slash.fill" : "bell.fill",
                        title: store.isMuted(contact.id) ? "ミュート解除" : "ミュート"
                    ) {
                        store.setMuted(contact.id, !store.isMuted(contact.id))
                    }
                    if !isOfficial {
                        popupAction(icon: "flag", title: "通報") {
                            withAnimation { showProfile = false }
                            showReport = true
                        }
                        popupAction(
                            icon: "person.badge.minus",
                            title: "削除",
                            tint: RM.error
                        ) {
                            withAnimation { showProfile = false }
                            confirmRemove = true
                        }
                    }
                }

                Button("閉じる") {
                    withAnimation(.easeOut(duration: 0.15)) { showProfile = false }
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(RM.onSurfaceVariant)
            }
            .padding(24)
            .frame(maxWidth: 320)
            .background(RM.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 22, y: 8)
            .padding(30)
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
    }

    private func popupAction(
        icon: String,
        title: String,
        tint: Color = RM.primary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .frame(width: 48, height: 48)
                    .background(tint.opacity(0.12), in: Circle())
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
            .frame(width: 72)
        }
        .buttonStyle(.plain)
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
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(RM.primary)
                    .frame(width: 30, height: 34)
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
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(RM.primary)
                        .frame(width: 34, height: 34)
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
                    .font(.system(size: 16))
                    .foregroundStyle(RM.primary)
                    .frame(width: 32, height: 34)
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
            Button(
                isBlocked ? "ブロックを解除" : "ブロック",
                systemImage: isBlocked ? "hand.raised.slash" : "hand.raised"
            ) {
                store.setBlocked(contact.id, !isBlocked)
            }
            Button("名前を変更", systemImage: "pencil") {
                renameName = contactDisplayName
                showRename = true
            }
            if !isOfficial {
                Button("安全番号を確認", systemImage: "checkmark.shield") {
                    showSafety = true
                }
                Button(
                    contact.verified == true
                        ? "確認済みを取り消す"
                        : "確認済みにする",
                    systemImage: contact.verified == true
                        ? "shield.slash" : "checkmark.shield.fill"
                ) {
                    store.setVerified(contact.id, contact.verified != true)
                }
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
            Button("通報", systemImage: "flag", role: .destructive) {
                showReport = true
            }
            Divider()
            Button("トークを削除", systemImage: "trash", role: .destructive) {
                confirmClearChat = true
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(RM.primary)
                .frame(width: 32, height: 34)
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
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(isBlocked ? RM.onSurfaceVariant : RM.primary)
                        .frame(width: 34, height: 34)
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
                .onChange(of: draft) { _, text in
                    store.sendTyping(!text.isEmpty, to: contact.id)
                }
                .padding(.leading, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 38)
                .disabled(isBlocked)

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(
                            canSend
                                ? RM.primary
                                : RM.onSurfaceVariant.opacity(0.45)
                        )
                        .padding(.trailing, 6)
                        .padding(.bottom, 5)
                }
                .disabled(!canSend)
                .accessibilityLabel("送信")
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
            .frame(maxWidth: 300, alignment: message.mine ? .trailing : .leading)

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

    /// Bubble text width: 300 pt cap minus the 12 pt horizontal padding.
    private static let bubbleTextWidth: CGFloat = 276

    /// Width of " HH:mm ✓✓" rendered at the stamp size. CoreText uses it to
    /// re-break the final line so the stamp never lands on an empty line.
    private var stampInlineWidth: CGFloat {
        let mark = message.mine ? " ✓✓" : ""
        return StampFitter.textWidth(
            " " + ChatTime.label(message.ts) + mark,
            font: .systemFont(ofSize: 10)
        )
    }

    private var fittedBody: String {
        StampFitter.fitted(
            message.body,
            font: .preferredFont(forTextStyle: .body),
            maxWidth: Self.bubbleTextWidth,
            stampWidth: stampInlineWidth
        )
    }

    private var inlineStamp: Text {
        var stamp = Text(" ")
            + Text(ChatTime.label(message.ts))
                .font(.system(size: 10))
                .foregroundStyle(stampColor)
        if message.mine {
            stamp = stamp + Text(" ") + deliveryMark
        }
        return stamp
    }

    /// Signal does not distinguish delivered from read inside the bubble:
    /// one check once the server accepted it, two once the device acked.
    private var deliveryGlyph: String {
        switch message.delivery {
        case .sent:
            // Signal keeps a clock on the bubble until the server accepts it.
            return message.relayAcceptedAt == nil ? "" : "✓"
        case .delivered, .received, .read: return "✓✓"
        }
    }

    /// Clock glyph (pending), one check (accepted), two checks (delivered).
    private var deliveryMark: Text {
        if message.delivery == .sent, message.relayAcceptedAt == nil {
            return Text(Image(systemName: "clock"))
                .font(.system(size: 9))
                .foregroundStyle(stampColor)
        }
        return Text(deliveryGlyph)
            .font(.system(size: 10))
            .foregroundStyle(stampColor)
    }

    private var stampColor: Color {
        message.mine ? RM.bubbleMeText.opacity(0.72) : RM.onSurfaceVariant
    }

    /// Stamp for non-text bubbles. It is drawn over the bubble's bottom
    /// strip, so it never widens the bubble (a Spacer-based row would force
    /// every image/card to the full 300 pt width).
    private var insideFooter: some View {
        HStack(spacing: 3) {
            Text(ChatTime.label(message.ts))
                .font(.system(size: 10))
                .foregroundStyle(stampColor)
            if message.mine { deliveryMark }
        }
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let replyPreview {
                replyQuote(replyPreview)
            }
            content
        }
        .padding(bubblePadding)
        .padding(.bottom, message.kind == .text ? 0 : 13)
        .background(
            BubbleStyle.color(mine: message.mine),
            in: BubbleStyle.shape(mine: message.mine)
        )
        .overlay(alignment: .bottomTrailing) {
            if message.kind != .text {
                insideFooter
                    .padding(.trailing, 12)
                    .padding(.bottom, 7)
            }
        }
    }

    private var bubblePadding: EdgeInsets {
        message.kind == .image
            ? EdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
            : EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
    }

    private var textColor: Color {
        message.mine ? RM.bubbleMeText : RM.bubbleThemText
    }

    private var subColor: Color {
        message.mine ? RM.bubbleMeText.opacity(0.8) : RM.onSurfaceVariant
    }

    private func replyQuote(_ text: String) -> some View {
        HStack(spacing: 6) {
            Rectangle()
                .fill(message.mine ? Color.white : RM.primary)
                .frame(width: 2)
            Text(text)
                .font(.system(size: 11))
                .lineLimit(1)
                .foregroundStyle(
                    message.mine ? Color.white.opacity(0.85) : RM.onSurfaceVariant
                )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (message.mine ? Color.white : RM.primary).opacity(0.14),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    @ViewBuilder
    private var content: some View {
        switch message.kind {
        case .text:
            (Text(fittedBody).font(.body).foregroundStyle(textColor) + inlineStamp)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        case .image:
            if let name = message.mediaName {
                MediaImageView(name: name) { name in
                    onOpenImage(name)
                }
            } else {
                Label("画像", systemImage: "photo")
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
            ? "\(size)・受信待ち"
            : "\(size)・タップで共有"
    }

}

/// Online / last-seen presentation shared by the chat header and talk rows.
enum PresenceUI {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "rm.presence") as? Bool ?? true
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
    static let presets = [0, 3600, 86_400, 604_800, 2_592_000]
    static let minSeconds = 60
    static let maxSeconds = 31_536_000  // 365 days

    static func label(_ seconds: Int) -> String {
        guard seconds > 0 else { return "オフ" }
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
                        Text("オフ").tag(0)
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
                    ContentUnavailableView(
                        "トーク内を検索",
                        systemImage: "magnifyingglass",
                        description: Text("\(peerName)とのメッセージから探します。")
                    )
                } else if results.isEmpty {
                    ContentUnavailableView.search(text: query)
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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 22) {
            HStack(spacing: 28) {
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
