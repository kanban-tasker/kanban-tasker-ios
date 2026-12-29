---
name: kanban-apple-testing
description: Select and run local Kanban Tasker Apple checks for SwiftUI, login callbacks, Billing and StoreKit recovery, shared agenda snapshots, widgets, Watch or release bundles.
---

# Verify an Apple client change

Use the [target map](../../../docs/architecture.md) to identify readers of the affected state. Run from the repository root. Keep test accounts, identifiers and app containers isolated from existing installations.

## Pick a suite

On a Mac with Xcode 27, use the [local test runner](../../../checks/community.sh). It creates disposable simulators. Check that the [required simulator runtimes](../../../docs/testing.md) are installed before starting.

| Command | Coverage |
| --- | --- |
| `bash checks/community.sh mac` | Mac app tests, mocked purchase recovery and direct-provider fixtures |
| `bash checks/community.sh providers` | Direct-provider fixtures alone, including independent Billing behavior |
| `bash checks/community.sh phone` | iPhone simulator tests, including sign-in and subscription presentation |
| `bash checks/community.sh watch` | Watch tests and validation of the executed test count |

- **Session and workspace changes.** Cancel a pending login and check that a late callback cannot change accounts. Verify sign-out clears the prior workspace and pending reads cannot restore it.
- **Payments.** Use the Mac suite for `BillingStoreTests`. Keep the independent client on server access checks with Billing on or off. Neither mode should invoke StoreKit. In the separate mocked store host, cover repeated restore, earlier expired periods and active access. A retry must preserve valid access and avoid duplicate delivery.
- **Shared models.** Exercise an older cached snapshot and a fresh one. Check the all-day date and a timed task near midnight on the phone and watch. Verify widget navigation opens the expected task.

## Check verification tools without Xcode

```sh
python3 -B checks/test_watch_results.py
python3 -B checks/test_release_bundle.py
```

These test the result parser and bundle checker with fixtures. Treat empty or entirely skipped watch runs as failures. For an actual local archive, follow the [bundle instructions](../../../docs/testing.md) to verify the executable targets and notices. Report simulator results separately from [signed upgrades](../../../COMPATIBILITY.md), real provider consent and store transactions.
