import CryptoKit
import SwiftUI

/// 支持的本机离线识别引擎
enum LocalAsrKind: String, CaseIterable {
    case xasr
    case cohere
    case qwen3

    var folderId: String {
        switch self {
        case .xasr: return "x-asr-480-v1"
        case .cohere: return "cohere-nano-int8-v1"
        case .qwen3: return "qwen3-asr-0.6b-ane-v1"
        }
    }

    var displayName: String {
        switch self {
        case .xasr: return "X-ASR"
        case .cohere: return "Cohere 2 Nano"
        case .qwen3: return "Qwen3-ASR ANE"
        }
    }

    var sizeLabel: String {
        switch self {
        case .xasr: return "162 MB"
        case .cohere: return "910 MB"
        case .qwen3: return "1.05 GB"
        }
    }

    /// Hugging Face 仓库名（xasr 走私有服务器，返回 nil）
    var hfRepo: String? {
        switch self {
        case .xasr: return nil
        case .cohere: return "csukuangfj/sherpa-onnx-cohere-transcribe-2.0-nano-int8"
        case .qwen3: return "xpchu/Qwen3-ASR-0.6B-CoreML-ANE"
        }
    }

    var gaveUp: Bool {
        switch self {
        case .xasr: return XAsr.shared.gaveUp
        case .cohere: return CohereAsr.shared.gaveUp
        case .qwen3: return Qwen3AneAsr.shared.gaveUp
        }
    }

    func resetTries() {
        switch self {
        case .xasr: XAsr.shared.resetTries()
        case .cohere: CohereAsr.shared.resetTries()
        case .qwen3: Qwen3AneAsr.shared.resetTries()
        }
    }

    var systemSupported: Bool {
        switch self {
        case .xasr, .cohere: return true
        case .qwen3: return Qwen3AneAsr.isSupported
        }
    }
}

/// 本机语音模型管理器：
/// - X-ASR（162 MB）：从芽音自有服务器分片断点续传
/// - Cohere 2 Nano（910 MB）与 Qwen3-ASR 0.6B ANE（1.05 GB）：直连中国境内极速镜像（hf-mirror.com 优先，huggingface.co 自动兜底）HTTP Range 断点续传
@MainActor
final class AsrModel: ObservableObject {
    static let shared = AsrModel()

    struct FileSpec {
        let name: String
        let size: Int
        let sha256: String?
    }

    /// 中国境内最快的 Hugging Face 镜像优先，直连兜底
    private static let mirrorHosts = [
        "https://hf-mirror.com",
        "https://huggingface.co",
    ]

