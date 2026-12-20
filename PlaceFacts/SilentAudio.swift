import AVFoundation

/// Loops a silent sound. An app that is playing audio is allowed to keep running in the background.
final class SilentAudio {
    private var player: AVAudioPlayer?

    func start() {
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silentWAV(seconds: 2))
            player?.numberOfLoops = -1
            player?.volume = 0
        }
        player?.play()
    }

    func stop() {
        player?.stop()
        player = nil
    }

    /// A WAV file of silence: 16-bit mono at 8 kHz.
    private static func silentWAV(seconds: Int) -> Data {
        let sampleRate: UInt32 = 8000
        let dataSize = sampleRate * UInt32(seconds) * 2
        var wav = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8))
        append32(36 + dataSize)
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8))
        append32(16)              // size of the format block
        append16(1)               // PCM
        append16(1)               // mono
        append32(sampleRate)
        append32(sampleRate * 2)  // bytes per second
        append16(2)               // bytes per sample frame
        append16(16)              // bits per sample
        wav.append(contentsOf: Array("data".utf8))
        append32(dataSize)
        wav.append(Data(count: Int(dataSize)))
        return wav
    }
}
