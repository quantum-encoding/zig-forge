import XCTest

@testable import GuardianShieldGUI

final class SurrealDBMonitorTests: XCTestCase {
    func testThereIsNoLoginWithoutAUserNameAndAPassword() {
        for (user, password) in [("", ""), ("ann", ""), ("", "pw1")] {
            XCTAssertThrowsError(try SurrealDBMonitor(user: user, password: password) { _ in }) { error in
                XCTAssertTrue(error is MissingDatabaseLogin)
                XCTAssertTrue(error.localizedDescription.contains("user name and a password"))
            }
        }
    }

    func testTheRequestCarriesTheLoginItWasGiven() throws {
        let monitor = try SurrealDBMonitor(user: "ann", password: "pw1") { _ in }
        // printf 'ann:pw1' | base64
        XCTAssertEqual(monitor.nextRequest().value(forHTTPHeaderField: "Authorization"), "Basic YW5uOnB3MQ==")
    }
}
