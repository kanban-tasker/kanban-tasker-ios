#!/usr/bin/env bash
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
xcodebuild -version
work=$(mktemp -d "${TMPDIR:-/tmp}/boards-checks.XXXXXX")
device=''
remove_device() {
  if [[ -n "$device" ]]; then
    xcrun simctl shutdown "$device" 2>/dev/null || true
    xcrun simctl delete "$device"
    device=''
  fi
}
cleanup() {
  remove_device
  if [[ -n "$work" && "$work" == "${TMPDIR:-/tmp}"/boards-checks.?????? ]]; then
    rm -rf -- "$work"
  fi
}
trap cleanup EXIT
args=(-project KanbanTasker.xcodeproj -configuration Debug -parallel-testing-enabled NO
      -test-timeouts-enabled YES -maximum-test-execution-time-allowance 120
      'API_BASE_URL=https://boards.example.invalid' LOCAL_DEV_AUTH_ENABLED=NO)
# Use disposable devices only. Never start, erase or otherwise reuse a contributor's simulator.
new_device() {
  local os="$1" model="$2" runtime
  runtime=$(xcrun simctl list runtimes -j | python3 -c '
import json,sys
runtimes=[r for r in json.load(sys.stdin)["runtimes"] if r["isAvailable"]
          and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime."+sys.argv[1]+"-27-")
          and all(part.isdigit() for part in r["identifier"].split("-")[1:])]
if not runtimes: sys.exit("Install Xcode 27 and the "+sys.argv[1]+" 27 simulator runtime.")
print(max(runtimes,key=lambda r:tuple(map(int,r["version"].split("."))))["identifier"])
' "$os")
  device=$(xcrun simctl create "Boards tests $os" "com.apple.CoreSimulator.SimDeviceType.$model" "$runtime")
}
mock_store() (
  # Mirror the managed compilation condition on an unsigned test host only. Setting
  # SWIFT_ACTIVE_COMPILATION_CONDITIONS globally would override package settings.
  local host="$work/mock-$1"
  shift
  python3 checks/independent-project.py org.fixture.store "$host"
  cd "$host"
  sed -i '' 's/BOARDS_COMMUNITY //g' KanbanTasker.xcodeproj/project.pbxproj
  xcodebuild "${args[@]}" -scheme KanbanTasker -derivedDataPath "$host-build" SERVER_SIGN_IN=NO "$@" test
)
mac() {
  local options=(-scheme KanbanTasker -destination platform=macOS CODE_SIGNING_ALLOWED=NO)
  mock_store mac -destination platform=macOS CODE_SIGNING_ALLOWED=NO \
    -only-testing:KanbanTaskerTests/BillingStoreTests -only-testing:KanbanTaskerTests/SignInPresentationTests \
    -only-testing:KanbanTaskerTests/SubscriptionStoreKitPresentationPolicyTests \
    -only-testing:KanbanTaskerTests/AppleReleasePrivacyTests
  xcodebuild "${args[@]}" "${options[@]}" -derivedDataPath "$work/mac" \
    -skip-testing:KanbanTaskerTests/BillingStoreTests test
  providers
}
providers() {
  # Exercise the actual property-list expansion without signing in, signing code, or using an operator's files.
  python3 checks/independent-project.py org.fixture.kanban "$work/client" --apple
  cat > "$work/client/Configs/Overrides.local.xcconfig" <<'FIXTURE'
API_BASE_URL = https:/$()/fixture.example.invalid
AUTHENTICATION_MODE = providers
MICROSOFT_SIGN_IN_ENABLED = YES
MS_CLIENT_ID = 467605f9-0019-4982-b7bd-8fd4d8d80a91
MS_SCOPES = api:/$()/synthetic/access_as_user
GOOGLE_SIGN_IN_ENABLED = YES
GOOGLE_CLIENT_ID = 123-app.apps.googleusercontent.com
GOOGLE_SERVER_CLIENT_ID = 123-web.apps.googleusercontent.com
GOOGLE_REVERSED_CLIENT_ID = com.googleusercontent.apps.123-app
APPLE_SIGN_IN_ENABLED = YES
SERVER_SIGN_IN = NO
BILLING_ENABLED = NO
LOCAL_DEV_AUTH_ENABLED = YES
FIXTURE
  (
    cd "$work/client"
    xcodebuild -project KanbanTasker.xcodeproj -configuration Debug -scheme KanbanTasker \
      -derivedDataPath "$work/providers" -destination platform=macOS CODE_SIGNING_ALLOWED=NO \
      -parallel-testing-enabled NO -only-testing:KanbanTaskerTests/AuthServiceTests \
      -only-testing:KanbanTaskerTests/IndependentBillingTests -only-testing:KanbanTaskerTests/SignInPresentationTests \
      -only-testing:KanbanTaskerTests/SubscriptionStoreKitPresentationPolicyTests \
      -only-testing:KanbanTaskerTests/WidgetAgendaSnapshotTests \
      -only-testing:KanbanTaskerTests/AppleReleasePrivacyTests test
  )
}
phone() {
  new_device iOS iPhone-17-Pro
  # Ad-hoc simulator signing permits isolated Keychain tests without an Apple team.
  xcodebuild "${args[@]}" -scheme KanbanTasker -derivedDataPath "$work/phone" \
    -destination "platform=iOS Simulator,id=$device" CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
    -skip-testing:KanbanTaskerTests/BillingStoreTests test
  mock_store phone -destination "platform=iOS Simulator,id=$device" CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
    -only-testing:KanbanTaskerTests/SignInPresentationTests \
    -only-testing:KanbanTaskerTests/SubscriptionStoreKitPresentationPolicyTests
  remove_device
}
watch() {
  new_device watchOS Apple-Watch-Series-11-46mm
  local bundle="$work/watch.xcresult"
  xcodebuild "${args[@]}" -scheme KanbanTaskerWatch -derivedDataPath "$work/watch" \
    -destination "platform=watchOS Simulator,id=$device" CODE_SIGNING_ALLOWED=NO \
    -resultBundlePath "$bundle" -only-testing:KanbanTaskerWatchTests test
  # XCTest can report zero before Swift Testing runs. Read the combined result.
  xcrun xcresulttool get test-results summary --path "$bundle" | python3 -B checks/watch_results.py
  remove_device
}
case "${1:-all}" in
  mac|providers|phone|watch) "$1" ;;
  all) mac; phone; watch ;;
  *) echo "Usage: bash checks/community.sh [mac|providers|phone|watch]" >&2; exit 2 ;;
esac
