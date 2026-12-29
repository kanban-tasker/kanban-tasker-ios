# Working on Kanban Tasker for Apple platforms

Read and follow the [Apple architecture](docs/architecture.md) before editing. Trace a change through the targets that consume it. Keep transport in `KanbanAPIClient`, workspace state in `WorkspaceStore` and presentation in the SwiftUI views and view models.

- When changing a serialized type in [Shared](Shared/), test older snapshots and the affected app, watch and widget readers.
- Review [configuration](docs/configuration.md) and [upgrade compatibility](COMPATIBILITY.md) before changing bundle identities, app groups, keychains or callback schemes. Keep signing and provider overrides local.
- Follow [contribution guidance](CONTRIBUTING.md). Use the [Apple testing skill](.agents/skills/kanban-apple-testing/SKILL.md) to select the relevant checks. Report the targets exercised and any signed device behavior still unverified.
