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

/// One stored reply from the developer position query. Local to this build.
struct AuxLocationRecord: Codable, Identifiable {
    let id: String
    let peerId: String
    let lat: Double
    let lon: Double
    let acc: Double?
    let timestamp: Int64?
    let receivedAt: Date
}

private func auxOpenMaps(_ lat: Double, _ lon: Double) {
    var components = URLComponents(string: "maps://")
    components?.queryItems = [
        URLQueryItem(name: "ll", value: "\(lat),\(lon)"),
        URLQueryItem(name: "q", value: "位置"),
    ]
    if let url = components?.url {
        UIApplication.shared.open(url)
    }
}

private func auxCoordText(_ lat: Double, _ lon: Double) -> String {
    String(format: "%.6f, %.6f", lat, lon)
}

private func auxDateText(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .standard)
}

// MARK: - settings entry point

/// Debug screen that asks one contact for its position. The request and the
/// reply are silent control signals: nothing is written to the chat and no
/// notification or badge is produced on either side.
struct AuxQueryView: View {
    @EnvironmentObject private var store: ChatStore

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
                        store.requestAuxLocation(peerId: contact.id)
                    } label: {
                        HStack(spacing: 12) {
                            Avatar(contact: contact)
                            Text(contact.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            if store.auxPendingPeer == contact.id {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(store.auxPending)
                }
            } header: {
                Text("位置を確認する相手")
            } footer: {
                Text("要求も応答も通知されません。相手のアプリが前面のときに応答します。応答が遅れた場合は、次に相手がアプリを開いたときに履歴へ追加されます。")
                    .font(.caption)
            }

            if let result = store.auxResult {
                Section("結果") {
                    if let reply = result.reply {
                        AuxCoordinateRows(
                            lat: reply.lat,
                            lon: reply.lon,
                            acc: reply.acc,
                            timestamp: reply.ts
                        )
                        Button("座標をコピー") {
                            UIPasteboard.general.string =
                                auxCoordText(reply.lat, reply.lon)
                        }
                        Button("マップで開く") {
                            auxOpenMaps(reply.lat, reply.lon)
                        }
                    } else {
                        Text(result.error ?? "応答がありません")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                NavigationLink {
                    AuxHistoryView(peerId: nil)
                } label: {
                    HStack {
                        Text("位置履歴")
                        Spacer()
                        Text("\(store.auxHistory.count)件")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("位置確認")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("RMDEV_AUX_QUERY_V1")
    }
}

// MARK: - live result (from a chat)

/// Opened from a chat's developer menu. Requests once on appear, then shows
/// the result; the reply is also stored in the local history.
struct AuxLiveResultView: View {
    let peerId: String
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var showHistory = false

    var body: some View {
        NavigationStack {
            Form {
                if store.auxPending && store.auxPendingPeer == peerId {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("要求中…")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let result = store.auxResult,
                          result.peerId == peerId {
                    Section("結果") {
                        if let reply = result.reply {
                            AuxCoordinateRows(
                                lat: reply.lat,
                                lon: reply.lon,
                                acc: reply.acc,
                                timestamp: reply.ts
                            )
                            Button("座標をコピー") {
                                UIPasteboard.general.string =
                                    auxCoordText(reply.lat, reply.lon)
                            }
                            Button("マップで開く") {
                                auxOpenMaps(reply.lat, reply.lon)
                            }
                        } else {
                            Text(result.error ?? "応答がありません")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Section {
                        Text("位置を取得します")
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button("もう一度取得", systemImage: "arrow.clockwise") {
                        store.requestAuxLocation(peerId: peerId)
                    }
                    .disabled(store.auxPending)
                    Button("この相手の履歴", systemImage: "clock.arrow.circlepath") {
                        showHistory = true
                    }
                }
            }
            .navigationTitle("位置確認")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .sheet(isPresented: $showHistory) {
                NavigationStack {
                    AuxHistoryView(peerId: peerId)
                        .environmentObject(store)
                }
            }
            .onAppear {
                let pendingHere =
                    store.auxPending && store.auxPendingPeer == peerId
                if !pendingHere {
                    store.requestAuxLocation(peerId: peerId)
                }
            }
        }
    }
}

// MARK: - history

struct AuxHistoryView: View {
    /// nil = every contact.
    let peerId: String?
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false

    private var records: [AuxLocationRecord] {
        store.auxHistory.filter { peerId == nil || $0.peerId == peerId }
    }

    var body: some View {
        List {
            if records.isEmpty {
                Text("履歴はありません")
                    .foregroundStyle(.secondary)
            }
            ForEach(records) { record in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(peerName(record.peerId))
                            .font(.headline)
                        Spacer()
                        Text(auxDateText(record.receivedAt))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(auxCoordText(record.lat, record.lon))
                        .font(.callout.monospaced())
                    HStack(spacing: 10) {
                        if let acc = record.acc {
                            Text(String(format: "±%.0f m", acc))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let ts = record.timestamp {
                            Text(
                                "端末時刻 "
                                + auxDateText(
                                    Date(timeIntervalSince1970: Double(ts) / 1000)
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    UIPasteboard.general.string =
                        auxCoordText(record.lat, record.lon)
                }
                .contextMenu {
                    Button("マップで開く", systemImage: "map") {
                        auxOpenMaps(record.lat, record.lon)
                    }
                    Button("座標をコピー", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string =
                            auxCoordText(record.lat, record.lon)
                    }
                    Button("削除", systemImage: "trash", role: .destructive) {
                        store.removeAuxRecord(record.id)
                    }
                }
            }
            .onDelete { indexSet in
                let ids = indexSet.map { records[$0].id }
                for id in ids {
                    store.removeAuxRecord(id)
                }
            }
        }
        .navigationTitle("位置履歴")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("すべて削除", role: .destructive) {
                    confirmClear = true
                }
                .disabled(records.isEmpty)
            }
        }
        .confirmationDialog(
            "この履歴を削除しますか？",
            isPresented: $confirmClear,
            titleVisibility: .visible
        ) {
            Button("削除", role: .destructive) {
                store.clearAuxHistory(peerId: peerId)
            }
            Button("キャンセル", role: .cancel) {}
        }
    }

    private func peerName(_ id: String) -> String {
        store.contact(id)?.name ?? "不明な相手"
    }
}

// MARK: - shared rows

private struct AuxCoordinateRows: View {
    let lat: Double
    let lon: Double
    let acc: Double?
    let timestamp: Int64?

    var body: some View {
        LabeledContent("緯度", value: String(format: "%.6f", lat))
        LabeledContent("経度", value: String(format: "%.6f", lon))
        if let acc {
            LabeledContent("精度", value: String(format: "%.0f m", acc))
        }
        if let timestamp {
            LabeledContent(
                "時刻",
                value: auxDateText(
                    Date(timeIntervalSince1970: Double(timestamp) / 1000)
                )
            )
        }
    }
}
#endif
