import SwiftUI

/// Shows the pairing code for the Android app and the paired phones.
struct RemotePanel: View {
    @EnvironmentObject var remote: RemoteServer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("手機連線").font(.title2.bold())
            Text(remote.status).foregroundStyle(.secondary)
            GroupBox {
                VStack(spacing: 8) {
                    Text("在手機 StemDJ 的「Mac」分頁輸入：").foregroundStyle(.secondary)
                    Text(remote.pairingCode)
                        .font(.system(size: 56, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .textSelection(.enabled)
                    Button("換一組數字") { remote.newPairingCode() }
                }
                .frame(maxWidth: .infinity)
                .padding(8)
            }
            Text("已配對的手機").font(.headline)
            if remote.devices.isEmpty {
                Text("還沒有").foregroundStyle(.secondary)
            } else {
                ForEach(remote.devices.sorted(by: { $0.value < $1.value }), id: \.key) { entry in
                    HStack {
                        Image(systemName: "iphone")
                        Text(entry.value)
                        Spacer()
                        Button("取消配對", role: .destructive) { remote.forget(entry.key) }
                    }
                }
            }
            Text("手機傳來的歌會出現在左邊的歌曲清單，分好後自動傳回手機。Mac 要開著 StemDJ、和手機在同一個 Wi‑Fi。")
                .font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(24)
        .frame(width: 420)
    }
}
