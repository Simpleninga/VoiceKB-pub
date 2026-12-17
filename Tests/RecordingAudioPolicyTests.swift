import XCTest
@testable import VoiceKB

final class RecordingAudioPolicyTests: XCTestCase {
    func testOnlyActiveDictationUsingOlderBuiltInAudioEnablesVoiceProcessing() {
        for capturing in [false, true] {
            for denoise in [false, true] {
                for nativeEcho in [false, true] {
                    for builtInOutput in [false, true] {
                        let fallback = RecordingAudioPolicy.useVoiceProcessing(
                            capturing: capturing, denoise: denoise, nativeEcho: nativeEcho, builtInOutput: builtInOutput
                        )
                        XCTAssertEqual(fallback, capturing && denoise && !nativeEcho && builtInOutput)
                    }
                }
            }
        }
    }
}
