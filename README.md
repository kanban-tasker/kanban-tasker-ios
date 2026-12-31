# Kanban Tasker for Apple platforms

Build a SwiftUI client for your own Kanban Tasker server. The app runs on iPhone, iPad and Mac, with an Apple Watch companion and widgets. All four platforms require OS version 26 or later.

<p>
  <img src="docs/images/ipad-landscape.png" alt="Studio launch board with design and review checklists on iPad" width="71%">
  <img src="docs/images/iphone-today.png" alt="Today on iPhone with the launch poster checklist open" width="24%">
</p>

| Full-screen demo | What to look for |
| --- | --- |
| [iPhone (26 s, silent MP4)](docs/demos/iphone-poster.mp4) | Open the poster task, check the print proof and confirm progress in Today. |
| [iPad (28 s, silent MP4)](docs/demos/ipad-studio.mp4) | Review the launch board, update the poster checklist and check Calendar. |
| [Mac (29 s, silent MP4)](docs/demos/macos-studio.mp4) | Open the poster on the studio board, complete a step and compare Calendar with Today. |

<details>
<summary>View the Mac screenshot</summary>

![Kanban Tasker running in dark mode on macOS with the Studio launch project](docs/images/macos-board.png)

</details>

The examples use fictional data in dark mode. Both light and dark modes are supported. [Artwork terms](ARTWORK.md)

| Goal | Start here |
| --- | --- |
| Check a fresh clone | [Run the fixture tests](#try-the-project-without-a-server). The shared project uses a placeholder API address. |
| Sign in and create a task | [Run on a simulator](#run-on-a-simulator) with the API demo on the same Mac. |
| Connect to your own service | [Choose a server profile](docs/configuration.md#pick-a-deployment-and-sign-in-method) and configure browser sign-in or your own Microsoft, Google or Apple registrations. |

## Try the project without a server

On a Mac with Xcode 27 and the iOS 27 simulator runtime, run this from the repository root.

```sh
bash checks/community.sh phone
```

The runner creates a temporary iPhone simulator, runs the app tests with fixtures and removes the simulator afterward. You can use it without an Apple development team or a purchase account. The [verification guide](docs/testing.md) also covers Mac and Apple Watch tests.

## Run on a simulator

Open the shared project directly in Xcode. Choose the [deployment and sign-in method](docs/configuration.md#pick-a-deployment-and-sign-in-method), then follow the [one-time setup guide](docs/configuration.md#one-time-setup-in-xcode). Teams can [link a separate configuration repository](docs/configuration.md#keep-settings-in-a-separate-configuration-repository). Check [which scheme and settings apply](docs/configuration.md#which-file-wins) before installing over an existing app.

1. Start a Kanban API with OpenID Connect enabled. For the local demo, follow the [API container quick start](https://github.com/kanban-tasker/kanban-tasker#container-quick-start) on the same Mac. Wait for `http://127.0.0.1:51470/health/ready` to return HTTP 200.
2. In the Apple checkout, create the Git-ignored file `Configs/Debug.local.xcconfig`. For the local demo use this line.

   ```xcconfig
   API_BASE_URL = http:/$()/127.0.0.1:51470
   ```

   Keep `/$()/` as written so Xcode treats the slashes as part of the URL. For a remote server, use its [HTTPS origin](docs/configuration.md#which-file-wins). The default placeholder cannot sign you in.

3. Open `KanbanTasker.xcodeproj`. Select the **KanbanTasker** scheme and an iPhone simulator. Run the app, choose **Continue with single sign-on** and sign in through the browser. Use the demo account from the API setup guide if you started the local example.
4. Open **Boards**. If the workspace is empty, tap **+** to add a board, enter a name and tap **Save**. You need a board before you can add tasks.
5. Open the board and tap **+** to add a task. Enter a title, turn on **Due**, select today's date and tap **Save**. Open **Today** and check that the task appears. Relaunch the app and confirm the task is still there.

Rebuild after changing the API origin.

For a real device, [generate a project with your identifiers](docs/configuration.md#use-your-own-native-registrations) and use a reachable HTTPS origin. Your signing team supplies the provisioning profiles. Direct Microsoft, Google and Apple sign-in are optional. Billing is a separate server choice. This client shows the server's plan when enabled and omits StoreKit purchases and restore.

## Work on the code

| I want to | Start here |
| --- | --- |
| Find a target, screen, API request or watch snapshot | [Architecture](docs/architecture.md) |
| Set up an installation, authentication, operator links or build overrides | [Configuration reference](docs/configuration.md) |
| Run automated tests or exercise a signed build | [Verification guide](docs/testing.md) |
| Preserve an existing session and installation identity | [Compatibility](COMPATIBILITY.md) |
| Understand Git tags and update the app version or build number | [Release versions](docs/releases.md) and [Xcode version settings](docs/configuration.md#target-identity-and-version) |

## Forks and branding

Local builds include the official Kanban Tasker icons. You can clone, fork, test and contribute with them in place. Before distributing your own app or offering your own service, choose a distinct name and replace the official artwork. The [artwork terms](ARTWORK.md) list the files to replace. You may describe your project as “based on Kanban Tasker.”

Use your own bundle IDs for the app and its extensions, signing team, associated domains and sign-in registrations. Publish your own support and privacy links.

The [MIT license](LICENSE.txt) covers original code and neutral sample artwork. Keep its copyright and license notices. The official icons and logos have separate terms.

## Project guides

[Contributing](CONTRIBUTING.md) · [Getting help](SUPPORT.md) · [Private reporting](SECURITY.md) · [Changes](CHANGELOG.md)

Read **Software licenses** offline from sign-in, Settings → About or the Watch agenda. See [release checks](docs/testing.md#check-an-offline-release) for the app and embedded widgets.

[License](LICENSE.txt) · [Third-party notices](THIRD_PARTY_NOTICES.md)
