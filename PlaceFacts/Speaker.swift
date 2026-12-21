import AVFoundation
import Foundation

/// Reads text out loud, through the glasses when they are the phone's audio output.
///
/// With a Deepgram key it uses a natural voice from the internet. Without one, or when that fails,
/// it uses the phone's own voice.
@MainActor
final class Speaker: ObservableObject {
    /// Why the natural voice is not working, in plain words.
    @Published private(set) var problem: String?
    @Published var voice = UserDefaults.standard.string(forKey: "voice") ?? NaturalVoice.all[0].id {
        didSet { UserDefaults.standard.set(voice, forKey: "voice") }
    }

    /// Goes up with every stop, so anything still loading knows it is no longer wanted.
    private var round = 0
    private var waiting = 0
    private var last: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var synthesizer = AVSpeechSynthesizer()
    /// Short lines such as "Taking a look." are only fetched once.
    private var shortLines: [String: Data] = [:]

    var isTalking: Bool { waiting > 0 }

    /// Lines queue up: a new one waits for the one before it.
    func say(_ text: String) {
        let mine = round
        let before = last
        waiting += 1
        last = Task {
            await before?.value
            guard mine == round else { return }
            await speak(text, round: mine)
            if mine == round { waiting -= 1 }
        }
    }

    /// Silent at once, and forgets everything still in the queue.
    func stop() {
        round += 1
        waiting = 0
        last = nil
        player?.stop()
        player = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    func waitUntilDone() async {
        let mine = round
        while mine == round, waiting > 0 { await Self.pause(0.05) }
    }

    // MARK: - Speaking

    private func speak(_ text: String, round mine: Int) async {
        guard let key = SavedKey.voice.load() else {
            await speakWithPhone(text, round: mine)
            return
        }
        // Sentence by sentence, so it starts quickly. The next part loads while this one plays.
        let parts = Self.split(text)
        var next = parts.first.map { load($0, key: key) }
        for index in parts.indices {
            guard let loading = next else { return }
            do {
                let sound = try await loading.value
                guard mine == round else { return }
                next = index + 1 < parts.count ? load(parts[index + 1], key: key) : nil
                try await play(sound, round: mine)
                guard mine == round else { return }
                problem = nil
            } catch {
                guard mine == round else { return }
                problem = (error as? Problem)?.text ?? "The natural voice could not be reached."
                await speakWithPhone(parts[index...].joined(separator: " "), round: mine)
                return
            }
        }
    }

    private func load(_ text: String, key: String) -> Task<Data, Error> {
        let voice = self.voice
        let id = voice + text
        return Task {
            if let saved = shortLines[id] { return saved }
            let sound = try await NaturalVoice.sound(for: text, voice: voice, key: key)
            if text.count < 60 { shortLines[id] = sound }
            return sound
        }
    }

    private func play(_ sound: Data, round mine: Int) async throws {
        let player = try AVAudioPlayer(data: sound)
        self.player = player
        guard player.play() else { throw Problem("The natural voice could not be played.") }
        while mine == round, player.isPlaying { await Self.pause(0.03) }
    }

    private func speakWithPhone(_ text: String, round mine: Int) async {
        // A fresh one each time: a reused one can get stuck after being stopped.
        synthesizer = AVSpeechSynthesizer()
        let line = AVSpeechUtterance(string: text)
        line.voice = Self.bestPhoneVoice()
        synthesizer.speak(line)
        let giveUp = Date().addingTimeInterval(10 + Double(text.count) / 8)
        await Self.pause(0.3)
        while mine == round, synthesizer.isSpeaking, Date() < giveUp { await Self.pause(0.05) }
    }

    /// A downloaded high quality English voice when there is one, otherwise the standard voice.
    private static func bestPhoneVoice() -> AVSpeechSynthesisVoice? {
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
        return english.first { $0.quality == .premium }
            ?? english.first { $0.quality == .enhanced }
            ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    /// The first sentence alone, then bigger pieces.
    private static func split(_ text: String) -> [String] {
        var parts: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in
            guard let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty else { return }
            let limit = parts.count <= 1 ? 40 : 300
            if let current = parts.last, current.count < limit, current.count + sentence.count < 1_500 {
                parts[parts.count - 1] = current + " " + sentence
            } else {
                parts.append(sentence)
            }
        }
        return parts.isEmpty ? [text] : parts
    }

    private static func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Deepgram's Aura voices.
struct NaturalVoice: Identifiable {
    let id: String
    let name: String

    static let all = [
        NaturalVoice(id: "aura-2-helena-en", name: "Helena, warm and friendly"),
        NaturalVoice(id: "aura-2-thalia-en", name: "Thalia, clear and lively"),
        NaturalVoice(id: "aura-2-cordelia-en", name: "Cordelia, soft and polite"),
        NaturalVoice(id: "aura-2-aries-en", name: "Aries, warm and energetic"),
    ]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral // nothing cached on disk
        config.timeoutIntervalForRequest = 8
        return URLSession(configuration: config)
    }()

    static func sound(for text: String, voice: String, key: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://api.deepgram.com/v1/speak?model=\(voice)&encoding=mp3")!)
        request.httpMethod = "POST"
        request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["text": text])
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return data
        case 401, 403: throw Problem("Deepgram did not accept the voice key. Paste it again in Setup.")
        case 402: throw Problem("Your Deepgram credit is used up.")
        case 429: throw Problem("Deepgram is getting too many requests. Try again in a minute.")
        case let status: throw Problem("The natural voice returned error \(status).")
        }
    }
}
