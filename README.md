# Kanban Tasker for Apple platforms

Build a SwiftUI client for your Kanban server on iPhone, iPad, Mac and Apple Watch. The project includes widgets, watch companions and tests. Targets support iOS, iPadOS, macOS and watchOS 26 or later.

## Run on a simulator

1. Use a Mac with Xcode 27 and the iOS 27 simulator runtime. Start a Kanban API with OpenID Connect enabled. The API's disposable Compose demo works on the same Mac.
2. In the checkout, create `Configs/Debug.local.xcconfig` and point it to that API. For the local demo use this line.

   ```xcconfig
   API_BASE_URL = http:/$()/127.0.0.1:51470
   ```

3. Open `KanbanTasker.xcodeproj`. Select the **KanbanTasker** scheme and an iPhone simulator. Run the app, sign in through the browser and check Today and Boards. The default server placeholder cannot sign you in.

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
