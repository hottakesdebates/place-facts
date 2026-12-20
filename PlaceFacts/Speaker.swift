import AVFoundation
import Foundation

/// Reads text out loud. The sound goes to the glasses when they are the phone's audio output.
@MainActor
final class Speaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var speaking = false

    private let synthesizer = AVSpeechSynthesizer()
    private lazy var voice = Self.bestVoice()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Lines queue up: a new one waits for the one before it.
    func say(_ text: String) {
        let line = AVSpeechUtterance(string: text)
        line.voice = voice
        speaking = true
        synthesizer.speak(line)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        speaking = false
    }

    func waitUntilDone() async {
        repeat {
            try? await Task.sleep(nanoseconds: 500_000_000)
        } while synthesizer.isSpeaking
        speaking = false
    }

    /// A downloaded high quality English voice when there is one, otherwise the standard voice.
    private static func bestVoice() -> AVSpeechSynthesisVoice? {
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
        return english.first { $0.quality == .premium }
            ?? english.first { $0.quality == .enhanced }
            ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.speaking = self.synthesizer.isSpeaking
        }
    }
}
