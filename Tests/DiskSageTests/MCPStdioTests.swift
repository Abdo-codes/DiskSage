import Foundation
import Testing
@testable import DiskSage

struct MCPStdioTests {
    @Test func lostReplyReaderEndsIdleSessionEvenIfRequestPipeStaysOpen() throws {
        let requests = Pipe(), replies = Pipe()
        defer { withExtendedLifetime((requests, replies)) {} }
        let bridge = MCPStdio(input: requests.fileHandleForReading.fileDescriptor,
                              output: replies.fileHandleForWriting.fileDescriptor)
        let done = DispatchSemaphore(value: 0)
        defer { try? requests.fileHandleForWriting.close() }
        DispatchQueue.global().async {
            defer { done.signal() }
            do { try bridge.serve { $0 } }
            catch { Issue.record("Unexpected transport failure: \(error)") }
        }
        let ready = DispatchSemaphore(value: 0)
        replies.fileHandleForReading.readabilityHandler = { handle in
            handle.readabilityHandler = nil
            ready.signal()
        }
        try requests.fileHandleForWriting.write(contentsOf: Data("ping\n".utf8))
        try #require(ready.wait(timeout: .now() + 2) == .success)
        #expect(try LocalToolConnection.readFrame(replies.fileHandleForReading.fileDescriptor) == Data("ping".utf8))
        try replies.fileHandleForReading.close()
        #expect(done.wait(timeout: .now() + 2) == .success)
    }

    @Test func drainsBufferedFramesAndIgnoresUnterminatedInputAtEOF() throws {
        let requests = Pipe(), replies = Pipe()
        defer { withExtendedLifetime((requests, replies)) {} }
        let bridge = MCPStdio(input: requests.fileHandleForReading.fileDescriptor,
                              output: replies.fileHandleForWriting.fileDescriptor)
        try requests.fileHandleForWriting.write(contentsOf: Data("one\ntwo\npartial".utf8))
        try requests.fileHandleForWriting.close()
        var received: [Data] = []
        try bridge.serve { received.append($0); return nil }
        #expect(received == [Data("one".utf8), Data("two".utf8)])
    }

    @Test func oversizedFramesNeverReachTheCoordinator() throws {
        let requests = Pipe(), replies = Pipe()
        defer { withExtendedLifetime((requests, replies)) {} }
        let bridge = MCPStdio(input: requests.fileHandleForReading.fileDescriptor,
                              output: replies.fileHandleForWriting.fileDescriptor)
        DispatchQueue.global().async {
            try? requests.fileHandleForWriting.write(contentsOf: Data(repeating: 65, count: LocalToolConnection.maximumFrameSize))
            try? requests.fileHandleForWriting.close()
        }
        #expect(throws: LocalToolConnection.ConnectionError.self) {
            try bridge.serve { _ in Issue.record("Oversized input accepted"); return nil }
        }
    }

}
