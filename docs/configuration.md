# Configure your Apple build

## Which file wins?

All [shared schemes](../KanbanTasker.xcodeproj/xcshareddata/xcschemes/) default to independent settings. A neighboring checkout cannot activate an official build. Set the following in the **project you build**, including when working in a generated copy.

1. [Community.xcconfig](../Configs/Community.xcconfig) supplies the defaults. `BOARDS_COMMUNITY` is the Swift compilation condition for the independent app and its extensions.
2. Use the ignored `Configs/Overrides.local.xcconfig` for settings common to this installation.
3. The selected configuration includes its optional local file. Use `Debug.local.xcconfig`, `PlayLocal.local.xcconfig`, `Staging.local.xcconfig` or `Release.local.xcconfig` in `Configs/`. Development is a template. None of the shared schemes load `Development.local.xcconfig`.
4. Leave `Configs/Profile.local.xcconfig` absent for an independent installation. It is an ignored, explicit opt-in for a separately provisioned distribution profile and loads last. The independent project generator excludes all local files. Check **Build Settings → Levels** in Xcode if you also set values at target level.

The Xcode project applies one configuration to the app, watch, widgets and tests. Inspect the Archive column before using **Product → Archive**.

| Scheme | Run | Archive |
| --- | --- | --- |
| KanbanTasker | Debug | Release |
| KanbanTasker Play Local | PlayLocal | PlayLocal |
| KanbanTasker Staging | Staging | Staging |
| KanbanTaskerWatch | Debug | Release |

Keep a private backup of your non-secret configuration and record the matching source revision. Restore it into a clean checkout before a release. Signing identities, private keys and server credentials belong in separate protected storage. Avoid loading a private profile in a checkout that runs unreviewed changes.

```xcconfig
API_BASE_URL = https:/$()/boards.example.org
AUTHENTICATION_MODE = oidc
```

Use your API origin without credentials, path, query or fragment. The default `boards.example.invalid` is intentionally unreachable. Use HTTPS on devices. For a simulator running on the Compose host, set `API_BASE_URL = http:/$()/127.0.0.1:51470` in the Debug override. Keep the `/$()/` syntax in xcconfig files to prevent a double slash starting a comment. The resulting URL uses normal slashes.

### App settings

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

`KT_BUILD_PROFILE` and `KT_PROFILE_REQUIREMENT` select matching Swift compilation conditions. Leave them unchanged. They separate installation and purchase authority from provider choice and server Billing status. A missing required profile or a conflicting compilation condition stops the build. Restore the matching profile or return to a clean independent checkout.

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

Set the server's `Authentication__Mode=Oidc` and register `https://boards.example.org/signin-oidc` with your identity provider, replacing the origin with the API origin. The app opens `/signin/native` in a browser. The server returns a short-lived ticket using `boards-apple://auth/callback` on both iOS and macOS. Keep the callback scheme and server allowlist aligned. No native provider registration is needed. The fixed callback is shared by independent builds, so only install one such build per device.

### Use your own native registrations

To create a signed OIDC installation, use the generator without the `--apple` flag and configure the HTTPS API origin in the generated directory. No direct sign-in settings are needed.

```sh
python3 checks/independent-project.py org.yourcompany.boards Private/MyBoards
```

For **direct providers** choose the following procedure instead. Generate each project in a fresh directory.

1. Set `Authentication__Mode=Providers` on your server, configure the chosen providers there, and keep OAuth secrets, Apple signing keys and client secrets on the server.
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

| Provider | Registration and exchange |
| --- | --- |
| Microsoft | Register the native client for your bundle with `msauth.org.yourcompany.boards://auth`, using your bundle ID. The app derives that redirect from its bundle. Grant delegated access to your API scope. The app uses its own MSAL keychain group and sends the API access token to `/api/v1/auth/microsoft/exchange`. |
| Google | Register the native client with your bundle. The reversed native client ID is the URL scheme, here `com.googleusercontent.apps.123-app`. Configure the separate web client ID as the server audience and allow the native client ID in the server's authorized parties. The app exchanges a challenge and authorization code at `/api/v1/auth/google/challenge` and `/api/v1/auth/google/exchange`. |
| Apple | Enable Sign in with Apple on the App ID and sign with a matching profile. Configure the server's Apple bundle ID to match. The native sheet returns a credential and nonce for `/api/v1/auth/apple/native`. This path needs no browser return URL. |

Provider mode requires at least one valid registration. A missing or inconsistent registration shows a setup error. The separate build identity prevents enabling hosted purchases by selecting a sign-in provider or changing the legacy `SERVER_SIGN_IN` setting. Provider linking and the hosted Microsoft To Do integration remain outside the independent client.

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
