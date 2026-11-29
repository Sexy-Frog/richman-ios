#if DEBUG
import SwiftUI
import UIKit
import RichManCore

/// Developer-build only. Never compiled into the App Store binary.
struct AuxQueryResult: Identifiable {
    let id = UUID()
    let peerId: String
    let reply: AuxReply?
    let error: String?
}

/// Debug screen that asks one contact for its position. The request and the
/// reply are silent control signals: nothing is written to the chat and no
/// notification or badge is produced on either side.
struct AuxQueryView: View {
    @EnvironmentObject private var store: ChatStore
    @State private var selected: String?

    private var peers: [Contact] {
        store.contacts.filter { !$0.official }
    }

    var body: some View {
        Form {
            Section {
                if peers.isEmpty {
                    Text("連絡先がありません")
                        .foregroundStyle(.secondary)
                }
                ForEach(peers) { contact in
                    Button {
                        selected = contact.id
                        store.requestAuxLocation(peerId: contact.id)
                    } label: {
                        HStack(spacing: 12) {
                            Avatar(contact: contact)
                            Text(contact.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            if store.auxPending && selected == contact.id {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(store.auxPending)
                }
            } header: {
                Text("位置を確認する相手")
            } footer: {
                Text("要求も応答も通知されません。相手のアプリが前面で、プライバシーゾーンが有効な場合のみ応答します。")
                    .font(.caption)
            }

            if let result = store.auxResult {
                Section("結果") {
                    if let reply = result.reply {
                        LabeledContent(
                            "緯度", value: String(format: "%.6f", reply.lat)
                        )
                        LabeledContent(
                            "経度", value: String(format: "%.6f", reply.lon)
                        )
                        if let acc = reply.acc {
                            LabeledContent(
                                "精度", value: String(format: "%.0f m", acc)
                            )
                        }
                        if let ts = reply.ts {
                            LabeledContent("時刻", value: dateLabel(ts))
                        }
                        Button("座標をコピー") {
                            UIPasteboard.general.string =
                                "\(reply.lat),\(reply.lon)"
                        }
                        Button("マップで開く") {
                            openMaps(reply.lat, reply.lon)
                        }
                    } else {
                        Text(result.error ?? "応答がありません")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("位置確認")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("RMDEV_AUX_QUERY_V1")
    }

    private func dateLabel(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000)
            .formatted(date: .abbreviated, time: .standard)
    }

    private func openMaps(_ lat: Double, _ lon: Double) {
        var components = URLComponents(string: "maps://")
        components?.queryItems = [
            URLQueryItem(name: "ll", value: "\(lat),\(lon)"),
            URLQueryItem(name: "q", value: "位置"),
        ]
        if let url = components?.url {
            UIApplication.shared.open(url)
        }
    }
}
#endif
