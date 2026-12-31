import AppKit
import AVFoundation
import StemCore
import SwiftUI

protocol DrumAudioPlayback: AnyObject {
    var currentTime: Double { get set }
    var deviceCurrentTime: Double { get }
    var duration: Double { get }
    var isPlaying: Bool { get }
    func prepareToPlay() -> Bool
    func play(atTime time: Double) -> Bool
    func pause()
    func stop()
}

extension AVAudioPlayer: DrumAudioPlayback {}

struct DrumFeedback: Identifiable {
    let id = UUID()
    let lane: DrumLane
    let judgement: DrumJudgement?
    let error: Double?
    let uptime: Double

    var title: String { judgement?.rawValue.uppercased() ?? "空打" }
    var detail: String {
        if let error {
            if abs(error) < 0.003 { return "正中拍點" }
            return String(format: "%@ %.0f ms", error < 0 ? "早了" : "晚了", abs(error) * 1000)
        }
        return judgement == .miss ? "漏打" : "這條軌道沒有音符"
    }
    var color: Color {
        switch judgement {
        case .perfect: return .green
        case .good: return .cyan
        case .ok: return .yellow
        case .miss: return .red
        case nil: return .orange
        }
    }
}

struct DrumFeedbackBanner: View {
    let event: DrumFeedback
    var body: some View {
        VStack(spacing: 3) {
            Text(event.title).font(.system(size: 42, weight: .black, design: .rounded))
            Text(event.detail).font(.system(.callout, design: .monospaced, weight: .semibold))
        }
        .foregroundStyle(event.color)
        .padding(.horizontal, 24).padding(.vertical, 10)
        .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(event.color.opacity(0.8), lineWidth: 2))
        .shadow(color: event.color.opacity(0.4), radius: 12)
    }
}

@MainActor
final class DrumGameModel: ObservableObject {
    enum Phase { case ready, playing, paused, finished }
    @Published private(set) var phase = Phase.ready
    @Published private(set) var session = DrumGameSession(chart: DrumChart(duration: 0, notes: []))
    @Published private(set) var time = -3.0
    @Published private(set) var feedback = "準備好了嗎？"
    @Published private(set) var laneFeedback: [DrumLane: DrumFeedback] = [:]
    @Published private(set) var lastFeedback: DrumFeedback?
    @Published var error: String?
    @Published var audioAvailable = false
    var offsetMS = 0.0 {
        didSet {
            if phase == .paused { time += (oldValue - offsetMS) / 1000 }
            else if phase == .ready { time = -3 - offsetMS / 1000 }
        }
    }
    private var audio: (any DrumAudioPlayback)?
    private let audioFactory: (URL) throws -> any DrumAudioPlayback
    private let uptime: () -> Double
    private let automaticTicks: Bool
    private var preview: AVAudioPlayer?
    private var timer: Timer?
    private var scheduledStart = 0.0
    private var audioEndedAt: Double?
    private var chart: DrumChart?