    private static let specs: [LocalAsrKind: [FileSpec]] = [
        .xasr: [
            FileSpec(name: "tokens.txt", size: 58_806, sha256: "b818a60878b9aae978cbb8ad594acbd403d76d1af2e31ef4197c84e2dbdba27c"),
            FileSpec(name: "bpe.vocab", size: 69_594, sha256: "28fc94d67aae53d8c58010fcfb16fc8c2f8dd263e03f3490c98210e354e8f914"),
            FileSpec(name: "joiner.int8.onnx", size: 2_581_422, sha256: "aedb7fa697b2ab43f20499826fff7c997eea7d67db77be97769aeeeb726e63b3"),
            FileSpec(name: "decoder.onnx", size: 11_309_084, sha256: "a1cbc9eac2d5e3fb6617a218c67ad6daaa7f4e0fd225f08b2c22ab0413c8c257"),
            FileSpec(name: "encoder.int8.onnx", size: 155_278_641, sha256: "908596dcc137a73b95be908ca55e88caa1b3dbbe8027c171615f4b0609c5eb1e"),
        ],
        .cohere: [
            FileSpec(name: "tokens.txt", size: 207_432, sha256: nil),
            FileSpec(name: "cohere-decoder.int8.onnx", size: 199_935_724, sha256: "2cf352c3c11f894d5bee528a5adbaa66751dd541655996085e3fb0d7a52ed706"),
            FileSpec(name: "cohere-encoder.int8.onnx", size: 754_558_826, sha256: "7625f9d004119645e2060e4838ac89eeece62b7908d69b210a4d33af56723104"),
        ],
        .qwen3: [
            FileSpec(name: "config.json", size: 291, sha256: nil),
            FileSpec(name: "tokenizer_config.json", size: 12_487, sha256: nil),
            FileSpec(name: "merges.txt", size: 1_671_853, sha256: nil),
            FileSpec(name: "vocab.json", size: 2_776_833, sha256: nil),
            FileSpec(name: "encoder.mlmodelc/analytics/coremldata.bin", size: 243, sha256: "b7b2f965675599770536fa7ddd7ae03cf1142c83be8a3bc482df9aafdc77a2ef"),
            FileSpec(name: "encoder.mlmodelc/coremldata.bin", size: 410, sha256: "fcb4e95f7bfa666fe7cc1e3d20c0a8efd4d5fa8f9e9925598f41f604adb9e7cb"),
            FileSpec(name: "encoder.mlmodelc/model.mil", size: 256_500, sha256: nil),
            FileSpec(name: "encoder.mlmodelc/weights/weight.bin", size: 187_011_584, sha256: "10817f37129f6aee37cd9f58d648e177c78b4ae49c257ad27760ccf53a2f5f36"),
            FileSpec(name: "decoder_part1.mlmodelc/analytics/coremldata.bin", size: 243, sha256: "f7776ea953946df25fa3bc07690ec571f79f3a13c6279dcc6e288dd506abb401"),
            FileSpec(name: "decoder_part1.mlmodelc/coremldata.bin", size: 2_262, sha256: "8380b46875a2970bff20f23c1169554cfdda7a4f5d8b8f62305934d64e1cdc9b"),
            FileSpec(name: "decoder_part1.mlmodelc/model.mil", size: 776_878, sha256: nil),
            FileSpec(name: "decoder_part1.mlmodelc/weights/weight.bin", size: 220_638_208, sha256: "cbe0c311025afcb7c7492060dd649ee900fb97f477e42b65ea27918299032b60"),
            FileSpec(name: "decoder_part2.mlmodelc/analytics/coremldata.bin", size: 243, sha256: "bbfbf71c9da373cf802138fd9687da0865d274f0aaa27e6c89608381b87fc120"),
            FileSpec(name: "decoder_part2.mlmodelc/coremldata.bin", size: 2_251, sha256: "d8479ce21e541157b3ecba01c29e531a158ffaa9c95af7068af8e60cd5b6e18d"),
            FileSpec(name: "decoder_part2.mlmodelc/model.mil", size: 784_680, sha256: nil),
            FileSpec(name: "decoder_part2.mlmodelc/weights/weight.bin", size: 376_830_720, sha256: "1b2d078d7f3d90c66344327e08b751d342f240968c8d5d77b653bfd444196c87"),
            FileSpec(name: "embeddings.bin", size: 311_164_928, sha256: "e80150119fa5f7e56e85aed64c3a02d5c78eb7a37cfdcb973d0987316f15bee2"),
        ],
    ]

    private static let serverChunk = 4 << 20

    @Published private(set) var ready = false
    @Published private(set) var status = "未下载"
    @Published private(set) var progress: Double = 0
    @Published private(set) var downloading: LocalAsrKind? = nil

    private var downloadTask: Task<Void, Never>?

