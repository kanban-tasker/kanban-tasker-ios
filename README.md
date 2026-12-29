# Kanban Tasker for Apple platforms

Build a SwiftUI client for your own Kanban Tasker server. The app runs on iPhone, iPad and Mac, with an Apple Watch companion and widgets. All four platforms require OS version 26 or later.

## Try the project without a server

On a Mac with Xcode 27 and the iOS 27 simulator runtime, run this from the repository root.

```sh
bash checks/community.sh phone
```

The runner creates a temporary iPhone simulator, runs the app tests with fixtures and removes the simulator afterward. You can use it without an Apple development team or a purchase account. The [verification guide](docs/testing.md) also covers Mac and Apple Watch tests.

## Run on a simulator

1. Start a Kanban API with OpenID Connect enabled. For the local demo, follow **Container quick start** in the `kanban-tasker` repository on the same Mac. Wait for `http://127.0.0.1:51470/health/ready` to return HTTP 200.
2. In the Apple checkout, create the Git-ignored file `Configs/Debug.local.xcconfig`. For the local demo use this line.

   ```xcconfig
   API_BASE_URL = http:/$()/127.0.0.1:51470
   ```

   Keep `/$()/` as written so Xcode treats the slashes as part of the URL. For a remote server, use its [HTTPS origin](docs/configuration.md#which-file-wins). The default placeholder cannot sign you in.

3. Open `KanbanTasker.xcodeproj`. Select the **KanbanTasker** scheme and an iPhone simulator. Run the app, choose **Continue with single sign-on** and sign in through the browser. Use the demo account from the API setup guide if you started the local example.
4. Open Boards, create a task due today and check that it appears in Today. Relaunch and confirm the task is still there. Rebuild after changing the API origin.

For a real device, [generate a project with your identifiers](docs/configuration.md#use-your-own-native-registrations) and use a reachable HTTPS origin. Your signing team supplies the provisioning profiles. Direct Microsoft, Google and Apple sign-in are optional. Billing is a separate server choice. This client shows the server's plan when enabled and omits StoreKit purchases and restore.

## Work on the code

| I want to | Start here |
| --- | --- |
| Find a target, screen, API request or watch snapshot | [Architecture](docs/architecture.md) |
| Set up an installation, authentication, operator links or build overrides | [Configuration reference](docs/configuration.md) |
| Run automated tests or exercise a signed build | [Verification guide](docs/testing.md) |
| Preserve an existing session and installation identity | [Compatibility](COMPATIBILITY.md) |

## Forks and branding

You can fork the repository, build locally and contribute without renaming anything. If you distribute your own app or offer a separate service, please use a distinct name and logo. You can say “based on Kanban Tasker” without presenting your version as official.

Use your own bundle IDs for the app and its extensions, signing team, associated domains and sign-in registrations. Publish your own support and privacy links.

The [MIT license](LICENSE.txt) covers the original code and neutral sample artwork. Keep the copyright and license notices. The official Kanban Tasker name and logo are separate from the sample artwork. This guidance does not add conditions to the MIT license.

## Project guides

[Contributing](CONTRIBUTING.md) · [Getting help](SUPPORT.md) · [Private reporting](SECURITY.md) · [Changes](CHANGELOG.md)

Read **Software licenses** offline from sign-in, Settings → About or the Watch agenda. See [release checks](docs/testing.md#check-an-offline-release) for the app and embedded widgets.

[License](LICENSE.txt) · [Third-party notices](THIRD_PARTY_NOTICES.md)
