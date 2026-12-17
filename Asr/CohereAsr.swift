import Foundation
import SherpaOnnxC

/// sherpa-onnx 离线识别器封装（Cohere Transcribe 2 Nano）。只在 CohereAsr 的串行队列上调用
private final class CohereRecognizer {
    private let rec: OpaquePointer

    init?(dir: URL) {
        var keep: [UnsafeMutablePointer<CChar>] = []
        defer { keep.forEach { free($0) } }
        func c(_ s: String) -> UnsafePointer<CChar> {
            let p = strdup(s)!
            keep.append(p)
            return UnsafePointer(p)
        }
        func path(_ name: String) -> UnsafePointer<CChar> { c(dir.appendingPathComponent(name).path) }
        var cfg = SherpaOnnxOfflineRecognizerConfig()
        cfg.feat_config.sample_rate = 16_000
        cfg.feat_config.feature_dim = 128
        cfg.model_config.cohere_transcribe.encoder = path("cohere-encoder.int8.onnx")
        cfg.model_config.cohere_transcribe.decoder = path("cohere-decoder.int8.onnx")
        cfg.model_config.cohere_transcribe.language = c("zh")
        cfg.model_config.cohere_transcribe.use_punct = 1
        cfg.model_config.cohere_transcribe.use_itn = 1
        cfg.model_config.tokens = path("tokens.txt")
        cfg.model_config.num_threads = 4
        cfg.model_config.provider = c("cpu")
        cfg.decoding_method = c("greedy_search")
        guard let r = SherpaOnnxCreateOfflineRecognizer(&cfg) else { return nil }
        rec = r
    }

    deinit {
        SherpaOnnxDestroyOfflineRecognizer(rec)
    }

    func recognize(_ samples: [Float]) -> String {
        guard !samples.isEmpty, let stream = SherpaOnnxCreateOfflineStream(rec) else { return "" }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            SherpaOnnxAcceptWaveformOffline(stream, 16_000, base, Int32(buf.count))
        }
        SherpaOnnxDecodeOfflineStream(rec, stream)
        guard let r = SherpaOnnxGetOfflineStreamResult(stream) else { return "" }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(r) }
        return r.pointee.text.map { String(cString: $0) } ?? ""
    }
}

/// 本机离线语音识别（Cohere Transcribe 2 Nano INT8）。
/// 说话时缓冲 16 kHz PCM，松手后整句解码（纯 CPU 约 14× 实时，自带标点与去口水词）。
final class CohereAsr: @unchecked Sendable {
    static let shared = CohereAsr()
    var log: ((String) -> Void)?

    private let q = DispatchQueue(label: "voicekb.cohere", qos: .userInitiated)
    private var rec: CohereRecognizer?
    private var open = false
    private var pcm: [Float] = []
    private var onText: ((String?, Bool, String?) -> Void)?
    private static let maxSamples = 16_000 * 90      // 最多缓冲 90 秒，防内存暴涨

    private static let triesKey = "cohereTries"
    var gaveUp: Bool { UserDefaults.standard.integer(forKey: Self.triesKey) >= 3 }
    func resetTries() { UserDefaults.standard.set(0, forKey: Self.triesKey) }
    private func arm() { UserDefaults.standard.set(UserDefaults.standard.integer(forKey: Self.triesKey) + 1, forKey: Self.triesKey) }

    private func load(_ dir: URL) -> CohereRecognizer? {
        if let rec { return rec }
        guard !gaveUp else { return nil }
        arm()
        let t = Date()
        rec = CohereRecognizer(dir: dir)
        if rec != nil {
            resetTries()
            log?(String(format: "Cohere 2 Nano 模型加载 %.1f 秒", Date().timeIntervalSince(t)))
        }
        return rec
    }

    func preload(dir: URL) { q.async { [self] in _ = load(dir) } }

    func unload() { q.async { [self] in if !open { rec = nil } } }

    func begin(dir: URL, onText: @escaping (String?, Bool, String?) -> Void) {
        q.async { [self] in
            guard load(dir) != nil else {
                onText(nil, true, "Cohere 2 Nano 模型加载失败")
                return
            }
            arm()
            self.onText = onText
            pcm.removeAll(keepingCapacity: true)
            open = true
        }
    }

    func feed(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        q.async { [self] in
            guard open else { return }
            let remain = Self.maxSamples - pcm.count
            if remain > 0 {
                pcm.append(contentsOf: samples.prefix(remain))
            }
        }
    }

    func end() {
        q.async { [self] in
            guard open, let r = rec else { return }
            open = false
            let samples = pcm
            pcm.removeAll(keepingCapacity: false)
            let audioSec = Double(samples.count) / 16_000
            let cb = onText
            onText = nil

            // 纯静音拦截：避免 Cohere Nano 在静音下产生复读幻觉
            guard samples.count >= 2400, !Self.isSilence(samples) else {
                resetTries()
                cb?("", true, nil)
                return
            }

            let t = Date()
            let chunks = Self.splitChunks(samples, maxLen: 16_000 * 26)
            var parts: [String] = []
            for ch in chunks {
                let s = AsrText.clean(r.recognize(ch))
                if !s.isEmpty { parts.append(s) }
            }
            let out = AsrText.clean(parts.joined())
            let spent = Date().timeIntervalSince(t)
            resetTries()
            log?(String(format: "Cohere 2 Nano 说了 %.1f 秒，解码用 %.2f 秒", audioSec, spent))
            cb?(out, true, nil)
        }
    }

    func cancel() {
        q.async { [self] in
            guard open else { return }
            open = false
            pcm.removeAll(keepingCapacity: false)
            resetTries()
            onText = nil
        }
    }

    static func isSilence(_ s: [Float]) -> Bool {
        var peak: Float = 0
        var sum: Float = 0
        for v in s {
            let a = abs(v)
            if a > peak { peak = a }
            sum += v * v
        }
        let rms = (sum / Float(max(1, s.count))).squareRoot()
        return peak < 0.008 && rms < 0.002
    }

    /// 超过 26 秒的长语音在 20~26 秒窗口内找能量最低点切段，避免超出编码器窗口
    static func splitChunks(_ samples: [Float], maxLen: Int) -> [[Float]] {
        guard samples.count > maxLen else { return [samples] }
        var out: [[Float]] = []
        var start = 0
        let win = 1600      // 100ms 能量窗
        while start < samples.count {
            if samples.count - start <= maxLen {
                out.append(Array(samples[start..<samples.count]))
                break
            }
            let lo = start + maxLen * 3 / 4
            let hi = min(start + maxLen, samples.count - win)
            var bestCut = hi
            var bestEnergy = Float.greatestFiniteMagnitude
            var i = lo
            while i <= hi {
                var e: Float = 0
                for j in i..<(i + win) { e += samples[j] * samples[j] }
                if e < bestEnergy { bestEnergy = e; bestCut = i + win / 2 }
                i += win
            }
            out.append(Array(samples[start..<bestCut]))
            start = bestCut
        }
        return out
    }
}
