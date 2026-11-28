// Turns per-chunk audio levels into speech start / end events, on the fed-audio clock.
struct Endpointer {
    enum Event { case started(at: Double), ended(at: Double) }

    var speechDB: Float = -45      // chunk RMS above this counts as speech
    var minSilence: Double = 0.45  // silence needed before speech counts as ended

    private var inSpeech = false
    private var lastVoice = 0.0

    mutating func process(db: Float, duration: Double, end: Double) -> Event? {
        if db > speechDB {
            lastVoice = end
            if !inSpeech { inSpeech = true; return .started(at: end - duration) }
        } else if inSpeech && end - lastVoice >= minSilence {
            inSpeech = false
            return .ended(at: lastVoice)
        }
        return nil
    }
}
