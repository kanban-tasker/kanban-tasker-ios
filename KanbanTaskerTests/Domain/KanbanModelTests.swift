import XCTest
@testable import KanbanTasker

final class KanbanModelTests: XCTestCase {
    @MainActor
    func testTaskDecodesBackendDatePayload() throws {
        let json = """
        {
          "id": 42,
          "boardId": 7,
          "title": "Ship mobile MVP",
          "description": "Finish the SwiftUI app",
          "category": "In Progress",
          "columnIndex": 1,
          "priority": "High",
          "colorKey": "High",
          "tags": "ios, mvp",
          "dueAt": "2026-05-12T21:00:00Z",
          "isArchived": false,
          "steps": []
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFallback

        let task = try decoder.decode(KanbanTask.self, from: json)

        XCTAssertEqual(task.id, 42)
        XCTAssertEqual(task.positionKey, 1)
        XCTAssertEqual(task.effectivePriority, .high)
        XCTAssertEqual(task.tagList, ["ios", "mvp"])
        XCTAssertNotNil(task.dueAt)
    }

    func testTaskDecodesPositionKeyPayload() throws {
        let json = """
        {
          "id": 43,
          "boardId": 7,
          "title": "Ordered task",
          "category": "Open",
          "positionKey": 1500000,
          "isArchived": false
        }
        """.data(using: .utf8)!
        let task = try JSONDecoder().decode(KanbanTask.self, from: json)

        XCTAssertEqual(task.positionKey, 1_500_000)
    }

    func testTaskDecodesChecklistSummaryCounts() throws {
        let json = """
        {
          "id": 44,
          "boardId": 7,
          "title": "Agenda task",
          "category": "Open",
          "positionKey": 1500000,
          "isArchived": false,
          "checklistCount": 3,
          "completedChecklistCount": 2
        }
        """.data(using: .utf8)!
        let task = try JSONDecoder().decode(KanbanTask.self, from: json)

        XCTAssertEqual(task.checklistCount, 3)
        XCTAssertEqual(task.completedChecklistCount, 2)
        XCTAssertEqual(task.effectiveChecklistCount, 3)
        XCTAssertEqual(task.effectiveCompletedChecklistCount, 2)
    }

    func testTaskChecklistSummaryFallsBackToSteps() throws {
        let json = """
        {
          "id": 45,
          "boardId": 7,
          "title": "Board task",
          "category": "Open",
          "positionKey": 1500000,
          "isArchived": false,
          "steps": [
            { "id": 1, "taskId": 45, "title": "One", "isComplete": true, "position": 0 },
            { "id": 2, "taskId": 45, "title": "Two", "isComplete": false, "position": 1 }
          ]
        }
        """.data(using: .utf8)!
        let task = try JSONDecoder().decode(KanbanTask.self, from: json)

        XCTAssertNil(task.checklistCount)
        XCTAssertNil(task.completedChecklistCount)
        XCTAssertEqual(task.effectiveChecklistCount, 2)
        XCTAssertEqual(task.effectiveCompletedChecklistCount, 1)
    }

    @MainActor
    func testTaskDecodesActivityEntries() throws {
        let json = """
        {
          "id": 48,
          "boardId": 7,
          "title": "Activity task",
          "category": "Open",
          "positionKey": 1500000,
          "isArchived": false,
          "activityEntries": [
            {
              "id": 91,
              "taskId": 48,
              "authorUserProfileId": 12,
              "authorDisplayName": "Alex",
              "body": "Checked with design.",
              "createdAt": "2026-07-01T14:30:00Z",
              "updatedAt": "2026-07-01T15:00:00Z",
              "deletedAt": null
            }
          ]
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFallback

        let task = try decoder.decode(KanbanTask.self, from: json)

        XCTAssertEqual(task.activityEntries?.count, 1)
        XCTAssertEqual(task.activityEntries?.first?.authorDisplayName, "Alex")
        XCTAssertEqual(task.activityEntries?.first?.body, "Checked with design.")
        XCTAssertNotNil(task.activityEntries?.first?.updatedAt)
        XCTAssertNil(task.activityEntries?.first?.deletedAt)
    }

    func testTaskDoesNotEncodeChecklistSummaryCounts() throws {
        let task = KanbanTask(
            id: 46,
            boardId: 7,
            title: "Saved task",
            description: nil,
            category: "Open",
            positionKey: 1500000,
            priority: nil,
            colorKey: nil,
            tags: nil,
            startAt: nil,
            dueAt: nil,
            endAt: nil,
            finishedAt: nil,
            archivedAt: nil,
            reminderTime: nil,
            reminderOffsetMinutes: nil,
            recurrenceKind: nil,
            recurrenceBehavior: nil,
            recurrenceInterval: nil,
            recurrenceTargetColumn: nil,
            recurrenceSourceTaskId: nil,
            isArchived: false,
            steps: [],
            workspaceId: nil,
            workspaceName: nil,
            boardName: nil,
            columnName: nil,
            checklistCount: 3,
            completedChecklistCount: 2
        )

        let data = try JSONEncoder().encode(task)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertNil(object["checklistCount"])
        XCTAssertNil(object["completedChecklistCount"])
    }

    func testTaskDecodesNegativeReminderOffsetAsNoReminder() throws {
        let json = """
        {
          "id": 47,
          "boardId": 7,
          "title": "No reminder",
          "category": "Open",
          "positionKey": 1500000,
          "isArchived": false,
          "reminderOffsetMinutes": -1
        }
        """.data(using: .utf8)!

        let task = try JSONDecoder().decode(KanbanTask.self, from: json)

        XCTAssertNil(task.reminderOffsetMinutes)
    }

    func testTaskEncodesNoReminderAsNegativeOne() throws {
        var task = KanbanTask.blank(boardId: 7, columnName: "Open")
        task.reminderOffsetMinutes = nil

        let data = try JSONEncoder().encode(task)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["reminderOffsetMinutes"] as? Int, -1)
    }

