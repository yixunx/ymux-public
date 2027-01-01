import XCTest
import YmuxProtocol

final class UsageLimitProtocolTests: XCTestCase {
    func testOlderHostAndOmittedFields() throws {
        let decoder = HostJSON.decoder(), encoder = HostJSON.encoder()
        let old = try decoder.decode(HostAPI.GoalsList.self, from: Data(#"{"revision":4,"goals":[]}"#.utf8))
        XCTAssertNil(old.usageLimits)
        XCTAssertFalse(String(decoding: try encoder.encode(old), as: UTF8.self).contains("usageLimits"))
        var item = HostAPI.UsageLimits.Provider(id: "future", name: "Other")
        item.windows = [.init(group: "g", label: "Monthly", remainingPercent: 22, resetsAt: Date(timeIntervalSince1970: 123456))]
        item.updatedAt = Date(timeIntervalSince1970: 123)
        item.error = "Offline"
        var change = HostAPI.WorkspaceChanged(revision: 5)
        XCTAssertTrue(change.isEmpty)
        change.usageLimits = .init(providers: [item])
        XCTAssertFalse(change.isEmpty)
        XCTAssertEqual(try decoder.decode(HostAPI.WorkspaceChanged.self, from: encoder.encode(change)), change)
        change.usageLimits = nil
        change.usageLimitsCleared = true
        XCTAssertFalse(change.isEmpty)
        XCTAssertEqual(HostAPI.Method.usageLimitsRefresh.version, 1)
        XCTAssertEqual(HostAPI.Method.settingsSetUsageLimits.version, 2)
    }
}
