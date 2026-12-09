import Foundation
import CryptoKit

public enum LaunchPlistParser {
    /// Parses a launchd plist (XML or binary). Returns nil only when `data` is not a plist dictionary.
    public static func parse(data: Data, plistPath: String) -> StartupItem? {
        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any] else { return nil }
        let label = dict["Label"] as? String
        let args = (dict["ProgramArguments"] as? [Any])?.compactMap { $0 as? String } ?? []
        let program = (dict["Program"] as? String) ?? args.first
        let runAtLoad = (dict["RunAtLoad"] as? Bool) ?? false
        let keepAlive: Bool
        switch dict["KeepAlive"] {
        case let b as Bool: keepAlive = b
        case is [String: Any]: keepAlive = true
        default: keepAlive = false
        }
        let material = (program ?? "") + "\u{0}" + args.joined(separator: "\u{0}") + "\u{0}"
            + (runAtLoad ? "1" : "0") + (keepAlive ? "1" : "0")
        let hash = sha256Hex(Data(material.utf8))
        return StartupItem(plistPath: plistPath, label: label, program: program, arguments: args,
                           runAtLoad: runAtLoad, keepAlive: keepAlive, contentHash: hash)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
