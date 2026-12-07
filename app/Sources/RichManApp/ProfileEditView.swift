import SwiftUI
import UIKit
import PhotosUI
import RichManCore

/// Signal-style "プロフィール" editor: avatar, display name, bio, the public
/// @username and the QR/link entry.
struct ProfileEditView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var profile: ProfileStore
    @EnvironmentObject private var tor: TorSession
    @Environment(\.dismiss) private var dismiss

    @AppStorage("rm.displayName") private var savedName = ""

    @State private var item: PhotosPickerItem?
    @State private var showName = false
    @State private var nameDraft = ""
    @State private var showBio = false
    @State private var bioDraft = ""
    @State private var showUsername = false
    @State private var usernameDraft = ""
    @State private var showQR = false
    @State private var usernameError: String?
    @State private var savingUsername = false
    @State private var error: String?

    private var handle: String? {
        store.username.isEmpty ? nil : "@" + store.username
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    avatarBlock
                    identityCard
                    caption(
                        "あなたのプロフィールとその更新情報は、メッセージの相手、連絡先、グループに表示されます。"
                    )
                    handleCard
                    caption(
                        "ユーザーIDは、相手があなたを検索して友だちに追加するための公開IDです。初回起動時に自動で割り当てられます。"
                    )
                    caption(
                        "ユーザーIDとQRコードはプロフィールには表示されません。ユーザーIDは信頼できる人とのみ共有してください。"
                    )
                    if let error {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(RM.error)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .background(RM.background)
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(RM.onSurface)
                            .frame(width: 36, height: 36)
                            .background(RM.surfaceVariant, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("戻る")
                    Spacer()
                    Text("プロフィール")
                        .font(.headline)
                    Spacer()
                    Color.clear.frame(width: 36, height: 36)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(RM.background)
            }
            .onChange(of: item) { _, newItem in
                guard let newItem else { return }
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        error = nil
                        profile.setAvatar(image)
                        store.updateAvatar(profile.avatar)
                    } else {
                        error = "写真を読み込めませんでした。"
                    }
                }
            }
            .alert("名前", isPresented: $showName) {
                TextField("表示名", text: $nameDraft)
                Button("保存") { saveName() }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("連絡先に表示される名前です。")
            }
            .sheet(isPresented: $showBio) {
                bioEditor
            }
            .sheet(isPresented: $showUsername) {
                usernameEditor
            }
            .sheet(isPresented: $showQR) {
                AddFriendView()
                    .environmentObject(store)
                    .environmentObject(tor)
            }
        }
    }

    // MARK: pieces

    private var avatarBlock: some View {
        VStack(spacing: 12) {
            Avatar(name: store.displayName, image: profile.avatar, size: 112)
                .padding(.top, 12)
            HStack(spacing: 10) {
                PhotosPicker(selection: $item, matching: .images) {
                    Text("画像を編集")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(RM.onSurface)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(RM.surfaceVariant, in: Capsule())
                }
                if profile.avatar != nil {
                    Button {
                        profile.removeAvatar()
                        store.updateAvatar(nil)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 15))
                            .foregroundStyle(RM.onSurfaceVariant)
                            .frame(width: 36, height: 34)
                            .background(RM.surfaceVariant, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("写真を削除")
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var identityCard: some View {
        VStack(spacing: 0) {
            Button {
                nameDraft = store.displayName
                showName = true
            } label: {
                row("名前", "person", detail: store.displayName, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 56)
            Button {
                bioDraft = store.bio
                showBio = true
            } label: {
                row(
                    "自己紹介",
                    "pencil",
                    detail: store.bio.isEmpty ? nil : store.bio,
                    chevron: true
                )
            }
            .buttonStyle(.plain)
        }
        .background(RM.surface, in: card)
    }

    private var handleCard: some View {
        VStack(spacing: 0) {
            Button {
                usernameDraft = store.username
                usernameError = nil
                showUsername = true
            } label: {
                row(
                    store.username.isEmpty
                        ? "ユーザーIDを設定"
                        : store.username,
                    "at",
                    detail: nil,
                    chevron: true
                )
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, 56)
            Button {
                showQR = true
            } label: {
                row("QR コード", "qrcode", detail: nil, chevron: true)
            }
            .buttonStyle(.plain)
        }
        .background(RM.surface, in: card)
    }

    private var card: RoundedRectangle {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(RM.onSurfaceVariant)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(
        _ title: String,
        _ icon: String,
        detail: String? = nil,
        chevron: Bool
    ) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(RM.onSurfaceVariant)
                .frame(width: 26)
            Text(title)
                .font(.body)
                .foregroundStyle(RM.onSurface)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(RM.onSurfaceVariant)
                    .lineLimit(1)
            }
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
    }

    // MARK: editors

    private var bioEditor: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: $bioDraft)
                    .font(.body)
                    .frame(minHeight: 140)
                    .padding(8)
                    .background(RM.surface, in: card)
                    .onChange(of: bioDraft) { _, text in
                        if text.count > 160 {
                            bioDraft = String(text.prefix(160))
                        }
                    }
                Text("\(bioDraft.count)/160")
                    .font(.caption)
                    .foregroundStyle(RM.onSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Spacer()
            }
            .padding(16)
            .background(RM.background)
            .navigationTitle("自己紹介")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { showBio = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.setBio(bioDraft)
                        showBio = false
                    }
                }
            }
        }
    }

    private var usernameEditor: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Text("@")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(RM.onSurfaceVariant)
                    TextField("username", text: $usernameDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.title3)
                        .onChange(of: usernameDraft) { _, _ in
                            usernameError = nil
                        }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(RM.surface, in: card)

                if let problem = UsernameRules.validate(usernameDraft),
                   !usernameDraft.isEmpty {
                    Text(problem.localizedDescription)
                        .font(.footnote)
                        .foregroundStyle(RM.error)
                } else if let usernameError {
                    Text(usernameError)
                        .font(.footnote)
                        .foregroundStyle(RM.error)
                }

                VStack(alignment: .leading, spacing: 6) {
                    bullet("\(UsernameRules.minLength)〜\(UsernameRules.maxLength)文字")
                    bullet("半角英数字とドット（.）のみ")
                    bullet("ドットは先頭・末尾・連続では使えません")
                    bullet("IDは公開情報です。信頼できる人とのみ共有してください")
                }
                .font(.footnote)
                .foregroundStyle(RM.onSurfaceVariant)

                if !store.username.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(RM.primary)
                        Text("現在のID: @\(store.username)")
                            .font(.footnote)
                            .foregroundStyle(RM.onSurfaceVariant)
                    }
                }
                Spacer()
            }
            .padding(16)
            .background(RM.background)
            .navigationTitle("ユーザーID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { showUsername = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if savingUsername {
                        ProgressView()
                    } else {
                        Button("保存") { Task { await saveUsername() } }
                            .disabled(
                                UsernameRules.validate(usernameDraft) != nil
                                    || UsernameRules.normalize(usernameDraft)
                                        == store.username
                            )
                    }
                }
            }
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("•")
            Text(text)
        }
    }

    // MARK: actions

    private func saveName() {
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            error = "表示名を入力してください。"
            return
        }
        savedName = trimmed
        store.updateDisplayName(trimmed)
        showName = false
    }

    private func saveUsername() async {
        guard UsernameRules.validate(usernameDraft) == nil, !savingUsername else {
            return
        }
        savingUsername = true
        defer { savingUsername = false }
        do {
            try await store.claimUsername(
                usernameDraft, using: tor.readyTransport
            )
            showUsername = false
        } catch let problem as UsernameRules.Problem {
            usernameError = problem.localizedDescription
        } catch RelayError.http(let status, _) where status == 409 {
            usernameError = "このIDは既に使われています。別のIDを選んでください。"
        } catch InviteError.malformed {
            usernameError = "接続できませんでした。通信状態を確認してください。"
        } catch {
            usernameError = "保存できませんでした。時間をおいて再試行してください。"
        }
    }

}
