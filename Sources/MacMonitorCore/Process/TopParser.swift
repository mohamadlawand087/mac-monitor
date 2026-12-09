import Foundation

public enum TopParser {
    /// Parses `top -stats pid,power` output. Only the last sample block is used,
    /// because the first sample of `top -l 2` is cumulative since boot.
    public static func parsePower(_ output: String) -> [Int32: Double] {
        var current: [Int32: Double] = [:]
        var sawHeader = false
        for line in output.split(whereSeparator: \.isNewline) {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = tokens.first else { continue }
            if first == "PID" {
                current = [:]
                sawHeader = true
                continue
            }
            guard sawHeader, tokens.count >= 2 else { continue }
            // Power is the last column; the pid is the first.
            guard let pid = Int32(first), let power = Double(tokens[tokens.count - 1]) else { continue }
            current[pid] = power
        }
        return current
    }
}
