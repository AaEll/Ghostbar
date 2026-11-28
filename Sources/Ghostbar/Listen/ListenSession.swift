import AVFoundation
import CoreGraphics

// Hands-free listen mode: system audio → live transcript → question detector.
@available(macOS 26.0, *)
final class ListenSession {
    let detector = QuestionDetector()
    var onError: ((String) -> Void)?   // main thread

    private let capture = SystemAudioCapture()
    private let transcriber = LiveTranscriber()
    private var endpointer = Endpointer()   // capture queue only

    func start() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw NSError(domain: "Ghostbar", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "Listen mode needs Screen Recording permission to hear system audio. Enable Ghostbar in System Settings › Privacy & Security › Screen Recording, then restart Ghostbar."])
        }
        transcriber.onUpdate = { [weak self] u in self?.detector.transcript(u) }
        try await transcriber.start()

        capture.onBuffer = { [weak self] buf in self?.process(buf) }
        capture.onError = { [weak self] err in
            DispatchQueue.main.async { self?.onError?(err.localizedDescription) }
        }
        do {
            try await capture.start()
        } catch {
            await transcriber.stop()
            throw error
        }
    }

    func stop() async {
        await capture.stop()
        await transcriber.stop()
    }

    private func process(_ buf: AVAudioPCMBuffer) {
        guard let chunk = transcriber.feed(buf),
              let event = endpointer.process(db: chunk.db, duration: chunk.duration, end: chunk.end) else { return }
        DispatchQueue.main.async { [weak self] in
            switch event {
            case .started(let t): self?.detector.speechStarted(at: t)
            case .ended(let t):   self?.detector.speechEnded(at: t)
            }
        }
    }
}
