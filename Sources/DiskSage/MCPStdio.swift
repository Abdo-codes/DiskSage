import Darwin
import Foundation

/// A stdio client owns both pipes. A lost reply reader ends the session even when
/// another process inherited the request writer. Healthy idle sessions never time out.
struct MCPStdio {
    let input: Int32
    let output: Int32

    func serve(_ respond: (Data) -> Data?) throws {
        let queue = kqueue()
        guard queue >= 0 else { throw LocalToolConnection.ConnectionError.unavailable }
        defer { close(queue) }
        var changes = [
            kevent(ident: UInt(input), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD),
                   fflags: 0, data: 0, udata: nil),
            kevent(ident: UInt(output), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD | EV_CLEAR),
                   fflags: 0, data: 0, udata: nil)
        ]
        guard kevent(queue, &changes, 2, nil, 0, nil) == 0 else {
            throw LocalToolConnection.ConnectionError.unavailable
        }
        var pending = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        var events = [kevent(), kevent()]
        while true {
            let count = kevent(queue, nil, 0, &events, 2, nil)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return }
            let ready = events.prefix(Int(count))
            if ready.contains(where: {
                $0.flags & UInt16(EV_ERROR) != 0 ||
                    ($0.filter == EVFILT_WRITE && $0.flags & UInt16(EV_EOF) != 0)
            }) { return }
            guard ready.contains(where: { $0.filter == EVFILT_READ }) else { continue }
            let length = Darwin.read(input, &bytes, bytes.count)
            if length < 0 && errno == EINTR { continue }
            guard length > 0 else { return }
            for byte in bytes.prefix(length) {
                if byte == 10 {
                    try autoreleasepool {
                        if let reply = respond(pending) {
                            try LocalToolConnection.writeFrame(reply, to: output, maximumSize: MCPServer.maximumResponseSize)
                        }
                    }
                    pending.removeAll(keepingCapacity: true)
                } else {
                    pending.append(byte)
                    guard pending.count < LocalToolConnection.maximumFrameSize else {
                        throw LocalToolConnection.ConnectionError.invalidFrame
                    }
                }
            }
        }
    }
}
