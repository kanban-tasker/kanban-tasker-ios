# Apple compatibility and upgrades

## Evaluation target

Use Xcode 27 and the simulators in the setup guide. Separate bundle IDs, app groups and keychains keep test installs isolated. Use your own team for device signing.

Test against the API and client revisions selected for the same installation. Record the revision of each component and the migration state before an upgrade. Test new versions first with a disposable copy of the installation. This candidate has no long-term support schedule.

## Keep the same installation

Keep the signing team, bundle IDs, keychain access groups, App Group, provider registrations and redirect settings together across app, watch and widget targets. The self-hosted app keys its saved session by the full API URL, including a trailing slash if present. Changing that spelling can require sign-in again. The managed app retains its own host-based keychain lookup and uses its bundled server outside local development. A saved developer URL cannot redirect a managed release.

For a different server, generate a fresh project with a separate bundle ID, App Group and keychain. Never reuse the same address for unrelated accounts. Test on a separate simulator. Independent OIDC builds share the callback scheme, so keep a single handler on each device.

The independent project uses its own bundle ID for the task and task-drag types. Generate the project before building so the declared types match the Swift code. Test dragging a task between columns after upgrading. The managed app retains its existing type identifiers.

## Rehearse an upgrade

1. Use a test account and a disposable installation of the previous version. Confirm a task and attachment reached the server. Back up the database and attachment storage together. Keep the previous build and a private record of its non-secret settings.
2. Generate the updated project in a new directory with the same identifiers and capabilities. Restore the reviewed local configuration there. The project helper intentionally omits local overrides. Keep the app and extension build numbers aligned and use a higher build number than the existing installation.
3. Install over the existing test app without deleting it or resetting the simulator. Check the account, workspace, task and file after a cold launch. Confirm widgets and the paired watch show the correct account. Sign out and check that previous account data disappears from widgets.
4. If the new app fails, stop rollout. Check the effective API URL, entitlements, bundle IDs and signing team before resetting anything. Test a recovery build from the last known good revision against a copy of the current installation. Confirm server and local storage compatibility before shipping a replacement.

## Regression checks

Use fixtures for missing, disabled, granted and expired Billing. Exercise an account switch and a canceled login. Compare Today and Calendar in two time zones. Check widget navigation and a restored session with a device build. Label simulator and StoreKit fixture results separately from signed-device results.

## Compatibility checks for v0.1.0

From a full clone of this repository, open the exact source used for these checks in a new sibling directory. Run in Bash with an unused destination.

```sh
git fetch --no-tags origin refs/tags/v0.1.0 &&
  test "$(git rev-parse 'FETCH_HEAD^{commit}')" = "f28219d1670bd1b9ed0dcf569203e529e1b03eff" &&
  git worktree add --detach ../kanban-tasker-ios-v0.1.0 f28219d1670bd1b9ed0dcf569203e529e1b03eff
```

Build 24 is the source manifest value for this release. For an installed app, verify its actual build, bundle and team identifiers, keychain access groups and callback registrations before attempting an upgrade.

| Client | Counterpart | What was verified |
| --- | --- | --- |
| Apple 1.2.0, build 24 | Standalone Swift and local configuration | The standalone Swift check and 10 configuration checks passed. |
| macOS | Local release fixtures | Xcode reported 1,938 tests including 44 skips, plus 203 mock store and 62 provider tests. Zero failures. |
| iPhone simulator | Local release fixtures | Xcode reported 1,928 tests including 43 skips, plus seven mock store tests. Zero failures. |
| watchOS simulator | Companion app fixtures | The combined test result reported 25 passes with no skips or failures. |
| iOS, iPadOS and macOS | [API 2.1.54](https://github.com/kanban-tasker/kanban-tasker/tree/v0.1.0) | The release check did not exercise a distribution-signed client against a running API. |

To repeat these checks, run `bash checks/community.sh mac`, `bash checks/community.sh phone` and `bash checks/community.sh watch` from a clean clone with the matching simulator runtimes. The [test script](checks/community.sh) creates its own temporary devices. Mock store and provider tests do not authenticate a live account.\n\nBefore distribution, verify the callback for each enabled provider, upgrade an existing installation and confirm that the same account and workspace reopen. Test purchases and restoration separately if Billing is enabled.
