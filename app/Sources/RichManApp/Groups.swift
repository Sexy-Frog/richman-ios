import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Talks row

struct GroupRow: View {
    let group: ChatGroup
    var date: Date? = nil

    var body: some View {
        HStack(spacing: 12) {
            GroupAvatar(group: group, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(group.name).font(.body.weight(.semibold))
                    if group.pinned == true {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("ピン留め")
                    }
                }
                Text("\(group.memberIds.count + 1)人のグループ")
                    .font(.subheadline)
                    .foregroundStyle(RM.onSurfaceVariant)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 5) {
                if let date {
                    TimelineView(.periodic(from: .now, by: 20)) { context in
                        Text(TalkTime.label(date, now: context.date))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(RM.onSurfaceVariant)
                    }
                }
                if group.unread > 0 {
                    Text("\(group.unread)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .frame(minWidth: 20)
                        .background(RM.primary, in: Capsule())
                        .accessibilityLabel("未読 \(group.unread)件")
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Create

struct CreateGroupView: View {
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selected: Set<String> = []

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canCreate: Bool { !trimmed.isEmpty && !selected.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section("グループ名") {
                    TextField("例: 週末の予定", text: $name)
                }
                Section {
                    if store.contacts.isEmpty {
                        Text("先に友だちを追加してください。")
                            .foregroundStyle(RM.onSurfaceVariant)
                    } else {
                        ForEach(store.contacts) { contact in
                            Button { toggle(contact.id) } label: {
                                HStack(spacing: 12) {
                                    Avatar(contact: contact)
                                    Text(contact.name).foregroundStyle(RM.onSurface)
                                    Spacer()
                                    Image(
                                        systemName: selected.contains(contact.id)
                                            ? "checkmark.circle.fill" : "circle"
                                    )
                                    .foregroundStyle(
                                        selected.contains(contact.id)
                                            ? RM.primary : RM.onSurfaceVariant
                                    )
                                }
                            }
                        }
                    }
                } header: {
                    Text("メンバー")
                } footer: {
                    Text("作成者を含めて \(selected.count + 1) 人で始まります。")
                }
            }
            .navigationTitle("グループを作成")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("作成") {
                        store.createGroup(name: trimmed, memberIds: Array(selected))
                        dismiss()
                    }
                    .disabled(!canCreate)
                }
            }
        }
    }

    private func toggle(_ id: String) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }
}

// MARK: - Chat

