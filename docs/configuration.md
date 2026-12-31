# Configure your Apple build

## Pick a deployment and sign-in method

Choose the [installation profile on the API server](https://github.com/kanban-tasker/kanban-tasker/blob/main/docs/installation-profiles.md). Use the matching sign-in settings in Xcode. Changing the build configuration from Debug to Staging selects a set of client settings. It does not change the server's installation profile.

| Server profile | Sign-in on iPhone, iPad and Mac | Access and purchases |
| --- | --- | --- |
| `SelfHosted` | Choose [browser-based OpenID Connect](#oidc-by-default) or [direct Microsoft, Google and Apple sign-in](#use-your-own-native-registrations). Enable any supported subset of the direct providers. | The server checks membership and workspace access. The app hides subscription and purchase controls. |
| `SelfHostedWithBilling` | The same two choices as `SelfHosted`. Adding Billing does not require a different login. | The app shows server plan information and honors server permissions. Manage payments through your service. Independent builds have no StoreKit purchase or restore flow. |
| `Managed` | The [provisioned distribution profile](#use-a-private-distribution-profile) uses native Microsoft and Apple sign-in, plus Google when enabled. The standard production profile enables all three. | The managed app uses the configured StoreKit catalog and verifies access with its backend. |

The watch and widgets receive agenda data from the signed-in app. They have no separate sign-in screen. Local development authentication stays disabled. Independent builds use their own server and registrations. Changing a provider flag cannot turn a fork into a managed installation.

When Billing is disabled, the server can still enforce attachment limits and workspace permissions. To enable [operator-funded Kora](https://github.com/kanban-tasker/kanban-tasker/blob/main/docs/configuration.md#operator-funded-kora), put the model API key on the server. Keep it out of Xcode settings, bundled files and app logs.

## One-time setup in Xcode

Use a dedicated checkout for each installation. The shared project reads local configuration files when you build. For a simulator or an already provisioned profile, open `KanbanTasker.xcodeproj` directly. There is no setup script to run.

Create the files below in a plain-text editor, with the exact names shown and no `.txt` extension. Keep them on disk next to the tracked [configuration files](../Configs/). There is no need to add them to a target or edit the shared project. If Xcode was already open, close and reopen the project.

### Connect a simulator to your own server

1. Set up the [OIDC server and callback](#oidc-by-default). Leave `Configs/Profile.local.xcconfig` absent.
2. For a single server across all schemes, create `Configs/Overrides.local.xcconfig` in the checkout you build. Replace the example host with your API host.

   ```xcconfig
   API_BASE_URL = https:/$()/boards.example.org
   AUTHENTICATION_MODE = oidc
   ```

3. To use a different server just for Staging, create `Configs/Staging.local.xcconfig`.

   ```xcconfig
   API_BASE_URL = https:/$()/staging.boards.example.org
   ```

4. Select **KanbanTasker Staging**, choose a disposable iPhone simulator and use **Product → Run**. Check the host before signing in. Choose **Continue with single sign-on**. For the shared server, switch to **KanbanTasker** and use a separate simulator.

Use a bare origin without credentials, path, query or fragment. In an xcconfig, `/$()/` expands to `//` without starting a comment. The sample above resolves to `https://staging.boards.example.org` for Staging. The repository default `boards.example.invalid` is intentionally unreachable. For the [local demo](../README.md#run-on-a-simulator), put `API_BASE_URL = http:/$()/127.0.0.1:51470` in `Configs/Debug.local.xcconfig` on the Mac running the server. Use HTTPS on devices.

For your own signed installation, [assign your bundle namespace and capabilities](#use-your-own-native-registrations) before configuring the resulting project. A change to just the bundle ID leaves the App Group, task types and extensions out of sync.

### Keep settings in a separate configuration repository

For a team or a second Mac, keep reusable, non-secret settings in a configuration repository with restricted access. Clone the app and configuration repositories side by side. The following layout uses example directory names.

```text
Projects/
  AppleClient/
    KanbanTasker.xcodeproj
    Configs/
  AppleSettings/
    SelfHosted.xcconfig
```

For either self-hosted profile, put the common settings from step 2 above in `AppleSettings/SelfHosted.xcconfig`. In the app checkout, use this single line in `AppleClient/Configs/Overrides.local.xcconfig` in place of those settings.

```xcconfig
#include "../../AppleSettings/SelfHosted.xcconfig"
```

Leave `Profile.local.xcconfig` absent. An optional `Staging.local.xcconfig` still takes precedence over the common settings. For direct sign-in, put your [public provider settings](#use-your-own-native-registrations) in the external file and place the include in the project you actually build. Recalculate the relative path if the generated project lives deeper in the directory tree.

Set up the include once per checkout. Record the compatible app and configuration revisions together, then use Xcode normally. To recover on another Mac, restore those revisions and recreate the ignored include. Restore signing access separately. Never put private keys, client secrets or session tokens in either repository.

### Use a private distribution profile

This path is for a team that already maintains a complete, provisioned profile. A self-hosted fork can keep using the independent settings above, including when it uses direct providers. Keep the private profile and its matching metadata and entitlements outside the source checkout. Review the project and the profile before building under a signing account.

A managed team can use the same sibling layout with its approved distribution file in the configuration repository.

```text
Projects/
  AppleClient/
    KanbanTasker.xcodeproj
    Configs/Profile.local.xcconfig
  AppleSettings/
    Distribution.xcconfig
```

In a dedicated checkout without competing overrides, create `AppleClient/Configs/Profile.local.xcconfig` once using the template from your configuration repository. For the layout above, a pointer can look like this.

```xcconfig
KT_PROFILE_REQUIREMENT = KT_REQUIRE_MANAGED
#include "../../AppleSettings/Distribution.xcconfig"
```

The include resolves from `Configs/`. Project-relative build settings such as `KT_APP_INFO` and `KT_ENTITLEMENTS_ROOT` resolve from `AppleClient/` when used for the plist and entitlements. Follow the profile's instructions for any additional path variables. The private file must set `KT_BUILD_PROFILE` to `KT_NATIVE_MANAGED` and supply the matching identity, provider and catalog settings for the selected configuration. The pointer alone cannot provision an app.

Keep the inner include mandatory. If it breaks, restore the approved file and path. Do not remove the guard to get past a compiler error. Removing the entire ignored pointer returns the checkout to the independent defaults and any remaining local overrides. A sibling directory by itself has no effect.

## Which file wins?

The project reads these files in order. For the same unqualified setting, the last assignment in the include chain wins.

| Order | Location | Scope |
| --- | --- | --- |
| 1 | [Configs/Community.xcconfig](../Configs/Community.xcconfig) | Tracked independent defaults |
| 2 | `Configs/Overrides.local.xcconfig` | Optional settings for all configurations |
| 3 | `Configs/Debug.local.xcconfig`, `PlayLocal.local.xcconfig`, `Staging.local.xcconfig` or `Release.local.xcconfig` | Optional file matching the selected configuration in `Configs/` |
| 4 | `Configs/Profile.local.xcconfig` | Optional explicit private profile, loaded last |

The shared schemes use **Debug** for normal development. None reads `Development.local.xcconfig`. If an environment-specific file is missing, shared values still apply. A scheme name alone does not guarantee a particular API host. A target-level setting or a conditional assignment can affect the final value.

### Select a scheme

Choose a [shared scheme](../KanbanTasker.xcodeproj/xcshareddata/xcschemes/) in the toolbar. In **Product → Scheme → Edit Scheme**, check the build configuration for the action you intend to use.

| Scheme | Run and Test | Archive | Intended use |
| --- | --- | --- | --- |
| KanbanTasker | Debug | Release | Normal app development and the Release archive |
| KanbanTasker Play Local | PlayLocal | PlayLocal | A separate local test configuration |
| KanbanTasker Staging | Staging | Staging | Staging checks |
| KanbanTaskerWatch | Debug | Release | Watch development and tests |

The **Staging** scheme is optional. Leave it alone for the local demo. A fresh checkout points all four configurations at `boards.example.invalid`. To exercise a separate test installation, set its origin in `Configs/Staging.local.xcconfig` and check the resolved settings before launching it.

Use **KanbanTasker** for an app archive that includes the watch and widgets. Use a separate simulator when two configurations share a bundle ID. Installing one over another can replace the app and reuse its saved data.

### Check the effective settings

1. Select the project in Xcode, then each applicable target. In **Build Settings → All → Levels**, expand the selected configuration and inspect the resolved column. Check `API_BASE_URL`, `PRODUCT_BUNDLE_IDENTIFIER`, `DEVELOPMENT_TEAM`, `INFOPLIST_FILE` and `CODE_SIGN_ENTITLEMENTS`. Check the group and callback schemes against the app, watch and both widgets. Test targets also need distinct identifiers.
2. In **Active Compilation Conditions**, independent builds show `BOARDS_COMMUNITY` and `KT_REQUIRE_INDEPENDENT`. A provisioned managed build shows `KT_NATIVE_MANAGED` and `KT_REQUIRE_MANAGED`. Debug and PlayLocal include `DEBUG`, Staging includes `DEBUG STAGING`, and Release has neither debug flag.
3. Rebuild after changing an override. Inspect the built app's `Info.plist` for the expanded API origin and the chosen sign-in settings. Before distributing, verify the identifiers and signed capabilities in the archive against the [previous installation](../COMPATIBILITY.md). Stop if any target points to a different installation.

### Keep local settings out of upstream changes

The [ignore rules](../.gitignore) cover `*.local.xcconfig` and `Private/`. The independent project generator omits local overrides, so recreate them in the generated project. Back up non-secret settings privately with the matching source revision.

Before committing from a fork, review the changes in Xcode's Source Control navigator and inspect the staged diff. Keep personal settings out of the shared schemes, the project and tracked xcconfig files. Ignore rules cannot protect a file that is already tracked or force-added.

If you use Git in Terminal, these optional checks run from the repository root.

```sh
git check-ignore -v Configs/Overrides.local.xcconfig Configs/Staging.local.xcconfig Configs/Profile.local.xcconfig
git ls-files -- '*.local.xcconfig' 'Private/**'
git diff --cached --name-only
```

The first command should report the ignore rule for each path. The second should print nothing. Review every staged path from the third command. If a local file is staged, unstage it before committing. Keep signing keys, server secrets and account credentials out of every client setting, including ignored files. Values compiled into the app are readable by its users.

## App settings

These names are build settings. The [Info.plist template](../Configs/Info.plist) passes values to the app. Anyone with the app can read them. Keep provider secrets, server credentials, private keys and signing files out of these settings.

| Setting | Default and use |
| --- | --- |
| `API_BASE_URL` | Replace the placeholder above. Official service origins are reserved. Keep this stable on upgrade. |
| `AUTHENTICATION_MODE` | `oidc` opens the server login. `providers` needs at least one valid registration below. |
| `MICROSOFT_SIGN_IN_ENABLED`, `MS_CLIENT_ID`, `MS_SCOPES` | Default `NO` and no client or scope. Set `YES` with the public client UUID and delegated API scope for direct Microsoft login. Separate multiple scopes with commas. |
| `MS_AUTHORITY_URL`, `MS_REDIRECT_URI` | Default Microsoft common authority and `msauth.$(PRODUCT_BUNDLE_IDENTIFIER)://auth`. Register the expanded URI for your app. |
| `GOOGLE_SIGN_IN_ENABLED`, `GOOGLE_CLIENT_ID`, `GOOGLE_SERVER_CLIENT_ID`, `GOOGLE_REVERSED_CLIENT_ID` | Default `NO`, empty client IDs and a disabled scheme based on the bundle. Set all three IDs with `YES` for Google. |
| `APPLE_SIGN_IN_ENABLED` | Default `NO`. Enable only with the generated Apple entitlement, registered capability and matching server audience. |
| `PRIVACY_URL`, `TERMS_URL`, `SUPPORT_URL` | Empty by default. Each nonempty public HTTPS URL adds a link. |
| `BILLING_ENABLED`, `BILLING_MODE` | Keep `YES` and `appleBackend`. The client still checks access when the server disables Billing. |
| `SERVER_SIGN_IN`, `LOCAL_DEV_AUTH_ENABLED`, `LOCAL_DEV_USER` | Leave legacy login at `YES`, development auth at `NO` and the test user unset. Select sign-in through `AUTHENTICATION_MODE`. |
| `APP_GROUP_ID`, `PRODUCT_BUNDLE_IDENTIFIER`, `KEYCHAIN_SHARING_GROUP` | The sample namespace is `org.example.boards.community`. Generate a separate project before signing. Keep app, extension, keychain and App Group entitlements aligned. Setting a group string alone cannot grant an entitlement. |
| `APNS_ENVIRONMENT`, `APP_STORE_APP_ID` | Push environment and Store listing metadata for provisioned builds. Leave unset for this setup. |
| `BILLING_ENTITLEMENT_ID`, `BILLING_PRODUCT_IDS`, `BILLING_SUBSCRIPTION_PRODUCT_IDS`, `BILLING_CREDIT_PRODUCT_IDS` | Official StoreKit catalog fields. Leave unset. These fields cannot activate independent purchases. |

### Target identity and version

The project derives its identities from `KT_APP_ID`, `KT_TEST_ID`, `KT_APP_SCHEME`, `KT_APP_INFO` and `KT_ENTITLEMENTS_ROOT`. Keep those defaults in an independent checkout. Use the [project generator](#use-your-own-native-registrations) to set the bundle namespace, group, task types and entitlements together. `KT_TEAM_ID` is empty by default. For a provisioned independent build, choose your team on each applicable target in **Signing & Capabilities** or set `KT_TEAM_ID` in the ignored overrides file. Confirm the signed entitlements match the capabilities registered for each identifier.

`KT_BUILD_PROFILE` and `KT_PROFILE_REQUIREMENT` select matching Swift compilation conditions. Leave them unchanged for independent builds. They separate installation and purchase authority from provider choice and server Billing status. A missing required profile or a conflicting compilation condition stops the build. Restore the matching profile or return to a clean independent checkout.

Keep `PRODUCT_BUNDLE_IDENTIFIER` unique per target. `MARKETING_VERSION` is the displayed release version and `CURRENT_PROJECT_VERSION` is the build number. Keep both consistent across the app, watch and widget targets that ship together. Xcode supplies `PRODUCT_NAME`, `EXECUTABLE_NAME`, `DEVELOPMENT_LANGUAGE` and `PRODUCT_BUNDLE_PACKAGE_TYPE` from the product and target. These are bundle metadata, separate from the server settings.

### Account and support behavior

Choose whether to operate Billing on the server. The independent client always checks server access and supplies an empty StoreKit catalog, even if a local override changes the legacy Billing settings. Confirmed unmetered workspace access hides plan, payment, credit and upgrade controls. A connected independent installation shows server plan information. StoreKit sales, transaction listening and restoration belong only to the official configuration. Missing access, inconsistent responses or an outage must not grant membership.

The independent project registers `boards-apple` and `boards-apple-watch`. Widget links must use the same scheme as their parent app. Keep those settings together when changing a bundle ID. The managed project keeps its own schemes and omits `BOARDS_COMMUNITY`.

Feedback goes through your configured API. Arrange a support channel and provide your users with your privacy policy and terms before distributing your build. The self-hosted app directs users to their operator for these details. It omits the hosted support email, legal links and review prompts.

You can add your own public pages alongside `API_BASE_URL` in `Configs/Overrides.local.xcconfig`. Each setting is optional. Use HTTPS links without credentials, query strings or fragments. Leave a value blank to hide that link. The app rejects the managed service domains. Verify these links on the sign-in screen and in Settings before distribution. They open only when the user selects them.

    PRIVACY_URL = https:/$()/boards.example.org/privacy
    TERMS_URL = https:/$()/boards.example.org/terms
    SUPPORT_URL = https:/$()/help.example.org/contact

For a connected catalog, use a unique plan code and a human-readable display name. The app looks up the exact current entitlement code in the server catalog, falling back to the code when a name is unavailable or ambiguous. The account status is a fallback when no current entitlement exists. Feature access comes only from the server's permission flags. Changing prices, suggesting a future plan or enabling checkout in the catalog cannot enable an Apple purchase. Manage subscriptions and recovery through your own service.

## Choose an independent sign-in method

Use one application bundle per installation. Sign-in and Billing are separate decisions. The same client can use a server with Billing disabled or connected. Each server must match the client's authentication mode. For upgrades, keep the [installation identifiers and API address](../COMPATIBILITY.md) stable.

### OIDC by default

Use `AUTHENTICATION_MODE = oidc` in Xcode. The app presents one **Continue with single sign-on** button. The local server example uses Keycloak. You can instead use another compatible OpenID Connect issuer. If the issuer offers several upstream providers, users choose among them on the issuer's page. Keep direct provider flags disabled in this mode.

On the server, set `Authentication__Mode=Oidc`, configure the issuer, web client, origins and user allowlist, and register `https://boards.example.org/signin-oidc` with your identity provider, replacing the origin with the API origin. The app opens `/signin/native` in a browser. The server returns a short-lived ticket using `boards-apple://auth/callback` on both iOS and macOS. The issuer redirects to the API, and the API returns control to the app. Keep the callback scheme and server allowlist aligned. The user also needs access under the server’s email and workspace policies. No native provider registration is needed. The fixed callback is shared by independent builds, so only install one such build per device.

### Use your own native registrations

To create a signed OIDC installation, use the generator without the `--apple` flag and configure the HTTPS API origin in the generated directory. No direct sign-in settings are needed.

```sh
python3 checks/independent-project.py org.yourcompany.boards Private/MyBoards
```

For **direct providers** choose the following procedure instead. Generate each project in a fresh directory.

1. Set `Authentication__Mode=Providers` on your server, omit the OIDC authority and enable at least one matching provider below. Direct sign-in runs without Keycloak. Keep provider secrets on the server. Use the same enabled providers in the client.
2. Run the following command from this checkout with Python 3.9+ and Git. Use your own lowercase reverse-DNS bundle ID with at least three components. The sample `org.example` namespace and official identifiers are reserved. Include `--apple` only for Sign in with Apple. The helper copies tracked app sources into a new ignored directory and assigns the app, watch, widgets and App Group their own identifiers. It never copies local overrides or changes the source project. Regenerate into a new directory after source changes.

        python3 checks/independent-project.py org.yourcompany.boards Private/MyBoards --apple

3. Open the generated project. Select your signing team and register the bundle identifiers, group and applicable capabilities in your developer account. Set `Private/MyBoards/Configs/Overrides.local.xcconfig` using only the lines for the providers you enable. Replace the sample values. In xcconfig, `/$()/` keeps the second slash from starting a comment.

        API_BASE_URL = https:/$()/boards.example.org
        AUTHENTICATION_MODE = providers

        MICROSOFT_SIGN_IN_ENABLED = YES
        MS_CLIENT_ID = your-native-entra-app-uuid
        MS_SCOPES = api:/$()/your-api-application-id/access_as_user
        MS_AUTHORITY_URL = https:/$()/login.microsoftonline.com/common

        GOOGLE_SIGN_IN_ENABLED = YES
        GOOGLE_CLIENT_ID = 123-app.apps.googleusercontent.com
        GOOGLE_SERVER_CLIENT_ID = 123-web.apps.googleusercontent.com
        GOOGLE_REVERSED_CLIENT_ID = com.googleusercontent.apps.123-app

        APPLE_SIGN_IN_ENABLED = YES

4. Check the callback and audience for each enabled provider.

| Provider | API settings | Apple client and exchange |
| --- | --- | --- |
| Microsoft | Set `Authentication__Microsoft__Enabled=true` and configure the API's tenant, application ID and delegated audience. | Register the native client for your bundle with `msauth.org.yourcompany.boards://auth`, using your bundle ID. The app derives that redirect from its bundle. Grant delegated access to your API scope. The app uses its own MSAL keychain group and sends the API access token to `/api/v1/auth/microsoft/exchange`. |
| Google | Set `Authentication__Google__Enabled=true`. Under `Authentication__Google`, configure `ServerClientId`, `ServerClientSecret` and `AllowedAuthorizedPartyClientIds` on the API. The Apple app uses an authorization code, so the server needs the web client secret. | Register the native client with your bundle. The reversed native client ID is the URL scheme, here `com.googleusercontent.apps.123-app`. Configure the separate web client ID as the server audience and allow the native client ID in the server's authorized parties. The app exchanges a challenge and authorization code at `/api/v1/auth/google/challenge` and `/api/v1/auth/google/exchange`. |
| Apple | Set `Authentication__AppleSignIn__Enabled=true`. Configure the team, Services ID, signing key, matching native bundle ID, HTTPS callback and exact allowed return URLs required by the server. | Enable Sign in with Apple on the App ID and sign with a matching profile. The app sends the native credential and nonce to `/api/v1/auth/apple/native`. The native sheet does not use the web callback. |

See the `kanban-tasker` server repository’s **Installation profiles** guide for the complete server settings and required credentials. Provider mode requires at least one valid registration. A missing or inconsistent registration shows a setup error. The separate build identity prevents enabling hosted purchases by selecting a sign-in provider or changing the legacy `SERVER_SIGN_IN` setting. Provider linking and the hosted Microsoft To Do integration remain outside the independent client.

## Test-only environment variables

Leave these unset in normal use. The [Debug screenshot harness](../KanbanTasker/Services/Testing/AppStoreScreenshotRoute.swift) checks launch arguments before the environment. Use only fictional data and a disposable server.

| Environment variable | Debug use |
| --- | --- |
| `KANBAN_APP_STORE_PREVIEW_MODE` | Select the `iphone` preview. |
| `KANBAN_APP_STORE_SCREENSHOT_ROUTE` | Start on `today`, `boards`, `product-launch`, `my-plate`, `calendar`, `task-details` or `kora`. |
| `KANBAN_APP_STORE_SCREENSHOT_APPEARANCE` | Select `light` or `dark`. |
| `KANBAN_APP_STORE_SCREENSHOT_USER`, `KANBAN_APP_STORE_SCREENSHOT_API_URL` | Fixture user and isolated API endpoint. |
| `KT_STOREKIT_BINDING_DIAGNOSTICS` | `1` opts into Debug binding diagnostics. Keep test logs private. |
| `KT_STOREKIT_READONLY_STATUS` | `1` requests a status inspection when binding diagnostics are also enabled and the StoreKit path runs. This cannot authorize a purchase. |

### Historical live acceptance fixtures

The [acceptance tests](../KanbanTaskerTests/Acceptance/) reference a dedicated development dataset, including fixed record IDs. These are test process inputs only. **Leave all of them unset.** The [shared test context](../KanbanTaskerTests/Acceptance/LivePagingAcceptanceTests.swift) uses reserved placeholder identities and skips outside its fixture. Several checks write or delete data. Use [the interactive checks](testing.md#check-the-app-against-your-server) for your own server.

| Variable | Purpose within the old fixture |
| --- | --- |
| `KT_LIVE_PAGING` | `1` opts into the shared context. Other flags cannot substitute for its account and host checks. |
| `KT_LIVE_PAGING_WRITES`, `KT_LIVE_PAGING_KEEP_FIXTURE` | `1` enables write scenarios or retains the example task after the move test, respectively. |
| `KT_LIVE_ATTACHMENT_FRESH`, `KT_LIVE_BOUNDARY_RECEIPT_ONLY` | `1` requests a fresh upload or restricts the boundary test to checking the existing task. |
| `KT_LIVE_CHECKLIST_FIELDS` | `1` opts into a checklist update race. |
| `KT_LIVE_TAG_WRITES`, `KT_LIVE_TAG_ARCHIVE`, `KT_LIVE_TAG_LIST_DELETE` | `1` selects tag edits, optional archiving or list cleanup. |
| `KT_LIVE_TAG_TRACE`, `KT_LIVE_ISOLATED_TAGS`, `KT_LIVE_EXISTING_BOARD_TAG_FIXTURE`, `KT_LIVE_DELETE_TAG42` | `1` selects a read trace, generated tag writes, use of an existing fixture board or cleanup of a fixed tag. |
| `KT_LIVE_SCHEDULER_COUNTS`, `KT_LIVE_SCHEDULER_LIFECYCLE`, `KT_LIVE_SCHEDULER_GRID` | `1` checks counts, runs a task lifecycle or writes a scheduler grid fixture. |
| `KT_LIVE_NATIVE_WINDOW_WIDTHS`, `KT_LIVE_NATIVE_WINDOW_OBSERVE` | `1` exercises Mac window sizes or pauses for observation during that test. |
| `KT_LIVE_INTERRUPTION_RECEIPT` | Checks a controlled interruption at `baseline`, `save`, `upload` or `restored`. |
| `KT_LIVE_COLD_BOARD_EXPECTED`, `KT_LIVE_COLD_KORA_BASELINE` | Expected board count (`0` or `1`) or integer credit balance before a separately controlled action. |
| `KT_LIVE_BILLING_REFRESH` | The Billing diagnostics test requests a fresh overview unless this is exactly `false`. |

[Build and test](testing.md) · [Architecture](architecture.md) · [Overview](../README.md)
