import AVFoundation
import Foundation
import ImageIO
import UIKit

/// Runs a session: a tap, listening, a photo when needed, Claude, and speech.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum Phase {
        case off, starting, ready, listening, looking, thinking, talking, stopping
    }

    let glasses = GlassesLink()
    let speaker = Speaker()
    let conversation = Conversation()
    private let ear = Ear()
    private let sounds = Sounds()
    private let mediaTaps = MediaTaps()
    private let location = LocationHelper()

    @Published private(set) var phase: Phase = .off
    /// True from Start until Stop: microphone on, glasses connected, taps work.
    @Published private(set) var live = false
    @Published private(set) var problem: String?
    /// What you are saying, while you say it.
    @Published private(set) var hearing = ""
    @Published private(set) var photo: UIImage?
    @Published private(set) var micName = "off"
    /// Optional place name. Forgotten when the app closes, so an old place never misleads Claude.
    @Published var placeName = ""
    @Published var useLocation = UserDefaults.standard.bool(forKey: "useLocation") {
        didSet {
            UserDefaults.standard.set(useLocation, forKey: "useLocation")
            if useLocation { location.askPermission() }
            if live { useLocation ? location.start() : location.stop() }
        }
    }

    /// Go quiet when you talk over it.
    @Published var stopWhenITalk = UserDefaults.standard.object(forKey: "stopWhenITalk") as? Bool ?? true {
        didSet { UserDefaults.standard.set(stopWhenITalk, forKey: "stopWhenITalk") }
    }

    private var booted = false
    private var canListen = false
    private var turn: Task<Void, Never>?
    private var watcher = UUID()
    private var lastTap = Date.distantPast
    private var lastUse = Date()
    /// A double tap while Claude was talking: stop, and listen again.
    private var interrupted = false
    /// A single tap: just stop.
    private var hushed = false
    /// A tap while Claude was thinking: do not say the answer.
    private var dropped = false

    /// A session nobody uses ends by itself, to save the battery of the glasses and the phone.
    private static let sleepAfter: TimeInterval = 30 * 60

    func boot() {
        guard !booted else { return }
        booted = true
        if let error = SDKBoot.configError {
            problem = "Meta's glasses software did not start: \(error)"
            return
        }
        glasses.onDoubleTap = { [weak self] in self?.tap() }
        glasses.onSingleTap = { [weak self] in self?.hush() }
        mediaTaps.onDoubleTap = { [weak self] in self?.tap() }
        mediaTaps.onSingleTap = { [weak self] in self?.hush() }
        ear.onPartial = { [weak self] in
            // While it talks, the microphone may hear the app itself.
            if self?.phase == .listening { self?.hearing = $0 }
        }
        ear.onInterrupted = { [weak self] in self?.hush() }
        glasses.startMonitoring()
    }

    // MARK: - Starting and stopping

    func start() {
        Task { await startLive(greet: true) }
    }

    @discardableResult
    private func startLive(greet: Bool) async -> Bool {
        if live { return true }
        guard phase == .off else { return false }
        guard SavedKey.claude.load() != nil else {
            problem = "Add your Claude API key first. Tap Setup."
            return false
        }
        phase = .starting
        problem = nil
        // iOS only lets the microphone start while the app is on screen.
        for _ in 0..<30 where UIApplication.shared.applicationState != .active {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        canListen = await Ear.askPermission()
        if canListen {
            do {
                try await ear.open()
            } catch {
                ear.close()
                canListen = false
                problem = (error as? Problem)?.text ?? "The microphone did not start: \(error.localizedDescription)"
            }
        } else {
            problem = "I can't hear you yet. Allow the microphone and speech recognition for Place Facts in iPhone Settings."
        }
        if !canListen { playOnly() }
        micName = canListen ? ear.micName : "off"
        sounds.startSilence()
        mediaTaps.start()
        if useLocation { location.start() }

        // Right after launch the SDK needs a moment to remember that it is connected.
        for _ in 0..<50 where !glasses.isRegistered {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let linked = await glasses.openSession()
        live = true
        lastUse = Date()
        phase = .ready
        watch()
        if !linked {
            problem = glasses.isRegistered
                ? "I can't reach your glasses, so taps and photos won't work yet. I'll keep trying."
                : "Your glasses are not connected to this app. Tap Setup, then Connect glasses."
        }
        if greet {
            speaker.say(linked ? "Ready. Double tap your glasses and talk to me." : "I can't reach your glasses yet.")
        }
        return true
    }

    func stop() {
        guard live else { return }
        Task { await stopLive() }
    }

    private func stopLive() async {
        guard live else { return }
        live = false
        phase = .stopping
        ear.cancel()
        speaker.stop()
        await turn?.value
        phase = .stopping
        // The glasses first, then the sound: changing the sound during a session can make them drop it.
        await glasses.shutDown()
        location.stop()
        mediaTaps.stop()
        sounds.stopSilence()
        ear.close()
        micName = "off"
        phase = .off
    }

    /// Brings the glasses back when the link drops, and ends a session nobody uses.
    private func watch() {
        let mine = UUID()
        watcher = mine
        Task {
            var misses = 0
            var nextTry = Date()
            while live, watcher == mine {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard live, watcher == mine else { return }
                guard phase == .ready else { continue }
                if Date().timeIntervalSince(lastUse) > Self.sleepAfter {
                    speaker.say("I'm going to sleep now. Open Place Facts when you need me.")
                    await speaker.waitUntilDone()
                    if phase == .ready { await stopLive() }
                    return
                }
                if glasses.sessionOpen {
                    misses = 0
                    continue
                }
                guard glasses.isRegistered, !glasses.busy, Date() >= nextTry else { continue }
                if await glasses.openSession() {
                    misses = 0
                    problem = nil
                } else {
                    misses += 1
                    nextTry = Date().addingTimeInterval(min(120, 10 * pow(2, Double(misses))))
                    if misses == 3 {
                        problem = "I lost your glasses. Switch them off and on again with the little switch, and I'll reconnect."
                        speaker.say("I lost the link to your glasses. Try switching them off and on.")
                    }
                }
            }
        }
    }

    // MARK: - Taps

    /// A double tap on the glasses, the Talk button or the Action Button.
    func tap() {
        // The same tap can arrive by two routes.
        guard Date().timeIntervalSince(lastTap) > 1.2 else { return }
        lastTap = Date()
        lastUse = Date()
        switch phase {
        case .off:
            Task { if await startLive(greet: false) { beginTurn() } }
        case .ready:
            beginTurn()
        case .talking:
            interrupted = true
            speaker.stop()
        case .listening:
            ear.cancel()
        case .looking, .thinking:
            drop()
        case .starting, .stopping:
            break
        }
    }

    /// Be quiet. Also what a single tap on the glasses does.
    func hush() {
        switch phase {
        case .talking:
            hushed = true
            speaker.stop()
        case .listening:
            hushed = true
            ear.cancel()
        case .looking, .thinking:
            drop()
        case .ready:
            speaker.stop()
        case .off, .starting, .stopping:
            break
        }
    }

    private func drop() {
        guard !dropped else { return }
        dropped = true
        speaker.stop()
        sounds.playDone()
    }

    // MARK: - Talking back and forth

    private func beginTurn() {
        guard phase == .ready else { return }
        speaker.stop()
        problem = nil
        phase = .listening
        turn = Task {
            await converse()
            hearing = ""
            lastUse = Date()
            if live { phase = .ready }
        }
    }

    /// Listens, answers, and listens again until nobody says anything.
    private func converse() async {
        var tapped = true
        /// What you said over the last answer.
        var cutIn: String?
        while live {
            interrupted = false
            hushed = false
            dropped = false
            var question: String?
            if let words = cutIn {
                question = words
                cutIn = nil
            } else if canListen {
                switch await hear(patience: tapped ? 3 : 7) {
                case .cancelled:
                    sounds.playDone()
                    return
                case .silence:
                    // A tap and no words means "what am I looking at?". Silence after an answer means we're done.
                    if !tapped {
                        sounds.playDone()
                        return
                    }
                case .words(let words):
                    question = words
                }
            } else if !tapped {
                return
            }
            guard live else { return }

            if let words = question {
                if Phrases.goodbye.match(words) {
                    sounds.playDone()
                    return
                }
                if Phrases.holdOn.match(words) {
                    tapped = false
                    continue
                }
                // "What am I looking at?" on its own: ask for context first, then take the photo.
                if Self.needsEyes(words), words.split(separator: " ").count <= 10 {
                    guard let full = await addContext(to: words) else {
                        sounds.playDone()
                        return
                    }
                    question = full
                }
            }

            do {
                let answer = try await answer(question)
                guard live, !dropped else { return }
                cutIn = await sayAloud(answer)
            } catch {
                guard live, !dropped else { return }
                await report(error)
                return
            }
            if hushed { return }
            tapped = interrupted
        }
    }

    private func hear(patience: TimeInterval, pause: TimeInterval = 1.6) async -> Ear.Heard {
        phase = .listening
        hearing = ""
        sounds.playListening()
        try? await Task.sleep(nanoseconds: 300_000_000)
        return await ear.listen(patience: patience, pause: pause, hints: placeName.isEmpty ? [] : [placeName])
    }

    /// Lets you say more before the photo. Silence, "no" or a double tap means "go ahead".
    /// - Returns: the question with the context, or nil when you changed your mind.
    private func addContext(to question: String) async -> String? {
        phase = .talking
        speaker.say("Okay. Any context?")
        await speaker.waitUntilDone()
        guard live, !hushed else { return nil }
        switch await hear(patience: 4, pause: 2.5) {
        case .cancelled:
            return hushed ? nil : question
        case .silence:
            return question
        case .words(let words):
            if Phrases.changedMind.match(words) { return nil }
            return Phrases.nothingToAdd.match(words) ? question : "\(question) Context: \(words)"
        }
    }

    /// Typed in the app. Works with or without a session.
    func ask(typed text: String) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        single { try await self.answer(question) }
    }

    /// A picture that is already on the phone. The current location is left out: the photo may be older.
    func ask(aboutLibraryPhoto data: Data) {
        single {
            guard let jpeg = Self.shrink(data) else { throw Problem("That photo could not be read. Try another one.") }
            self.photo = UIImage(data: jpeg)
            self.phase = .thinking
            return try await self.conversation.ask(
                "Here is a photo from my phone. What is this? Tell me about it.",
                context: await self.context(withLocation: false), photo: jpeg, look: nil)
        }
    }

    /// One question and one answer, without listening afterwards.
    private func single(_ work: @escaping @MainActor () async throws -> String) {
        guard phase == .off || phase == .ready else { return }
        guard SavedKey.claude.load() != nil else {
            problem = "Add your Claude API key first. Tap Setup."
            return
        }
        speaker.stop()
        problem = nil
        interrupted = false
        hushed = false
        dropped = false
        phase = .thinking
        if !live { playOnly() }
        let background = BackgroundTime()
        background.begin()
        turn = Task {
            do {
                let answer = try await work()
                if !dropped { await say(answer) }
            } catch {
                if !dropped { await report(error) }
            }
            background.end()
            lastUse = Date()
            guard phase != .stopping else { return }
            phase = live ? .ready : .off
            if interrupted { beginTurn() }
        }
    }

    /// - Parameter question: nil means a tap without words: look and explain.
    private func answer(_ question: String?) async throws -> String {
        var picture: Data?
        if live, question.map(Self.needsEyes) ?? true { picture = try await look() }
        phase = .thinking
        return try await conversation.ask(
            question ?? "What am I looking at? Tell me about it.",
            context: await context(withLocation: true),
            photo: picture,
            look: live ? { try await self.look() } : nil)
    }

    /// Says an answer, and stops the moment you talk over it.
    /// - Returns: what you said over it.
    private func sayAloud(_ text: String) async -> String? {
        guard canListen, stopWhenITalk else {
            await say(text)
            return nil
        }
        phase = .talking
        hearing = ""
        speaker.say(text)
        let words = await ear.overhear(script: text, while: { speaker.isTalking }, interrupted: {
            speaker.stop()
            phase = .listening
        })
        await speaker.waitUntilDone()
        return words
    }

    private func say(_ text: String) async {
        phase = .talking
        speaker.say(text)
        await speaker.waitUntilDone()
    }

    private func report(_ error: Error) async {
        let text = (error as? Problem)?.text ?? error.localizedDescription
        problem = text
        await say(text)
    }

    /// Plays the chosen voice, from the Setup screen.
    func tryVoice() {
        guard phase == .off || phase == .ready else { return }
        if !live { playOnly() }
        speaker.stop()
        speaker.say("Hi! This is how I'll sound when we're out exploring together.")
    }

    // MARK: - Looking

    /// Takes a photo with the glasses. It is only held in memory.
    private func look() async throws -> Data {
        phase = .looking
        if !dropped { speaker.say("Taking a look.") }
        for _ in 0..<100 where glasses.busy {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let outcome = await glasses.captureOnce(keepSessionOpen: true)
        guard let data = outcome.photo ?? outcome.frame else { throw Problem(Self.plainReason(outcome)) }
        guard let jpeg = Self.shrink(data) else { throw Problem("That photo could not be read. Try again.") }
        photo = UIImage(data: jpeg)
        phase = .thinking
        return jpeg
    }

    private func context(withLocation: Bool) async -> String {
        var parts = [Date().formatted(.dateTime.month().day().year().hour().minute())]
        let typed = placeName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { parts.append("at \(typed)") }
        if withLocation, useLocation, let place = await location.describe() { parts.append("near \(place)") }
        return parts.joined(separator: ", ")
    }

    /// Questions that clearly need a photo skip a step. For the rest, Claude decides.
    private static func needsEyes(_ question: String) -> Bool {
        let text = question.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return ["what is this", "what's this", "whats this", "what am i looking", "i'm looking at", "i am looking at",
                "tell me about this", "look at", "in front of me", "can you see",
                "do you see", "take a picture", "take a photo", "what building is", "what place is"]
            .contains { text.contains($0) }
    }

    // MARK: - Small helpers

    /// Sound without the microphone.
    private func playOnly() {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? session.setActive(true)
    }

    private static func plainReason(_ outcome: CaptureOutcome) -> String {
        switch outcome.failureStage {
        case "registration":
            return "The glasses are not connected to this app yet. Tap Setup, then Connect glasses."
        case "device":
            return "I can't find your glasses. Put them on, check they are connected in Meta AI, and try again."
        case "permission":
            return "This app may not use the glasses camera yet. Tap Setup, then Allow camera."
        case "busy":
            return "Still finishing the last photo. Try again in a moment."
        default:
            return "The glasses did not send a photo. Try again. (\(outcome.detail ?? "no details"))"
        }
    }

    /// Makes the photo smaller, which also drops its hidden details, such as where it was taken.
    private static func shrink(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1280,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.8)
    }
}

