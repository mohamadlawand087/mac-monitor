import Testing
@testable import MacMonitorCore

@Test func trustedSigners() {
    #expect(SignatureCategory.apple.isTrustedSigner)
    #expect(SignatureCategory.developerID.isTrustedSigner)
    #expect(!SignatureCategory.adHoc.isTrustedSigner)
    #expect(!SignatureCategory.missing.isTrustedSigner)
}
