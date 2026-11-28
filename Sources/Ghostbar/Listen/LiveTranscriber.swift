import AVFoundation
import Speech

struct TranscriptUpdate {
    let text: String
    let isFinal: Bool
    let start: Double   // seconds on the fed-audio clock
    let end: Double
}

// Streams audio into an on-device SpeechAnalyzer and reports partial and final text.
// `feed` runs on the caller's audio queue; `onUpdate` is delivered on the main thread.
@available(macOS 26.0, *)
final class LiveTranscriber: @unchecked Sendable {
    var onUpdate: ((TranscriptUpdate) -> Void)?

    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private(set) var audioTime: Double = 0

    func start() async throws {
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) ?? Locale(identifier: "en-US")
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults],
                                            attributeOptions: [.audioTimeRange])
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            Log.listen.notice("downloading speech model for \(locale.identifier, privacy: .public)")
            try await req.downloadAndInstall()
        }
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw NSError(domain: "Ghostbar", code: 2, userInfo: [NSLocalizedDescriptionKey: "No speech audio format"])
        }
        let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.prepareToAnalyze(in: fmt)
        try await analyzer.start(inputSequence: stream)
        self.analyzer = analyzer
        self.input = cont
        self.format = fmt
        Log.listen.notice("transcriber started locale=\(locale.identifier, privacy: .public) format=\(fmt.description, privacy: .public)")

        resultsTask = Task { [self] in
            do {
                for try await r in transcriber.results {
                    let u = TranscriptUpdate(text: String(r.text.characters).trimmingCharacters(in: .whitespaces),
                                             isFinal: r.isFinal,
                                             start: r.range.start.seconds, end: r.range.end.seconds)
                    await MainActor.run { self.onUpdate?(u) }
                }
            } catch {
                Log.listen.error("transcriber results failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // Converts to the analyzer's format, feeds it, and returns the chunk's level and end time.
    func feed(_ buffer: AVAudioPCMBuffer) -> (db: Float, duration: Double, end: Double)? {
        guard let fmt = format, let input else { return nil }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: fmt)
        }
        guard let conv = converter else { return nil }
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * fmt.sampleRate / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: cap) else { return nil }
        var fed = false
        var error: NSError?
        conv.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        guard error == nil, out.frameLength > 0 else { return nil }
        input.yield(AnalyzerInput(buffer: out))
        let duration = Double(out.frameLength) / fmt.sampleRate
        audioTime += duration
        return (Self.rmsDB(out), duration, audioTime)
    }

    func stop() async {
        input?.finish()
        await analyzer?.cancelAndFinishNow()
        resultsTask?.cancel()
        analyzer = nil; input = nil; resultsTask = nil
        Log.listen.notice("transcriber stopped")
    }

    private static func rmsDB(_ b: AVAudioPCMBuffer) -> Float {
        let n = Int(b.frameLength)
        guard n > 0 else { return -160 }
        var sum: Float = 0
        if let f = b.floatChannelData?[0] {
            for i in 0..<n { sum += f[i] * f[i] }
        } else if let s = b.int16ChannelData?[0] {
            for i in 0..<n { let v = Float(s[i]) / 32768; sum += v * v }
        } else {
            return -160
        }
        return 10 * log10(max(sum / Float(n), 1e-16))
    }
}
