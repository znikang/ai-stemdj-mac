import AppKit
import StemCore
import SwiftUI

@main
struct StemDJMacApp: App {
    @StateObject private var library = Library()
    @StateObject private var player = PlayerModel()
    @StateObject private var remote = RemoteServer()

    init() {
        // Also behave like a normal app when started as a bare executable (swift run).
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("StemDJ") {
            ContentView()
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(remote)
                .frame(minWidth: 980, minHeight: 620)
                .onAppear { remote.attach(library) }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("加入歌曲…") { NotificationCenter.default.post(name: .addSongs, object: nil) }
                    .keyboardShortcut("o")
            }
        }
        Settings {
            SettingsView().environmentObject(library)
        }
    }
}

extension Notification.Name {
    static let addSongs = Notification.Name("StemDJ.addSongs")
}

let kStemColors: [Color] = [
    Color(red: 0.90, green: 0.28, blue: 0.30),  // 鼓
    Color(red: 0.24, green: 0.39, blue: 0.87),  // 貝斯
    Color(red: 0.19, green: 0.64, blue: 0.42),  // 其他
    Color(red: 0.96, green: 0.65, blue: 0.14),  // 人聲
    Color(red: 0.56, green: 0.31, blue: 0.78),  // 吉他
    Color(red: 0.07, green: 0.65, blue: 0.58),  // 鋼琴
]

struct SettingsView: View {
    @EnvironmentObject var library: Library
    @AppStorage("geniusToken") private var geniusToken = ""
    var body: some View {
        Form {
            Picker("執行裝置", selection: $library.computeUnits) {
                Text("自動（GPU + 神經網路引擎）").tag("all")
                Text("只用 GPU").tag("gpu")
                Text("只用 CPU（最慢）").tag("cpu")
            }
            Text("下一首開始分軌時生效。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Toggle("分完自動做逐字歌詞（Whisper）", isOn: $library.lyricsEnabled)
            Text("先從 LRCLIB 找歌詞，再用人聲軌對時間；第一次會下載約 1 GB 的 Whisper 模型。")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Genius token（選填）", text: $geniusToken)
            Text("沒有歌名時，用聽到的歌詞在 Genius 反查歌名（只拿歌名和歌手，歌詞仍從 LRCLIB 拿）。不填 token 就用 Genius 網站本身的搜尋。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("模型：BS-RoFormer SW（jarredou），CC-BY-NC-SA-4.0，僅限非商業用途。MP3 編碼：LAME（LGPL）。歌詞時間：WhisperKit（MIT）、OpenAI Whisper（MIT）。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 460)
    }
}
