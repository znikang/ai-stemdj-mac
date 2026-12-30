import AppKit
import AVFoundation
import StemCore
import SwiftUI

@MainActor
final class DrumGameModel: ObservableObject {
    enum Phase { case ready, playing, paused, finished }
    @Published private(set) var phase = Phase.ready
    @Published private(set) var session = DrumGameSession(chart: DrumChart(duration: 0, notes: []))
    @Published private(set) var time = -3.0
    @Published private(set) var feedback = "準備好了嗎？"
    @Published private(set) var flashes: [DrumLane: Double] = [:]
    @Published var error: String?
    @Published var audioAvailable = false
    var offsetMS = 0.0
    private var audio: AVAudioPlayer?
    private var preview: AVAudioPlayer?
    private var timer: Timer?
    private var scheduledStart = 0.0
    private var audioEndedAt: Double?
    private var chart: DrumChart?

    func configure(chart: DrumChart, source: URL) {
        stop()
        self.chart = chart
        session = DrumGameSession(chart: chart)
        phase = .ready; feedback = "準備好了嗎？"; error = nil; time = -3
        do {
            let player = try AVAudioPlayer(contentsOf: source)
            player.prepareToPlay()
            // A different-length recording would make the chart misleading.
            guard abs(player.duration - chart.duration) < 0.25 else {
                throw CohereEngine.Failure.step("歌曲與鼓軌長度不同，請重新分軌後再玩")
            }
            audio = player; audioAvailable = true
        } catch { self.error = error.localizedDescription; audio = nil; audioAvailable = false }
    }

    func toggle() {
        switch phase {
        case .ready, .finished: start()
        case .playing: pause()
        case .paused: resume()
        }
    }

    func start() {
        guard let audio, let chart, !chart.notes.isEmpty else { return }
        stopPreview()
        audio.stop(); audio.currentTime = 0
        session = DrumGameSession(chart: chart); flashes = [:]; feedback = "跟著音符，準備開始"
        resumePosition = 0
        audioEndedAt = nil
        time = -3
        scheduledStart = audio.deviceCurrentTime + 3
        guard audio.play(atTime: scheduledStart) else { error = "無法開始播放音訊"; return }
        phase = .playing
        beginTimer()
    }

    private func beginTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private var audioTime: Double {
        guard let audio else { return time }
        if let ended = audioEndedAt { return session.chart.duration + audio.deviceCurrentTime - ended }
        return audio.deviceCurrentTime < scheduledStart ? audio.deviceCurrentTime - scheduledStart : audio.currentTime
    }

    private func tick() {
        guard phase == .playing, let audio else { return }
        // Preserve the last note's full late-hit window after audio playback
        // stops (AVAudioPlayer resets currentTime to zero at EOF).
        if audio.deviceCurrentTime >= scheduledStart + 0.1 && !audio.isPlaying && audioEndedAt == nil {
            audioEndedAt = audio.deviceCurrentTime
        }
        time = audioTime
        let misses = session.advance(to: time - offsetMS / 1000)
        if misses > 0 { feedback = "Miss" }
        if audioEndedAt != nil && time >= session.chart.duration + DrumGameSession.hitWindow + max(0, offsetMS / 1000) {
            time = session.chart.duration
            session.finish(); phase = .finished; feedback = "演奏完成"
            timer?.invalidate(); timer = nil
        }
    }

    func hit(_ lane: DrumLane) {
        guard phase == .playing else { return }
        let now = audioTime
        guard now >= 0 else { return }
        time = now
        flashes[lane] = ProcessInfo.processInfo.systemUptime
        if let judgement = session.hit(lane: lane, at: now - offsetMS / 1000) {
            feedback = judgement.rawValue
        } else { feedback = "空打" }
    }

    func pause() {
        guard phase == .playing, let audio else { return }
        if audioEndedAt != nil {
            session.finish(); phase = .finished; time = session.chart.duration; feedback = "演奏完成"
            timer?.invalidate(); timer = nil
            return
        }
        time = audioTime
        if time < 0 {
            audio.stop(); audio.currentTime = resumePosition
            if resumePosition > 0 { time = resumePosition }
        } else { audio.pause() }
        phase = .paused; feedback = "已暫停"
        timer?.invalidate(); timer = nil
    }

    private func resume() {
        guard let audio else { return }
        // A short countdown also gives the player time to find the keys again.
        let position = audio.currentTime
        scheduledStart = audio.deviceCurrentTime + 2
        guard audio.play(atTime: scheduledStart) else { error = "無法繼續播放"; return }
        // While resuming, negative display time is a countdown only. Notes must
        // remain relative to the paused audio position (handled by tick/hit).
        resumePosition = position
        phase = .playing; feedback = "準備繼續"
        beginTimer()
    }

