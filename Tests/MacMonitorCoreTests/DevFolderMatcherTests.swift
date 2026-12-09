import Testing
@testable import MacMonitorCore

@Suite struct DevFolderMatcherTests {
    let m = DevFolderMatcher(projectRoots: ["/Users/u/work"], home: "/Users/u")

    @Test func derivedData() {
        #expect(m.isDevBuild("/Users/u/Library/Developer/Xcode/DerivedData/App-x/Build/Products/Debug/App.app/Contents/MacOS/App"))
    }
    @Test func buildDirsUnderRoot() {
        #expect(m.isDevBuild("/Users/u/work/proj/.build/debug/tool"))
        #expect(m.isDevBuild("/Users/u/work/proj/target/release/cli"))
    }
    @Test func nonBuildOrOutsideRoot() {
        #expect(!m.isDevBuild("/Users/u/work/proj/scripts/tool"))
        #expect(!m.isDevBuild("/Users/u/Downloads/target/x"))
        #expect(!m.isDevBuild("/Users/u/workother/proj/target/x"))
    }

    @Test func dotDotEscapeNotDevBuild() {
        #expect(!m.isDevBuild("/Users/u/work/../evil/.build/x"))
        #expect(!m.isDevBuild("relative/.build/x"))
    }
    @Test func caseVariantStillMatches() {
        #expect(m.isDevBuild("/USERS/u/WORK/p/.build/x"))
    }
}
