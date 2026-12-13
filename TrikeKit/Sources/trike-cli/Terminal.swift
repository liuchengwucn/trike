import Darwin
import Foundation

func eprint(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Puts stdin into raw mode; `restore()` puts back the original settings.
struct RawMode {
    private var original = termios()

    static func enable() throws -> RawMode {
        var mode = RawMode()
        guard tcgetattr(STDIN_FILENO, &mode.original) == 0 else { throw POSIXError(.ENOTTY) }
        var raw = mode.original
        cfmakeraw(&raw)
        guard tcsetattr(STDIN_FILENO, TCSADRAIN, &raw) == 0 else { throw POSIXError(.ENOTTY) }
        return mode
    }

    func restore() {
        var original = self.original
        tcsetattr(STDIN_FILENO, TCSADRAIN, &original)
    }
}

func terminalSize() -> (columns: Int, rows: Int) {
    var size = winsize()
    if ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &size) == 0, size.ws_col > 0 {
        return (Int(size.ws_col), Int(size.ws_row))
    }
    return (80, 24)
}

/// Line log for the mirror (stderr would corrupt the mirrored screen).
final class FileLog {
    private let handle: FileHandle

    init(path: String) throws {
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    }

    func write(_ line: String) {
        handle.write(Data("\(Date().ISO8601Format()) \(line)\n".utf8))
    }
}

/// Bytes for a log line: ESC as `\e`, other control and non-ASCII bytes as `\xNN`, cut at `limit` characters.
func escapedForLog(_ bytes: [UInt8], limit: Int = 80) -> String {
    var out = ""
    for byte in bytes {
        if out.utf8.count >= limit { return out + "..." }
        switch byte {
        case 0x1B: out += "\\e"
        case 0x20..<0x7F: out.append(Character(Unicode.Scalar(byte)))
        default: out += String(format: "\\x%02X", byte)
        }
    }
    return out
}
