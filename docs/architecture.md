# How the Apple clients fit together

The [Xcode project](../KanbanTasker.xcodeproj/project.pbxproj) contains six targets. The same SwiftUI app supplies the phone, tablet and Mac experience. The watch and widgets consume smaller representations of the user's agenda.

| Target | Responsibility |
| --- | --- |
| [KanbanTasker](../KanbanTasker/) | iOS, iPadOS and macOS app, session, workspaces, task editing and account settings |
| [KanbanTaskerWidgets](../KanbanTaskerWidgets/) | Widget extension for the main app |
| [KanbanTaskerWatch](../KanbanTaskerWatch/) | Watch app, cached agenda and task navigation |
| [KanbanTaskerWatchWidgets](../KanbanTaskerWatchWidgets/) | Watch widgets and complications |
| [KanbanTaskerTests](../KanbanTaskerTests/) | App state, networking, identity, billing and presentation tests |
| [KanbanTaskerWatchTests](../KanbanTaskerWatchTests/) | Watch behavior and snapshot tests |

[Shared](../Shared/) holds value types for widget snapshots, watch agendas and task details. It compiles into multiple targets. Keep older readers in mind when changing a serialized property.

```mermaid
flowchart LR
    Login[Browser or native sign-in] --> Session[App session]
    Session --> Store[WorkspaceStore]
    Store --> API[KanbanAPIClient]
    API --> Server[Your Kanban API]
    Store --> UI[Today, Boards and Calendar]
    Store --> Snap[Agenda snapshots]
    Snap --> Widget[Widgets]
    Snap --> Watch[Watch app]
```

## Trace a change

1. Start at [KanbanTaskerApp](../KanbanTasker/KanbanTaskerApp.swift). [AppConfiguration](../KanbanTasker/Services/App/AppConfiguration.swift) interprets the values compiled into the app. Review the [settings reference](configuration.md) before adding a switch.
2. [Authentication](../KanbanTasker/Services/Authentication/) handles browser sign-in and the native exchanges. A returned callback must belong to the pending sign-in. Keep account and endpoint changes isolated when saving credentials.
3. [WorkspaceStore](../KanbanTasker/Services/Workspaces/WorkspaceStore.swift) manages discovery and selected workspace state. [KanbanAPIClient](../KanbanTasker/Services/Networking/API/) separates request transport from the extensions for paging, Calendar, agenda and attachments. For example, compare a missing day in Calendar to the raw day returned by the Calendar paging code before changing date formatting.
4. [Views](../KanbanTasker/Views/) and [view models](../KanbanTasker/ViewModels/) turn that state into screens. The server controls membership, plan limits and access. The [Billing services](../KanbanTasker/Services/Billing/) also contain StoreKit code for official builds. Independent builds never use StoreKit for sales or recovery.
5. For stale watch content, follow the [phone coordinator](../KanbanTasker/Services/Watch/PhoneWatchAgendaCoordinator.swift), [snapshot](../Shared/WatchAgendaSnapshot.swift) and [watch store](../KanbanTaskerWatch/WatchAgendaStore.swift). For a widget issue, check [WidgetAgendaSnapshot](../Shared/WidgetAgendaSnapshot.swift), the extension's App Group and the URL scheme of its parent.

## Before submitting a change

Run the [checks for the affected targets](testing.md). For shared model or app identity changes, include watch, widgets and a signed install over the prior build. Use fictional data in screenshots and omit account identifiers, receipts and device logs from public reports. See [upgrade boundaries](../COMPATIBILITY.md).
