#!/bin/bash
# Builds telltale's apps for the Mac and the iPhone. Run it in telltale's root.
#   telltale.sh test|mac|iphone|testflight <output folder>
# It calls only build tools, never a script from telltale. VERSION, BUILD_NUMBER and
# RUNNER_TEMP are required. The rest comes from the signing step of mac-build.yml.
set -euo pipefail

target=${1:-} output=${2:-}
: "${output:?telltale.sh test|mac|iphone|testflight <output folder>}" "${VERSION:?}" "${BUILD_NUMBER:?}" "${RUNNER_TEMP:?}"
export GOWORK=$PWD/go.work.ci
apple=$PWD/clients/apple
work=$(mktemp -d "$RUNNER_TEMP/telltale.XXXXXX")
bundle=com.flanksource.telltale.vault

notarize() { xcrun notarytool submit "$1" --wait --key "$NOTARY_KEY_FILE" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"; }

# VaultKeys' tests need a Secure Enclave and somebody to unlock it.
run_tests() { swift test --package-path "$apple" --scratch-path .tmp/swift --filter VaultUITests; }

# "Telltale vault.app" for both kinds of Mac, with telltale and telltale-enclave inside.
build_mac() {
  local programs=(telltale telltale-enclave telltale-vault-app) app="$work/Telltale vault.app"
  local slices=() swift products arch program sign
  for arch in arm64 x86_64; do
    mkdir "$work/$arch"
    slices+=("$work/$arch")
    swift=(swift build --package-path "$apple" --scratch-path .tmp/swift -c release --arch "$arch")
    "${swift[@]}"
    products=$("${swift[@]}" --show-bin-path)
    cp "$products/telltale-enclave" "$products/telltale-vault-app" "$work/$arch/"
    CGO_ENABLED=0 GOOS=darwin GOARCH="${arch/x86_64/amd64}" go build -trimpath \
      -ldflags "-s -w -X main.version=$VERSION" -o "$work/$arch/telltale" ./cmd/telltale
  done
  mkdir -p "$app/Contents/MacOS"
  for program in "${programs[@]}"; do
    lipo -create "${slices[@]/%//$program}" -output "$app/Contents/MacOS/$program"
  done
  cp "$apple/Sources/telltale-vault-app/Info.plist" "$app/Contents/Info.plist"
  # Apple allows only numbers here: 1.2.3-rc.1 is 1.2.3.
  plutil -replace CFBundleShortVersionString -string "${VERSION%%-*}" "$app/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$app/Contents/Info.plist"

  sign=(codesign --force --options runtime --sign -)
  if [[ -n "${SIGNING_KEYCHAIN:-}" ]]; then sign=(codesign --force --options runtime --timestamp --sign "Developer ID Application"); fi
  # From the inside out: the app's signature covers the programs in it.
  for program in telltale telltale-enclave; do
    "${sign[@]}" --identifier "$bundle.$program" "$app/Contents/MacOS/$program"
  done
  "${sign[@]}" "$app"
  codesign --verify --deep --strict "$app"
  if [[ -n "${NOTARY_KEY_FILE:-}" ]]; then
    ditto -c -k --keepParent "$app" "$work/notarize.zip"
    notarize "$work/notarize.zip"
    # So that a Mac without a connection accepts it too. This fails if Apple refused it.
    xcrun stapler staple "$app"
    spctl --assess --type execute --verbose "$app"
  fi
  ditto -c -k --keepParent "$app" "$output/telltale-vault-macos.zip"
  (cd "$output" && shasum -a 256 telltale-vault-macos.zip | tee telltale-vault-macos.zip.sha256)
}

# The vault's Go code, for the iPhone app.
build_core() {
  local sdk arch minimum flags
  case "$1" in
    device) sdk=iphoneos arch=arm64 minimum=-miphoneos-version-min=17.0 ;;
    simulator) sdk=iphonesimulator arch=$(uname -m) minimum=-mios-simulator-version-min=17.0 ;;
  esac
  flags="-arch $arch -isysroot $(xcrun --sdk "$sdk" --show-sdk-path) $minimum"
  CC=$(xcrun --sdk "$sdk" --find clang) CGO_CFLAGS=$flags CGO_LDFLAGS=$flags CGO_ENABLED=1 GOOS=ios GOARCH=${arch/x86_64/amd64} \
    go build -trimpath -ldflags '-s -w' -buildmode=c-archive -o "$apple/iphone/Generated/$1/libtelltale.a" ./cmd/telltale-vault-ios
}

project() { (cd "$apple/iphone" && xcodegen generate --quiet); }
xcode=(xcodebuild -quiet -project "$apple/iphone/TelltaleVault.xcodeproj" -scheme TelltaleVault -derivedDataPath "$work/derived")

# Compiles the app, unsigned, so no iPhone can run it.
check_iphone() {
  build_core device
  project
  "${xcode[@]}" -destination generic/platform=iOS -configuration Release build CODE_SIGNING_ALLOWED=NO
}