    func testTaskEncodesAtDueTimeReminderAsZero() throws {
        var task = KanbanTask.blank(boardId: 7, columnName: "Open")
        task.reminderOffsetMinutes = 0

        let data = try JSONEncoder().encode(task)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["reminderOffsetMinutes"] as? Int, 0)
    }

    @MainActor
    func testUnknownReminderOffsetUsesCustomReminderOption() {
        XCTAssertEqual(TaskReminderOption.option(for: 120), .custom)
        XCTAssertTrue(TaskReminderOption.options(for: 120).contains(.custom))
        XCTAssertFalse(TaskReminderOption.options(for: 15).contains(.custom))
        XCTAssertNil(TaskReminderOption.custom.minutes)
    }

    func testTagFormattingDeduplicatesCaseInsensitiveTags() {
        let joined = TagFormatting.join([" iOS ", "mvp", "ios", "", "Backend"])

        XCTAssertEqual(joined, "iOS, mvp, Backend")
    }

    func testAuthUserSignInEmailDoesNotUseBillingContact() {
        let user = KanbanAuthUser(
            id: 1,
            displayName: "Alex Example",
            email: "signin@example.com",
            billingEmail: "contact@example.com",
            billingDisplayName: nil,
            billingEmailUpdatedAt: nil,
            identities: [
                UserIdentity(
                    id: 10,
                    provider: "microsoft",
                    issuer: "https://login.microsoftonline.com/common",
                    subject: "subject",
                    tenantId: nil,
                    email: "signin@example.com",
                    emailVerified: true,
                    displayName: "Alex Example",
                    createdAt: nil,
                    lastUsedAt: Date(timeIntervalSince1970: 100)
                )
            ]
        )

        XCTAssertEqual(user.signInEmail, "signin@example.com")
        XCTAssertEqual(user.preferredEmail, "signin@example.com")
        XCTAssertEqual(user.billingContactEmail, "contact@example.com")
    }

    func testAuthUserSignInEmailFallsBackToMostRecentVerifiedIdentity() {
        let olderIdentity = UserIdentity(
            id: 10,
            provider: "apple",
            issuer: "https://appleid.apple.com",
            subject: "apple-subject",
            tenantId: nil,
            email: "old@example.com",
            emailVerified: true,
            displayName: "Alex",
            createdAt: nil,
            lastUsedAt: Date(timeIntervalSince1970: 100)
        )
        let newerIdentity = UserIdentity(
            id: 11,
            provider: "microsoft",
            issuer: "https://login.microsoftonline.com/common",
            subject: "ms-subject",
            tenantId: nil,
            email: "new@example.com",
            emailVerified: true,
            displayName: "Alex",
            createdAt: nil,
            lastUsedAt: Date(timeIntervalSince1970: 200)
        )
        let unverifiedIdentity = UserIdentity(
            id: 12,
            provider: "apple",
            issuer: "https://appleid.apple.com",
            subject: "unverified-subject",
            tenantId: nil,
            email: "unverified@example.com",
            emailVerified: false,
            displayName: "Alex",
            createdAt: nil,
            lastUsedAt: Date(timeIntervalSince1970: 300)
        )
        let user = KanbanAuthUser(
            id: 1,
            displayName: "Alex Example",
            email: " ",
            billingEmail: "billing@example.com",
            billingDisplayName: nil,
            billingEmailUpdatedAt: nil,
            identities: [olderIdentity, newerIdentity, unverifiedIdentity]
        )

        XCTAssertEqual(user.signInEmail, "new@example.com")
        XCTAssertEqual(user.preferredEmail, "new@example.com")
        XCTAssertEqual(user.billingContactEmail, "billing@example.com")
    }

    @MainActor
    func testAccountDeletionAppleManagedActiveSubscriptionDetection() {
        let appleActive = AccountDeletionSummary(
            canDelete: true,
            confirmationText: "DELETE",
            linkedIdentityCount: 1,
            connectedMicrosoftTodoCount: 0,
            workspaceCount: 1,
            soleMemberWorkspaceCount: 1,
            sharedWorkspaceCount: 0,
            boardCount: 2,
            taskCount: 10,
            listCount: 1,
            billingProvider: "apple",
            billingManagementMode: "app_store",
            billingSubscriptionStatus: "active",
            billingCanCancelSubscription: false,
            billingRequiresExternalSubscriptionManagement: true,
            externalSubscriptionManagementMessage: nil,
            deletedData: [],
            retainedData: []
        )

        let appleExpired = AccountDeletionSummary(
            canDelete: true,
            confirmationText: "DELETE",
            linkedIdentityCount: 1,
            connectedMicrosoftTodoCount: 0,
            workspaceCount: 1,
            soleMemberWorkspaceCount: 1,
            sharedWorkspaceCount: 0,
            boardCount: 2,
            taskCount: 10,
            listCount: 1,
            billingProvider: "apple",
            billingManagementMode: "app_store",
            billingSubscriptionStatus: "expired",
            billingCanCancelSubscription: false,
            billingRequiresExternalSubscriptionManagement: true,
            externalSubscriptionManagementMessage: nil,
            deletedData: [],
            retainedData: []
        )

        let stripeActive = AccountDeletionSummary(
            canDelete: true,
            confirmationText: "DELETE",
            linkedIdentityCount: 1,
            connectedMicrosoftTodoCount: 0,
            workspaceCount: 1,
            soleMemberWorkspaceCount: 1,
            sharedWorkspaceCount: 0,
            boardCount: 2,
            taskCount: 10,
            listCount: 1,
            billingProvider: "stripe",
            billingManagementMode: "portal",
            billingSubscriptionStatus: "active",
            billingCanCancelSubscription: true,
            billingRequiresExternalSubscriptionManagement: true,
            externalSubscriptionManagementMessage: nil,
            deletedData: [],
            retainedData: []
        )

        var googlePlayActive = appleActive
        googlePlayActive.billingProvider = "google_play"
        googlePlayActive.billingManagementMode = "play_store"

        XCTAssertTrue(appleActive.isAppleManagedActiveSubscription)
        XCTAssertFalse(appleExpired.isAppleManagedActiveSubscription)
        XCTAssertFalse(stripeActive.isAppleManagedActiveSubscription)
        XCTAssertTrue(googlePlayActive.isGooglePlayManagedActiveSubscription)
        XCTAssertFalse(appleActive.isGooglePlayManagedActiveSubscription)
        XCTAssertFalse(stripeActive.isGooglePlayManagedActiveSubscription)
    }

    @MainActor
    func testAppleDeletionReauthorizationDependsOnLinkedIdentityNotBillingProvider() {
        let microsoft = UserIdentity(
            id: 1,
            provider: "microsoft",
            issuer: "https://login.microsoftonline.com/tenant/v2.0",
            subject: "microsoft-subject",
            tenantId: "tenant",
            email: "person@example.com",
            emailVerified: true,
            displayName: "Person",
            createdAt: nil,
            lastUsedAt: nil
        )
        let apple = UserIdentity(
            id: 2,
            provider: " Apple ",
            issuer: "https://appleid.apple.com",
            subject: "apple-subject",
            tenantId: nil,
            email: nil,
            emailVerified: true,
            displayName: nil,
            createdAt: nil,
            lastUsedAt: nil
        )
        var user = KanbanAuthUser(
            id: 1,
            displayName: "Person",
            email: "person@example.com",
            billingEmail: nil,
            billingDisplayName: nil,
            billingEmailUpdatedAt: nil,
            identities: [microsoft]
        )

        XCTAssertFalse(user.hasLinkedAppleIdentity)
        user.identities.append(apple)
        XCTAssertTrue(user.hasLinkedAppleIdentity)
    }

    @MainActor
    func testAccountDeletionWarningCodesDecodeTolerantly() throws {
        let oldPayload = """
        {
          "deleted": true,
          "message": "Account deleted.",
          "billing": {
            "productCode": "kanban_tasker",
            "accountId": "acct_1",
            "deleted": true,
            "contactAnonymized": true,
            "canceledSubscriptions": [],
            "warnings": ["Apple revocation could not be completed."]
          },
          "warnings": []
        }
        """.data(using: .utf8)!
        let oldResult = try JSONDecoder().decode(AccountDeletionResult.self, from: oldPayload)
        XCTAssertTrue(oldResult.deleted)
        XCTAssertNil(oldResult.billing?.warningCodes)
        XCTAssertNil(oldResult.warningCodes)
        XCTAssertEqual(oldResult.completionNotice, "Account deleted.")

        let newPayload = """
        {
          "deleted": true,
          "message": "Account deleted.",
          "billing": {
            "productCode": "kanban_tasker",
            "accountId": "acct_1",
            "deleted": true,
            "contactAnonymized": true,
            "canceledSubscriptions": [],
            "warnings": ["Apple revocation could not be completed."],
            "warningCodes": ["apple_revoke_failed"]
          },
          "warnings": []
        }
        """.data(using: .utf8)!
        let newResult = try JSONDecoder().decode(AccountDeletionResult.self, from: newPayload)
        XCTAssertEqual(newResult.billing?.warningCodes, ["apple_revoke_failed"])
        XCTAssertNil(newResult.warningCodes)
        XCTAssertEqual(
            newResult.completionNotice,
            "Account deleted, but Apple access could not be revoked automatically. "
                + "Remove Kanban Tasker manually from Sign in with Apple in your Apple Account settings."
        )

        let topLevelPayload = """
        {
          "deleted": true,
          "message": "Account deleted.",
          "billing": null,
          "warnings": [],
          "warningCodes": ["apple_revoke_not_configured"]
        }
        """.data(using: .utf8)!
        let topLevelResult = try JSONDecoder().decode(AccountDeletionResult.self, from: topLevelPayload)
        XCTAssertEqual(topLevelResult.warningCodes, ["apple_revoke_not_configured"])
        XCTAssertEqual(
            topLevelResult.completionNotice,
            "Account deleted, but Apple access could not be revoked automatically. "
                + "Remove Kanban Tasker manually from Sign in with Apple in your Apple Account settings."
        )
    }
}
