import SwiftUI
import WatchKit

@main
struct KanbanTaskerWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchNotificationAppDelegate.self) private var appDelegate
    @State private var store = WatchAgendaStore()

    var body: some Scene {
        WindowGroup {
            WatchAgendaRootView(store: store)
                .task { [store] in
                    WatchNotificationAppDelegate.notificationTaskHandler = { [weak store] taskID in
                        store?.handle(.task(taskID))
                    }
                    store.start()
                    await store.synchronizeOnLaunch()
                }
                .onOpenURL { url in
                    guard let route = WatchAgendaRoute.parse(url) else { return }
                    store.handle(route)
                }
        }
    }
}
