import os

// View with: log stream --level info --predicate 'subsystem == "com.local.ghostbar"'
enum Log {
    private static let subsystem = "com.local.ghostbar"
    static let bridge  = Logger(subsystem: subsystem, category: "bridge")
    static let js      = Logger(subsystem: subsystem, category: "js")
    static let audio   = Logger(subsystem: subsystem, category: "audio")
    static let whisper = Logger(subsystem: subsystem, category: "whisper")
    static let listen  = Logger(subsystem: subsystem, category: "listen")
}
