import AVFoundation
import MediaPlayer

/// Short beeps, plus silence that keeps the app running while the phone is in a pocket.
@MainActor
final class Sounds {
    private var silence: AVAudioPlayer?
    private let listening = try? AVAudioPlayer(data: Sounds.wav(tones: [660, 880], secondsEach: 0.09))
    private let done = try? AVAudioPlayer(data: Sounds.wav(tones: [660, 440], secondsEach: 0.09))

    /// "I'm listening."
    func playListening() { listening?.play() }
    /// "I've stopped listening."
    func playDone() { done?.play() }

    func startSilence() {
        if silence == nil {
            silence = try? AVAudioPlayer(data: Self.wav(tones: [0], secondsEach: 2))
            silence?.numberOfLoops = -1
        }
        silence?.play()
    }

    func stopSilence() {
        silence?.stop()
        silence = nil
    }

    /// A WAV file, 16-bit mono at 16 kHz. A tone of 0 is silence.
    private static func wav(tones: [Double], secondsEach: Double) -> Data {
        let rate = 16_000.0
        let count = Int(rate * secondsEach)
        var samples = Data()
        for tone in tones {
            for i in 0..<count {
                // Fades in and out so it does not click.
                let fade = min(1, Double(min(i, count - i)) / 200)
                let value = Int16(sin(2 * .pi * tone * Double(i) / rate) * fade * 9_000)
                withUnsafeBytes(of: value.littleEndian) { samples.append(contentsOf: $0) }
            }
        }
        var wav = Data()
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { wav.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8))
        append32(36 + samples.count)
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)             // size of the format block
        append16(1)              // PCM
        append16(1)              // mono
        append32(Int(rate))
        append32(Int(rate) * 2)  // bytes per second
        append16(2)              // bytes per sample
        append16(16)             // bits per sample
        wav.append(contentsOf: Array("data".utf8))
        append32(samples.count)
        wav.append(samples)
        return wav
    }
}

/// A second way to hear taps: the glasses can send them as music buttons (two taps is "next track").
/// Which way works depends on the glasses, so the app listens for both.
@MainActor
final class MediaTaps {
    var onDoubleTap: (() -> Void)?
    var onSingleTap: (() -> Void)?
    private var targets: [(MPRemoteCommand, Any)] = []

    func start() {
        guard targets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        add(center.nextTrackCommand) { [weak self] in self?.onDoubleTap?() }
        for command in [center.pauseCommand, center.playCommand, center.togglePlayPauseCommand] {
            add(command) { [weak self] in self?.onSingleTap?() }
        }
        showPlaying()
    }

    func stop() {
        for (command, target) in targets { command.removeTarget(target) }
        targets.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func showPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Place Facts",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
    }

    private func add(_ command: MPRemoteCommand, action: @escaping @MainActor () -> Void) {
        command.isEnabled = true
        targets.append((command, command.addTarget(handler: Self.handler(action))))
    }

    /// Outside the main actor: iOS picks the thread.
    nonisolated private static func handler(_ action: @escaping @MainActor () -> Void) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { _ in
            Task { @MainActor in action() }
            return .success
        }
    }
}