/// Short things people say that the app handles itself.
enum Phrases {
    case goodbye, holdOn, changedMind, nothingToAdd

    private var list: [String] {
        switch self {
        case .goodbye:
            return ["stop", "bye", "goodbye", "never mind", "nevermind", "thats all", "thats it", "thanks", "thank you",
                    "no thanks", "no thank you", "im good", "be quiet", "quiet", "shut up", "stop talking", "stop it",
                    "enough", "thats enough", "hush", "shush", "cancel"]
        case .holdOn:
            return ["wait", "hold on", "hang on", "pause", "hey", "hey claude", "claude", "one second"]
        case .changedMind:
            return ["stop", "never mind", "nevermind", "cancel", "shut up", "forget it", "wait stop"]
        case .nothingToAdd:
            return ["no", "nope", "nah", "nothing", "none", "no context", "not really", "just look", "go ahead", "go",
                    "thats it", "thats all", "no thanks", "no thank you", "im good", "take it", "take the picture"]
        }
    }

    func match(_ words: String) -> Bool {
        var text = words.lowercased().filter { $0.isLetter || $0 == " " }.trimmingCharacters(in: .whitespaces)
        for opener in ["ok ", "okay ", "hey ", "claude ", "oh ", "please ", "no "] where text.hasPrefix(opener) {
            if list.contains(text) { return true }
            text.removeFirst(opener.count)
        }
        for closer in [" please", " claude", " now"] where text.hasSuffix(closer) {
            text.removeLast(closer.count)
        }
        return list.contains(text)
    }
}

/// A failure with words that make sense when read out loud.
struct Problem: Error {
    let text: String
    init(_ text: String) { self.text = text }
}

/// Asks iOS for extra running time for one question, and always gives it back.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    func begin() {
        id = UIApplication.shared.beginBackgroundTask(withName: "question") { [weak self] in
            Task { @MainActor [weak self] in self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