    init(audioFactory: @escaping (URL) throws -> any DrumAudioPlayback = { try AVAudioPlayer(contentsOf: $0) },
         uptime: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }, automaticTicks: Bool = true) {
        self.audioFactory = audioFactory
        self.uptime = uptime
        self.automaticTicks = automaticTicks
    }

    var feedbackAge: Double { lastFeedback.map { uptime() - $0.uptime } ?? .infinity }
    var feedbackColor: Color { phase == .playing ? lastFeedback?.color ?? .cyan : .cyan }

    private func chartTime(_ raw: Double) -> Double { DrumTiming.chartTime(audioTime: raw, offsetMS: offsetMS) }

    func configure(chart: DrumChart, source: URL) {
        stop()
        self.chart = chart
        session = DrumGameSession(chart: chart)
        phase = .ready; feedback = "準備好了嗎？"; error = nil; time = chartTime(-3)
        lastFeedback = nil; laneFeedback = [:]
        do {
            let player = try audioFactory(source)
            guard player.prepareToPlay() else { throw CohereEngine.Failure.step("音訊裝置尚未準備好") }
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

    var firstNoteTime: Double? { chart?.notes.first?.time }
    var canSkipIntro: Bool { (firstNoteTime ?? 0) > 5 && (phase == .ready || phase == .finished) }
    var waitingForFirstNote: Double? {
        guard phase == .playing, countdown == nil, let firstNoteTime,
              firstNoteTime > displayTime else { return nil }
        return firstNoteTime - displayTime
    }

    func start() { start(at: 0) }

    func skipIntro() {
        guard canSkipIntro, let firstNoteTime else { return }
        start(at: max(0, firstNoteTime - 3))
    }

    private func start(at position: Double) {
        guard let audio, let chart, !chart.notes.isEmpty else { return }
        stopPreview()
        audio.stop(); audio.currentTime = position
        session = DrumGameSession(chart: chart); laneFeedback = [:]; lastFeedback = nil
        feedback = "跟著音符，準備開始"
        resumePosition = position
        audioEndedAt = nil
        time = chartTime(position - 3)
        scheduledStart = audio.deviceCurrentTime + 3
        guard audio.play(atTime: scheduledStart) else { error = "無法開始播放音訊"; return }
        phase = .playing
        beginTimer()
    }

    private func beginTimer() {
        timer?.invalidate()
        guard automaticTicks else { return }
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

    func tick() {
        guard phase == .playing, let audio else { return }
        // Preserve the last note's full late-hit window after audio playback
        // stops (AVAudioPlayer resets currentTime to zero at EOF).
        if audio.deviceCurrentTime >= scheduledStart + 0.1 && !audio.isPlaying && audioEndedAt == nil {
            audioEndedAt = audio.deviceCurrentTime
        }
        let raw = audioTime
        time = chartTime(raw)
        session.advance(to: time)
        publishMisses()
        if audioEndedAt != nil && raw >= session.chart.duration + DrumGameSession.hitWindow + max(0, offsetMS / 1000) {
            time = session.chart.duration
            session.finish(); phase = .finished; feedback = "演奏完成"
            timer?.invalidate(); timer = nil
        }
    }

    func hit(_ lane: DrumLane, eventUptime: Double? = nil) {
        guard phase == .playing else { return }
        let raw = audioTime
        let input = DrumTiming.inputTime(audioTime: raw, offsetMS: offsetMS,
                                          eventUptime: eventUptime, observedUptime: uptime())
        guard raw >= 0, input + offsetMS / 1000 >= 0 else { return }
        time = chartTime(raw)
        let judgement = session.hit(lane: lane, at: input)
        publishMisses()
        publish(DrumFeedback(lane: lane, judgement: judgement, error: session.lastHit?.error, uptime: uptime()), prominent: true)
    }

    private func publishMisses() {
        for index in session.recentMisses {
            let note = session.chart.notes[index]
            publish(DrumFeedback(lane: note.lane, judgement: .miss, error: nil, uptime: uptime()),
                    prominent: feedbackAge > 0.55)
        }
    }

    private func publish(_ event: DrumFeedback, prominent: Bool) {
        laneFeedback[event.lane] = event
        if prominent { lastFeedback = event; feedback = event.title }
    }

    func pause() {
        guard phase == .playing, let audio else { return }
        if audioEndedAt != nil {
            session.finish(); phase = .finished; time = session.chart.duration; feedback = "演奏完成"
            timer?.invalidate(); timer = nil
            return
        }
        let raw = audioTime
        time = chartTime(raw)
        if raw < 0 {
            audio.stop(); audio.currentTime = resumePosition
            time = chartTime(resumePosition)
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
            return chartTime(resumePosition)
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
    @State private var verification = false
    @State private var difficulty = DrumDifficulty.easy
    @AppStorage("drumInputOffsetMS") private var offsetMS = 0.0
    @AppStorage("drumScrollSeconds") private var travel = 2.4

    private var result: DrumAnalysisResult? { worker.result(song, selected) }
    private var busy: Bool { !verification && worker.runningSong != nil }
    private var hasChart: Bool { verification || result != nil }
    private var activeLanes: [DrumLane] { verification ? DrumDifficulty.easy.lanes : difficulty.lanes }

    var body: some View {
        VStack(spacing: 14) {
            header
            if showComparison && !verification { comparison }
            if hasChart {
                difficultyStrip
                scoreStrip
                DrumHighway(session: game.session, time: game.displayTime, travel: travel,
                            events: game.laneFeedback, frameUptime: ProcessInfo.processInfo.systemUptime,
                            lanes: activeLanes, onHit: { game.hit($0) })
                    .overlay { gameOverlay }
                    .frame(minHeight: 210, maxHeight: .infinity)
                controls
                Text(verification ? "人工基準：120 BPM，16 個已知鼓點，A 大鼓／S 小鼓。驗證使用 0 ms 校正，歌曲的校正設定會保留。這項驗證不代表歌曲分軌準確率。" : (result?.warnings.joined(separator: " ") ?? ""))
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
        .background(DrumKeyboard(onHit: { lane, stamp in if !busy && hasChart && activeLanes.contains(lane) { game.hit(lane, eventUptime: stamp) } },
                                 onToggle: { if !busy && hasChart { game.toggle() } }, onFocusLost: game.pause))
        .onChange(of: game.phase) { _, phase in if phase == .playing { showComparison = false } }
        .onChange(of: selected) { _, _ in configure() }
        .onChange(of: difficulty) { _, _ in if !verification { configure() } }
        .onChange(of: worker.results[worker.key(song, selected)]?.sourceSHA256) { _, _ in if !verification { configure() } }
        // Reprocessing the same recording keeps its SHA but changes the chart.
        .onChange(of: result?.notes) { _, _ in if !verification { configure() } }
        .onChange(of: offsetMS) { _, value in if !verification { game.offsetMS = value } }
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
                Text(verification ? "簡單鼓點驗證 · A 大鼓／S 小鼓" : song.title).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button(verification ? "回歌曲譜面" : "簡單鼓點驗證") {
                game.stop()
                verification.toggle()
                configure()
            }.disabled(game.phase == .playing)
            Button(showComparison ? "收起模型比較" : "模型比較") { showComparison.toggle() }
                .disabled(verification || game.phase == .playing)
            Button("關閉") { dismiss() }.keyboardShortcut(.escape, modifiers: [])
        }
    }

    private var difficultyStrip: some View {
        HStack(spacing: 14) {
            if verification {
                Label("已知鼓點驗證 · 2 鍵 · 16 點", systemImage: "checkmark.seal")
                    .foregroundStyle(.cyan)
            } else {
                Text("難度").font(.headline)
                Picker("難度", selection: $difficulty) {
                    ForEach(DrumDifficulty.allCases) { level in Text(level.label).tag(level) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 230)
                .disabled(game.phase == .playing)
                Text(difficulty.detail).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Text("\(game.session.chart.notes.count) / \(result?.notes.count ?? 0) 個鼓點")
                    .font(.caption).monospacedDigit()
                Text("切換會重設分數").font(.caption2).foregroundStyle(.secondary)
            }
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
            if let c = worker.comparisons[song.id] {
                Text(String(format: "共同五類鼓點一致率 %.1f%% · ±50 ms 內配對 %d 組。這是一致程度，並非準確率。", c.agreement * 100, c.matched))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
    }

    private func engineCard(_ engine: DrumAnalysisEngine) -> some View {
        let r = worker.result(song, engine)
        let analyzeLabel = r.map { $0.version < 5 ? "更新鼓點（沿用分軌）" : "讀取／檢查快取" } ?? "分析此模型"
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
                if let seconds = r.onsetSeconds {
                    Text(String(format: "%@ v%d · 鼓點整理 %.1f 秒", r.version >= 5 ? "重複檢查" : r.version >= 4 ? "串音檢查" : r.version >= 3 ? "涵蓋優先" : "清晰鼓點", r.version, seconds))
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text("舊版譜面，更新鼓點即可沿用分軌，不必重跑模型。")
                        .font(.caption2).foregroundStyle(.orange)
                }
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
            Button(analyzeLabel) { analyze([engine]) }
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
            hitBanner.frame(width: 250, height: 90)
            Text("\(formatTime(max(0, game.displayTime))) / \(formatTime(game.session.chart.duration))")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var hitBanner: some View {
        if game.phase == .playing, game.countdown == nil, let event = game.lastFeedback, game.feedbackAge < 0.65 {
            DrumFeedbackBanner(event: event)
                .allowsHitTesting(false).id(event.id)
        } else if let remaining = game.waitingForFirstNote {
            VStack(spacing: 3) {
                Text("等待首個鼓點").font(.headline)
                Text(String(format: "還有 %.1f 秒", remaining)).monospacedDigit()
            }.foregroundStyle(.cyan)
        } else {
            Text(game.feedback).font(.system(.title2, design: .rounded, weight: .bold)).foregroundStyle(game.feedbackColor)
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
                Text(game.phase == .paused ? "已暫停" : verification ? "簡單鼓點驗證" : "\(activeLanes.count)鍵準備").font(.title.bold())
                Text(verification ? "A 大鼓    S 小鼓" : activeLanes.map(\.key).joined(separator: "   ")).font(.system(.title2, design: .monospaced)).foregroundStyle(.cyan)
                Text(game.session.chart.notes.isEmpty ? "沒有偵測到鼓點，請試另一個模型。" : "空白鍵開始／暫停 · 按住按鍵不會連打")
                    .foregroundStyle(.secondary).font(.callout)
                Text("音符到判定線／按鍵中央時擊打").foregroundStyle(.secondary).font(.callout)
                if game.phase == .ready, let first = game.firstNoteTime {
                    Text(String(format: "首個鼓點在 %.1f 秒，之前沒有音符", first))
                        .font(.callout).foregroundStyle(.cyan)
                }
                if game.canSkipIntro {
                    Button("跳過前奏，從首個鼓點前 3 秒開始") { game.skipIntro() }
                        .buttonStyle(.borderedProminent).tint(.cyan).disabled(busy || !game.audioAvailable)
                }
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
                Text(verification ? "驗證校正固定 0 ms" : "音畫校正").font(.caption)
                if !verification {
                    Slider(value: $offsetMS, in: -500...500, step: 5).frame(width: 140)
                        .disabled(game.phase == .playing)
                    Text(String(format: "%+.0f ms", offsetMS)).font(.caption).monospacedDigit().frame(width: 60)
                    Button("歸零") { offsetMS = 0 }.disabled(game.phase == .playing)
                }
            }
            Text(verification ? "每半秒一聲，A／S 交替，共 16 次；開始後先倒數，再等 2 秒。音符到線時應同時聽到鼓聲。" : "音符比鼓聲早到判定線 → 增加校正；比鼓聲晚 → 減少。暫停時可調整，畫面與判分一起改。")
                .font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            Text("綠：Perfect · 青：Good · 黃：OK · 紅：漏打 · 橘：空打。帶小圓點的音符為鼓種估算。")
                .font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func configure() {
        if verification {
            do {
                let source = FileManager.default.temporaryDirectory.appendingPathComponent("stemdj-drum-verification-v1.wav")
                try DrumVerification.wavData().write(to: source, options: .atomic)
                game.offsetMS = 0
                game.configure(chart: DrumVerification.chart, source: source)
            } catch { game.error = "無法建立鼓點驗證：\(error.localizedDescription)" }
            return
        }
        game.offsetMS = offsetMS
        guard let result else { game.stop(); return }
        game.configure(chart: difficulty.chart(from: result.chart), source: URL(fileURLWithPath: song.sourcePath))
    }
    private func analyze(_ engines: [DrumAnalysisEngine]) {
        game.pause(); game.stopPreview()
        worker.analyze(song, directory: directory, engines: engines)
    }
}

private let drumColors: [Color] = [.orange, .pink, .cyan, .teal, .purple, .indigo, .yellow, .green]

struct DrumHighway: View {
    let session: DrumGameSession
    let time: Double
    let travel: Double
    let events: [DrumLane: DrumFeedback]
    let frameUptime: Double
    var lanes: [DrumLane] = DrumLane.allCases
    let onHit: (DrumLane) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width / CGFloat(max(1, lanes.count))
            let hitY = geo.size.height - 66
            Canvas { context, size in
                for (laneIndex, lane) in lanes.enumerated() {
                    let x = CGFloat(laneIndex) * width
                    let color = drumColors[lane.rawValue]
                    let event = events[lane]
                    let age = frameUptime - (event?.uptime ?? -.infinity)
                    let active = age >= 0 && age < 0.45
                    let flashColor = active ? (event?.color ?? color) : color
                    context.fill(Path(CGRect(x: x + 1, y: 0, width: width - 2, height: size.height)), with: .color(flashColor.opacity(active ? 0.24 * (1 - age / 0.45) + 0.05 : 0.045)))
                    context.fill(Path(CGRect(x: x + 1, y: hitY - 2, width: width - 2, height: 5)), with: .color(flashColor))
                    if active, let event {
                        let radius = CGFloat(14 + age * 90)
                        let ring = CGRect(x: x + width / 2 - radius, y: hitY - radius, width: radius * 2, height: radius * 2)
                        context.stroke(Path(ellipseIn: ring), with: .color(event.color.opacity(1 - age / 0.45)), lineWidth: 3)
                        let label = event.judgement.map { $0 == .miss ? "MISS" : "+\($0.points)" } ?? "空打"
                        context.draw(Text(label).font(.system(size: 16, weight: .black, design: .rounded)).foregroundColor(event.color),
                                     at: CGPoint(x: x + width / 2, y: hitY - 26 - CGFloat(age * 48)))
                    }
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
                    if session.results[index] == nil, let laneIndex = lanes.firstIndex(of: note.lane) {
                        let y = hitY - CGFloat((note.time - time) / travel) * hitY
                        let x = CGFloat(laneIndex) * width + 8
                        let rect = CGRect(x: x, y: y - 8, width: width - 16, height: 16)
                        context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(drumColors[note.lane.rawValue]))
                        if note.inferred {
                            context.fill(Path(ellipseIn: CGRect(x: x + 5, y: y - 2, width: 4, height: 4)), with: .color(.white))
                        }
                    }
                    index += 1
                }
                context.draw(Text("判定線").font(.system(size: 10, weight: .bold)).foregroundColor(.white.opacity(0.8)),
                             at: CGPoint(x: 28, y: hitY + 10))
            }
            HStack(spacing: 0) {
                ForEach(lanes, id: \.rawValue) { lane in
                    let event = events[lane]
                    let age = frameUptime - (event?.uptime ?? -.infinity)
                    let active = age >= 0 && age < 0.22
                    let color = active ? (event?.color ?? drumColors[lane.rawValue]) : drumColors[lane.rawValue]
                    Button { onHit(lane) } label: {
                        VStack(spacing: 3) {
                            Text(lane.key).font(.system(.title3, design: .monospaced, weight: .black))
                                .frame(width: 46, height: 25)
                                .background(color.opacity(active ? 0.45 : 0.12), in: RoundedRectangle(cornerRadius: 5))
                                .background(.black.opacity(0.95), in: RoundedRectangle(cornerRadius: 5))
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(color.opacity(0.8)))
                            Text(lane.label).font(.system(size: 10))
                        }
                        .foregroundStyle(color).frame(width: width, height: 56)
                    }
                    .buttonStyle(.plain).focusable(false)
                    .help("按 \(lane.key) 或點擊擊打")
                }
            // The keycap centre is the receptor; align it with the actual
            // judgement line instead of putting it visibly below that line.
            }.position(x: geo.size.width / 2, y: hitY + 8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.12)))
        .accessibilityLabel("鼓譜，按鍵 \(lanes.map(\.key).joined(separator: " "))")
    }
}

/// Physical keycodes avoid input-method/layout differences. The monitor is
/// scoped to this sheet's window and removed as soon as the view disappears.
private struct DrumKeyboard: NSViewRepresentable {
    var onHit: (DrumLane, Double) -> Void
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
                else if let lane = self.keys[event.keyCode] { self.parent.onHit(lane, event.timestamp) }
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
