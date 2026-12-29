# Changes

## Unreleased

The app and Watch agenda now include offline license information. Release builds strip local symbols from the app and widget executables.

The clients use the server login by default and support independent registrations. StoreKit test fixtures run separately from the self-hosted installation.

Self-hosted builds now reject the managed service domains and their subdomains as independent API addresses. Set your own server origin before installing.

Feedback and deletion help now direct self-hosted users to their own operator. Hosted policy links and review prompts appear only in managed builds.

See the [compatibility notes](COMPATIBILITY.md) before changing an existing installation.