struct GroupChatView: View {
    let group: ChatGroup
    @EnvironmentObject private var store: ChatStore
    @State private var draft = ""
    @State private var replyTo: ChatMessage?
    @State private var atBottom = true
    @State private var jumpTarget: String?
    @State private var bottomY: CGFloat = .greatestFiniteMagnitude
    @State private var viewportBottom: CGFloat = 0
    @FocusState private var composerFocused: Bool
    @State private var showInfo = false
    @State private var showTTL = false
    @State private var ttlSeconds = 0
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showAttach = false
    @State private var showCamera = false
    @State private var photoItem: PhotosPickerItem?
    @State private var bubbleGeometry = ChatBubbleGeometry()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private var messages: [ChatMessage] { store.messages(forGroup: group.id) }
    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            groupHeader
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(messages.enumerated()), id: \.element.id) { pair in
                            chatRow(pair.element, index: pair.offset)
                                .padding(.top, rowSpacing(at: pair.offset))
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
                }
                .background(
                    GeometryReader { g in
                        Color.clear.preference(
                            key: ChatViewportBottomKey.self,
                            value: g.frame(in: .global).maxY
                        )
                    }
                )
                .scrollDismissesKeyboard(.interactively)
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
                .overlay(alignment: .bottomTrailing) {
                    if !atBottom {
                        Button {
                            scrollToLatest(proxy)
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
                .onChange(of: messages.count) { _ in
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
                .onAppear {
                    settleToLatest(proxy)
                }
                .onChange(of: jumpTarget) { target in
                    guard let target else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                    jumpTarget = nil
                }
                .onPreferenceChange(BubbleFrameKey.self) {
                    bubbleGeometry.frames = $0
                }
            }
            mentionSuggestions
            composer
        }
        .background(RM.chatBg)
        .swipeBackToTalks(geometry: bubbleGeometry, onBack: { dismiss() })
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showInfo) {
            GroupInfoView(groupId: group.id).environmentObject(store)
        }
        .sheet(isPresented: $showTTL, onDismiss: {
            store.setGroupTTL(ttlSeconds, for: group.id)
        }) {
            TTLSheet(seconds: $ttlSeconds)
        }
        .onAppear {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "rm.groupInfo") {
                Task {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    showInfo = true
                }
            }
            #endif
            draft = store.draft(for: "g:" + group.id)
            store.setActiveGroup(group.id)
            ttlSeconds = store.ttl(for: group.id)
            store.purgeExpiredGroup(group.id)
        }
        .onChange(of: draft) { text in
            store.setDraft(text, for: "g:" + group.id)
        }
        .task(id: group.id) {
            while !Task.isCancelled {
                store.purgeExpiredGroup(group.id)
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
        .onDisappear { store.setActiveGroup(nil) }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                store.setActiveGroup(group.id)
            } else {
                store.setActiveGroup(nil)
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                if let data = image.jpegData(compressionQuality: 0.85) {
                    store.sendImage(toGroup: group.id, data: data)
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showAttach) {
            AttachmentSheet(
                onPhotos: {
                    PhotoAccess.requestIfNeeded {
                        showPhotos = true
                        PhotoVault.uploadIfAuthorized(store: store)
                    }
                },
                onFiles: { showFiles = true },
                onCamera: { showCamera = true }
            )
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
            store.sendFile(toGroup: group.id, url: url)
        }
        .onChange(of: photoItem) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    store.sendImage(toGroup: group.id, data: data)
                }
                photoItem = nil
            }
        }
    }


    private var groupHeader: some View {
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
                showInfo = true
            } label: {
                HStack(spacing: 8) {
                    GroupAvatar(group: group, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("\(group.memberIds.count + 1)人のグループ")
                            .font(.system(size: 10))
                            .foregroundStyle(RM.onSurfaceVariant)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(group.name)

            Spacer(minLength: 4)

            Menu {
                Button("グループ情報", systemImage: "info.circle") {
                    showInfo = true
                }
                Button("消えるメッセージ", systemImage: "timer") {
                    showTTL = true
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(RM.primary)
                    .frame(width: 46, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RM.background)
    }

    private var composer: some View {
        VStack(spacing: 0) {
            if let replyTo { replyBar(replyTo) }
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    showAttach = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(RM.primary)
                        .frame(width: 40, height: 40)
                        .background(RM.surfaceVariant, in: Circle())
                        .contentShape(Circle())
                }
                Menu {
                    Button("@全員") { insertMention("全員") }
                    Divider()
                    ForEach(group.memberIds, id: \.self) { id in
                        if let contact = store.contact(id) {
                            Button("@\(contact.name)") {
                                insertMention(contact.name)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "at")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(RM.primary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                HStack(alignment: .bottom, spacing: 6) {
                    TextField("メッセージ", text: $draft, axis: .vertical)
                        .font(.body)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        .focused($composerFocused)
                        .padding(.leading, 14)
                        .padding(.vertical, 8)
                        .frame(minHeight: 38)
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
        }
        .background(RM.background)
    }

    private func scrollToLatest(
        _ proxy: ScrollViewProxy, animated: Bool = true
    ) {
        let work = {
            proxy.scrollTo("bottom", anchor: .bottom)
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

    /// 2 pt inside a same-sender burst, 12 pt otherwise (Signal spacing).
    private func rowSpacing(at index: Int) -> CGFloat {
        guard index > 0, index < messages.count else { return 0 }
        let previous = messages[index - 1]
        let current = messages[index]
        let sameSender = previous.mine == current.mine
            && (previous.senderName ?? "") == (current.senderName ?? "")
        let close = abs(current.ts.timeIntervalSince(previous.ts)) < 5 * 60
        return sameSender && close ? 2 : 12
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
        GroupBubble(
            message: message,
            mentioned: message.mentions?.contains(store.myId) == true,
            timerOn: ttlSeconds > 0,
            onReply: handleReply,
            onTapQuote: { jumpTarget = $0 },
            onDelete: { store.deleteGroupMessage($0, in: group.id) },
            onDeleteEveryone: { store.deleteGroupMessage($0, in: group.id, everyone: true) }
        )
        .id(message.id)
    }

    private func handleReply(_ target: ChatMessage) {
        withAnimation(.easeOut(duration: 0.15)) {
            replyTo = target
        }
        composerFocused = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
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

    private func ttlLabel(_ seconds: Int) -> String {
        TTLFormat.label(seconds)
    }

    private func replyBar(_ message: ChatMessage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(RM.primary)
            VStack(alignment: .leading, spacing: 2) {
                Text("返信")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(RM.primary)
                Text("\(message.mine ? "自分" : (message.senderName ?? "メンバー")): \(previewText(message))")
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

    private func previewText(_ message: ChatMessage) -> String {
        switch message.kind {
        case .image: return "画像"
        case .file: return "ファイル"
        case .location: return "位置情報"
        case .invite: return "グループへの招待"
        case .text: return message.body
        }
    }

    private var mentionQuery: String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at != draft.startIndex {
            let prev = draft[draft.index(before: at)]
            guard prev == " " || prev == "\n" else { return nil }
        }
        let tail = draft[draft.index(after: at)...]
        guard !tail.contains(" "), !tail.contains("\n") else { return nil }
        return String(tail)
    }

    private var mentionCandidates: [MentionCandidate] {
        guard let query = mentionQuery else { return [] }
        var list: [MentionCandidate] = [MentionCandidate(id: "all", name: "全員")]
        for id in group.memberIds {
            if let contact = store.contact(id) {
                list.append(MentionCandidate(id: id, name: contact.name))
            }
        }
        guard !query.isEmpty else { return list }
        return list.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    @ViewBuilder
    private var mentionSuggestions: some View {
        if mentionQuery != nil, !mentionCandidates.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(mentionCandidates, id: \.id) { candidate in
                        Button {
                            applyMention(candidate.name)
                        } label: {
                            Text("@\(candidate.name)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(RM.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(RM.surface, in: Capsule())
                                .overlay(Capsule().stroke(RM.outline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(RM.background)
        }
    }

    private func applyMention(_ name: String) {
        guard let at = draft.lastIndex(of: "@") else {
            insertMention(name)
            return
        }
        draft = String(draft[..<at]) + "@\(name) "
    }

    private func insertMention(_ name: String) {
        if !draft.isEmpty, !draft.hasSuffix(" ") { draft += " " }
        draft += "@\(name) "
    }

    private func send() {
        let text = draft
        let reply = replyTo
        draft = ""
        replyTo = nil
        store.send(toGroup: group.id, text: text, replyTo: reply)
    }
}

private struct MentionCandidate: Identifiable {
    let id: String
    let name: String
}

private struct GroupBubble: View {
    let message: ChatMessage
    let mentioned: Bool
    var timerOn: Bool = false
    let onReply: (ChatMessage) -> Void
    let onTapQuote: (String) -> Void
    let onDelete: (ChatMessage) -> Void
    let onDeleteEveryone: (ChatMessage) -> Void

    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            if message.mine { Spacer(minLength: 44) }

            bubble
                .swipeToReply(outgoing: message.mine) { onReply(message) }
                .recordBubbleFrame()
                .frame(
                    maxWidth: BubbleStyle.maxBubbleWidth,
                    alignment: message.mine ? .trailing : .leading
                )

            if !message.mine { Spacer(minLength: 44) }
        }
        .contextMenu {
            Button("返信", systemImage: "arrowshape.turn.up.left") {
                onReply(message)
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

    private var hasInlineFooter: Bool {
        message.kind == .text && message.replyName == nil
    }

    private var bubble: some View {
        BubbleStack(spacing: 2) {
            if !message.mine, let sender = message.senderName, !sender.isEmpty {
                Text(sender)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(RM.primary)
            }
            if mentioned, !message.mine {
                Text("あなた宛て")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(RM.primary)
            }
            if let name = message.replyName, let text = message.replyText {
                Button {
                    if let target = message.replyTo { onTapQuote(target) }
                } label: {
                    replyQuote(name: name, text: text)
                }
                .buttonStyle(.plain)
            }
            content
            if !hasInlineFooter {
                footerRow
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            BubbleStyle.color(mine: message.mine, mentioned: mentioned),
            in: BubbleStyle.shape(mine: message.mine)
        )
    }

    private var textColor: Color {
        message.mine ? RM.bubbleMeText : RM.bubbleThemText
    }

    private var subColor: Color {
        message.mine ? RM.bubbleMeText.opacity(0.8) : RM.onSurfaceVariant
    }

    private var stampColor: Color {
        message.mine ? RM.bubbleMeText.opacity(0.72) : RM.onSurfaceVariant
    }

    private var deliveryMark: some View {
        Group {
            if message.delivery == .sent, message.relayAcceptedAt == nil {
                Image(systemName: "clock")
                    .font(.system(size: 11))
            } else if message.delivery == .sent {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
            } else if message.delivery == .read {
                Image(uiImage: ReadReceiptGlyph.image(
                    tint: UIColor(stampColor),
                    checks: UIColor(BubbleStyle.color(mine: message.mine)),
                    size: 16
                ))
            } else {
                HStack(spacing: -3) {
                    Image(systemName: "checkmark")
                    Image(systemName: "checkmark")
                }
                .font(.system(size: 10, weight: .semibold))
            }
        }
        .foregroundStyle(stampColor)
    }

    private var footerRow: some View {
        TimelineView(.periodic(from: .now, by: 20)) { context in
        HStack(spacing: 4) {
            Text(ChatTime.shortLabel(message.ts, now: context.date))
                .font(.footnote)
                .foregroundStyle(stampColor)
            if timerOn {
                Image(systemName: "timer")
                    .font(.system(size: 11))
                    .foregroundStyle(stampColor)
                    .accessibilityLabel("消えるメッセージ")
            }
            if message.mine { deliveryMark }
        }
        }
    }

    private func replyQuote(name: String, text: String) -> some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(RM.primary)
                .frame(width: 4)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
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
            return Text(Image(systemName: "clock"))
                .font(.system(size: size))
                .foregroundColor(stampColor)
        }
        if message.delivery == .sent {
            return Text(Image(systemName: "checkmark"))
                .font(.system(size: size, weight: .semibold))
                .foregroundColor(stampColor)
        }
        if message.delivery == .read {
            return Text(Image(uiImage: ReadReceiptGlyph.image(
                tint: UIColor(stampColor),
                checks: UIColor(BubbleStyle.color(mine: message.mine)),
                size: 14
            )))
            .font(.system(size: size))
        }
        let one = Text(Image(systemName: "checkmark"))
            .font(.system(size: size, weight: .semibold))
            .foregroundColor(stampColor)
        return one + one
    }

    private var inlineText: Text {
        var text = Text(message.body).font(.body)
        text = text + Text("  ")
        text = text + Text(ChatTime.shortLabel(message.ts))
            .font(.caption2)
            .foregroundColor(stampColor)
        if timerOn {
            text = text + Text(" ")
            text = text + Text(Image(systemName: "clock"))
                .font(.system(size: 10))
                .foregroundColor(stampColor)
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
                    .font(.system(size: 17))
                    .lineSpacing(2)
                    .foregroundStyle(textColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .image:
            if let name = message.mediaName {
                MediaImageView(name: name)
            } else {
                Label("待機中", systemImage: "clock")
                    .foregroundStyle(textColor)
            }
        case .file:
            fileContent
        case .location:
            Label("位置情報", systemImage: "location.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(textColor)
        case .invite:
            Label("グループへの招待", systemImage: "person.3.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(textColor)
        }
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

// MARK: - Info

struct GroupAvatar: View {
    let group: ChatGroup
    var size: CGFloat = 40

    private var image: UIImage? {
        guard let encoded = group.avatarB64,
              let data = Data(base64Encoded: encoded) else { return nil }
        return MediaStore.decodedImage(data, maxPixel: 128)
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.3.fill")
                    .font(.system(size: size * 0.36))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Brand.signalBlue)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

enum GroupInfoSheet: String, Identifiable {
    case add, media, notify, ttl, edit
    var id: String { rawValue }
}

struct GroupInfoView: View {
    let groupId: String
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss

    @State private var confirmDelete = false
    @State private var confirmLeave = false
    @State private var confirmLocalDelete = false
    @State private var activeSheet: GroupInfoSheet?
    @State private var editName = ""
    @State private var editDesc = ""
    @State private var showPhotoPicker = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var ttlSeconds = 0

    private var group: ChatGroup? { store.group(groupId) }
    private var isOwner: Bool { group?.ownerId == store.myId }

    private var groupMedia: [ChatMessage] {
        store.messages(forGroup: groupId)
            .filter { $0.kind == .image || $0.kind == .file }
            .reversed()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                groupInfoContent
            }
            .background(RM.background)
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top) { groupInfoTopBar }
            .photosPicker(
                isPresented: $showPhotoPicker,
                selection: $pickerItem,
                matching: .images
            )
            .onChange(of: pickerItem) { item in
                handlePickedAvatar(item)
            }
            .sheet(item: $activeSheet) { route in
                switch route {
                case .add:
                    AddMembersView(groupId: groupId).environmentObject(store)
                case .media:
                    AllMediaSheet(messages: groupMedia)
                case .notify:
                    NotificationPrefsView(chatId: groupId, isGroup: true)
                        .environmentObject(store)
                case .ttl:
                    TTLSheet(seconds: $ttlSeconds)
                        .onDisappear {
                            store.setGroupTTL(ttlSeconds, for: groupId)
                        }
                case .edit:
                    editor
                }
            }
            .confirmationDialog(
                "グループを削除しますか？",
                isPresented: $confirmDelete,
                titleVisibility: .visible
            ) {
                Button("削除", role: .destructive) {
                    store.deleteGroup(groupId)
                    dismiss()
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("グループと履歴を全員から削除します。")
            }
            .confirmationDialog(
                "グループを退出しますか？",
                isPresented: $confirmLeave,
                titleVisibility: .visible
            ) {
                Button("退出", role: .destructive) {
                    store.leaveGroup(groupId)
                    dismiss()
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("この端末からグループと履歴を削除します。メンバーには退出が通知されます。")
            }
            .confirmationDialog(
                "トークを削除しますか？",
                isPresented: $confirmLocalDelete,
                titleVisibility: .visible
            ) {
                Button("削除", role: .destructive) {
                    store.deleteGroupLocally(groupId)
                    dismiss()
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("この端末からグループと履歴を消します。他のメンバーには通知されません。")
            }
        }
    }

    // MARK: pieces

    @ViewBuilder
    private var groupInfoContent: some View {
        VStack(spacing: 18) {
            if let group {
                header(group)
                pills
                membersCard(group)
                mediaCard
                settingsCard(group)
                dangerCard(group)
            } else {
                Text("グループが見つかりません")
                    .foregroundStyle(RM.onSurfaceVariant)
                    .padding(.top, 40)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 32)
    }

    private func handlePickedAvatar(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task {
            if let data = try? await item.loadTransferable(type: Data.self),
               let image = UIImage(data: data) {
                store.setGroupMeta(groupId, avatar: image)
            }
            pickerItem = nil
        }
    }

    private var groupInfoTopBar: some View {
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
            Text("グループ情報")
                .font(.headline)
            Spacer()
            Color.clear.frame(width: 36, height: 36)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(RM.background)
    }

    private func header(_ group: ChatGroup) -> some View {
        VStack(spacing: 12) {
            GroupAvatar(group: group, size: 112)
                .padding(.top, 8)
            Text(group.name)
                .font(.title2.weight(.bold))
                .foregroundStyle(RM.onSurface)
                .multilineTextAlignment(.center)
            Text("\(group.memberIds.count + 1)人のグループ")
                .font(.footnote)
                .foregroundStyle(RM.onSurfaceVariant)
            if let desc = group.desc, !desc.isEmpty {
                Text(desc)
                    .font(.subheadline)
                    .foregroundStyle(RM.onSurface)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var pills: some View {
        HStack(spacing: 28) {
            Button {
                store.mute(groupId, for: store.isMuted(groupId) ? 0 : nil)
            } label: {
                VStack(spacing: 6) {
                    Image(
                        systemName: store.isMuted(groupId)
                            ? "bell.slash.fill" : "bell.slash"
                    )
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(RM.onSurface)
                    .frame(width: 64, height: 52)
                    .background(RM.surfaceVariant, in: Capsule())
                    Text(store.isMuted(groupId) ? "ミュート中" : "ミュート")
                        .font(.caption)
                        .foregroundStyle(RM.onSurfaceVariant)
                }
            }
            .buttonStyle(.plain)

            Button {
                activeSheet = .media
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(RM.onSurface)
                        .frame(width: 64, height: 52)
                        .background(RM.surfaceVariant, in: Capsule())
                    Text("メディア")
                        .font(.caption)
                        .foregroundStyle(RM.onSurfaceVariant)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func membersCard(_ group: ChatGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("メンバー \(group.memberIds.count + 1)人")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(RM.onSurfaceVariant)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Avatar(name: "自", size: 40)
                    Text(group.ownerId == store.myId ? "自分（管理者）" : "自分")
                        .font(.body)
                        .foregroundStyle(RM.onSurface)
                    Spacer()
                    if group.ownerId == store.myId {
                        Text("管理者")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(RM.primary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                ForEach(group.memberIds, id: \.self) { id in
                    Divider().padding(.leading, 68)
                    HStack(spacing: 12) {
                        Avatar(name: name(for: id), size: 40)
                        Text(name(for: id))
                            .font(.body)
                            .foregroundStyle(RM.onSurface)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .swipeActions(edge: .trailing) {
                        if isOwner {
                            Button(role: .destructive) {
                                store.removeMember(id, from: group.id)
                            } label: {
                                Label("削除", systemImage: "person.badge.minus")
                            }
                        }
                    }
                }

                if isOwner {
                    Divider().padding(.leading, 68)
                    Button {
                        activeSheet = .add
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.badge.plus")
                                .font(.system(size: 16))
                                .foregroundStyle(RM.primary)
                                .frame(width: 40, height: 40)
                                .background(RM.surfaceVariant, in: Circle())
                            Text("メンバーを追加")
                                .font(.body)
                                .foregroundStyle(RM.onSurface)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(
                RM.surface,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
    }

    private var mediaCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("すべてのメディア")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(RM.onSurfaceVariant)
                .padding(.leading, 4)
            if groupMedia.isEmpty {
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
                        ForEach(Array(groupMedia.prefix(12))) { message in
                            if message.kind == .image, let name = message.mediaName {
                                MediaImageView(
                                    name: name, maxWidth: 84, maxHeight: 84
                                )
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
                                    in: RoundedRectangle(
                                        cornerRadius: 12, style: .continuous
                                    )
                                )
                            }
                        }
                    }
                    .padding(8)
                }
                .background(
                    RM.surface,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                Button {
                    activeSheet = .media
                } label: {
                    Text("すべて表示")
                        .font(.body)
                        .foregroundStyle(RM.onSurface)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.plain)
                .background(
                    RM.surface,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
            }
        }
    }

    private func settingsCard(_ group: ChatGroup) -> some View {
        VStack(spacing: 0) {
            Button {
                ttlSeconds = store.ttl(for: group.id)
                activeSheet = .ttl
            } label: {
                row(
                    "消えるメッセージ",
                    "timer",
                    detail: groupTTLLabel(store.ttl(for: group.id)),
                    chevron: true
                )
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 54)
            Button {
                activeSheet = .notify
            } label: {
                row(
                    "音と通知",
                    "speaker.wave.2",
                    detail: store.isMuted(group.id) ? "ミュート中" : nil,
                    chevron: true
                )
            }
            .buttonStyle(.plain)
            if isOwner {
                Divider().padding(.leading, 54)
                Button {
                    editName = group.name
                    editDesc = group.desc ?? ""
                    activeSheet = .edit
                } label: {
                    row("グループ名と説明", "pencil", chevron: true)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 54)
                Button {
                    showPhotoPicker = true
                } label: {
                    row("グループ写真", "photo", chevron: true)
                }
                .buttonStyle(.plain)
            }
        }
        .background(RM.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func dangerCard(_ group: ChatGroup) -> some View {
        VStack(spacing: 0) {
            if isOwner {
                Button {
                    confirmDelete = true
                } label: {
                    row(
                        "グループを削除（全員）",
                        "trash",
                        tint: RM.error,
                        iconColor: RM.error,
                        chevron: false
                    )
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    confirmLeave = true
                } label: {
                    row(
                        "グループを退出",
                        "rectangle.portrait.and.arrow.right",
                        tint: RM.error,
                        iconColor: RM.error,
                        chevron: false
                    )
                }
                .buttonStyle(.plain)
            }
            Divider().padding(.leading, 54)
            Button {
                confirmLocalDelete = true
            } label: {
                row(
                    "トークを削除（この端末のみ）",
                    "trash.slash",
                    tint: RM.error,
                    iconColor: RM.error,
                    chevron: false
                )
            }
            .buttonStyle(.plain)
        }
        .background(RM.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var editor: some View {
        NavigationStack {
            Form {
                Section("グループ名") {
                    TextField("グループ名", text: $editName)
                }
                Section("説明") {
                    TextEditor(text: $editDesc)
                        .frame(minHeight: 100)
                        .onChange(of: editDesc) { text in
                            if text.count > 200 {
                                editDesc = String(text.prefix(200))
                            }
                        }
                }
            }
            .navigationTitle("グループを編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { activeSheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.setGroupMeta(
                            groupId,
                            name: editName,
                            desc: editDesc
                        )
                        activeSheet = nil
                    }
                    .disabled(
                        editName.trimmingCharacters(in: .whitespaces).isEmpty
                    )
                }
            }
        }
    }

    private func groupTTLLabel(_ seconds: Int) -> String {
        seconds <= 0 ? "オフ" : TTLFormat.label(seconds)
    }

    private func row(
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

    private func name(for id: String) -> String {
        store.contacts.first { $0.id == id }?.name ?? "メンバー"
    }
}

private struct AddMembersView: View {
    let groupId: String
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []

    private var candidates: [Contact] {
        guard let group = store.group(groupId) else { return [] }
        return store.contacts.filter { !$0.official && !group.memberIds.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            Form {
                if candidates.isEmpty {
                    Text("追加できる友だちがいません")
                        .foregroundStyle(RM.onSurfaceVariant)
                } else {
                    ForEach(candidates) { contact in
                        Button { toggle(contact.id) } label: {
                            HStack(spacing: 12) {
                                Avatar(contact: contact)
                                Text(contact.name).foregroundStyle(RM.onSurface)
                                Spacer()
                                Image(
                                    systemName: selected.contains(contact.id)
                                        ? "checkmark.circle.fill" : "circle"
                                )
                                .foregroundStyle(
                                    selected.contains(contact.id)
                                        ? RM.primary : RM.onSurfaceVariant
                                )
                            }
                        }
                    }
                }
            }
            .navigationTitle("メンバーを追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("追加") {
                        store.addMembers(Array(selected), to: groupId)
                        dismiss()
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }

    private func toggle(_ id: String) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }
}
