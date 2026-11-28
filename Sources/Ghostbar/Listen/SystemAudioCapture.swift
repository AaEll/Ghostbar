import AVFoundation
import ScreenCaptureKit

// Captures what the Mac is playing (e.g. the meeting app's output) as PCM buffers.
// Uses the Screen Recording permission; video frames are requested but ignored.
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "ghostbar.system-audio")
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?   // called on the capture queue
    var onError: ((Error) -> Void)?

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "Ghostbar", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"])
        }
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 1
        cfg.width = 2
        cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                         configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        Log.listen.notice("system audio capture started")
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
        Log.listen.notice("system audio capture stopped")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, let buf = Self.pcmBuffer(from: sb) else { return }
        onBuffer?(buf)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.listen.error("capture stopped: \(error.localizedDescription, privacy: .public)")
        onError?(error)
    }

    private static func pcmBuffer(from sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard var asbd = sb.formatDescription?.audioStreamBasicDescription,
              let fmt = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(sb.numSamples)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sb, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
        return status == noErr ? pcm : nil
    }
}