    private var resumePosition = 0.0
    var displayTime: Double {
        if phase == .playing, let audio, audio.deviceCurrentTime < scheduledStart, resumePosition > 0 {
            return resumePosition
        }
        return time
    }
    var countdown: Int? {
        guard phase == .playing, let audio, audio.deviceCurrentTime < scheduledStart else { return nil }
        return max(1, Int(ceil(scheduledStart - audio.deviceCurrentTime)))
    }

    func audition(_ url: URL) {
        guard phase != .playing else { return }
        do { preview?.stop(); preview = try AVAudioPlayer(contentsOf: url); preview?.play() }
        catch { self.error = error.localizedDescription }
    }
    func stopPreview() { preview?.stop(); preview = nil }
    func stop() {
        audio?.stop(); stopPreview(); timer?.invalidate(); timer = nil
        resumePosition = 0
        audioEndedAt = nil
        if phase == .playing { phase = .paused }
    }
}

struct DrumGameView: View {
    let song: Song
    let directory: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var game = DrumGameModel()
    @ObservedObject private var worker = DrumAnalysisWorker.shared
    @State private var selected = DrumAnalysisEngine.mdx23c
    @State private var showComparison = true
    @AppStorage("drumInputOffsetMS") private var offsetMS = 0.0
    @AppStorage("drumScrollSeconds") private var travel = 2.4

    private var result: DrumAnalysisResult? { worker.result(song, selected) }
    private var busy: Bool { worker.runningSong != nil }

    var body: some View {
        VStack(spacing: 14) {
            header
            if showComparison { comparison }
            if let result {
                scoreStrip
                DrumHighway(session: game.session, time: game.displayTime, travel: travel, flashes: game.flashes)
                    .overlay { gameOverlay }
                    .frame(minHeight: 210, maxHeight: .infinity)
                controls
                Text(result.warnings.joined(separator: " "))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(3)
            } else {
                Spacer()
                Image(systemName: "waveform.path").font(.system(size: 48)).foregroundStyle(.cyan)
                Text("把鼓聲變成你的八鍵譜面").font(.title2.bold())
                Text("先用兩個模型分析同一條鼓軌，再選一份譜面開始玩。\n首次使用會下載 Python 套件和模型；歌曲留在這台 Mac。")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                Spacer()
            }
            if let error = game.error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(22)
        .frame(minWidth: 940, idealWidth: 1080, minHeight: 720, idealHeight: 840)
        .background(Color(red: 0.035, green: 0.045, blue: 0.075))
        .preferredColorScheme(.dark)
        .background(DrumKeyboard(onHit: { if !busy && result != nil { game.hit($0) } },
                                 onToggle: { if !busy && result != nil { game.toggle() } }, onFocusLost: game.pause))
        .onChange(of: selected) { _, _ in configure() }
        .onChange(of: worker.results[worker.key(song, selected)]?.sourceSHA256) { _, _ in configure() }
        .onChange(of: offsetMS) { _, value in game.offsetMS = value }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in game.pause() }
        .onAppear {
            game.offsetMS = offsetMS
            configure()
            // Opening the game restores validated charts but never downloads.
            if worker.runningSong == nil {
                worker.analyze(song, directory: directory, engines: DrumAnalysisEngine.allCases, cacheOnly: true)
            }
        }
        .onDisappear {
            game.stop()
            if worker.runningSong == song.id { worker.cancel() }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "waveform.circle.fill").font(.system(size: 34)).foregroundStyle(.cyan)
            VStack(alignment: .leading, spacing: 3) {
                Text("DRUM STAGE").font(.system(.title2, design: .rounded, weight: .black)).tracking(3)
                Text(song.title).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button(showComparison ? "收起模型比較" : "模型比較") { showComparison.toggle() }
            Button("關閉") { dismiss() }.keyboardShortcut(.escape, modifiers: [])
        }
    }

