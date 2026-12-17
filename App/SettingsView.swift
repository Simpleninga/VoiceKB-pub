import SwiftUI

/// 设置页：系统 Form 形态（分组列表 + 彩色图标 + 开关）。
/// 所有 @AppStorage 的 key 跟旧版首页完全一致，老用户的设置原样保留。
struct SettingsView: View {
    @ObservedObject var d: Dictation
    @ObservedObject private var model = AsrModel.shared
    @AppStorage("asrEngine") private var engine = "xasr"
    @AppStorage("keepMin") private var keepMin = 30
    @AppStorage("onDevice") private var onDevice = false
    @AppStorage("polish") private var polish = true
    @AppStorage("denoise") private var denoise = true
    @AppStorage("style") private var style = "light"
    @AppStorage("allowCellularDownload") private var allowCellularDownload = false
    @State private var serviceMsg = "检查中…"
    @State private var pendingDelete: LocalAsrKind? = nil

    private var selectedLocal: LocalAsrKind? { LocalAsrKind(rawValue: engine) }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    IconBadge(systemImage: "waveform", color: Brand.green)
                    Picker("后台待命时长", selection: $keepMin) {
                        Text("不待命").tag(0)
                        Text("5 分钟").tag(5)
                        Text("30 分钟").tag(30)
                        Text("60 分钟").tag(60)
                        Text("一直开").tag(-1)
                    }
                    .pickerStyle(.menu)
                }

                HStack(spacing: 12) {
                    IconBadge(systemImage: "cpu", color: Color(uiColor: .systemTeal))
                    Picker("识别引擎", selection: $engine) {
                        Text("X-ASR（流式）").tag("xasr")
                        Text("Cohere 2 Nano（整句）").tag("cohere")
                        Text("Qwen3-ASR ANE（整句）").tag("qwen3")
                        Text("苹果").tag("apple")
                    }
                    .pickerStyle(.menu)
                }

                if let local = selectedLocal {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent {
                            Text(local.gaveUp ? "连续出错，暂用苹果识别" : model.status)
                                .foregroundStyle(model.ready && !local.gaveUp ? Brand.deep : Color.secondary)
                                .multilineTextAlignment(.trailing)
                        } label: {
                            HStack(spacing: 12) {
                                IconBadge(systemImage: "arrow.down.circle", color: Color(uiColor: .systemBlue))
                                Text("语音模型")
                            }
                        }

                        if model.downloading == local {
                            ProgressView(value: model.progress)
                                .tint(Brand.green)
                            HStack {
                                Spacer()
                                Button("暂停下载", role: .destructive) {
                                    model.cancelDownload()
                                }
                                .font(.footnote)
                            }
                        } else if !model.ready, local.systemSupported {
                            HStack {
                                Spacer()
                                Button(model.progress > 0 ? "继续下载" : "开始下载") {
                                    model.ensure(userInitiated: true)
                                }
                                .font(.footnote)
                            }
                        } else if model.ready {
                            HStack {
                                Spacer()
                                Button("删除模型释放空间", role: .destructive) {
                                    pendingDelete = local
                                }
                                .font(.footnote)
                            }
                        }
                    }

                    HStack(spacing: 12) {
                        IconBadge(systemImage: "antenna.radiowaves.left.and.right", color: Brand.green)
                        Toggle("允许数据流量下载", isOn: $allowCellularDownload)
                    }
                } else {
                    HStack(spacing: 12) {
                        IconBadge(systemImage: "iphone", color: Color(uiColor: .systemGray))
                        Toggle("只用本机识别", isOn: $onDevice)
                    }
                }
            } header: {
                Text("语音")
            } footer: {
                footerText
            }

            Section {
                HStack(spacing: 12) {
                    IconBadge(systemImage: "ear", color: Color(uiColor: .systemIndigo))
                    Toggle("背景降噪", isOn: $denoise)
                }

                NavigationLink {
                    LexiconView()
                } label: {
                    HStack(spacing: 12) {
                        IconBadge(systemImage: "character.book.closed", color: Brand.green)
                        Text("我的词库")
                    }
                }
            } header: {
                Text("识别")
            } footer: {
                Text("后台待命不会启用通话降噪。支持原生回声消除的 iPhone 优先用它；较旧机型用手机外放时，仅在听写中临时降噪，媒体可能略降。想转写外放声音时可关闭。")
            }

            Section {
                HStack(spacing: 12) {
                    IconBadge(systemImage: "sparkles", color: Color(uiColor: .systemPurple))
                    Toggle("说完润色", isOn: $polish)
                }

                if polish {
                    Picker("润色风格", selection: $style) {
                        Text("轻润色").tag("light")
                        Text("书面语").tag("formal")
                    }
                    .pickerStyle(.menu)

                    LabeledContent {
                        Text(serviceMsg)
                            .foregroundStyle(serviceMsg == "正常" ? Brand.deep : Color.secondary)
                    } label: {
                        HStack(spacing: 12) {
                            IconBadge(systemImage: "server.rack", color: Color(uiColor: .systemOrange))
                            Text("润色服务")
                        }
                    }
                }
            } header: {
                Text("润色")
            } footer: {
                Text("补标点、去口癖，约 1~2 秒")
            }

            Section {
                LabeledContent("版本", value: version)

                NavigationLink {
                    DiagnosticsView(d: d)
                } label: {
                    HStack(spacing: 12) {
                        IconBadge(systemImage: "stethoscope", color: Color(uiColor: .systemRed))
                        Text("诊断")
                    }
                }
            } header: {
                Text("关于")
            }
        }
        .navigationTitle("设置")
        .task {
            model.refreshStatus()
            serviceMsg = await Server.check() ?? "正常"
        }
        .onChange(of: engine) { _, _ in
            selectedLocal?.resetTries()
            model.ensure(userInitiated: true)
            if d.engineRunning { d.preloadLocal() }
        }
        .onChange(of: denoise) { _, _ in Dictation.shared.denoiseChanged() }
        .alert(
            "确认删除模型？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { target in
            Button("删除", role: .destructive) {
                model.removeModel(target)
                pendingDelete = nil
            }
            Button("取消", role: .cancel) {
                pendingDelete = nil
            }
        } message: { target in
            Text("将删除 \(target.displayName) 本地模型（约 \(target.sizeLabel)），之后如需使用需要重新下载。")
        }
    }

    @ViewBuilder
    private var footerText: some View {
        switch selectedLocal {
        case .xasr:
            Text("真流式边说边出字，中英混说准，支持热词。模型约 162MB，自动下载，下好之前先用苹果识别")
        case .cohere:
            Text("Cohere Transcribe 2 Nano（约 910MB）：整句离线识别，纯 CPU 极速、自带标点与去口水词。走中国境内镜像（hf-mirror）断点续传下载")
        case .qwen3:
            if Qwen3AneAsr.isSupported {
                Text("Qwen3-ASR 0.6B（约 1.05GB）：全量运行在苹果神经引擎（ANE），中英混说裸字错率极低。走中国境内镜像（hf-mirror）断点续传下载，首次加载需编译数秒")
            } else {
                Text("Qwen3-ASR CoreML-ANE 需要 iOS 18 或以上系统，当前设备不可用，将自动退回苹果识别")
            }
        case nil:
            Text(d.onDeviceOK ? "离线识别，声音不出手机" : "这台设备不支持，会走苹果云端")
        }
    }

    private var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1")
    }
}
