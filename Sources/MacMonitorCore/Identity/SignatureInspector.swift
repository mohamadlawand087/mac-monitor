import Foundation
import Security
import CryptoKit

public final class SecStaticCodeInspector: @unchecked Sendable {
    private struct Key: Hashable {
        let path: String
        let inode: UInt64
        let dev: Int32
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        init(path: String, st: stat) {
            self.path = path
            inode = UInt64(st.st_ino)
            dev = st.st_dev
            size = Int64(st.st_size)
            mtimeSec = Int(st.st_mtimespec.tv_sec)
            mtimeNsec = Int(st.st_mtimespec.tv_nsec)
            ctimeSec = Int(st.st_ctimespec.tv_sec)
            ctimeNsec = Int(st.st_ctimespec.tv_nsec)
        }
    }

    private let lock = NSLock()
    private var cache: [Key: SignatureInfo] = [:]

    public init() {}

    public func inspect(path: String) -> SignatureInfo {
        var st = stat()
        guard stat(path, &st) == 0 else { return SignatureInfo(category: .missing) }
        let key = Key(path: path, st: st)
        lock.lock()
        let hit = cache[key]
        lock.unlock()
        if let hit { return hit }
        let (info, definitive) = Self.compute(path: path)
        // Re-stat: if the file changed while we inspected it, don't cache (TOCTOU).
        var st2 = stat()
        let stable = stat(path, &st2) == 0 && Key(path: path, st: st2) == key
        if definitive && stable {
            lock.lock()
            cache[key] = info
            lock.unlock()
        }
        return info
    }

    /// Returns the result and whether it is definitive (cacheable). Transient or unexpected
    /// Security failures fail closed to `.invalid` and are never cached.
    private static func compute(path: String) -> (SignatureInfo, Bool) {
        let invalid = (SignatureInfo(category: .invalid), false)
        var code: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code)
        if createStatus == errSecCSUnsigned { return (SignatureInfo(category: .unsigned), true) }
        guard createStatus == errSecSuccess, let code else { return invalid }

        let validity = SecStaticCodeCheckValidity(
            code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | SecCSFlags.noNetworkAccess.rawValue), nil)
        if validity == errSecCSUnsigned { return (SignatureInfo(category: .unsigned), true) }

        var infoRef: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef)
        guard infoStatus == errSecSuccess, let dict = infoRef as? [String: Any] else { return invalid }
        guard let identifier = dict[kSecCodeInfoIdentifier as String] as? String else {
            return (SignatureInfo(category: .unsigned), true)
        }
        let teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String
        let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        let signer = certs.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }
        func make(_ c: SignatureCategory) -> (SignatureInfo, Bool) {
            (SignatureInfo(category: c, teamID: teamID, signingIdentifier: identifier, signerName: signer), true)
        }
        if validity != errSecSuccess {
            // Only a genuine signature failure is definitive; other errors may be transient.
            let definitive = [errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSSignatureNotVerifiable,
                              errSecCSSignatureUnsupported, errSecCSResourcesNotFound, errSecCSResourcesInvalid,
                              errSecCSResourceDirectoryFailed, errSecCSResourceNotSupported, errSecCSResourceRulesInvalid,
                              errSecCSStaticCodeChanged, errSecCSBadObjectFormat, errSecCSBadResource]
                .contains(validity)
            return (make(.invalid).0, definitive)
        }

        let flags = (dict[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        if flags & SecCodeSignatureFlags.adhoc.rawValue != 0 || certs.isEmpty { return make(.adHoc) }

        if satisfies(code, "anchor apple") { return make(.apple) }
        if satisfies(code, "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9]") {
            return make(.appStore)
        }
        if satisfies(code, "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]") {
            return make(.developerID)
        }
        return make(.adHoc)
    }

    private static func satisfies(_ code: SecStaticCode, _ requirement: String) -> Bool {
        var req: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess,
              let req else { return false }
        return SecStaticCodeCheckValidity(code, .noNetworkAccess, req) == errSecSuccess
    }

    public static func sha256(ofFileAt path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        do {
            while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
