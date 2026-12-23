import Foundation

// Thin wrappers so the pipe-driven MCP tests run on both platforms.

#if canImport(Darwin)
import Darwin

func makeTestPipe(_ fds: inout [Int32]) -> Int32 { pipe(&fds) }
func closeFD(_ fd: Int32) { close(fd) }
func readFD(_ fd: Int32, _ buffer: inout [UInt8]) -> Int { Darwin.read(fd, &buffer, buffer.count) }

func writeFD(_ fd: Int32, _ text: String) {
    _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }
}

/// Waits until `fd` is readable; false on timeout.
func waitReadable(_ fd: Int32, timeoutMs: Int32) -> Bool {
    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    return poll(&pfd, 1, timeoutMs) > 0
}
#elseif os(Windows)
import ucrt
import WinSDK

func makeTestPipe(_ fds: inout [Int32]) -> Int32 { _pipe(&fds, 65_536, _O_BINARY) }
func closeFD(_ fd: Int32) { _ = _close(fd) }
func readFD(_ fd: Int32, _ buffer: inout [UInt8]) -> Int { Int(_read(fd, &buffer, UInt32(buffer.count))) }

func writeFD(_ fd: Int32, _ text: String) {
    let bytes = Array(text.utf8)
    _ = _write(fd, bytes, UInt32(bytes.count))
}

/// Waits until `fd` is readable; false on timeout.
func waitReadable(_ fd: Int32, timeoutMs: Int32) -> Bool {
    guard let handle = HANDLE(bitPattern: _get_osfhandle(fd)) else { return false }
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
    while Date() < deadline {
        var available: DWORD = 0
        guard PeekNamedPipe(handle, nil, 0, nil, &available, nil) else { return true } // EOF: let read report it
        if available > 0 { return true }
        Thread.sleep(forTimeInterval: 0.005)
    }
    return false
}
#endif
