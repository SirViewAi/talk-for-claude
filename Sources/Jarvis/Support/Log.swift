import Foundation
import os

/// A plain record of what was done, for finding out what went wrong. It never contains what the user
/// said, what was typed or what was on screen.
enum Log {
    private static let logger = Logger(subsystem: "local.jarvis", category: "app")
    private static let echoes = CommandLine.arguments.contains("--verbose")
    static let file = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Jarvis.log")

    static func note(_ text: String) {
        logger.info("\(text, privacy: .public)")
        let line = "\(Date.now.formatted(.iso8601.timeSeparator(.colon))) \(text)\n"
        if echoes { print(line, terminator: "") }
        // Not through a link that something else has put there, and without waiting on a pipe.
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { return }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        if let size = try? handle.seekToEnd(), size > 2_000_000 { try? handle.truncate(atOffset: 0) }
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
