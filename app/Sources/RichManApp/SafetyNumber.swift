import SwiftUI
import UIKit
import CryptoKit
import RichManCore

/// Signal-style safety number: a 60-digit fingerprint of both identity keys.
/// Comparing it in person (or over a trusted channel) verifies that no relay
/// substituted a key.
enum SafetyNumber {
    static func groups(myId: String, peerId: String) -> [String] {
        guard let mine = try? Base64URL.decode(myId),
              let theirs = try? Base64URL.decode(peerId) else {
            return []
        }
        var joined = Data()
        if mine.lexicographicallyPrecedes(theirs) {
            joined.append(mine); joined.append(theirs)
        } else {
            joined.append(theirs); joined.append(mine)
        }
        let digest = Array(SHA512.hash(data: joined))
        var digits = ""
        for byte in digest {
            digits.append(Character(UnicodeScalar(48 + Int(byte % 10))!))
            if digits.count == 60 { break }
        }
        var out: [String] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let end = digits.index(index, offsetBy: 5, limitedBy: digits.endIndex)
                ?? digits.endIndex
            out.append(String(digits[index..<end]))
            index = end
        }
        return out
    }
}

struct SafetyNumberView: View {
    let myId: String
    let peerId: String
    let peerName: String
    @EnvironmentObject private var store: ChatStore
    @Environment(\.dismiss) private var dismiss

    private var groups: [String] { SafetyNumber.groups(myId: myId, peerId: peerId) }
    private var digits: String { groups.joined() }
    private var qr: UIImage? {
        guard !digits.isEmpty else { return nil }
        return QRCode.image(from: "tenki-safety:\(digits)", size: 520)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let qr {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 220, height: 220)
                            .padding(12)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                    }
                    Text("安全番号")
                        .font(.title3.weight(.bold))
                    Text("この番号が相手と一致すれば、会話が端末間で暗号化され、途中で鍵が差し替えられていないことを確認できます。")
                        .font(.footnote)
                        .foregroundStyle(RM.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3),
                        spacing: 10
                    ) {
                        ForEach(groups, id: \.self) { group in
                            Text(group)
                                .font(.system(size: 15, weight: .medium, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(RM.surfaceVariant, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    Button {
                        UIPasteboard.general.string = digits
                    } label: {
                        Label("番号をコピー", systemImage: "doc.on.doc")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)

                    let verified = store.contact(peerId)?.verified == true
                    Button {
                        store.setVerified(peerId, !verified)
                    } label: {
                        Label(
                            verified ? "確認済みを取り消す" : "確認済みにする",
                            systemImage: verified
                                ? "shield.slash" : "checkmark.shield.fill"
                        )
                        .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    Text(peerName)
                        .font(.caption)
                        .foregroundStyle(RM.onSurfaceVariant)
                }
                .padding(20)
            }
            .background(RM.background)
            .navigationTitle("安全番号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }
}
