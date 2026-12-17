import Accelerate
import CoreML
import CryptoKit
import Foundation

/// OpenAI Whisper / Qwen3-ASR 标准 128-bin log-mel 特征提取器（16 kHz，400 点 Hann 窗，160 hop，Slaney mel）。
/// 用预计算 400×201 DFT 矩阵 + vDSP_mmul 计算精确 400 点 STFT，与 PyTorch torch.stft(n_fft=400) 数值一致。
final class WhisperMelExtractor {
    static let nFFT = 400
    static let hop = 160
    static let nFreqs = 201      // nFFT / 2 + 1
    static let nMels = 128

    private let window: [Float]
    private let cosMat: [Float]  // [nFFT, nFreqs] row-major
    private let sinMat: [Float]  // [nFFT, nFreqs] row-major
    private let melBank: [Float] // [nMels, nFreqs] row-major

    init() {
        let n = Self.nFFT
        let nf = Self.nFreqs
        var win = [Float](repeating: 0, count: n)
        for i in 0..<n {
            win[i] = 0.5 * (1 - cos(2 * .pi * Float(i) / Float(n)))
        }
        window = win

        var cMat = [Float](repeating: 0, count: n * nf)
        var sMat = [Float](repeating: 0, count: n * nf)
        for t in 0..<n {
            let base = -2.0 * Double.pi * Double(t) / Double(n)
            for k in 0..<nf {
                let ang = base * Double(k)
                cMat[t * nf + k] = Float(cos(ang))
                sMat[t * nf + k] = Float(sin(ang))
            }
        }
        cosMat = cMat
        sinMat = sMat
        melBank = Self.buildSlaneyMelBank(sampleRate: 16_000, nFFT: n, nMels: Self.nMels)
    }

    /// 输入 16 kHz 单声道 Float PCM，返回 (data: [128 * frames] row-major, frames)
    func extract(_ audio: [Float]) -> (data: [Float], frames: Int) {
        let pad = Self.nFFT / 2
        let n = audio.count
        guard n > 0 else { return ([], 0) }

        // reflect padding（左右各 200 点，对齐 torch.stft center=True）
        var padded = [Float](repeating: 0, count: n + 2 * pad)
        for i in 0..<pad {
            let src = min(n - 1, pad - i)
            padded[i] = audio[src]
        }
        padded.replaceSubrange(pad..<(pad + n), with: audio)
        for i in 0..<pad {
            let src = max(0, n - 2 - i)
            padded[pad + n + i] = audio[src]
        }

        // Whisper 丢弃最后一帧，总帧数 = n / hop
        let totalStftFrames = (padded.count - Self.nFFT) / Self.hop + 1
        let frames = max(1, totalStftFrames - 1)

        // 组装加窗帧矩阵 [frames, 400]
        var frameMat = [Float](repeating: 0, count: frames * Self.nFFT)
        for f in 0..<frames {
            let off = f * Self.hop
            let dst = f * Self.nFFT
            for i in 0..<Self.nFFT {
                frameMat[dst + i] = padded[off + i] * window[i]
            }
        }

        // Re = frameMat * cosMat, Im = frameMat * sinMat -> [frames, 201]
        var re = [Float](repeating: 0, count: frames * Self.nFreqs)
        var im = [Float](repeating: 0, count: frames * Self.nFreqs)
        vDSP_mmul(frameMat, 1, cosMat, 1, &re, 1, vDSP_Length(frames), vDSP_Length(Self.nFreqs), vDSP_Length(Self.nFFT))
        vDSP_mmul(frameMat, 1, sinMat, 1, &im, 1, vDSP_Length(frames), vDSP_Length(Self.nFreqs), vDSP_Length(Self.nFFT))

        // Power = Re^2 + Im^2 -> 转置为 [201, frames] 方便 melBank [128, 201] * PowerT [201, frames] = [128, frames]
        var powerT = [Float](repeating: 0, count: Self.nFreqs * frames)
        for f in 0..<frames {
            let row = f * Self.nFreqs
            for k in 0..<Self.nFreqs {
                let r = re[row + k], imv = im[row + k]
                powerT[k * frames + f] = r * r + imv * imv
            }
        }

        var mel = [Float](repeating: 0, count: Self.nMels * frames)
        vDSP_mmul(melBank, 1, powerT, 1, &mel, 1, vDSP_Length(Self.nMels), vDSP_Length(frames), vDSP_Length(Self.nFreqs))

        // log10 动态范围裁剪与 Whisper 归一化
        var maxVal = -Float.infinity
        for i in 0..<mel.count {
            let v = log10f(max(mel[i], 1e-10))
            mel[i] = v
            if v > maxVal { maxVal = v }
        }
        let floorVal = maxVal - 8.0
        for i in 0..<mel.count {
            mel[i] = (max(mel[i], floorVal) + 4.0) / 4.0
        }
        return (mel, frames)
    }

