import SwiftUI
import UIKit
import RichManCore

// MARK: トーク

struct TalksView: View {
    @EnvironmentObject private var store: ChatStore
    @State private var path = NavigationPath()
    @State private var showCreateGroup = false
    @State private var peek: Contact?
    @State private var query = ""
    @State private var showNewMessage = false

    private var visibleGroups: [ChatGroup] {
        store.groups.filter { !store.isHidden($0.id) }
    }

    private var visibleContacts: [Contact] {
        store.contacts.filter { !store.isHidden($0.id) }
    }

    private var sortedTalks: [TalkItem] {
        var items: [TalkItem] = []
        for group in visibleGroups {
            items.append(
                TalkItem(
                    id: "g:" + group.id,
                    date: store.messages(forGroup: group.id).last?.ts ?? .distantPast,
                    pinned: group.pinned ?? false,
                    kind: .group(group)
                )
            )
        }
        for contact in visibleContacts {
            items.append(
                TalkItem(
                    id: "c:" + contact.id,
                    date: store.messages(for: contact.id).last?.ts ?? .distantPast,
                    pinned: contact.pinned ?? false,
                    kind: .contact(contact)
                )
            )
        }
        let sorted = items.sorted {
            if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
            return $0.date > $1.date
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return sorted }
        return sorted.filter { item in
            switch item.kind {
            case .contact(let contact):
                return contact.name.localizedCaseInsensitiveContains(needle)
                    || contact.lastMessage.localizedCaseInsensitiveContains(needle)
            case .group(let group):
                return group.name.localizedCaseInsensitiveContains(needle)
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if visibleContacts.isEmpty && visibleGroups.isEmpty
                    && store.pendingGroupInvites.isEmpty {
                    EmptyState(
                        icon: "bubble.left.and.bubble.right",
                        title: "まだトークがありません",
                        message: "「友だち」から相手を追加すると、ここにトークが表示されます。"
                    )
                } else {
                    List {
                        if let warning = store.connectionWarning {
                            Section {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "wifi.exclamationmark")
                                        .foregroundStyle(.orange)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(warning)
                                            .font(.caption)
                                        Button("再試行") {
                                            Task { await store.pollOnce() }
                                        }
                                        .font(.caption.weight(.semibold))
                                    }
                                }
                            }
                        }
                        if !store.pendingGroupInvites.isEmpty {
                            Section("グループへの招待") {
                                ForEach(store.pendingGroupInvites) { invite in
                                    inviteRow(invite)
                                }
                            }
                        }
                        if !sortedTalks.isEmpty {
                            Section {
                                ForEach(sortedTalks) { item in
                                    talkRow(item)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .navigationDestination(for: Contact.self) { ChatView(contact: $0) }
                    .navigationDestination(for: ChatGroup.self) { GroupChatView(group: $0) }
                }
            }
            .navigationTitle("トーク")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "トークを検索")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showNewMessage = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新規メッセージ")
                }
            }
            .sheet(isPresented: $showNewMessage) {
                NewMessageSheet(
                    onPick: { contact in
                        showNewMessage = false
                        path.append(contact)
                    },
                    onNewGroup: {
                        showNewMessage = false
                        showCreateGroup = true
                    }
                )
                .environmentObject(store)
            }
            .sheet(isPresented: $showCreateGroup) {
                CreateGroupView().environmentObject(store)
            }
            .onAppear {
                store.purgeAllExpired()
                #if DEBUG
                if peek == nil,
                   let id = UserDefaults.standard.string(forKey: "rm.peek"),
                   let contact = store.contact(id) {
                    peek = contact
                }
                #endif
            }
        }
        .overlay {
            if let contact = peek {
                ChatPeekPopup(
                    contact: contact,
                    onOpen: {
                        peek = nil
                        path.append(contact)
                    },
                    onClose: { peek = nil }
                )
            }
        }
    }

    @ViewBuilder
    private func talkRow(_ item: TalkItem) -> some View {
        switch item.kind {
        case .group(let group):
            GroupRow(
                group: group,
                date: store.messages(forGroup: group.id).last?.ts
            )
                .contentShape(Rectangle())
                .onTapGesture { path.append(group) }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button {
                        store.togglePinned(groupId: group.id)
                    } label: {
                        Label(
                            group.pinned == true ? "ピン解除" : "ピン留め",
                            systemImage: group.pinned == true
                                ? "pin.slash" : "pin"
                        )
                    }
                    .tint(.orange)
                    Button {
                        store.setHidden(group.id, true)
                    } label: {
                        Label("非表示", systemImage: "eye.slash")
                    }
                    .tint(.gray)

                    Button(role: .destructive) {
                        if group.ownerId == store.myId {
                            store.deleteGroup(group.id)
                        } else {
                            store.leaveGroup(group.id)
                        }
                    } label: {
                        Label("削除", systemImage: "trash")
                    }
                }
        case .contact(let contact):
            ContactRow(
                contact: contact,
                typing: store.isTyping(contact.id),
                draft: store.draft(for: contact.id),
                muted: store.isMuted(contact.id),
                date: store.messages(for: contact.id).last?.ts,
                outgoing: store.lastOutgoingMessage(contact.id)
            )
            .contentShape(Rectangle())
            .onTapGesture { path.append(contact) }
            .onLongPressGesture(minimumDuration: 0.45) {
                peek = contact
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !contact.official {
                    Button {
                        store.togglePinned(contact.id)
                    } label: {
                        Label(
                            contact.pinned == true ? "ピン解除" : "ピン留め",
                            systemImage: contact.pinned == true
                                ? "pin.slash" : "pin"
                        )
                    }
                    .tint(.orange)
                    Button {
                        store.setHidden(contact.id, true)
                    } label: {
                        Label("非表示", systemImage: "eye.slash")
                    }
                    .tint(.gray)

                    Button(role: .destructive) {
                        store.clearChat(contact.id)
                        store.setHidden(contact.id, true)
                    } label: {
                        Label("削除", systemImage: "trash")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func inviteRow(_ invite: PendingGroupInvite) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "person.3.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(RM.primary, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(invite.message.inviteName ?? "グループ")
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Text("\(store.contact(invite.peerId)?.name ?? "友だち") からの招待")
                        .font(.caption)
                        .foregroundStyle(RM.onSurfaceVariant)
                }
                Spacer()
            }
            HStack(spacing: 10) {
                Button("参加") {
                    if let group = store.acceptGroupInvite(
                        invite.message, in: invite.peerId
                    ) {
                        path.append(group)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(RM.primary)
                .controlSize(.small)

                Button("拒否") {
                    store.declineGroupInvite(
                        invite.message, in: invite.peerId
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct TalkItem: Identifiable {
    enum Kind {
        case group(ChatGroup)
        case contact(Contact)
    }

    let id: String
    let date: Date
    let pinned: Bool
    let kind: Kind
}

/// LINE-style long-press popup for a talk: recent messages plus quick actions.
/// Rendered in place (never presented as a bottom sheet).
private struct ChatPeekPopup: View {
    let contact: Contact
    var onOpen: () -> Void
    var onClose: () -> Void
    @EnvironmentObject private var store: ChatStore

    private var recent: [ChatMessage] {
        Array(
            store.messages(for: contact.id)
                .filter { $0.system != true }
                .suffix(6)
        )
    }
    private var muted: Bool { store.isMuted(contact.id) }
    @State private var showMuteOptions = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                header
                if !recent.isEmpty {
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(recent) { message in
                                HStack(alignment: .top, spacing: 8) {
                                    if message.mine { Spacer(minLength: 30) }
                                    Text(previewText(message))
                                        .font(.system(size: 13))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .foregroundStyle(RM.onSurface)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .background(
                                            message.mine
                                                ? RM.primary.opacity(0.16)
                                                : RM.surfaceVariant,
                                            in: RoundedRectangle(cornerRadius: 10)
                                        )
                                    if !message.mine { Spacer(minLength: 30) }
                                }
                            }
                        }
                        .padding(12)
                    }
                    .frame(maxHeight: 280)
                }
                Divider()
                actionRow("開く", "bubble.left", tint: RM.primary) { onOpen() }
                actionRow(
                    muted ? "通知をオン" : "通知オフ",
                    muted ? "bell" : "bell.slash"
                ) {
                    if muted {
                        store.mute(contact.id, for: 0)
                    } else {
                        showMuteOptions = true
                    }
                }
                actionRow("既読にする", "envelope.open") {
                    store.markRead(contact.id)
                    onClose()
                }
                if !contact.official {
                    actionRow("非表示", "eye.slash") {
                        store.setHidden(contact.id, true)
                        onClose()
                    }
                    actionRow("削除", "trash", tint: RM.error) {
                        store.clearChat(contact.id)
                        store.setHidden(contact.id, true)
                        onClose()
                    }
                }
            }
            .frame(maxWidth: 352)
            .confirmationDialog(
                "通知をオフにする期間",
                isPresented: $showMuteOptions,
                titleVisibility: .visible
            ) {
                Button("1時間") { mute(3600) }
                Button("8時間") { mute(8 * 3600) }
                Button("1日") { mute(86_400) }
                Button("1週間") { mute(7 * 86_400) }
                Button("常に") { mute(nil) }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("ミュート中もメッセージは届きます。")
            }
            .background(RM.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
            .padding(.horizontal, 18)
            .padding(.vertical, 24)
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Avatar(contact: contact, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.name)
                    .font(.headline)
                    .lineLimit(1)
                if contact.unread > 0 {
                    Text("未読 \(contact.unread)件")
                        .font(.caption2)
                        .foregroundStyle(RM.primary)
                } else {
                    Text("トークのプレビュー")
                        .font(.caption2)
                        .foregroundStyle(RM.onSurfaceVariant)
                }
            }
            Spacer()
            Button { onClose() } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(RM.onSurfaceVariant)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("閉じる")
        }
        .padding(14)
    }

    private func mute(_ interval: TimeInterval?) {
        store.mute(contact.id, for: interval)
        onClose()
    }

    private func actionRow(
        _ title: String,
        _ icon: String,
        tint: Color = RM.onSurface,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .frame(width: 22)
                Text(title)
                    .font(.subheadline)
                Spacer()
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
}

private struct ContactRow: View {
    let contact: Contact
    var typing: Bool = false
    var draft: String = ""
    var muted: Bool = false
    var date: Date? = nil
    var outgoing: ChatMessage? = nil
    @ViewBuilder
    private func statusIcon(_ message: ChatMessage) -> some View {
        if message.delivery == .sent, message.relayAcceptedAt == nil {
            Image(systemName: "clock")
                .font(.system(size: 10))
                .foregroundStyle(RM.onSurfaceVariant)
        } else if message.delivery == .sent {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(RM.onSurfaceVariant)
        } else if message.delivery == .read {
            Image(uiImage: ReadReceiptGlyph.image(
                tint: UIColor(RM.onSurfaceVariant),
                checks: UIColor(RM.background),
                size: 15
            ))
        } else {
            HStack(spacing: -2) {
                Image(systemName: "checkmark")
                Image(systemName: "checkmark")
            }
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(RM.onSurfaceVariant)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            if contact.official {
                Image(systemName: "megaphone.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Brand.signalBlue, in: Circle())
            } else {
                ZStack(alignment: .bottomTrailing) {
                    Avatar(contact: contact, size: 44)
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        if PresenceUI.isOnline(contact, at: context.date) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 10, height: 10)
                                .overlay(
                                    Circle().stroke(RM.background, lineWidth: 2)
                                )
                                .offset(x: 1, y: 1)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(contact.name).font(.headline)
                    if contact.pinned == true {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("ピン留め")
                    }
                    if contact.official {
                        Text("公式")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(RM.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RM.primary.opacity(0.12), in: Capsule())
                    }
                }
                if !draft.isEmpty {
                    HStack(spacing: 4) {
                        Text("下書き:")
                            .fontWeight(.semibold)
                            .foregroundStyle(RM.error)
                        Text(draft)
                            .lineLimit(1)
                    }
                    .font(.subheadline)
                } else if typing {
                    Text("入力中…")
                        .font(.subheadline)
                        .foregroundStyle(RM.primary)
                } else {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        // Signal puts the receipt after the snippet, not
                        // before it, and keeps it on the first line.
                        Text(contact.lastMessage.isEmpty
                             ? PresenceUI.label(contact, at: context.date)
                             : contact.lastMessage)
                            .font(.subheadline)
                            .foregroundStyle(RM.onSurfaceVariant)
                            .lineLimit(1)
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 5) {
                if let date {
                    TimelineView(.periodic(from: .now, by: 20)) { context in
                        Text(TalkTime.label(date, now: context.date))
                            .font(.footnote)
                            .foregroundStyle(RM.onSurfaceVariant)
                    }
                }
                // Signal places the receipt under the timestamp on the right,
                // and hides it while an unread badge occupies the column.
                if let outgoing, contact.unread == 0 {
                    statusIcon(outgoing)
                }
                HStack(spacing: 4) {
                    if muted {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("ミュート中")
                    }
                    if contact.unread > 0 {
                        Text("\(contact.unread)")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .frame(minWidth: 20)
                            .background(
                                muted
                                    ? RM.onSurfaceVariant.opacity(0.55)
                                    : RM.primary,
                                in: Capsule()
                            )
                            .accessibilityLabel("未読 \(contact.unread)件")
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// Signal's list timestamps: time today, 昨日, weekday within a week, else a
/// short date.
enum TalkTime {
    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "H:mm"
        return f
    }()

    private static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "E"
        return f
    }()

    private static let shortDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "M/d/yy"
        return f
    }()

    static func label(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "たった今" }
        if seconds < 3600 { return "\(Int(seconds / 60))分前" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return time.string(from: date) }
        if calendar.isDateInYesterday(date) { return "昨日" }
        let days = calendar.dateComponents([.day], from: date, to: now).day ?? 99
        if days < 7 { return weekday.string(from: date) }
        return shortDate.string(from: date)
    }
}

/// Signal's 新規メッセージ sheet: search, a group shortcut, then every contact.
private struct NewMessageSheet: View {
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    let onPick: (Contact) -> Void
    let onNewGroup: () -> Void

    @State private var query = ""

    private var results: [Contact] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = store.contacts
        guard !needle.isEmpty else { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(needle) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(action: onNewGroup) {
                        Label("新しいグループ", systemImage: "person.2.badge.plus")
                    }
                }
                Section("連絡先") {
                    if results.isEmpty {
                        Text("該当する連絡先がありません")
                            .foregroundStyle(RM.onSurfaceVariant)
                    } else {
                        ForEach(results) { contact in
                            Button {
                                onPick(contact)
                            } label: {
                                HStack(spacing: 12) {
                                    Avatar(contact: contact, size: 36)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(contact.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(RM.onSurface)
                                        if !contact.lastMessage.isEmpty {
                                            Text(contact.lastMessage)
                                                .font(.caption)
                                                .foregroundStyle(RM.onSurfaceVariant)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "名前で検索")
            .navigationTitle("新規メッセージ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
            }
        }
    }
}

// MARK: 友だち

struct FriendsView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var tor: TorSession
    @State private var showAdd = false
    @State private var reportTarget: Contact?
    @State private var path: [Contact] = []
    @State private var query = ""
    @State private var lookup: IDLookup = .idle

    private var friends: [Contact] { store.contacts.filter { !$0.official } }

    /// Signal-style search: local name matches first, and an exact user-ID query
    /// resolves through the relay directory.
    private var matches: [Contact] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return friends.filter {
            $0.name.localizedCaseInsensitiveContains(needle)
                || $0.id.caseInsensitiveCompare(needle) == .orderedSame
        }
    }

    private var normalizedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSelf: Bool {
        if normalizedQuery == store.myId { return true }
        let handle = UsernameRules.normalize(normalizedQuery)
        return !store.username.isEmpty && handle == store.username
    }

    /// A raw identity id is 43 base64url chars; anything shorter that passes the
    /// username rules is treated as "@name".
    private var looksLikeID: Bool {
        let value = normalizedQuery
        guard value.count >= 16 else { return false }
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        )
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private var looksLikeUsername: Bool {
        UsernameRules.validate(normalizedQuery) == nil
    }

    private var canLookup: Bool { looksLikeID || looksLikeUsername }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if normalizedQuery.isEmpty {
                    if friends.isEmpty {
                        EmptyState(
                            icon: "person.2",
                            title: "友だちがいません",
                            message: "右上のQRコードを見せ合うか、上の検索欄に相手のユーザーIDを貼り付けて追加します。"
                        )
                    } else {
                        friendList
                    }
                } else {
                    searchList
                }
            }
            .navigationTitle("友だち")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "名前またはユーザーIDで検索")
            .onSubmit(of: .search) {
                if !matches.isEmpty { return }
                guard canLookup, !isSelf else { return }
                Task { await lookupID() }
            }
            .onChange(of: query) { _ in
                lookup = .idle
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAdd = true
                    } label: {
                        Image(systemName: "qrcode")
                    }
                    .accessibilityLabel("QRコードで追加")
                }
            }
            .onAppear {
                store.prewarmInvite(using: tor.readyTransport)
                #if DEBUG
                if let seeded = UserDefaults.standard.string(
                    forKey: "rm.friendsQuery"
                ), query.isEmpty {
                    query = seeded
                }
                #endif
            }
            .sheet(isPresented: $showAdd) {
                AddFriendView { contact in
                    showAdd = false
                    path.append(contact)
                }
                .environmentObject(store)
                .environmentObject(tor)
            }
            .sheet(item: $reportTarget) {
                ReportSheet(contact: $0).environmentObject(store)
            }
        }
    }

    private var friendList: some View {
        List {
            ForEach(friends) { friend in
                NavigationLink(value: friend) {
                    FriendRow(contact: friend, blocked: store.isBlocked(friend.id))
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        store.removeContact(friend.id)
                    } label: {
                        Label("削除", systemImage: "trash")
                    }
                    Button {
                        store.setBlocked(friend.id, !store.isBlocked(friend.id))
                    } label: {
                        Label(
                            store.isBlocked(friend.id) ? "解除" : "ブロック",
                            systemImage: "hand.raised"
                        )
                    }
                    .tint(.orange)
                    Button {
                        reportTarget = friend
                    } label: {
                        Label("通報", systemImage: "flag")
                    }
                    .tint(.red)
                }
            }
        }
        .listStyle(.plain)
        .navigationDestination(for: Contact.self) { ChatView(contact: $0) }
    }

    private var searchList: some View {
        List {
            if !matches.isEmpty {
                Section("連絡先") {
                    ForEach(matches) { contact in
                        NavigationLink(value: contact) {
                            FriendRow(
                                contact: contact,
                                blocked: store.isBlocked(contact.id)
                            )
                        }
                    }
                }
            }

            Section {
                if isSelf {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("これはあなたのIDです", systemImage: "person.crop.circle")
                            .font(.subheadline.weight(.semibold))
                        Text("自分のIDは検索対象になりません。相手に共有してください。")
                            .font(.caption)
                            .foregroundStyle(RM.onSurfaceVariant)
                        Button {
                            UIPasteboard.general.string = store.myId
                        } label: {
                            Label("IDをコピー", systemImage: "doc.on.doc")
                                .font(.footnote.weight(.semibold))
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    switch lookup {
                    case .idle:
                        Button {
                            Task { await lookupID() }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.badge.plus")
                                    .foregroundStyle(RM.primary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(
                                        looksLikeUsername
                                            ? "「@\(UsernameRules.normalize(normalizedQuery))」を追加"
                                            : "IDで追加"
                                    )
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(RM.onSurface)
                                    Text(shortQuery)
                                        .font(.caption)
                                        .foregroundStyle(RM.onSurfaceVariant)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        .disabled(!canLookup)
                        .opacity(canLookup ? 1 : 0.5)
                    case .searching:
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("IDを検索中…")
                                .font(.subheadline)
                                .foregroundStyle(RM.onSurfaceVariant)
                        }
                    case .found(let contact):
                        Button {
                            path.append(contact)
                        } label: {
                            HStack(spacing: 12) {
                                Avatar(contact: contact, size: 40)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(contact.name)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(RM.onSurface)
                                    Text("トークを開く")
                                        .font(.caption)
                                        .foregroundStyle(RM.primary)
                                }
                            }
                        }
                    case .notFound:
                        VStack(alignment: .leading, spacing: 8) {
                            Label("見つかりませんでした", systemImage: "questionmark.circle")
                                .font(.subheadline.weight(.semibold))
                            Text("IDまたはユーザー名を確認してください。相手がTENKIを起動していないと、一時的に見つからないことがあります。")
                                .font(.caption)
                                .foregroundStyle(RM.onSurfaceVariant)
                            HStack(spacing: 10) {
                                Button("再試行") { Task { await lookupID() } }
                                    .buttonStyle(.borderedProminent)
                                Button("IDをコピー") {
                                    UIPasteboard.general.string = normalizedQuery
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 4)
                    case .failed(let message):
                        VStack(alignment: .leading, spacing: 8) {
                            Label(message, systemImage: "wifi.exclamationmark")
                                .font(.subheadline.weight(.semibold))
                            Button("再試行") { Task { await lookupID() } }
                                .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 4)
                    }
                }
            } header: {
                Text("ユーザーID")
            } footer: {
                if !isSelf {
                    Text("相手の「自分のID」をそのまま貼り付けてください。QRが使えない時に使えます。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationDestination(for: Contact.self) { ChatView(contact: $0) }
    }

    private var shortQuery: String {
        guard normalizedQuery.count > 24 else { return normalizedQuery }
        return String(normalizedQuery.prefix(12)) + "…"
            + String(normalizedQuery.suffix(6))
    }

    private func lookupID() async {
        let id = normalizedQuery
        guard !id.isEmpty, !isSelf else { return }
        lookup = .searching
        // A transient relay hiccup used to surface as "not found"; retry once
        // before telling the user the ID does not exist.
        for attempt in 0..<2 {
            var ready = tor.readyTransport
            if ready == nil { ready = await waitForTransport() }
            if let transport = ready {
                do {
                    let contact = try await store.addFriend(byId: id, using: transport)
                    lookup = .found(contact)
                    return
                } catch DirectoryLookupError.notFound {
                    if attempt == 0 {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        continue
                    }
                    lookup = .notFound
                    return
                } catch InviteError.mismatchedIdentity,
                        InviteError.mismatchedRouting,
                        InviteError.mismatchedMailbox {
                    lookup = .failed(
                        "IDは見つかりましたが、安全に確認できませんでした。相手のアプリの更新を確認してください。"
                    )
                    return
                } catch InviteError.selfAdd {
                    lookup = .failed("これはあなたのIDです。")
                    return
                } catch {
                    if attempt == 0 {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        continue
                    }
                    lookup = .failed(
                        "IDを確認できませんでした。通信状態を確認して再試行してください。"
                    )
                    return
                }
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        lookup = .failed("接続できませんでした。通信状態を確認してください。")
    }

    private func waitForTransport() async -> RelayTransport? {
        for _ in 0..<10 {
            if let transport = tor.readyTransport { return transport }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return nil
    }
}

private enum IDLookup: Equatable {
    case idle
    case searching
    case found(Contact)
    case notFound
    case failed(String)
}

private struct FriendRow: View {
    let contact: Contact
    let blocked: Bool

    var body: some View {
        HStack(spacing: 12) {
            Avatar(contact: contact)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(contact.name).font(.body.weight(.semibold))
                    if blocked {
                        Image(systemName: "hand.raised.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                Text(contact.lastMessage.isEmpty ? "トークを始めましょう" : contact.lastMessage)
                    .font(.subheadline)
                    .foregroundStyle(RM.onSurfaceVariant)
                    .lineLimit(1)
            }
            Spacer()
            if contact.unread > 0 {
                Text("\(contact.unread)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(RM.primary, in: Circle())
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: shared bits

struct EmptyState: View {
    let icon: String
    let title: String
    let message: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 44)).foregroundStyle(RM.onSurfaceVariant)
            Text(title).font(.headline)
            Text(message)
                .font(.subheadline).foregroundStyle(RM.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RM.background)
    }
}

struct FABButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(RM.primary, in: Circle())
                .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .padding(.trailing, 20)
        .padding(.bottom, 16)
    }
}

struct Avatar: View {
    let name: String
    var size: CGFloat = 40
    private let fileName: String?
    @State private var image: UIImage?

    init(name: String, image: UIImage? = nil, size: CGFloat = 40) {
        self.name = name
        self.size = size
        self.fileName = nil
        _image = State(initialValue: image)
    }

    init(contact: Contact, size: CGFloat = 40) {
        self.name = contact.name
        self.fileName = contact.avatarFile
        self.size = size
        _image = State(initialValue: nil)
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Text(String(name.prefix(1)))
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Brand.signalBlue)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(RM.outline, lineWidth: image == nil ? 0 : 1))
        .task(id: fileName) {
            guard let fileName, image == nil else { return }
            image = await MediaStore.thumbnailAsync(
                named: fileName, maxPixel: Int(size * 3)
            )
        }
    }
}
