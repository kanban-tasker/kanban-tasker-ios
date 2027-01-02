# Test an Apple client

Run `python3 -B -m unittest discover -s checks -p 'test_*.py'` from the checkout root to run the same tooling tests as CI. They cover shared schemes, ignored overrides, independent project generation, release metadata, bundle validation and watch results. These tests need no Apple account or signing key.

For an actual build, check the effective bundle identifiers, signing team and entitlement paths in Xcode for the app, watch and both widgets. Confirm [the selected configuration](configuration.md#which-file-wins) before launching an installed app.

Use macOS and Xcode 27. [CI](../.github/workflows/ci.yml) runs the Mac, phone and watch suites. The Mac suite includes direct-provider checks. Run these commands from the repository root. Start with an unmodified checkout before adding machine-specific overrides.

```sh
work=$(mktemp -d)
swiftc KanbanTasker/Services/Authentication/ServerLogin.swift checks/ServerPolicy.swift -o "$work/server-policy"
"$work/server-policy"
bash checks/community.sh
```

The Swift executable exercises URL and callback policy. The [test script](../checks/community.sh) uses iOS 27 and watchOS 27 simulator runtimes. Select one suite with `mac`, `phone` or `watch`. Set `DEVELOPER_DIR` if Xcode is installed outside `/Applications/Xcode.app/Contents/Developer`. The script creates its temporary workspace below `TMPDIR` or `/tmp`.

The script creates disposable simulators and removes them and its temporary build products after each run. It uses ad-hoc iPhone simulator signing for Keychain access. No development team or publishing credentials are needed.

For watchOS, run `bash checks/community.sh watch`. XCTest can print “Executed 0 tests” before the Swift Testing suite starts. Read the final `watchOS` line. The [result check](../checks/watch_results.py) reads the watch-only `.xcresult` summary before cleanup and requires a successful run with at least one passing test. Missing results and selections that skip every test fail the job. Run `python3 -B checks/test_watch_results.py` to exercise this check without a simulator.

The workflow uses GitHub's [hosted Xcode 27 image](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md). It checks the [runner environment](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts#runner-context) before checkout, uses a read-only repository token and leaves checkout credentials unpersisted. Keep self-hosted runner groups and signing credentials inaccessible to this repository, including through organization settings. A workflow check alone cannot enforce runner assignment for a changed workflow.

## What the local suites verify

| Check | Coverage |
| --- | --- |
| Default client | Server sign-in, access with Billing on and off, conflicting access responses and the absence of StoreKit product, recovery or restore calls in independent builds. |
| Store fixtures | The phone and Mac suites build a separate Debug host with an isolated identity and mock store. The Mac host is unsigned. Never ship either test build. |
| `bash checks/community.sh providers` | The Mac provider suite checks bundled provider settings and receipt isolation using generated identifiers and fixtures. Signed-device callback and consent checks still require your own registrations. |

## Verify the installed simulator settings

After running the app from Xcode, check which server and sign-in mode reached the installed app. With just one iPhone simulator running and the default identifier, use the following commands. Replace `booted` with the simulator UDID if several are running, and substitute your bundle ID if you changed it.

```sh
app=$(xcrun simctl get_app_container booted org.example.boards.community app)
plutil -extract API_BASE_URL raw -o - "$app/Info.plist"
plutil -extract AUTHENTICATION_MODE raw -o - "$app/Info.plist"
```

An untouched checkout gives `https://boards.example.invalid` and `oidc`. After [local setup](../README.md#run-on-a-simulator), expect `http://127.0.0.1:51470` and `oidc`. For your own native registrations, expect your HTTPS origin and `providers`. If the values differ, check [configuration precedence](configuration.md#which-file-wins), rebuild and check again before signing in. Keep private origins out of public issue reports.

## Check an offline release

Turn off network access in a test environment. Open **Software licenses** on the sign-in screen or in **Settings → About**. On Apple Watch, scroll to the end of the agenda, empty state or sign-in instructions. Open each document and check that the final lines are readable. Widgets include their own copies, and users can read them in the app.

Run these checks from the source revision used to build each app. Use Python 3.9 or newer and replace the sample paths with your own unpacked Release bundles.

```sh
python3 -B checks/test_release_bundle.py
python3 -B checks/release_bundle.py /path/to/ios/KanbanTasker.app
python3 -B checks/release_bundle.py /path/to/mac/KanbanTasker.app
```

The [bundle check](../checks/release_bundle.py) compares the three notice files byte for byte against the repository. It checks the app executable and, on iOS, the embedded Watch app and both widget executables for the current home and checkout paths. For an archive built elsewhere, pass the original directories with repeated `--build-root /path/to/directory` options. Keep the same line endings as the build checkout.

Release builds strip local symbols during Xcode postprocessing. Keep the matching dSYMs in private storage for crash reports. The path check only covers the specified markers in the target executables. Review embedded resources, final signing identities, entitlements and dependency terms separately.

## Check the app against your server

1. Sign in and verify the intended workspace opens. Cancel a second sign-in, relaunch, and verify no stale callback changes your account.
2. Create one all-day and one timed task with a file. Compare Today, Calendar and Boards on phone and tablet. Open the task from a widget. Check the watch after a refresh and inspect the same workspace on Mac.
3. With server Billing disabled, verify the plan, payment and credit controls stay hidden. Add a small attachment to a test task and open it again after a reload. With Billing connected, check plan details, a denied quota operation and recovery after a temporary server outage. Neither independent configuration should open StoreKit.
4. Sign out and verify previous account content clears. Check session continuity during an in-place signed upgrade separately. Simulator tests do not establish store upgrade behavior.

For the Compose demo, use `API_BASE_URL = http:/$()/127.0.0.1:51470` in Configs/Debug.local.xcconfig on a simulator running on the Docker host. The sample provider uses loopback and cannot sign in from another device. A physical phone requires a reachable TLS installation with matching callback and issuer settings. No hosted service or operator repository is needed for these checks.

[Configuration](configuration.md) · [Project overview](../README.md)
