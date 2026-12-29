import XCTest
@testable import KanbanTasker

final class NotificationModelTests: XCTestCase {
    func testSignedOutTapDoesNotReplayOnNextSignIn() throws {
        var buffer = NotificationTaskRouteBuffer()
        let task = try XCTUnwrap(NotificationTaskDeepLink(taskId: 42, workspaceId: 7))

        buffer.receive(task, session: .signedOut)
        buffer.reconcile(.signedIn(2))
        XCTAssertNil(buffer.link)

        buffer.receive(task, session: .restoring)
        buffer.reconcile(.signedOut)
        buffer.reconcile(.signedIn(3))
        XCTAssertNil(buffer.link)
    }

    func testColdLaunchTapBelongsOnlyToTheRestoredSession() throws {
        var buffer = NotificationTaskRouteBuffer()
        let task = try XCTUnwrap(NotificationTaskDeepLink(taskId: 42, workspaceId: 7))

        buffer.receive(task, session: .restoring)
        buffer.reconcile(.signedIn(1))
        buffer.reconcile(.signedIn(1))
        XCTAssertEqual(buffer.link, task)
        buffer.reconcile(.signedIn(2))
        XCTAssertNil(buffer.link)
    }

    func testNotificationWaitsForCurrentForegroundAccessCheck() throws {
        var readiness = NotificationForegroundReadiness()
        XCTAssertFalse(readiness.isReady)
        let initial = try XCTUnwrap(readiness.beginCheck(isSceneActive: true))
        let active = try XCTUnwrap(readiness.beginCheck(isSceneActive: true))
        readiness.finishCheck(initial)
        XCTAssertFalse(readiness.isReady, "Stale bootstrap must not release a tap")
        XCTAssertNil(readiness.beginCheck(isSceneActive: false), "An inactive window must not replace the active ticket")
        readiness.finishCheck(active)
        XCTAssertNil(readiness.beginCheck(isSceneActive: false), "An inactive bootstrap must not close a ready gate")
        XCTAssertTrue(readiness.isReady)

        readiness.invalidate()
        readiness.finishCheck(active)
        XCTAssertFalse(readiness.isReady, "Backgrounding or signing out invalidates the prior check")
        let next = try XCTUnwrap(readiness.beginCheck(isSceneActive: true))
        readiness.finishCheck(next)
        XCTAssertTrue(readiness.isReady)
    }

    func testSuppressedForegroundCheckNeedsFreshAccessAfterStoreKit() throws {
        var readiness = NotificationForegroundReadiness()
        let original = try XCTUnwrap(readiness.beginCheck(isSceneActive: true))
        readiness.deferForStoreKit()
        readiness.finishCheck(original)
        XCTAssertFalse(readiness.isReady)
        let revision = try XCTUnwrap(readiness.postStoreKitRevision)

        readiness.invalidate() // Backgrounding does not turn a skipped check into a completed one.
        let retry = try XCTUnwrap(readiness.beginCheck(isSceneActive: true))
        XCTAssertEqual(readiness.postStoreKitRevision, revision)
        readiness.finishCheck(retry)
        XCTAssertTrue(readiness.isReady)
        XCTAssertNil(readiness.postStoreKitRevision)

        readiness.deferForStoreKit()
        let stale = try XCTUnwrap(readiness.beginCheck(isSceneActive: true))
        readiness.resetSession()
        readiness.finishCheck(stale)
        XCTAssertFalse(readiness.isReady)
        XCTAssertNil(readiness.postStoreKitRevision)
    }

    func testOnlyDeliveryReadAfterSameDeferredCheckCanReplaceBillingRead() throws {
        var readiness = NotificationForegroundReadiness()
        let oldRead = ContinuousClock.now - .seconds(1)
        readiness.deferForStoreKit()
        let revision = try XCTUnwrap(readiness.postStoreKitRevision)
        let read = ContinuousClock.now
        _ = readiness.beginCheck(isSceneActive: true)
        XCTAssertTrue(readiness.deliveryReadSatisfiesBillingCheck(revision, started: read))
        XCTAssertFalse(readiness.deliveryReadSatisfiesBillingCheck(revision, started: oldRead))
        XCTAssertFalse(readiness.deliveryReadSatisfiesBillingCheck(revision + 1, started: read))
        readiness.invalidate() // A real background transition requires a later read.
        XCTAssertFalse(readiness.deliveryReadSatisfiesBillingCheck(revision, started: read))
        readiness.resetSession()
        XCTAssertFalse(readiness.deliveryReadSatisfiesBillingCheck(revision, started: .now))
    }

