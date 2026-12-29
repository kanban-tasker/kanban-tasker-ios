import XCTest
import SwiftUI
@testable import KanbanTasker

@MainActor
final class MicrosoftTodoNavigationTests: XCTestCase {
    func testMoreNavigationKeepsWorkspaceAndSettingsOnOneValueBasedPath() {
        var path = NavigationPath()
        path.append(MoreWorkspaceDestination.workspaces)
        XCTAssertEqual(path.count, 1)
        path.removeLast()
        for page in [AppPage.scheduler, .lists, .tags, .ai, .subscribe, .settings] {
            path.append(page)
            XCTAssertEqual(path.count, 1)
            path.removeLast()
            XCTAssertTrue(path.isEmpty)
        }
        path = NavigationPath(SettingsNavigationState.phoneImportPath)
        XCTAssertEqual(path.count, 2)
        path.removeLast()
        XCTAssertEqual(path.count, 1, "Import Back keeps the Settings parent")
        path.removeLast()
        XCTAssertTrue(path.isEmpty)
    }
    func testPrimaryNavigationOmitsImportButKeepsLegacyDestination() {
        XCTAssertFalse(AppPage.primaryPages.contains(.microsoftTodo))
        XCTAssertEqual(AppPage.primaryPages.filter { $0 == .settings }.count, 1)
        XCTAssertEqual(AppPage(rawValue: "Microsoft To Do"), .microsoftTodo)
        XCTAssertTrue(AppPage.allCases.contains(.microsoftTodo))
    }

    func testRestoredImportHasOneDestinationAndStandardBackToSettings() {
        var navigation = SettingsNavigationState(restoring: .microsoftTodo)
        XCTAssertEqual(navigation.path, [.microsoftTodo])
        navigation.path.removeLast()
        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertTrue(SettingsNavigationState().path.isEmpty)
        XCTAssertTrue(SettingsNavigationState(restoring: .settings).path.isEmpty)
        var phonePath = SettingsNavigationState.phoneImportPath
        XCTAssertEqual(phonePath, [.settings, .microsoftTodo])
        XCTAssertEqual(phonePath.filter { $0 == .microsoftTodo }.count, 1)
        phonePath.removeLast()
        XCTAssertEqual(phonePath, [.settings])
    }

    func testLegacySplitRouteKeepsSettingsParentAndClearsBoard() {
        var navigation = AppSplitNavigationState(page: .boards, selectedBoardID: 42)
        navigation.selectPage(.microsoftTodo)
        XCTAssertEqual(navigation.page, .microsoftTodo)
        XCTAssertEqual(navigation.page.sidebarParent, .settings)
        XCTAssertNil(navigation.selectedBoardID)
        navigation.selectPage(.settings)
        XCTAssertEqual(navigation.page.sidebarParent, .settings)
    }

    func testCleanupStatusOnlyReadsExistingKanbanStatusEndpoint() async {
        let api = makeClient(connected: true, allowed: true)
        let todo = MicrosoftTodoStore()
        await todo.loadConnectionStatus(api: api)
        XCTAssertEqual(todo.status?.isConnected, true)
        XCTAssertFalse(todo.needsConnection)
        XCTAssertTrue(todo.tasks.isEmpty)
        XCTAssertTrue(todo.lists.isEmpty)
        XCTAssertNil(todo.errorMessage)
    }

    func testDisconnectedStatusDoesNotConnectOrImport() async {
        let todo = MicrosoftTodoStore()
        await todo.loadConnectionStatus(api: makeClient(connected: false, allowed: true))
        XCTAssertEqual(todo.status?.isConnected, false)
        XCTAssertTrue(todo.needsConnection)
        XCTAssertTrue(todo.tasks.isEmpty)
    }

    func testStatusFailureIsVisibleAndReadOnlyRetryRecovers() async {
        let todo = MicrosoftTodoStore()
        await todo.loadConnectionStatus(api: makeClient(connected: false, allowed: false))
        XCTAssertNotNil(todo.errorMessage)
        XCTAssertNil(todo.status)
        await todo.loadConnectionStatus(api: makeClient(connected: true, allowed: true))
        XCTAssertNil(todo.errorMessage)
        XCTAssertEqual(todo.status?.isConnected, true)
    }

    func testCleanupDisconnectUsesOnlyExistingDeleteAndHonorsServerDenial() async {
        for permitted in [false, true] {
            let todo = MicrosoftTodoStore()
            let api = makeClient(connected: true, allowed: true)
            await todo.loadConnectionStatus(api: api)
            URLProtocolMock.requestHandler = { request in
                XCTAssertEqual(request.httpMethod, "DELETE")
                XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/connection")
                let body = Data(#"{"isAvailable":true,"requiresMicrosoftSignIn":false,"isConnected":false,"accountName":"Fixture","message":"Disconnected"}"#.utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: permitted ? 200 : 403,
                                        httpVersion: nil, headerFields: nil)!, body)
            }
            await todo.disconnect(api: api)
            XCTAssertEqual(todo.status?.isConnected, !permitted)
            XCTAssertEqual(todo.errorMessage == nil, permitted)
            XCTAssertFalse(todo.isDisconnecting)
        }
    }

    private func makeClient(connected: Bool, allowed: Bool) -> KanbanAPIClient {
        let body = Data("""
        {"isAvailable":true,"requiresMicrosoftSignIn":false,"isConnected":\(connected),"accountName":"Fixture","message":""}
        """.utf8)
        URLProtocolMock.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/v1/microsoft-todo/status")
            return (HTTPURLResponse(url: request.url!, statusCode: allowed ? 200 : 403,
                                    httpVersion: nil, headerFields: nil)!, body)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolMock.self]
        return KanbanAPIClient(baseURL: URL(string: "https://todo-navigation.invalid")!,
            authService: LocalDevAuthService(userName: "fixture@example.test"), session: URLSession(configuration: config))
    }
}