    private static func hzToMel(_ f: Double) -> Double {
        let minLogHz = 1000.0
        let minLogMel = 15.0
        let logStep = log(6.4) / 27.0
        return f >= minLogHz ? minLogMel + log(f / minLogHz) / logStep : 3.0 * f / 200.0
    }

    private static func melToHz(_ m: Double) -> Double {
        let minLogHz = 1000.0
        let minLogMel = 15.0
        let logStep = log(6.4) / 27.0
        return m >= minLogMel ? minLogHz * exp(logStep * (m - minLogMel)) : 200.0 * m / 3.0
    }

    private static func buildSlaneyMelBank(sampleRate: Double, nFFT: Int, nMels: Int) -> [Float] {
        let nFreqs = nFFT / 2 + 1
        let fftFreqs = (0..<nFreqs).map { Double($0) * (sampleRate / 2.0) / Double(nFreqs - 1) }
        let minMel = hzToMel(0)
        let maxMel = hzToMel(sampleRate / 2.0)
        let melPts = (0..<(nMels + 2)).map { minMel + (maxMel - minMel) * Double($0) / Double(nMels + 1) }
        let hzPts = melPts.map(melToHz)

        var bank = [Float](repeating: 0, count: nMels * nFreqs)
        for m in 0..<nMels {
            let fLeft = hzPts[m], fCenter = hzPts[m + 1], fRight = hzPts[m + 2]
            let enorm = 2.0 / (fRight - fLeft)
            for k in 0..<nFreqs {
                let f = fftFreqs[k]
                let lower = (f - fLeft) / (fCenter - fLeft)
                let upper = (fRight - f) / (fRight - fCenter)
                let w = max(0.0, min(lower, upper)) * enorm
                bank[m * nFreqs + k] = Float(w)
            }
        }
        return bank
    }
}

/// Qwen3 Byte-Level BPE 分词器（从 vocab.json 构建，支持解码与短 ASCII 提示词编码）
final class Qwen3BpeTokenizer {
    private var idToToken: [Int: String] = [:]
    private var tokenToId: [String: Int] = [:]
    private let unicodeToByte: [UnicodeScalar: UInt8]
    private let byteToUnicode: [UInt8: UnicodeScalar]

    init() {
        var bs: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var cs = bs
        var n = 0
        for b in 0..<256 where !bs.contains(b) {
            bs.append(b)
            cs.append(256 + n)
            n += 1
        }
        var u2b: [UnicodeScalar: UInt8] = [:]
        var b2u: [UInt8: UnicodeScalar] = [:]
        for (b, c) in zip(bs, cs) {
            if let scalar = UnicodeScalar(c) {
                u2b[scalar] = UInt8(b)
                b2u[UInt8(b)] = scalar
            }
        }
        unicodeToByte = u2b
        byteToUnicode = b2u
    }

    func load(from vocabURL: URL) throws {
        let data = try Data(contentsOf: vocabURL)
        let dict = try JSONDecoder().decode([String: Int].self, from: data)
        tokenToId = dict
        idToToken.removeAll(keepingCapacity: true)
        for (k, v) in dict { idToToken[v] = k }
    }