    private var baseDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("asr")
    }

    func dir(for kind: LocalAsrKind) -> URL {
        baseDir.appendingPathComponent(kind.folderId)
    }

    var selectedKind: LocalAsrKind? {
        let raw = UserDefaults.standard.string(forKey: "asrEngine") ?? "xasr"
        return LocalAsrKind(rawValue: raw)
    }

    /// 兼容旧属性：指向当前选中本地模型的目录（若选苹果则默认返回 xasr 目录）
    var dir: URL { dir(for: selectedKind ?? .xasr) }

    /// 当前选中的本地引擎是否可用
    var activeLocalKind: LocalAsrKind? {
        guard let k = selectedKind, k.systemSupported, isReady(k), !k.gaveUp else { return nil }
        return k
    }

    var usable: Bool { activeLocalKind != nil }

    func isReady(_ kind: LocalAsrKind) -> Bool {
        guard let list = Self.specs[kind] else { return false }
        let d = dir(for: kind)
        return list.allSatisfy { size(d.appendingPathComponent($0.name)) == $0.size }
    }

    private init() {
        refreshStatus()
    }

    func refreshStatus() {
        guard let k = selectedKind else {
            ready = false
            status = "使用苹果识别"
            progress = 0
            return
        }
        if !k.systemSupported {
            ready = false
            status = "需要 iOS 18 及以上"
            progress = 0
            return
        }
        if isReady(k) {
            ready = true
            status = "已就绪（\(k.sizeLabel)）"
            progress = 1
        } else if downloading == k {
            ready = false
        } else {
            ready = false
            let (done, total) = downloadedBytes(for: k)
            if done > 0 && total > 0 {
                progress = Double(done) / Double(total)
                status = "已下 \(done * 100 / total)%（点此继续）"
            } else {
                progress = 0
                status = "未下载（约 \(k.sizeLabel)）"
            }
        }
    }

    private func downloadedBytes(for kind: LocalAsrKind) -> (Int, Int) {
        guard let list = Self.specs[kind] else { return (0, 0) }
        let d = dir(for: kind)
        var done = 0, total = 0
        for f in list {
            total += f.size
            let u = d.appendingPathComponent(f.name)
            let s = size(u)
            if s == f.size {
                done += f.size
            } else {
                let ps = size(u.appendingPathExtension("part"))
                if ps > 0 { done += min(ps, f.size) }
            }
        }
        return (done, total)
    }

    private func size(_ u: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.intValue ?? -1
    }

    var allowCellularDownload: Bool {
        UserDefaults.standard.bool(forKey: "allowCellularDownload")
    }

    /// 打开 App、切引擎时调用；默认仅 Wi-Fi 下载，打开「允许数据流量下载」后也可走蜂窝网络
    func ensure(userInitiated: Bool = false) {
        refreshStatus()
        guard let kind = selectedKind, kind.systemSupported else { return }
        if isReady(kind) {
            Task { @MainActor in
                if Dictation.shared.engineRunning { Dictation.shared.preloadLocal() }
            }
            return
        }
        if downloading == kind { return }
        // 切换引擎时先停掉上一个引擎的下载
        if downloading != nil { cancelDownload() }
        // 900MB+ 大模型在用户切过来或点按钮时立即开下（支持国内镜像断点续传）
        downloading = kind
        status = "连接国内镜像中…"
        downloadTask = Task {
            defer {
                if self.downloading == kind { self.downloading = nil }
                self.refreshStatus()
            }
            let t = Date()
            do {
                let targetDir = dir(for: kind)
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                var d = targetDir, v = URLResourceValues()
                v.isExcludedFromBackup = true
                try? d.setResourceValues(v)

                guard let files = Self.specs[kind] else { return }
                let total = files.reduce(0) { $0 + $1.size }
                var before = 0
                let allowCellular = allowCellularDownload
                for f in files {
                    try Task.checkCancellation()
                    if kind == .xasr {
                        try await fetchFromServer(kind: kind, f: f, before: before, total: total, allowCellular: allowCellular)
                    } else {
                        try await fetchFromMirror(kind: kind, f: f, before: before, total: total, allowCellular: allowCellular)
                    }
                    before += f.size
                }
                if selectedKind == kind {
                    ready = true
                    progress = 1
                    status = "已就绪（\(kind.sizeLabel)）"
                }
                Dictation.shared.log(String(format: "%@ 模型下载完成，用了 %.0f 秒", kind.displayName, Date().timeIntervalSince(t)))
                if Dictation.shared.engineRunning { Dictation.shared.preloadLocal() }
            } catch is CancellationError {
                Dictation.shared.log("\(kind.displayName) 下载已暂停")
            } catch {
                let noWifi = (error as? URLError)?.networkUnavailableReason != nil
                if selectedKind == kind {
                    status = noWifi ? "仅限 Wi-Fi（可开启数据流量下载）" : "下载中断，点击继续（支持断点续传）"
                }
                Dictation.shared.log("\(kind.displayName) 模型没下完：\(error.localizedDescription)")
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloading = nil
        refreshStatus()
    }

    func removeModel(_ kind: LocalAsrKind) {
        if downloading == kind { cancelDownload() }
        switch kind {
        case .xasr: XAsr.shared.unload()
        case .cohere: CohereAsr.shared.unload()
        case .qwen3: Qwen3AneAsr.shared.unload()
        }
        try? FileManager.default.removeItem(at: dir(for: kind))
        refreshStatus()
        Dictation.shared.log("已删除 \(kind.displayName) 本地模型")
    }

    // MARK: - X-ASR 自有服务器分片下载

    private func fetchFromServer(kind: LocalAsrKind, f: FileSpec, before: Int, total: Int, allowCellular: Bool) async throws {
        let fm = FileManager.default
        let url = dir(for: kind).appendingPathComponent(f.name)
        let part = url.appendingPathExtension("part")
        if size(url) == f.size { return }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        let h = try FileHandle(forWritingTo: part)
        defer { try? h.close() }
        var off = Int(try h.seekToEnd())
        while off < f.size {
            try Task.checkCancellation()
            let d = try await Server.modelChunk("\(kind.folderId)/\(f.name)", off: off, len: min(Self.serverChunk, f.size - off), allowCellular: allowCellular)
            guard !d.isEmpty else { throw Server.Fail(msg: "服务器没给数据") }
            try h.write(contentsOf: d)
            off += d.count
            updateProgress(kind: kind, done: before + off, total: total, via: "服务器")
        }
        if let want = f.sha256 {
            guard await Self.sha256(part) == want else {
                try? fm.removeItem(at: part)
                throw Server.Fail(msg: "\(f.name) 校验没过")
            }
        }
        if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
        try fm.moveItem(at: part, to: url)
    }

    // MARK: - 国内镜像（hf-mirror 优先 + huggingface 兜底）流式 Range 断点续传

    private func fetchFromMirror(kind: LocalAsrKind, f: FileSpec, before: Int, total: Int, allowCellular: Bool) async throws {
        guard let repo = kind.hfRepo else { return }
        let fm = FileManager.default
        let url = dir(for: kind).appendingPathComponent(f.name)
        let part = url.appendingPathExtension("part")
        if size(url) == f.size { return }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }

        var lastError: Error = Server.Fail(msg: "镜像下载失败")
        for host in Self.mirrorHosts {
            try Task.checkCancellation()
            let encoded = f.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? f.name
            guard let remote = URL(string: "\(host)/\(repo)/resolve/main/\(encoded)") else { continue }
            let via = host.contains("hf-mirror") ? "国内镜像" : "直连"
            do {
                try await streamFile(remote: remote, part: part, expectSize: f.size, kind: kind, before: before, total: total, via: via, allowCellular: allowCellular)
                if let want = f.sha256 {
                    guard await Self.sha256(part) == want else {
                        try? fm.removeItem(at: part)
                        throw Server.Fail(msg: "\(f.name) 校验没过")
                    }
                }
                if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
                try fm.moveItem(at: part, to: url)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                Dictation.shared.log("\(via)下载 \(f.name) 失败，尝试切换节点：\(error.localizedDescription)")
            }
        }
        throw lastError
    }

    private func streamFile(remote: URL, part: URL, expectSize: Int, kind: LocalAsrKind, before: Int, total: Int, via: String, allowCellular: Bool) async throws {
        let h = try FileHandle(forWritingTo: part)
        defer { try? h.close() }
        var off = Int(try h.seekToEnd())
        if off > expectSize {
            try h.truncate(atOffset: 0)
            off = 0
        }
        if off == expectSize { return }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 300
        cfg.allowsCellularAccess = allowCellular
        cfg.allowsExpensiveNetworkAccess = allowCellular
        cfg.allowsConstrainedNetworkAccess = allowCellular
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        let chunkSize = 8 << 20      // 8 MB 分片 Range 断点续传：跑满国内宽带且内存恒定 8 MB
        while off < expectSize {
            try Task.checkCancellation()
            let end = min(off + chunkSize - 1, expectSize - 1)
            var req = URLRequest(url: remote)
            req.setValue("VoiceKB/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            req.setValue("bytes=\(off)-\(end)", forHTTPHeaderField: "Range")

            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw Server.Fail(msg: "无效响应")
            }
            if http.statusCode == 206 {
                guard !data.isEmpty else { throw Server.Fail(msg: "分片为空") }
                if let cr = http.value(forHTTPHeaderField: "Content-Range"), !cr.hasPrefix("bytes \(off)-") {
                    throw Server.Fail(msg: "分片偏移不符（\(cr)）")
                }
                try h.write(contentsOf: data)
                off += data.count
            } else if http.statusCode == 200 {
                // 服务器直接返回整文件（通常很小如 config.json / analytics）
                try h.truncate(atOffset: 0)
                try h.seek(toFileOffset: 0)
                try h.write(contentsOf: data)
                off = data.count
                updateProgress(kind: kind, done: before + off, total: total, via: via)
                break
            } else {
                throw Server.Fail(msg: "HTTP \(http.statusCode)")
            }
            updateProgress(kind: kind, done: before + off, total: total, via: via)
        }
        guard off == expectSize else {
            throw Server.Fail(msg: "文件大小不符（\(off)/\(expectSize)）")
        }
    }

    private func updateProgress(kind: LocalAsrKind, done: Int, total: Int, via: String) {
        guard selectedKind == kind, total > 0 else { return }
        let pct = min(100, done * 100 / total)
        progress = Double(done) / Double(total)
        let doneMB = Double(done) / 1_048_576
        let totalMB = Double(total) / 1_048_576
        status = String(format: "%@下载中 %d%%（%.0f/%.0f MB）", via, pct, doneMB, totalMB)
    }

    private nonisolated static func sha256(_ u: URL) async -> String {
        await Task.detached {
            guard let h = try? FileHandle(forReadingFrom: u) else { return "" }
            defer { try? h.close() }
            var s = SHA256()
            while let d = try? h.read(upToCount: 1 << 20), !d.isEmpty { s.update(data: d) }
            return s.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}
