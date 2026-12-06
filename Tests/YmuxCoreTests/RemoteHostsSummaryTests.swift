import XCTest
@testable import YmuxCore

/// The sidebar's Remote hosts button (#290): one state, symbol and sentence for every host.
final class RemoteHostsSummaryTests: XCTestCase {
    private func summary(_ hosts: [(String, RemoteHost.Reachability)]) -> RemoteHostsSummary {
        RemoteHostsSummary(hosts.map { .init(name: $0.0, reachability: $0.1) })
    }

    func testNoHostsHasNothingToShow() {
        let s = summary([])
        XCTAssertNil(s.state)
        XCTAssertEqual(s.description, "")
        XCTAssertFalse(s.needsAttention)
    }

    func testOneHostNamesItInEachState() {
        XCTAssertEqual(summary([("Work Coder", .connected)]).state, .connected)
        XCTAssertEqual(summary([("Work Coder", .connected)]).description, "Work Coder is connected")
        XCTAssertEqual(summary([("Work Coder", .connecting)]).state, .connecting)
        XCTAssertEqual(summary([("Work Coder", .connecting)]).description, "Connecting to Work Coder")
        // The only host offline is all of them: the crossed-out cloud, not the warning.
        XCTAssertEqual(summary([("Work Coder", .offline)]).state, .allOffline)
        XCTAssertEqual(summary([("Work Coder", .offline)]).description, "Work Coder is offline")
    }

    func testManyHosts() {
        let all = summary([("A", .connected), ("B", .connected), ("C", .connected)])
        XCTAssertEqual(all.state, .connected)
        XCTAssertEqual(all.description, "All 3 hosts are connected")
        XCTAssertFalse(all.needsAttention)

        let connecting = summary([("A", .connected), ("B", .connecting), ("C", .connecting)])
        XCTAssertEqual(connecting.state, .connecting)
        XCTAssertEqual(connecting.description, "Connecting to 2 hosts")
        XCTAssertFalse(connecting.needsAttention, "connecting is no reason to look yet")

        let one = summary([("A", .connected), ("Home Linux", .offline), ("C", .connected)])
        XCTAssertEqual(one.state, .someOffline)
        XCTAssertEqual(one.description, "Home Linux is offline")
        XCTAssertTrue(one.needsAttention)

        let two = summary([("A", .offline), ("B", .offline), ("C", .connected)])
        XCTAssertEqual(two.description, "2 of 3 hosts are offline")

        let none = summary([("A", .offline), ("B", .offline)])
        XCTAssertEqual(none.state, .allOffline)
        XCTAssertEqual(none.description, "All 2 hosts are offline")
        XCTAssertTrue(none.needsAttention)
    }

    func testOfflineWinsOverConnecting() {
        let s = summary([("Work Coder", .connected), ("Home Linux", .offline), ("GPU Box", .connecting)])
        XCTAssertEqual(s.state, .someOffline)
        XCTAssertEqual(s.offline, ["Home Linux"])
        XCTAssertEqual(s.connecting, ["GPU Box"])
    }

    /// The state reads from the symbol's shape, not only its color.
    func testEachStateHasItsOwnSymbol() {
        let symbols = [summary([("A", .connected)]), summary([("A", .connecting)]), summary([("A", .connected), ("B", .offline)]), summary([("A", .offline)])].map(\.symbol)
        XCTAssertEqual(Set(symbols).count, 4, "\(symbols)")
    }
}