    func decode(_ tokens: [Int]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(tokens.count * 3)
        for id in tokens {
            if id >= 151643 { continue }      // 跳过特殊控制 token
            guard let tok = idToToken[id] else { continue }
            for scalar in tok.unicodeScalars {
                if let b = unicodeToByte[scalar] {
                    bytes.append(b)
                }
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 贪心最长匹配编码（用于 "language Chinese" 等短提示串）
    func encodeSimple(_ text: String) -> [Int] {
        let mapped = String(String.UnicodeScalarView(text.utf8.compactMap { byteToUnicode[$0] }))
        var out: [Int] = []
        var idx = mapped.startIndex
        while idx < mapped.endIndex {
            var end = mapped.endIndex
            var matched = false
            while end > idx {
                let sub = String(mapped[idx..<end])
                if let id = tokenToId[sub] {
                    out.append(id)
                    idx = end
                    matched = true
                    break
                }
                end = mapped.index(before: end)
            }
            if !matched {
                idx = mapped.index(after: idx)
            }
        }
        return out
    }
}

@available(iOS 18.0, *)
private struct Qwen3AneConfig: Decodable {
    let hidden_size: Int
    let head_dim: Int
    let rope_theta: Double
    let max_seq: Int
    let prefill: Int
    let parts: Int
    let window_frames: Int
    let chunk_frames: Int
    let window_tokens: Int
    let tokens_per_chunk: Int
}

/// CoreML-ANE 推理器（完整跑在 Apple Neural Engine，移植自 xpchu/live-trans）
@available(iOS 18.0, *)
private final class Qwen3AneRunner {
    private static let imEnd: Int32 = 151645
    private static let asrText: Int32 = 151704

    private let cfg: Qwen3AneConfig
    private let melExtractor = WhisperMelExtractor()
    private let tokenizer = Qwen3BpeTokenizer()
    private let encoder: MLModel
    private let encMel: MLMultiArray
    private let encMask: MLMultiArray
    private let embeddings: Data
    private let parts: [(decode: MLModel, prefill: MLModel)]
    private var states: [MLState]
    private let invFreq: [Float]
    private let one: DecInputs
    private let many: DecInputs
    let integrityReport: String

    private static let weightHashes: [(String, String)] = [
        ("encoder.mlmodelc/weights/weight.bin", "10817f37129f6aee37cd9f58d648e177c78b4ae49c257ad27760ccf53a2f5f36"),
        ("decoder_part1.mlmodelc/weights/weight.bin", "cbe0c311025afcb7c7492060dd649ee900fb97f477e42b65ea27918299032b60"),
        ("decoder_part2.mlmodelc/weights/weight.bin", "1b2d078d7f3d90c66344327e08b751d342f240968c8d5d77b653bfd444196c87"),
        ("embeddings.bin", "e80150119fa5f7e56e85aed64c3a02d5c78eb7a37cfdcb973d0987316f15bee2"),
    ]

    private static func verifyWeights(in dir: URL) -> String {
        var bad: [String] = []
        for (rel, want) in weightHashes {
            let u = dir.appendingPathComponent(rel)
            guard let h = try? FileHandle(forReadingFrom: u) else { bad.append(rel + "(missing)"); continue }
            defer { try? h.close() }
            var s = SHA256()
            while let d = try? h.read(upToCount: 4 << 20), !d.isEmpty { s.update(data: d) }
            let got = s.finalize().map { String(format: "%02x", $0) }.joined()
            if got != want { bad.append(rel) }
        }
        return bad.isEmpty ? "OK" : "BAD:" + bad.joined(separator: ",")
    }

    private struct DecInputs {
        let slots: Int
        let embeds, cos, sin, mask, write: MLMultiArray
        init(slots: Int, cfg: Qwen3AneConfig) throws {
            func half(_ dims: [Int]) throws -> MLMultiArray {
                try MLMultiArray(shape: dims.map { $0 as NSNumber }, dataType: .float16)
            }
            self.slots = slots
            embeds = try half([1, slots, cfg.hidden_size])
            cos = try half([1, 1, slots, cfg.head_dim])
            sin = try half([1, 1, slots, cfg.head_dim])
            mask = try half([1, 1, slots, cfg.max_seq])
            write = try half([1, 1, cfg.max_seq, slots])
        }
    }

    private static func loadML(_ url: URL, function: String? = nil) throws -> MLModel {
        let c = MLModelConfiguration()
        c.computeUnits = .cpuAndNeuralEngine
        c.functionName = function
        return try MLModel(contentsOf: url, configuration: c)
    }

    init(dir: URL) throws {
        cfg = try JSONDecoder().decode(Qwen3AneConfig.self, from: Data(contentsOf: dir.appendingPathComponent("config.json")))
        try tokenizer.load(from: dir.appendingPathComponent("vocab.json"))
        encoder = try Self.loadML(dir.appendingPathComponent("encoder.mlmodelc"))
        encMel = try MLMultiArray(shape: [1, 1, 128, cfg.window_frames as NSNumber], dataType: .float16)
        encMask = try MLMultiArray(shape: [1, 1, 1, cfg.window_tokens as NSNumber], dataType: .float16)
        embeddings = try Data(contentsOf: dir.appendingPathComponent("embeddings.bin"), options: .alwaysMapped)

        var loadedParts: [(decode: MLModel, prefill: MLModel)] = []
        for i in 1...cfg.parts {
            let u = dir.appendingPathComponent("decoder_part\(i).mlmodelc")
            loadedParts.append((try Self.loadML(u, function: "decode"), try Self.loadML(u, function: "prefill")))
        }
        parts = loadedParts
        states = loadedParts.map { $0.decode.makeState() }
        let theta = Float(cfg.rope_theta)
        let headDim = cfg.head_dim
        invFreq = (0..<(headDim / 2)).map { 1.0 / powf(theta, Float(2 * $0) / Float(headDim)) }
        one = try DecInputs(slots: 1, cfg: cfg)
        many = try DecInputs(slots: cfg.prefill, cfg: cfg)
        integrityReport = Self.verifyWeights(in: dir)
    }

    private func embed(_ token: Int32) -> [Float16] {
        let h = cfg.hidden_size
        return embeddings.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: Float16.self)
            let start = Int(token) * h
            return Array(buf[start..<(start + h)])
        }
    }

    var diagInfo = ""

    private func encodeAudio(_ samples: [Float]) throws -> [[Float16]] {
        let (melData, frames) = melExtractor.extract(samples)
        guard frames > 0 else { return [] }
        let melMin = melData.min() ?? 0, melMax = melData.max() ?? 0
        let window = cfg.window_frames, hidden = cfg.hidden_size
        let melRowStride = encMel.strides[2].intValue
        let melColStride = encMel.strides[3].intValue
        let maskColStride = encMask.strides[3].intValue
        var rows: [[Float16]] = []
        var start = 0
        var encMin: Float = .infinity, encMax: Float = -.infinity
        while start < frames {
            let n = min(window, frames - start)
            let p = encMel.dataPointer.assumingMemoryBound(to: Float16.self)
            for bin in 0..<128 {
                let srcRow = bin * frames + start
                let dstRow = bin * melRowStride
                for t in 0..<window {
                    p[dstRow + t * melColStride] = t < n ? Float16(melData[srcRow + t]) : 0
                }
            }
            let valid = (n / cfg.chunk_frames) * cfg.tokens_per_chunk + (n % cfg.chunk_frames + 7) / 8
            let m = encMask.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<cfg.window_tokens { m[i * maskColStride] = i < valid ? 0 : -10000 }

            let out = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: ["mel": encMel, "token_mask": encMask]))
                .featureValue(for: "audio_embeddings")!.multiArrayValue!
            let o = out.dataPointer.assumingMemoryBound(to: Float16.self)
            let stride = out.strides[1].intValue
            for i in 0..<valid {
                let row = Array(UnsafeBufferPointer(start: o + i * stride, count: hidden))
                for v in row {
                    let fv = Float(v)
                    if fv < encMin { encMin = fv }
                    if fv > encMax { encMax = fv }
                }
                rows.append(row)
            }
            start += n
        }
        diagInfo = String(format: "sha=%@ f=%d mel=[%.2f,%.2f] r=%d enc=[%.2f,%.2f] ws=%@/%@",
                          integrityReport, frames, melMin, melMax, rows.count, encMin, encMax,
                          one.write.strides.map(\.intValue).description,
                          many.write.strides.map(\.intValue).description)
        return rows
    }

    func transcribe(_ samples: [Float]) throws -> String {
        let audioRows = try encodeAudio(samples)
        guard !audioRows.isEmpty else { return "" }

        // <|im_start|>system\n<|im_end|>\n<|im_start|>user\n<|audio_start|> … <|audio_end|><|im_end|>\n<|im_start|>assistant\n
        let prefix: [Int32] = [151644, 8948, 198, 151645, 198, 151644, 872, 198, 151669]
        var suffix: [Int32] = [151670, 151645, 198, 151644, 77091, 198]
        suffix += tokenizer.encodeSimple("language Chinese").map { Int32($0) }
        suffix.append(Self.asrText)

        let maxAudio = max(1, cfg.max_seq - prefix.count - suffix.count - 32)
        let clippedAudio = audioRows.count > maxAudio ? Array(audioRows.prefix(maxAudio)) : audioRows
        let rows = prefix.map(embed) + clippedAudio + suffix.map(embed)
        guard rows.count < cfg.max_seq else { return "" }

        var position = 0
        var done = 0
        while done < rows.count - 1 {
            let end = min(done + cfg.prefill, rows.count - 1)
            _ = try run(rows[done..<end], many, position: &position)
            done = end
        }
        var logits = try run(rows[(rows.count - 1)...], one, position: &position)
        let top3 = Self.topK(logits, k: 3).map { String(format: "%d:%.1f", $0.0, $0.1) }.joined(separator: ",")
        let embSample = embed(Self.asrText)
        let embMin = embSample.map(Float.init).min() ?? 0
        let embMax = embSample.map(Float.init).max() ?? 0
        var next = Self.argmax(logits)
        if next == Self.imEnd { next = Self.argmax(logits, skipping: Self.imEnd) }
        var generated: [Int32] = [next]
        var sameRun = 1

        while next != Self.imEnd, generated.count < 256, position < cfg.max_seq {
            let prev = next
            logits = try run([embed(next)][...], one, position: &position)
            next = Self.argmax(logits)
            generated.append(next)
            sameRun = (next == prev) ? sameRun + 1 : 1
            if sameRun >= 12 { break }
        }
        diagInfo += String(format: " emb=[%.2f,%.2f] top3=%@ toks=%@ n=%d",
                           embMin, embMax, top3,
                           generated.prefix(8).map(String.init).joined(separator: ","),
                           generated.count)
        let text = tokenizer.decode(generated.filter { $0 != Self.imEnd }.map { Int($0) })
        if let r = text.range(of: "<asr_text>") {
            return String(text[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func run(_ rows: ArraySlice<[Float16]>, _ input: DecInputs, position: inout Int) throws -> MLMultiArray {
        let n = rows.count, slots = input.slots, hidden = cfg.hidden_size, headDim = cfg.head_dim, maxSeq = cfg.max_seq
        let e = input.embeds.dataPointer.assumingMemoryBound(to: Float16.self)
        let c = input.cos.dataPointer.assumingMemoryBound(to: Float16.self)
        let s = input.sin.dataPointer.assumingMemoryBound(to: Float16.self)
        let m = input.mask.dataPointer.assumingMemoryBound(to: Float16.self)
        let w = input.write.dataPointer.assumingMemoryBound(to: Float16.self)

        let eRow = input.embeds.strides[1].intValue
        let cRow = input.cos.strides[2].intValue
        let sRow = input.sin.strides[2].intValue
        let mRow = input.mask.strides[2].intValue
        let wRow = input.write.strides[2].intValue
        let wCol = input.write.strides[3].intValue

        w.update(repeating: 0, count: maxSeq * wRow)
        for t in 0..<slots {
            let k = min(t, n - 1), p = position + k
            rows[rows.startIndex + k].withUnsafeBufferPointer {
                (e + t * eRow).update(from: $0.baseAddress!, count: hidden)
            }
            if t < n { w[p * wRow + t * wCol] = 1 }
            for i in 0..<headDim {
                let angle = Float(p) * invFreq[i % (headDim / 2)]
                c[t * cRow + i] = Float16(Foundation.cos(angle))
                s[t * sRow + i] = Float16(Foundation.sin(angle))
            }
            let row = m + t * mRow
            row.update(repeating: 0, count: p + 1)
            if p + 1 < maxSeq {
                (row + p + 1).update(repeating: -10000, count: maxSeq - p - 1)
            }
        }
        position += n
        var features: [String: MLFeatureValue] = [
            "input_embeds": .init(multiArray: input.embeds),
            "rope_cos": .init(multiArray: input.cos),
            "rope_sin": .init(multiArray: input.sin),
            "attention_mask": .init(multiArray: input.mask),
            "write_mask": .init(multiArray: input.write),
        ]
        for (i, part) in parts.enumerated() {
            let output = try (slots == 1 ? part.decode : part.prefill)
                .prediction(from: MLDictionaryFeatureProvider(dictionary: features), using: states[i])
            if i == parts.count - 1 {
                return output.featureValue(for: "logits")!.multiArrayValue!
            }
            features["input_embeds"] = output.featureValue(for: "hidden_state")!
        }
        fatalError("decoder parts empty")
    }

    private static func argmax(_ logits: MLMultiArray, skipping skip: Int32? = nil) -> Int32 {
        let n = logits.shape.last!.intValue
        let stride = logits.strides.last!.intValue
        let p = logits.dataPointer.assumingMemoryBound(to: Float16.self)
        var best: Int32 = 0
        var top = -Float.infinity
        for i in 0..<n where Int32(i) != skip {
            let v = Float(p[i * stride])
            if v > top { top = v; best = Int32(i) }
        }
        return best
    }

    private static func topK(_ logits: MLMultiArray, k: Int) -> [(Int32, Float)] {
        let n = logits.shape.last!.intValue
        let stride = logits.strides.last!.intValue
        let p = logits.dataPointer.assumingMemoryBound(to: Float16.self)
        var top: [(Int32, Float)] = []
        top.reserveCapacity(k + 1)
        for i in 0..<n {
            let v = Float(p[i * stride])
            if top.count < k || v > top.last!.1 {
                top.append((Int32(i), v))
                top.sort { $0.1 > $1.1 }
                if top.count > k { top.removeLast() }
            }
        }
        return top
    }
}

/// 本机离线语音识别（Qwen3-ASR-0.6B CoreML-ANE，需要 iOS 18+）。
final class Qwen3AneAsr: @unchecked Sendable {
    static let shared = Qwen3AneAsr()
    var log: ((String) -> Void)?

    static var isSupported: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    private let q = DispatchQueue(label: "voicekb.qwen3ane", qos: .userInitiated)
    private var runnerBox: AnyObject?
    private var open = false
    private var pcm: [Float] = []
    private var onText: ((String?, Bool, String?) -> Void)?
    private static let maxSamples = 16_000 * 90

    private static let triesKey = "qwen3AneTries"
    var gaveUp: Bool { UserDefaults.standard.integer(forKey: Self.triesKey) >= 3 }
    func resetTries() { UserDefaults.standard.set(0, forKey: Self.triesKey) }
    private func arm() { UserDefaults.standard.set(UserDefaults.standard.integer(forKey: Self.triesKey) + 1, forKey: Self.triesKey) }

    @available(iOS 18.0, *)
    private func load(_ dir: URL) -> Qwen3AneRunner? {
        if let r = runnerBox as? Qwen3AneRunner { return r }
        guard !gaveUp else { return nil }
        arm()
        let t = Date()
        do {
            let r = try Qwen3AneRunner(dir: dir)
            runnerBox = r
            resetTries()
            log?(String(format: "Qwen3-ASR ANE 模型加载 %.1f 秒 (sha=%@)", Date().timeIntervalSince(t), r.integrityReport))
            return r
        } catch {
            log?("Qwen3-ASR ANE 加载失败：\(error.localizedDescription)")
            return nil
        }
    }

    func preload(dir: URL) {
        guard #available(iOS 18.0, *) else { return }
        q.async { [self] in _ = load(dir) }
    }

    func unload() {
        q.async { [self] in if !open { runnerBox = nil } }
    }

    func begin(dir: URL, onText: @escaping (String?, Bool, String?) -> Void) {
        guard #available(iOS 18.0, *) else {
            onText(nil, true, "Qwen3-ASR ANE 需要 iOS 18 或以上系统")
            return
        }
        q.async { [self] in
            guard load(dir) != nil else {
                onText(nil, true, "Qwen3-ASR ANE 模型加载失败")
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
        guard #available(iOS 18.0, *) else { return }
        q.async { [self] in
            guard open, let r = runnerBox as? Qwen3AneRunner else { return }
            open = false
            let samples = pcm
            pcm.removeAll(keepingCapacity: false)
            let audioSec = Double(samples.count) / 16_000
            let cb = onText
            onText = nil

            guard samples.count >= 2400, !CohereAsr.isSilence(samples) else {
                resetTries()
                cb?("", true, nil)
                return
            }

            let t = Date()
            // 每段最多 22 秒（约 286 个音频 token，给输出留足空间不超 512 上限）
            let chunks = CohereAsr.splitChunks(samples, maxLen: 16_000 * 22)
            var parts: [String] = []
            do {
                for ch in chunks {
                    let s = AsrText.clean(try r.transcribe(ch))
                    if !s.isEmpty { parts.append(s) }
                }
                let out = AsrText.clean(parts.joined())
                let spent = Date().timeIntervalSince(t)
                resetTries()
                log?(String(format: "Qwen3-ASR ANE 说了 %.1f 秒，解码用 %.2f 秒 [%@]", audioSec, spent, r.diagInfo))
                cb?(out, true, nil)
            } catch {
                resetTries()
                log?("Qwen3-ASR ANE 解码失败：\(error.localizedDescription)")
                cb?(nil, true, "Qwen3-ASR ANE 解码失败")
            }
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
}
