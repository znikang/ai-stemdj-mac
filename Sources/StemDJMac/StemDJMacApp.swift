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
        LyricsModel.removeDropped()
    }

    var body: some Scene {
        WindowGroup("StemDJ", id: "main") {
            ContentView()
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(remote)
                .frame(minWidth: 980, minHeight: 620)
                .onAppear {
                    remote.attach(library)
                    NSApplication.shared.setActivationPolicy(.regular)
                }
                .onDisappear {
                    // Window closed: keep running in the menu bar (phone link and
                    // the queue go on), without a Dock icon.
                    if UserDefaults.standard.object(forKey: "menuBarOnly") as? Bool ?? true {
                        NSApplication.shared.setActivationPolicy(.accessory)
                    }
                }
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
        MenuBarExtra {
            MenuBarPanel()
                .environmentObject(library)
                .environmentObject(remote)
                .onAppear { remote.attach(library) }
        } label: {
            Image(systemName: library.songs.contains(where: { $0.status.isBusy }) ? "waveform.circle.fill" : "waveform")
        }
        .menuBarExtraStyle(.window)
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
    @AppStorage("menuBarOnly") private var menuBarOnly = true
    @AppStorage("lyricsModel") private var lyricsModel = LyricsModel.whisperLargeV3.rawValue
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
            Toggle("關掉視窗後縮到右上角選單列（不佔 Dock）", isOn: $menuBarOnly)
            Text("手機連線和分軌排隊會繼續跑；按右上角的波形圖示打開。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Toggle("分完自動做逐字歌詞", isOn: $library.lyricsEnabled)
            Text("先從 LRCLIB 找歌詞，再用人聲軌對時間；第一次用某個模型會先下載。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("歌詞辨識模型", selection: $lyricsModel) {
                ForEach(LyricsModel.allCases) { m in Text(m.label).tag(m.rawValue) }
            }
            Text((LyricsModel(rawValue: lyricsModel) ?? .whisperLargeV3).note +
                 "。換了之後在歌曲頁按「重新對時間」就會用新的；歌詞來源那行會寫用了哪個、聽了幾秒。")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("分完順便抓和弦和調性", isOn: $library.chordsEnabled)
            Text("用貝斯、吉他、鋼琴、其他軌辨識（不含人聲和鼓），每拍一個和弦，顯示在歌詞上方；一首約幾秒。已分好的歌可在歌曲頁按「抓和弦」。")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Genius token（選填）", text: $geniusToken)
            Text("沒有歌名時，用聽到的歌詞在 Genius 反查歌名（只拿歌名和歌手，歌詞仍從 LRCLIB 拿）。不填 token 就用 Genius 網站本身的搜尋。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("模型：BS-RoFormer SW（jarredou），CC-BY-NC-SA-4.0，僅限非商業用途。MP3 編碼：LAME（LGPL）。歌詞時間：WhisperKit（MIT）、OpenAI Whisper（MIT）、SenseVoice（FunASR 模型授權）經 sherpa-onnx（Apache-2.0）與 ONNX Runtime（MIT）。和弦：BTC（Jonggwon Park，MIT）。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// The menu bar (top right) panel: what is being split, the phone link, open / quit.
struct MenuBarPanel: View {
    @EnvironmentObject var library: Library
    @EnvironmentObject var remote: RemoteServer
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("StemDJ").font(.headline)
            let busy = library.songs.first { $0.status.isBusy }
            let queued = library.songs.filter { $0.status == .queued }.count
            if let s = busy, case .separating(let p) = s.status {
                VStack(alignment: .leading, spacing: 4) {
                    Text("分軌中：\(s.title)").lineLimit(1)
                    ProgressView(value: p)
                    if queued > 0 { Text("後面還有 \(queued) 首").font(.caption).foregroundStyle(.secondary) }
                }
            } else if queued > 0 {
                Text("排隊中 \(queued) 首").foregroundStyle(.secondary)
            } else {
                Text("沒有在分軌").foregroundStyle(.secondary)
            }
            if library.hasWork {
                Button("全部停止分軌") { library.cancelAll() }
            }
            if let e = library.lyricsStatus.first, let s = library.songs.first(where: { $0.id == e.key }) {
                Text("歌詞：\(s.title) — \(e.value)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if !library.modelStatus.isEmpty {
                Text(library.modelStatus).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                Text("手機連線：\(remote.status)").font(.callout)
                Text("配對碼 \(remote.pairingCode) · 已配對 \(remote.devices.count) 台")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Divider()
            HStack {
                Button("打開 StemDJ") { show() }
                Button("加入歌曲…") {
                    show()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        NotificationCenter.default.post(name: .addSongs, object: nil)
                    }
                }
                Spacer()
                Button("結束") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private func show() {
        NSApplication.shared.setActivationPolicy(.regular)
        // Bring back the existing window if there is one, else open a new one.
        if let w = NSApplication.shared.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true && $0.canBecomeMain }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
