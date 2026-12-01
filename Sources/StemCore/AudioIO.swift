import AVFoundation
import CLame
import Foundation

public enum AudioIOError: LocalizedError {
    case cannotRead(String)
    case cannotWrite(String)
    public var errorDescription: String? {
        switch self {
        case .cannotRead(let m): return "讀不了音檔：\(m)"
        case .cannotWrite(let m): return "寫不了檔案：\(m)"
        }
    }
}

public enum AudioIO {
    public static let sampleRate = 44100.0

    /// Decodes any file AVFoundation can read (mp3, m4a, wav, aiff, flac…) to 44.1 kHz stereo float.
    public static func decode(_ url: URL) throws -> StereoAudio {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw AudioIOError.cannotRead(error.localizedDescription) }
        let inFmt = file.processingFormat
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw AudioIOError.cannotRead("不支援的格式")
        }
        if inFmt.channelCount == 1 {
            conv.channelMap = [0, 0]  // mono -> both channels
        }
        let estimate = Int(Double(file.length) * sampleRate / inFmt.sampleRate) + 4096
        var left = [Float](), right = [Float]()
        left.reserveCapacity(estimate)
        right.reserveCapacity(estimate)
        let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: 65536)!
        let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: 65536 * 2)!
        var done = false
        var readError: Error?
        while true {
            var status: AVAudioConverterOutputStatus
            var err: NSError?
            status = conv.convert(to: outBuf, error: &err) { _, outStatus in
                if done { outStatus.pointee = .endOfStream; return nil }
                do {
                    try file.read(into: inBuf)
                } catch {
                    readError = error
                    done = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if inBuf.frameLength == 0 {
                    done = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inBuf
            }
            if let err { throw AudioIOError.cannotRead(err.localizedDescription) }
            let n = Int(outBuf.frameLength)
            if n > 0 {
                left.append(contentsOf: UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: n))
                right.append(contentsOf: UnsafeBufferPointer(start: outBuf.floatChannelData![1], count: n))
            }
            if status == .endOfStream || status == .error || (n == 0 && done) { break }
        }
        if let readError, left.isEmpty { throw AudioIOError.cannotRead(readError.localizedDescription) }
        return StereoAudio(left: left, right: right)
    }

    /// 16-bit PCM stereo WAV.
    public static func writeWav(_ a: StereoAudio, to url: URL) throws {
        var data = Data()
        let n = a.count
        let dataBytes = UInt32(n * 4)
        func u32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append("RIFF".data(using: .ascii)!); u32(36 + dataBytes); data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(2)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate) * 4); u16(4); u16(16)
        data.append("data".data(using: .ascii)!); u32(dataBytes)
        var pcm = [Int16](repeating: 0, count: n * 2)
        for i in 0..<n {
            pcm[2 * i] = toInt16(a.left[i])
            pcm[2 * i + 1] = toInt16(a.right[i])
        }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        do { try data.write(to: url, options: .atomic) } catch { throw AudioIOError.cannotWrite(error.localizedDescription) }
    }

    /// Reads a WAV written by `writeWav` (or any file) back as float stereo.
    public static func read(_ url: URL) throws -> StereoAudio { try decode(url) }

    /// MP3 (LAME, CBR) of stereo float audio.
    public static func writeMp3(_ a: StereoAudio, to url: URL, kbps: Int32 = 320) throws {
        guard let lame = lame_init() else { throw AudioIOError.cannotWrite("MP3 編碼器無法啟動") }
        defer { lame_close(lame) }
        lame_set_in_samplerate(lame, Int32(sampleRate))
        lame_set_out_samplerate(lame, Int32(sampleRate))
        lame_set_num_channels(lame, 2)
        lame_set_brate(lame, kbps)
        lame_set_VBR(lame, vbr_off)
        lame_set_quality(lame, 2)
        guard lame_init_params(lame) >= 0 else { throw AudioIOError.cannotWrite("MP3 參數錯誤") }

        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else { throw AudioIOError.cannotWrite(url.path) }
        defer { try? fh.close() }
        let chunk = 8192
        var pcm = [Int16](repeating: 0, count: chunk * 2)
        var mp3 = [UInt8](repeating: 0, count: Int(1.25 * Double(chunk)) + 7200)
        var pos = 0
        while pos < a.count {
            let n = min(chunk, a.count - pos)
            for i in 0..<n {
                pcm[2 * i] = toInt16(a.left[pos + i])
                pcm[2 * i + 1] = toInt16(a.right[pos + i])
            }
            let w = lame_encode_buffer_interleaved(lame, &pcm, Int32(n), &mp3, Int32(mp3.count))
            if w < 0 { throw AudioIOError.cannotWrite("MP3 編碼失敗 (\(w))") }
            fh.write(Data(mp3[0..<Int(w)]))
            pos += n
        }
        let w = lame_encode_flush(lame, &mp3, Int32(mp3.count))
        if w > 0 { fh.write(Data(mp3[0..<Int(w)])) }
    }

    /// AAC-LC in an .m4a (AVFoundation's encoder). `url` must end in .m4a (it names the container).
    public static func writeM4a(_ a: StereoAudio, to url: URL, bitrate: Int = 256_000) throws {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false) else {
            throw AudioIOError.cannotWrite("AAC 格式")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: bitrate,
        ]
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AudioIOError.cannotWrite(error.localizedDescription)
        }
        let chunk = 32_768
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(chunk)),
              let ch = buf.floatChannelData else { throw AudioIOError.cannotWrite("記憶體不足") }
        var pos = 0
        while pos < a.count {
            let n = min(chunk, a.count - pos)
            for i in 0..<n {
                ch[0][i] = max(-1, min(1, a.left[pos + i]))   // a sum of stems can go over full scale
                ch[1][i] = max(-1, min(1, a.right[pos + i]))
            }
            buf.frameLength = AVAudioFrameCount(n)
            do { try file.write(from: buf) } catch { throw AudioIOError.cannotWrite(error.localizedDescription) }
            pos += n
        }
    }

    @inline(__always) static func toInt16(_ v: Float) -> Int16 {
        Int16(max(-32768, min(32767, (v * 32767).rounded())))
    }

    /// Mono mix at another sample rate (16 kHz for Whisper).
    public static func monoResampled(_ a: StereoAudio, to rate: Double) throws -> [Float] {
        let n = a.count
        guard n > 0,
              let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt),
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(n)) else { return [] }
        let p = inBuf.floatChannelData![0]
        for i in 0..<n { p[i] = 0.5 * (a.left[i] + a.right[i]) }
        inBuf.frameLength = AVAudioFrameCount(n)
        let cap = AVAudioFrameCount(Double(n) * rate / sampleRate) + 1024
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return [] }
        var given = false
        var err: NSError?
        conv.convert(to: outBuf, error: &err) { _, status in
            if given { status.pointee = .endOfStream; return nil }
            given = true
            status.pointee = .haveData
            return inBuf
        }
        if let err { throw AudioIOError.cannotRead(err.localizedDescription) }
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
    }

    /// Peak envelope for drawing: `bins` values in 0…1.
    public static func peaks(_ a: StereoAudio, bins: Int = 1200) -> [Float] {
        guard a.count > 0 else { return [] }
        let per = max(1, a.count / bins)
        return (0..<bins).map { b in
            let s = b * per
            let e = min(a.count, s + per)
            var m: Float = 0
            if s < e { for i in s..<e { m = max(m, abs(a.left[i]), abs(a.right[i])) } }
            return min(1, m)
        }
    }
}
