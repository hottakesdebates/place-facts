import AVFoundation
import Foundation
import Speech

/// Hears the owner through the glasses' microphone and turns speech into text.
///
/// The microphone stays on for the whole session, because iOS does not let an app switch it on while
/// the phone is locked. Sound is only passed on while listening. Otherwise it is dropped at once.
@MainActor
final class Ear {
    enum Heard {
        case words(String)
        case silence
        case cancelled
    }

    /// The words so far, while someone is talking.
    var onPartial: ((String) -> Void)?
    /// A phone call or Siri took the sound.
    var onInterrupted: (() -> Void)?

    private let engine = AVAudioEngine()
    private let gate = MicGate()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var observers: [NSObjectProtocol] = []
    private var opened = false

    private var round = 0
    private var earlier = ""
    private var current = ""
    private var changedAt = Date()
    private var finished = false
    private var cancelled = false

    var micName: String {
        AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "none"
    }

    nonisolated static func askPermission() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else { return false }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
    }

    // MARK: - Session

    /// Switches the microphone on. Only works while the app is on screen. Do this before the glasses
    /// session starts: changing the sound setup later can make the glasses drop it.
    func open() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true)
        for _ in 0..<30 {
            if let glasses = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
                try? session.setPreferredInput(glasses)
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // Meta: let the Bluetooth microphone settle before starting the camera.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        opened = true
        try startEngine()
        observe()
    }

    /// Switches the microphone off and gives the sound back to other apps.
    func close() {
        cancelled = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if opened {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        opened = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func startEngine() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        guard input.outputFormat(forBus: 0).sampleRate > 0 else {
            throw Problem("The microphone did not start. Check that your glasses are connected and try again.")
        }
        Self.connect(gate, to: input)
        engine.prepare()
        try engine.start()
    }

    /// Outside the main actor, because iOS calls this on its sound thread.
    nonisolated private static func connect(_ gate: MicGate, to input: AVAudioInputNode) {
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in gate.pass(buffer) }
    }

    private func observe() {
        let center = NotificationCenter.default
        // The sound format can change when Bluetooth switches, which stops the engine.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                self?.restart()
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let ended = raw == AVAudioSession.InterruptionType.ended.rawValue
            Task { @MainActor [weak self] in
                guard let self, self.opened else { return }
                if ended {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self.restart()
                } else {
                    self.cancelled = true
                    self.onInterrupted?()
                }
            }
        })
    }

    private func restart() {
        guard opened, !engine.isRunning else { return }
        try? startEngine()
    }

    // MARK: - Listening

    /// Listens until the person stops talking.
    /// - Parameters:
    ///   - patience: how long to wait for the first word.
    ///   - pause: how long a silence means they are done.
    func listen(patience: TimeInterval, pause: TimeInterval = 1.6, hints: [String]) async -> Heard {
        cancelled = false
        guard let stopHearing = startHearing(hints: hints) else { return .silence }
        defer { stopHearing() }
        let began = Date()
        while true {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if cancelled { return .cancelled }
            let waited = Date().timeIntervalSince(began)
            if words.isEmpty {
                if finished || waited > patience { return .silence }
            } else if finished || waited > 60 || Date().timeIntervalSince(changedAt) > pause {
                return .words(words)
            }
        }
    }

    /// Listens while the app itself is talking. Returns what the person said over it, or nil if they let it finish.
    ///
    /// The microphone can pick up the app's own voice, so words from the script do not count.
    /// - Parameter interrupted: called the moment someone talks over it.
    func overhear(script: String, while talking: () -> Bool, interrupted: () -> Void) async -> String? {
        cancelled = false
        let own = Set(Self.pieces(script).map(\.plain))
        while talking(), !cancelled {
            guard let stopHearing = startHearing(hints: []) else { return nil }
            defer { stopHearing() }
            while talking(), !cancelled, !finished {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let start = Self.interruption(in: words, own: own) else { continue }
                interrupted()
                // They are still talking. Hear them out.
                while !cancelled, !finished, Date().timeIntervalSince(changedAt) < 1.6 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if cancelled { return nil }
                return Self.pieces(words).dropFirst(start).map(\.original).joined(separator: " ")
            }
            // The recognizer gives up after a while without speech. Start it again.
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return nil
    }

    private static func pieces(_ text: String) -> [(original: String, plain: String)] {
        text.split(whereSeparator: \.isWhitespace).compactMap { piece in
            let plain = piece.lowercased().filter { $0.isLetter || $0.isNumber }
            return plain.isEmpty ? nil : (String(piece), plain)
        }
    }

    /// Where the person starts talking, if they do: a clear "stop" word, or several words that are not in the script.
    private static func interruption(in heard: String, own: Set<String>) -> Int? {
        let words = pieces(heard).map(\.plain)
        let recent = max(0, words.count - 6)
        let new = words.indices.filter { $0 >= recent && !own.contains(words[$0]) }
        guard let first = new.first else { return nil }
        let stopWords: Set<String> = ["stop", "wait", "quiet", "enough", "hush", "shush", "pause", "hey", "claude", "shut"]
        if let stop = new.first(where: { stopWords.contains(words[$0]) }) { return stop }
        return new.count >= 3 ? first : nil
    }

    private var words: String {
        (earlier + current).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Lets sound through to a new recognizer.
    /// - Returns: what to call when done, or nil when hearing is not possible right now.
    private func startHearing(hints: [String]) -> (() -> Void)? {
        restart()
        guard opened, engine.isRunning, let recognizer, recognizer.isAvailable else { return nil }
        round += 1
        let mine = round
        earlier = ""
        current = ""
        finished = false
        changedAt = Date()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.contextualStrings = hints
        let task = Self.recognize(request, with: recognizer) { [weak self] words, done in
            Task { @MainActor [weak self] in self?.received(words, done: done, round: mine) }
        }
        gate.open(request)
        return { [self] in
            gate.close()
            request.endAudio()
            task.cancel()
            round += 1
        }
    }

    func cancel() { cancelled = true }

    private func received(_ words: String?, done: Bool, round: Int) {
        guard round == self.round else { return }
        if let words, words != current {
            // After a pause the recognizer can start again from nothing. Keep what came before.
            if words.count + 10 < current.count { earlier += current + " " }
            current = words
            changedAt = Date()
            onPartial?(self.words)
        }
        if done { finished = true }
    }

    nonisolated private static func recognize(
        _ request: SFSpeechAudioBufferRecognitionRequest, with recognizer: SFSpeechRecognizer,
        report: @escaping @Sendable (String?, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            report(result?.bestTranscription.formattedString, error != nil || result?.isFinal == true)
        }
    }
}

/// Lets sound through to the recognizer only while listening. Called on the sound thread.
private final class MicGate: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func open(_ request: SFSpeechAudioBufferRecognitionRequest) {
        lock.lock()
        self.request = request
        lock.unlock()
    }

    func close() {
        lock.lock()
        request = nil
        lock.unlock()
    }

    func pass(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let request = self.request
        lock.unlock()
        request?.append(buffer)
    }
}
