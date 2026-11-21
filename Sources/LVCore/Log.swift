import os

/// Logging policy: never log transcript text, cleaned text, prompts, dictionary terms, clipboard
/// contents, window titles or audio. Log state names, durations, error codes and JobID prefixes.
/// `Scripts/check-no-network.sh` also bans `print(`/`NSLog(` in app targets.
public enum LVLog {
    public static let subsystem = "app.localvoice"
    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let capture = Logger(subsystem: subsystem, category: "capture")
    public static let input = Logger(subsystem: subsystem, category: "input")
    public static let inference = Logger(subsystem: subsystem, category: "inference")
    public static let delivery = Logger(subsystem: subsystem, category: "delivery")
    public static let storage = Logger(subsystem: subsystem, category: "storage")
    public static let cleanup = Logger(subsystem: subsystem, category: "cleanup")
    public static let meetings = Logger(subsystem: subsystem, category: "meetings")
}
