import Foundation

/// Coordinates writes to a log file to prevent racing.
// TODO(skip): kabir says: a channel-style AsyncSequence could be faster
public actor LogFileCoordinator {
    public static let shared = Log.file.flatMap { try? LogFileCoordinator(url: $0) }

    // log file is allowed to grow around double this limit, then is trimmed to
    // approximately match it - this avoids constant trimming
    public static let fileSizeLimit = 1024 * 1024 * 20

    private var fileURL: URL
    private var lastTrimTime: Date?

    private var handle: FileHandle

    public init(url: URL) throws {
        handle = try Self.handleFor(url)
        fileURL = url
    }

    private static func handleFor(_ url: URL) throws -> FileHandle {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let handle: FileHandle
        do {
            handle = try FileHandle(forUpdating: url)
        } catch {
            // try creating the file first
            try? "".write(to: url, atomically: false, encoding: .utf8)
            handle = try FileHandle(forUpdating: url)
        }
        try handle.seekToEnd()
        return handle
    }

    func reviveFileHandle() throws {
        Log.emitToConsole("imsg: reviving file handle")
        let newHandle = try Self.handleFor(fileURL)
        try? handle.close()
        handle = newHandle
    }

    private func writeLine(_ line: String) throws {
        try handle.write(contentsOf: Data("\(line)\n".utf8))
    }

    public func emit(line: String) {
        do {
            try writeLine(line)
        } catch {
            do {
                try reviveFileHandle()
                try writeLine(line)
            } catch {
                Log.emitToConsole("imsg: couldn't revive log file handle and retry write: \(error)")
            }
        }

        // wait until twice the file size limit so we aren't constantly trimming
        // after every message
        if let offset = try? handle.offset(), offset > Self.fileSizeLimit * 2 {
            try? tryTrimming(approximatelyPreservingBytesAtEnd: Self.fileSizeLimit)
        }
    }

    deinit {
        try? handle.close()
    }
}

extension LogFileCoordinator {
    private func findClosestPrecedingNewline(bufferLength: Int = 1024) throws -> Int? {
        var offset = handle.offsetInFile
        let newline = UInt8(ascii: "\n")

        while true {
            guard offset > bufferLength else {
                return nil
            }

            // keep on going backwards
            offset -= UInt64(bufferLength)
            try handle.seek(toOffset: offset)

            let buffer = handle.readData(ofLength: bufferLength)
            if let withinChunk = buffer.firstIndex(of: newline) {
                return withinChunk + Int(offset)
            }
        }
    }

    public func tryTrimming(approximatelyPreservingBytesAtEnd preserved: Int = LogFileCoordinator.fileSizeLimit) throws {
        let newlineDiscoveryBufferLength = 1024
        handle.seekToEndOfFile()

        let endOffset = Int(handle.offsetInFile)
        guard endOffset > preserved + newlineDiscoveryBufferLength else {
            Log.emitToConsole("platform-imessage: not trimming, file is only \(endOffset + 1) bytes big")
            return
        }

        if let lastTrimTime, lastTrimTime.timeIntervalSinceNow > -(60 * 5) {
            // guard against frequent trims if those are caused somehow
            return
        }
        defer { lastTrimTime = Date() }

        handle.seek(toFileOffset: UInt64(endOffset - preserved))

        guard let offset = try? findClosestPrecedingNewline() else {
            Log.emitToConsole("platform-imessage: couldn't find newline while rewinding")
            return
        }

        Log.emitToConsole("platform-imessage: trimming, found appropriate offset at \(offset)")
        // go to the next line immediately after this newline
        try handle.seek(toOffset: UInt64(offset) + 1)

        // move the tail to the beginning, deleting everything before it
        let tail = handle.readDataToEndOfFile()
        try handle.truncate(atOffset: 0)
        handle.write(tail)

        if tail.last != UInt8(ascii: "\n") {
            handle.write(Data("\n".utf8))
        }

        Log.emitToConsole("platform-imessage: trimmed, new offset: \(handle.offsetInFile)")
    }
}