    private var comparison: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("同曲雙引擎比較").font(.headline)
                Spacer()
                if busy {
                    ProgressView().controlSize(.small)
                    Button("停止分析") { worker.cancel() }
                } else {
                    Button("分析兩個模型") { analyze(DrumAnalysisEngine.allCases) }
                        .buttonStyle(.borderedProminent).tint(.cyan)
                }
            }
            HStack(alignment: .top, spacing: 12) {
                ForEach(DrumAnalysisEngine.allCases) { engine in engineCard(engine) }
            }
            Text("兩個模型依序使用 CPU 分析，避免同時運算影響耗時比較。")
                .font(.caption2).foregroundStyle(.secondary)
            if let a = worker.result(song, .mdx23c), let b = worker.result(song, .larsnet) {
                let c = DrumComparison(a.notes, b.notes)
                Text(String(format: "共同五類鼓點一致率 %.1f%% · ±50 ms 內配對 %d 組。這是一致程度，並非準確率。", c.agreement * 100, c.matched))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
    }

    private func engineCard(_ engine: DrumAnalysisEngine) -> some View {
        let r = worker.result(song, engine)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(engine.label).font(.headline)
                Spacer()
                if selected == engine { Image(systemName: "checkmark.circle.fill").foregroundStyle(.cyan) }
            }
            Text(engine.licenseNote).font(.caption2).foregroundStyle(.secondary)
            if let r {
                Text(String(format: "%d 個鼓點 · 分離 %.1f 秒 · %@", r.notes.count, r.seconds, r.device.uppercased()))
                    .font(.caption).monospacedDigit()
                HStack(spacing: 5) {
                    ForEach(r.stems, id: \.name) { stem in
                        Button(stem.name) {
                            if let folder = worker.folder(song, engine) { game.audition(folder.appendingPathComponent(stem.file)) }
                        }
                        .font(.caption2).disabled(game.phase == .playing)
                        .help("試聽 \(stem.name) · \(stem.noteCount) 個鼓點")
                    }
                }
                HStack {
                    Button("用這份譜面") { selected = engine; configure() }
                        .disabled(game.phase == .playing)
                    Button("停止試聽") { game.stopPreview() }
                    Spacer()
                }
            }
            Text(worker.status[worker.key(song, engine)] ?? "尚未分析")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            if let fraction = worker.progress[worker.key(song, engine)] {
                ProgressView(value: fraction).tint(.cyan)
            }
            Button(r == nil ? "分析此模型" : "讀取／檢查快取") { analyze([engine]) }
                .disabled(busy || game.phase == .playing)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(selected == engine ? Color.cyan.opacity(0.09) : Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
    }

    private var scoreStrip: some View {
        HStack(spacing: 32) {
            metric("SCORE", "\(game.session.score)")
            metric("COMBO", "\(game.session.combo)")
            metric("ACCURACY", String(format: "%.1f%%", game.session.accuracy * 100))
            Spacer()
            Text(game.feedback).font(.system(.title2, design: .rounded, weight: .bold)).foregroundStyle(.cyan)
            Text("\(formatTime(max(0, game.displayTime))) / \(formatTime(game.session.chart.duration))")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(.secondary)
            Text(value).font(.system(.title2, design: .rounded, weight: .bold)).monospacedDigit()
        }
    }

    @ViewBuilder private var gameOverlay: some View {
        if let countdown = game.countdown {
            Text("\(countdown)").font(.system(size: 84, weight: .black, design: .rounded)).shadow(color: .cyan, radius: 20)
        } else if game.phase == .finished {
            VStack(spacing: 10) {
                Text("演奏完成").font(.title.bold())
                Text("最高連擊 \(game.session.maxCombo) · 空打 \(game.session.strayHits)")
                HStack(spacing: 18) {
                    ForEach(DrumJudgement.allCases, id: \.rawValue) { judgement in
                        VStack { Text(judgement.rawValue); Text("\(game.session.count(judgement))").bold() }
                    }
                }.font(.callout)
                Button("再玩一次") { game.start() }.buttonStyle(.borderedProminent).tint(.cyan)
            }
            .padding(24).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        } else if game.phase == .paused || game.phase == .ready {
            VStack(spacing: 8) {
                Text(game.phase == .paused ? "已暫停" : "八鍵準備").font(.title.bold())
                Text("A S D F    J K L ;").font(.system(.title2, design: .monospaced)).foregroundStyle(.cyan)
                Text(game.session.chart.notes.isEmpty ? "沒有偵測到鼓點，請試另一個模型。" : "空白鍵開始／暫停 · 按住按鍵不會連打")
                    .foregroundStyle(.secondary).font(.callout)
            }
            .padding(22).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 18) {
                Button(game.phase == .playing ? "暫停（空白鍵）" : game.phase == .paused ? "繼續（空白鍵）" : "開始（空白鍵）") { game.toggle() }
                    .buttonStyle(.borderedProminent).tint(.cyan)
                    .disabled(!game.audioAvailable || game.session.chart.notes.isEmpty || busy)
                Button("重來") { game.start() }.disabled(!game.audioAvailable || busy)
                Spacer()
                Text("下落時間").font(.caption)
                Slider(value: $travel, in: 1.2...4.0, step: 0.1).frame(width: 100)
                Text(String(format: "%.1f s", travel)).font(.caption).monospacedDigit()
                Text("輸入校正").font(.caption)
                Slider(value: $offsetMS, in: -200...200, step: 5).frame(width: 120)
                    .disabled(game.phase == .playing || game.phase == .paused)
                Text(String(format: "%+.0f ms", offsetMS)).font(.caption).monospacedDigit().frame(width: 60)
            }
            Text("按得偏晚可增加校正值；偏早則減少。建議使用有線耳機。帶小圓點的音符代表鼓種由後處理估算。")
                .font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func configure() {
        guard let result else { game.stop(); return }
        game.configure(chart: result.chart, source: URL(fileURLWithPath: song.sourcePath))
    }
    private func analyze(_ engines: [DrumAnalysisEngine]) {
        game.pause(); game.stopPreview()
        worker.analyze(song, directory: directory, engines: engines)
    }
}

