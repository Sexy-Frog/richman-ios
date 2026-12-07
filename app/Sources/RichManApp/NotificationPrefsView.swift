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
        ("ding.wav", "チーン"),
        ("ping.wav", "ピン"),
        ("chime.wav", "チャイム"),
        ("drop.wav", "ドロップ"),
        ("note.wav", "ノート"),
        ("glass.wav", "グラス"),
        ("pop.wav", "ポップ"),
        ("none", "なし"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Menu {
                        ForEach(Self.sounds, id: \.0) { item in
                            Button {
                                selectSound(item.0)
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
                }

                Section {
                    Menu {
                        muteButton("ミュートなし", 0)
                        muteButton("1時間", 3600)
                        muteButton("8時間", 8 * 3600)
                        muteButton("1日", 86_400)
                        muteButton("1週間", 7 * 86_400)
                        muteButton("常に", nil)
                    } label: {
                        row(
                            "ミュート",
                            store.isMuted(chatId) ? "bell.slash.fill" : "bell.slash",
                            detail: muteLabel
                        )
                    }
                    // Signal's second row is a live control, not a label.
                    Menu {
                        muteButton("ミュートなし", 0)
                        muteButton("1時間", 3600)
                        muteButton("8時間", 8 * 3600)
                        muteButton("1日", 86_400)
                        muteButton("1週間", 7 * 86_400)
                        muteButton("常に", nil)
                    } label: {
                        row(
                            "ミュート中",
                            "phone.fill",
                            detail: store.isMuted(chatId) ? "通話は鳴る" : "—"
                        )
                    }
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

    private func muteButton(_ title: String, _ seconds: TimeInterval?) -> some View {
        Button(title) {
            store.mute(chatId, for: seconds)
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
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }

    /// Selecting a tone saves it and plays it immediately, like Signal.
    private func selectSound(_ name: String) {
        sound = name
        UserDefaults.standard.set(name, forKey: "rm.soundName.\(chatId)")
        play(name)
    }

    private func play(_ name: String) {
        if name.isEmpty {
            AudioServicesPlaySystemSound(1007)   // system default
            return
        }
        if name == "none" { return }
        let base = (name as NSString).deletingPathExtension
        guard let url = Bundle.main.url(
            forResource: base, withExtension: "wav"
        ) else {
            AudioServicesPlaySystemSound(1007)
            return
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        player = try? AVAudioPlayer(contentsOf: url)
        player?.prepareToPlay()
        player?.play()
    }
}
