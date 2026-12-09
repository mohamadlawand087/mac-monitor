import Foundation

/// Parser for the buffer returned by sysctl KERN_PROCARGS2.
public enum ProcArgs {
    /// Layout: Int32 argc, exec path (NUL-terminated), NUL padding, then argc NUL-terminated args.
    public static func parse(_ buffer: [UInt8]) -> (executable: String, arguments: [String])? {
        guard buffer.count >= 4 else { return nil }
        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc >= 0 else { return nil }
        var i = 4
        guard let end = buffer[i...].firstIndex(of: 0) else { return nil }
        let exec = String(decoding: buffer[i..<end], as: UTF8.self)
        i = end
        while i < buffer.count, buffer[i] == 0 { i += 1 }
        var args: [String] = []
        while args.count < argc {
            guard i < buffer.count, let e = buffer[i...].firstIndex(of: 0) else { return nil }
            args.append(String(decoding: buffer[i..<e], as: UTF8.self))
            i = e + 1
        }
        return (exec, args)
    }
}
