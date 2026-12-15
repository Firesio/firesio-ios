import FiresioNotifications
import Foundation
import XCTest

final class FiresioNotificationsTests: XCTestCase {
    @MainActor
    func testPermissionManagerNeverPromptsAgainWhenAuthorized() async {
        var requestCount = 0
        var openSettingsCount = 0
        let manager = NotificationPermissionManager(
            statusProvider: { .authorized },
            onRequestAuthorization: {
                requestCount += 1
                return true
            },
            onOpenSettings: {
                openSettingsCount += 1
            }
        )

        let result = await manager.requestOrOpenSettings()
        XCTAssertEqual(result, .authorized)
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(openSettingsCount, 0)
        XCTAssertFalse(manager.status.needsAction)
    }

    @MainActor
    func testPermissionManagerOpensSettingsWhenDenied() async {
        var requestCount = 0
        var openSettingsCount = 0
        let manager = NotificationPermissionManager(
            statusProvider: { .denied },
            onRequestAuthorization: {
                requestCount += 1
                return false
            },
            onOpenSettings: {
                openSettingsCount += 1
            }
        )

        let result = await manager.requestOrOpenSettings()
        XCTAssertEqual(result, .denied)
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(openSettingsCount, 1)
        XCTAssertTrue(manager.status.needsAction)
    }

    @MainActor
    func testPermissionManagerPromptsOnceWhenNotDeterminedAndUpdatesStatus() async {
        var currentStatus: NotificationPermissionStatus = .notDetermined
        var requestCount = 0
        let manager = NotificationPermissionManager(
            statusProvider: { currentStatus },
            onRequestAuthorization: {
                requestCount += 1
                currentStatus = .authorized
                return true
            },
            onOpenSettings: {}
        )

        let first = await manager.requestOrOpenSettings()
        XCTAssertEqual(first, .authorized)
        XCTAssertEqual(requestCount, 1)

        let second = await manager.requestOrOpenSettings()
        XCTAssertEqual(second, .authorized)
        XCTAssertEqual(requestCount, 1)
    }

    func testResolvedTopicPreferenceDecodesServerPayload() throws {
        let json = """
        {
          "topics": [
            {
              "id": "booking_requested",
              "group": "bookings",
              "channels": ["push"],
              "mandatory": false,
              "delivery": "remote",
              "values": { "push": false }
            },
            {
              "id": "security_alert",
              "group": "account",
              "channels": ["push"],
              "mandatory": true,
              "delivery": "remote",
              "values": { "push": false }
            }
          ],
          "updatedAt": 1734200000000
        }
        """
        let decoded = try JSONDecoder().decode(ResolvedPreferencesResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.topics.count, 2)
        XCTAssertFalse(decoded.topics[0].isEnabled(channel: "push"))
        XCTAssertTrue(decoded.topics[1].isEnabled(channel: "push"))
    }
}