private let drumColors: [Color] = [.orange, .pink, .cyan, .teal, .purple, .indigo, .yellow, .green]

private struct DrumHighway: View {
    let session: DrumGameSession
    let time: Double
    let travel: Double
    let flashes: [DrumLane: Double]

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width / 8
            let hitY = geo.size.height - 66
            Canvas { context, size in
                for lane in DrumLane.allCases {
                    let x = CGFloat(lane.rawValue) * width
                    let color = drumColors[lane.rawValue]
                    let flash = ProcessInfo.processInfo.systemUptime - (flashes[lane] ?? -.infinity) < 0.12
                    context.fill(Path(CGRect(x: x + 1, y: 0, width: width - 2, height: size.height)), with: .color(color.opacity(flash ? 0.24 : 0.045)))
                    context.fill(Path(CGRect(x: x + 1, y: hitY, width: width - 2, height: 3)), with: .color(color))
                }
                // The session's expiry cursor resolves old notes; the binary
                // search keeps rendering bounded by the visible time window.
                let notes = session.chart.notes
                var lo = 0, hi = notes.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if notes[mid].time < time - 0.2 { lo = mid + 1 } else { hi = mid }
                }
                var index = lo
                while index < notes.count && notes[index].time <= time + travel {
                    let note = notes[index]
                    if session.results[index] == nil {
                        let y = hitY - CGFloat((note.time - time) / travel) * hitY
                        let x = CGFloat(note.lane.rawValue) * width + 8
                        let rect = CGRect(x: x, y: y - 6, width: width - 16, height: 12)
                        context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(drumColors[note.lane.rawValue]))
                        if note.inferred {
                            context.fill(Path(ellipseIn: CGRect(x: x + 5, y: y - 2, width: 4, height: 4)), with: .color(.white))
                        }
                    }
                    index += 1
                }
            }
            HStack(spacing: 0) {
                ForEach(DrumLane.allCases, id: \.rawValue) { lane in
                    VStack(spacing: 4) {
                        Text(lane.key).font(.system(.title3, design: .monospaced, weight: .bold))
                        Text(lane.label).font(.system(size: 10))
                    }
                    .foregroundStyle(drumColors[lane.rawValue]).frame(width: width, height: 56)
                }
            }.position(x: geo.size.width / 2, y: hitY + 34)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.12)))
        .accessibilityLabel("八軌打鼓譜面，按鍵 A S D F J K L 分號")
    }
}

/// Physical keycodes avoid input-method/layout differences. The monitor is
/// scoped to this sheet's window and removed as soon as the view disappears.
private struct DrumKeyboard: NSViewRepresentable {
    var onHit: (DrumLane) -> Void
    var onToggle: () -> Void
    var onFocusLost: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.install()
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.parent = self }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.remove() }

    final class Coordinator {
        var parent: DrumKeyboard
        weak var view: NSView?
        var monitor: Any?
        var observer: NSObjectProtocol?
        var held = Set<UInt16>()
        let keys: [UInt16: DrumLane] = [0: .kick, 1: .snare, 2: .closedHat, 3: .openHat,
                                        38: .highTom, 40: .lowTom, 37: .crash, 41: .ride]
        init(_ parent: DrumKeyboard) { self.parent = parent }
        func install() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self, let window = self.view?.window, event.window === window else { return event }
                if event.type == .keyUp { self.held.remove(event.keyCode); return event }
                guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return event }
                guard self.keys[event.keyCode] != nil || event.keyCode == 49 else { return event }
                guard !event.isARepeat, self.held.insert(event.keyCode).inserted else { return nil }
                if event.keyCode == 49 { self.parent.onToggle() }
                else if let lane = self.keys[event.keyCode] { self.parent.onHit(lane) }
                return nil
            }
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let window = self.view?.window, note.object as? NSWindow === window else { return }
                self.held.removeAll(); self.parent.onFocusLost()
            }
        }
        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let observer { NotificationCenter.default.removeObserver(observer) }
            monitor = nil; observer = nil; held.removeAll()
        }
    }
}
