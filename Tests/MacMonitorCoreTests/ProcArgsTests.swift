import Testing
@testable import MacMonitorCore

@Suite struct ProcArgsTests {
    @Test func parsesArgcPathAndArgs() {
        var buf: [UInt8] = []
        var argc = Int32(3)
        withUnsafeBytes(of: &argc) { buf.append(contentsOf: $0) }
        buf.append(contentsOf: Array("/usr/bin/python3".utf8)); buf.append(0)
        buf.append(contentsOf: [0, 0, 0])
        for a in ["python3", "-u", "/tmp/x.py"] { buf.append(contentsOf: Array(a.utf8)); buf.append(0) }
        buf.append(contentsOf: Array("HOME=/x".utf8)); buf.append(0)
        let r = ProcArgs.parse(buf)
        #expect(r?.executable == "/usr/bin/python3")
        #expect(r?.arguments == ["python3", "-u", "/tmp/x.py"])
    }

    @Test func returnsNilForTruncatedBuffer() {
        #expect(ProcArgs.parse([3, 0, 0, 0]) == nil)
    }
}