    func testAPNsDeviceTokenConvertsToLowercaseHex() {
        let token = PushNotificationManager.hexToken(from: Data([0x00, 0x0f, 0xff, 0xa4]))

        XCTAssertEqual(token, "000fffa4")
    }

    func testAPNsEndpointMetadataIncludesLocalTimeContext() {
        let metadata = PushNotificationManager.registrationMetadata(
            bundleIdentifier: "com.example.KanbanTasker",
            environment: "sandbox",
            timeZoneIdentifier: "America/Detroit",
            localeIdentifier: "en_US"
        )

        XCTAssertEqual(metadata["bundleId"], "com.example.KanbanTasker")
        XCTAssertEqual(metadata["environment"], "sandbox")
        XCTAssertEqual(metadata["timeZoneIdentifier"], "America/Detroit")
        XCTAssertEqual(metadata["localeIdentifier"], "en_US")
    }

    func testAPNsEnvironmentUsesDevelopmentSigningEntitlementForLocalReleaseBuild() {
        let environment = PushNotificationManager.resolvedAPNsEnvironment(
            signedEntitlementValue: "development",
            configuredEnvironment: "production",
            fallbackEnvironment: "production"
        )

        XCTAssertEqual(environment, "sandbox")
    }

    func testAPNsEnvironmentUsesProductionSigningEntitlementForDistributedBuild() {
        let environment = PushNotificationManager.resolvedAPNsEnvironment(
            signedEntitlementValue: "production",
            configuredEnvironment: "sandbox",
            fallbackEnvironment: "sandbox"
        )

        XCTAssertEqual(environment, "production")
    }

    func testAPNsEnvironmentFallsBackToNormalizedBuildConfiguration() {
        let environment = PushNotificationManager.resolvedAPNsEnvironment(
            signedEntitlementValue: nil,
            configuredEnvironment: "development",
            fallbackEnvironment: "production"
        )

        XCTAssertEqual(environment, "sandbox")
    }

    func testAPNsEnvironmentReadsSignedValueFromEmbeddedProvisioningProfile() {
        let profile = """
        cms-envelope-prefix
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Entitlements</key>
            <dict>
                <key>aps-environment</key>
                <string>development</string>
            </dict>
        </dict>
        </plist>
        cms-envelope-suffix
        """

        XCTAssertEqual(
            PushNotificationManager.apnsEnvironmentFromProvisioningProfile(Data(profile.utf8)),
            "development"
        )
    }

    func testAPNsEnvironmentRejectsMalformedProvisioningProfile() {
        XCTAssertNil(
            PushNotificationManager.apnsEnvironmentFromProvisioningProfile(Data("not a profile".utf8))
        )
    }

    func testNotificationDeepLinkParsesNestedDataPayload() {
        let link = NotificationTaskDeepLink(userInfo: [
            "aps": [
                "alert": [
                    "title": "Task due",
                    "body": "Review launch checklist"
                ]
            ],
            "data": [
                "workspaceId": "123",
                "taskId": "456",
                "route": "/boards?workspaceId=123&taskId=456"
            ]
        ])

        XCTAssertEqual(link?.workspaceId, 123)
        XCTAssertEqual(link?.taskId, 456)
    }

    func testNotificationDeepLinkParsesFlatPayload() {
        let link = NotificationTaskDeepLink(userInfo: [
            "workspaceId": NSNumber(value: 8),
            "taskId": NSNumber(value: 99)
        ])

        XCTAssertEqual(link?.workspaceId, 8)
        XCTAssertEqual(link?.taskId, 99)
    }

    func testNotificationPreferencesDecodeWithOptionalUpdatedAt() throws {
        let json = """
        {
          "dueRemindersPushEnabled": true
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(NotificationPreferences.self, from: json)

        XCTAssertTrue(preferences.dueRemindersPushEnabled)
        XCTAssertNil(preferences.updatedAt)
    }
}
