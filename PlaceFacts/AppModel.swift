import AVFoundation
import Foundation
import ImageIO
import UIKit

/// One question from start to finish: photo, Claude, speech. Nothing is written to disk.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let glasses = GlassesLink()
    let speaker = Speaker()
    private let location = LocationHelper()

    @Published private(set) var busy = false
    @Published private(set) var status = "Ready"
    @Published private(set) var problem: String?
    @Published private(set) var answer: String?
    @Published private(set) var photo: UIImage?
    @Published private(set) var costLine: String?
    /// Optional place name. Forgotten when the app closes, so an old place never misleads Claude.
    @Published var placeName = ""
    @Published var useLocation = UserDefaults.standard.bool(forKey: "useLocation") {
        didSet {
            UserDefaults.standard.set(useLocation, forKey: "useLocation")
            if useLocation { location.askPermission() }
        }
    }

    /// The conversation about the current photo, kept in memory so "Tell me more" has context.
    private var messages: [[String: Any]] = []
    private var cents = 0.0
    private let silence = SilentAudio()
    private var booted = false

    var canFollowUp: Bool { !busy && answer != nil && !messages.isEmpty }

    func boot() {
        guard !booted else { return }
        booted = true
        if let error = SDKBoot.configError {
            problem = "Meta's glasses software did not start: \(error)"
            return
        }
        glasses.startMonitoring()
    }

    // MARK: - The three ways to ask

    func askWithGlasses() {
        run { [self] in
            guard SDKBoot.configError == nil else {
                throw Problem("The glasses software did not start. Close the app fully and open it again.")
            }
            if useLocation { location.refresh() }
            status = "Taking the photo. Keep looking at it."
            speaker.say("Hold still, taking a photo.")

            // Right after launch the SDK needs a moment to remember that it is connected.
            for _ in 0..<50 where !glasses.isRegistered {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let outcome = await glasses.captureOnce(keepSessionOpen: false)
            guard let data = outcome.photo ?? outcome.frame else {
                throw Problem(Self.plainReason(outcome))
            }
            let place = useLocation ? await location.describe() : nil
            try await startConversation(with: data, place: place)
        }
    }

    /// For a picture that is already on the phone. The current location is not used: the photo may be older.
    func askAboutLibraryPhoto(_ data: Data) {
        run { [self] in try await startConversation(with: data, place: nil) }
    }

    func followUp(_ question: String) {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canFollowUp, !text.isEmpty else { return }
        run { [self] in
            let next: [String: Any] = ["role": "user", "content": text]
            try await ask(messages + [next])
        }
    }

    func stopTalking() { speaker.stop() }

    func repeatAnswer() {
        guard let answer, !busy else { return }
        prepareAudio()
        speaker.say(answer)
    }

    // MARK: - Steps

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        guard ClaudeKey.load() != nil else {
            problem = "Add your Claude API key first. Tap Setup."
            return
        }
        busy = true
        problem = nil
        speaker.stop()
        prepareAudio()
        silence.start()
        let background = BackgroundTime()
        background.begin()

        Task { @MainActor in
            do {
                try await work()
                status = "Ready"
            } catch {
                let text = (error as? Problem)?.text ?? error.localizedDescription
                problem = text
                status = "That did not work"
                speaker.say(text)
            }
            busy = false
            await speaker.waitUntilDone()
            // A new question may have started while this one was still being read out.
            if !busy { silence.stop() }
            background.end()
        }
    }

    private func startConversation(with data: Data, place: String?) async throws {
        // Resizing also drops the photo's hidden details, such as where it was taken.
        guard let jpeg = Self.shrink(data, longEdge: 1280) else {
            throw Problem("That photo could not be read. Try again.")
        }
        photo = UIImage(data: jpeg)
        answer = nil
        messages = []
        cents = 0
        costLine = nil

        var lines = ["What am I looking at? Tell me about it."]
        let typed = placeName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { lines.append("I am at: \(typed)") }
        if let place { lines.append("My phone's approximate location: \(place)") }

        let source: [String: Any] = [
            "type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString(),
        ]
        let image: [String: Any] = ["type": "image", "source": source]
        let text: [String: Any] = ["type": "text", "text": lines.joined(separator: "\n")]
        let first: [String: Any] = ["role": "user", "content": [image, text]]
        try await ask([first])
    }

    /// Sends the conversation, and keeps it only if Claude answered.
    private func ask(_ conversation: [[String: Any]]) async throws {
        status = "Asking Claude"
        let reply = try await ClaudeClient.send(conversation)
        // Claude's reply goes back unchanged, which the API needs for follow-up questions.
        let turn: [String: Any] = ["role": "assistant", "content": reply.content]
        messages = conversation + [turn]
        answer = reply.text
        cents += reply.cents
        costLine = String(format: "This place so far: about %.1f cents", cents)
        speaker.say(reply.text)
    }

    private func prepareAudio() {
        let session = AVAudioSession.sharedInstance()
        // Playback only, set before the glasses session starts: changing the audio route
        // while one runs can drop the glasses.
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

    private static func shrink(_ data: Data, longEdge: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.8)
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
        id = UIApplication.shared.beginBackgroundTask(withName: "place-question") { [weak self] in
            Task { @MainActor [weak self] in self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
