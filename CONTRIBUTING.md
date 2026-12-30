# Contributing to Apple clients

The [official icons and logos](ARTWORK.md) have their own terms. Keep this notice with copies of the artwork. Use a distinct name and artwork for an independent release or hosted service.

Start with the [local setup](README.md). Work from the current development revision and keep the change focused. For a fix, include a regression test that fails on the previous behavior. For a UI change, include a fictional example and check keyboard access and text scaling.

## Local checks

Use Xcode 27 and the simulators in the setup guide. Separate bundle IDs, app groups and keychains keep test installs isolated. Use your own team for device signing.

```sh
bash checks/community.sh mac
bash checks/community.sh phone
bash checks/community.sh watch
```

The Mac pass includes a generated direct-provider project. To run those checks alone, use `bash checks/community.sh providers`. The mocked store builds use disposable identities. They do not verify a real purchase or a signed device upgrade.

Check About, Send feedback, Kora sharing and the account-deletion recovery state. A self-hosted build should identify the operator without offering hosted mail or review actions. Check the same screens in an isolated managed test build to confirm hosted URLs and actions remain available. Do not submit feedback, request deletion or open a real purchase for these checks.

Use fixtures for missing, disabled, granted and expired Billing. Exercise an account switch and a canceled login. Compare Today and Calendar in two time zones. Check widget navigation and a restored session with a device build. Label simulator and StoreKit fixture results separately from signed-device results.

## Source and asset rights

The [MIT license](LICENSE.txt) covers original project code, original neutral icons and original sample screenshots. Third-party logos, system symbols and hosted brand assets have separate terms. Use your own app branding for independent distribution.

Before submitting, check that you can contribute your work under the project license. For third-party material, include its source, version and redistribution terms. Preserve upstream attribution. Use fictional accounts and content in screenshots. If you change a dependency, compare the resolved packages against [the notices](THIRD_PARTY_NOTICES.md) and update [the bundled license texts](THIRD_PARTY_LICENSES.txt) as needed. Run the [offline notice checks](docs/testing.md#check-an-offline-release) before distributing an app.

## Sending a change

Explain the behavior before and after the change and list which checks ran. Call out any required configuration, migration or rollback steps. Keep local settings, provider registrations, store files and real user data out of the diff. Use the [private process](SECURITY.md) for sensitive reports.