# Joins a sample network in a simulator, and approves a request there.
try_iphone() {
  local files="$work/simulator" phone status=0
  mkdir "$files"
  build_core simulator
  go build -o "$files/serve" ./pkg/vault/vaulttest/sample/serve
  project
  phone=$(xcrun simctl list devices available -j |
    jq -er '[.devices | to_entries[] | select(.key | contains("iOS")) | .value[] | select(.name | startswith("iPhone"))] | last | .udid')
  xcrun simctl boot "$phone"
  # shellcheck disable=SC2064 # The phone is known only here.
  trap "kill \$(jobs -p) 2>/dev/null; xcrun simctl shutdown '$phone'" EXIT
  xcrun simctl bootstatus "$phone" -b > /dev/null
  xcrun simctl uninstall "$phone" "$bundle"
  xcrun simctl spawn "$phone" notifyutil -s com.apple.BiometricKit.enrollmentChanged 1
  xcrun simctl spawn "$phone" notifyutil -p com.apple.BiometricKit.enrollmentChanged
  "$files/serve" examples/vault/partner-deploy.yaml "$files" > "$files/serve.log" 2>&1 &
  # Somebody whose face matches looks at the phone all the time.
  while sleep 1; do xcrun simctl spawn "$phone" notifyutil -p com.apple.BiometricKit_Sim.pearl.match; done > /dev/null 2>&1 &
  TEST_RUNNER_TELLTALE_TEST_FILES="$files" "${xcode[@]}" -destination "id=$phone" test CODE_SIGN_IDENTITY=- || status=$?
  cat "$files/serve.log"
  grep -q "^opened with the share of alice-iphone$" "$files/serve.log" || { echo "no share of this phone opened the secret" >&2; exit 1; }
  return "$status"
}

expect() {
  local found
  found=$(plutil -extract "$2" raw "$1")
  if [[ "$found" != "$3" ]]; then echo "$2 is $found, not $3" >&2; exit 1; fi
}

# Signs the app, checks the result and sends it to TestFlight.
send_testflight() {
  : "${SIGNING_KEYCHAIN:?testflight needs certificates}" "${PROVISIONING_PROFILE_FILE:?testflight needs provisioning_profile}"
  : "${NOTARY_KEY_FILE:?testflight needs notary_key}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER_ID:?}"
  local profile="$work/profile.plist" options="$work/export.plist" archive="$work/vault.xcarchive" entitlements="$work/entitlements.plist"
  local profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" team name uuid app
  security cms -D -i "$PROVISIONING_PROFILE_FILE" -o "$profile"
  team=$(plutil -extract TeamIdentifier.0 raw "$profile")
  name=$(plutil -extract Name raw "$profile")
  uuid=$(plutil -extract UUID raw "$profile")
  mkdir -p "$profiles"
  cp "$PROVISIONING_PROFILE_FILE" "$profiles/$uuid.mobileprovision"

  build_core device
  project
  "${xcode[@]}" -destination generic/platform=iOS -configuration Release archive -archivePath "$archive" \
    MARKETING_VERSION="${VERSION%%-*}" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" APP_ATTEST_ENVIRONMENT=production \
    DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Distribution" VAULT_PROFILE="$name"

  plutil -create xml1 "$options"
  plutil -insert method -string app-store-connect "$options"
  plutil -insert destination -string export "$options"
  plutil -insert signingStyle -string manual "$options"
  plutil -insert teamID -string "$team" "$options"
  plutil -insert manageAppVersionAndBuildNumber -bool NO "$options"
  plutil -insert provisioningProfiles -dictionary "$options"
  plutil -insert "provisioningProfiles.${bundle//./\\.}" -string "$name" "$options"

  # What is sent cannot be taken back, so it is exported and checked first.
  xcodebuild -exportArchive -archivePath "$archive" -exportPath "$work/exported" -exportOptionsPlist "$options"
  unzip -q "$work/exported/TelltaleVault.ipa" -d "$work/unpacked"
  app="$work/unpacked/Payload/TelltaleVault.app"
  codesign --verify --deep --strict "$app"
  codesign -d --entitlements "$entitlements" --xml "$app"
  expect "$entitlements" 'com\.apple\.developer\.devicecheck\.appattest-environment' production
  expect "$app/Info.plist" TelltaleAppID "$team.$bundle"
  expect "$app/Info.plist" CFBundleShortVersionString "${VERSION%%-*}"
  expect "$app/Info.plist" CFBundleVersion "$BUILD_NUMBER"

  plutil -replace destination -string upload "$options"
  xcodebuild -exportArchive -archivePath "$archive" -exportPath "$work/sent" -exportOptionsPlist "$options" \
    -authenticationKeyPath "$NOTARY_KEY_FILE" -authenticationKeyID "$NOTARY_KEY_ID" -authenticationKeyIssuerID "$NOTARY_ISSUER_ID"
}

case "$target" in
  test) run_tests ;;
  mac) build_mac ;;
  iphone)
    check_iphone
    try_iphone
    ;;
  testflight) send_testflight ;;
  *) echo "telltale has no target '$target': use test, mac, iphone or testflight" >&2; exit 2 ;;
esac
