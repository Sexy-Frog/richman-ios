import SwiftUI
import UIKit
import AVFoundation
import AudioToolbox

/// Per-conversation "音と通知" screen, matching Signal's layout:
/// message sound, mute duration, what still comes through, unread reminder.
struct NotificationPrefsView: View {
    let chatId: String
    var isGroup: Bool = false

    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss

    @AppStorage("rm.soundName") private var globalSound = ""
    @State private var sound: String = ""
    @State private var reminder = false
    @State private var player: AVAudioPlayer?

    private static let sounds: [(String, String)] = [
        ("", "デフォルト"),
        ("ping.wav", "ピン"),
        ("chime.wav", "チャイム"),
        ("drop.wav", "ドロップ"),
        ("none", "なし"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Menu {
                        ForEach(Self.sounds, id: \.0) { item in
                            Button {
                                sound = item.0
                                UserDefaults.standard.set(
                                    item.0, forKey: "rm.soundName.\(chatId)"
                                )
                            } label: {
                                if sound == item.0 {
                                    Label(item.1, systemImage: "checkmark")
                                } else {
                                    Text(item.1)
                                }
                            }
                        }
                    } label: {
                        row(
                            "メッセージ着信音",
                            "speaker.wave.2.fill",
                            detail: soundLabel
                        )
                    }
                    Button("試聴") { preview() }
                        .font(.footnote.weight(.semibold))
                }

                Section {
                    Menu {
                        Button("ミュートなし") { store.mute(chatId, for: 0) }
                        Button("1時間") { store.mute(chatId, for: 3600) }
                        Button("8時間") { store.mute(chatId, for: 8 * 3600) }
                        Button("1日") { store.mute(chatId, for: 86_400) }
                        Button("1週間") { store.mute(chatId, for: 7 * 86_400) }
                        Button("常に") { store.mute(chatId, for: nil) }
                    } label: {
                        row(
                            "ミュート",
                            store.isMuted(chatId) ? "bell.slash.fill" : "bell.slash",
                            detail: muteLabel
                        )
                    }
                    row("ミュート中", "bell", detail: "通話")
                } footer: {
                    Text("ミュート中も通話は鳴ります。")
                }

                Section {
                    Toggle("未読リマインダー", isOn: $reminder)
                        .onChange(of: reminder) { on in
                            UserDefaults.standard.set(
                                on, forKey: "rm.reminder.\(chatId)"
                            )
                        }
                } footer: {
                    Text("ミュート中のトークに未読がある場合、1時間後に通知します。")
                }
            }
            .navigationTitle("音と通知")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .onAppear {
                let perChat = UserDefaults.standard.string(
                    forKey: "rm.soundName.\(chatId)"
                )
                sound = perChat ?? globalSound
                reminder = UserDefaults.standard.object(
                    forKey: "rm.reminder.\(chatId)"
                ) as? Bool ?? false
            }
        }
    }

    private var soundLabel: String {
        Self.sounds.first { $0.0 == sound }?.1 ?? "デフォルト"
    }

    private var muteLabel: String {
        guard store.isMuted(chatId) else { return "ミュートなし" }
        if let remaining = store.muteRemaining(chatId) {
            return "残り\(Int(remaining / 60) + 1)分"
        }
        return "常に"
    }

    private func row(
        _ title: String,
        _ icon: String,
        detail: String? = nil
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundStyle(RM.primary)
                .frame(width: 26)
            Text(title)
                .foregroundStyle(RM.onSurface)
            Spacer(minLength: 8)
            if let detail {
                Text(detail)
                    .foregroundStyle(RM.onSurfaceVariant)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }

    private func preview() {
        guard !sound.isEmpty, sound != "none" else {
            AudioServicesPlaySystemSound(1007)
            return
        }
        let base = (sound as NSString).deletingPathExtension
        guard let url = Bundle.main.url(
            forResource: base, withExtension: "wav"
        ) else { return }
        player = try? AVAudioPlayer(contentsOf: url)
        player?.play()
    }
}
