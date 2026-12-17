/// 音频会话的策略与 AVFoundation 分离，便于验证后台待命不会启用会压低媒体的语音处理。
enum RecordingAudioPolicy {
    static func useVoiceProcessing(capturing: Bool, denoise: Bool, nativeEcho: Bool, builtInOutput: Bool) -> Bool {
        capturing && denoise && !nativeEcho && builtInOutput
    }
}
