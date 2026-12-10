import XCTest
@testable import YmuxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The user's passwd entry, read with getpwuid_r so that the `gh` polls can ask from several
/// threads at once (#429).
final class UserAccountTests: XCTestCase {
    func testItIsThisUsersEntryAlsoFromManyThreadsAtOnce() throws {
        let account = try XCTUnwrap(UserAccount.current())
        // getpwuid, on this one thread, as the reference.
        let entry = try XCTUnwrap(getpwuid(getuid()))
        XCTAssertEqual(account.name, entry.pointee.pw_name.map { String(cString: $0) })
        XCTAssertEqual(account.home, entry.pointee.pw_dir.map { String(cString: $0) })
        XCTAssertEqual(account.shell, entry.pointee.pw_shell.map { String(cString: $0) })
        final class Results: @unchecked Sendable { let lock = NSLock(); var values: [UserAccount?] = [] }
        let results = Results()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<200 {
                let value = UserAccount.current()
                results.lock.withLock { results.values.append(value) }
            }
        }
        XCTAssertEqual(results.values.count, 1600)
        XCTAssertTrue(results.values.allSatisfy { $0 == account })
        XCTAssertEqual(GitHubCLI.environment()["HOME"], account.home)
        XCTAssertEqual(GitHubCLI.environment()["USER"], account.name)
    }
}
