import Testing
@testable import MacMonitorCore

struct TopParserTests {
    @Test func usesLastSample() {
        let out = """
        Processes: 400 total
        PID    COMMAND          POWER
        633    foo              50.0
        1      launchd          0.1

        Processes: 400 total
        PID    COMMAND          POWER
        633    foo              12.5
        """
        let r = TopParser.parsePower(out)
        #expect(r == [633: 12.5])
    }

    @Test func garbageNeverCrashes() {
        #expect(TopParser.parsePower("").isEmpty)
        #expect(TopParser.parsePower("PID POWER\nabc def\n12\n7 1.5").count == 1)
    }
}
