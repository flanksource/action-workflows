#!/bin/bash
# Builds time-kiosk's agents for the Mac and the iPhone. Run it in time-kiosk's root.
#   time-kiosk.sh test|mac|iphone <output folder>
# It calls only build tools, never a script from time-kiosk. VERSION, RUNNER_TEMP and
# GITHUB_SHA are required. The rest comes from the signing step of mac-build.yml.
set -euo pipefail

target=${1:-} output=${2:-}
: "${output:?time-kiosk.sh test|mac|iphone <output folder>}" "${VERSION:?}" "${RUNNER_TEMP:?}" "${GITHUB_SHA:?}"
tag=agents-v$VERSION
# Installers accept only numbers, so 1.2.3-rc.1 is 1.2.3.
number=${VERSION%%-*}
agents=$PWD/agents
work=$(mktemp -d "$RUNNER_TEMP/time-kiosk.XXXXXX")
label=com.flanksource.timekiosk.agent
app_identity=
if [[ -n "${SIGNING_KEYCHAIN:-}" ]]; then app_identity="Developer ID Application"; fi

run_tests() {
  local package
  go -C agents vet ./...
  go -C agents test ./...
  for package in PolicyKit MacMenu; do swift test --package-path "$agents/apple/$package"; done
}

# go_build <command> <os> <arch> <file>
go_build() {
  CGO_ENABLED=0 GOOS=$2 GOARCH=$3 go -C agents build -trimpath \
    -ldflags "-s -w -X main.tag=$tag -X main.commit=$GITHUB_SHA" -o "$4" "./cmd/$1"
}

# swift_app <Info.plist> <output.app> <Swift files...>, for both kinds of Mac
swift_app() {
  local info=$1 app=$2 program arch
  shift 2
  program="$app/Contents/MacOS/$(plutil -extract CFBundleExecutable raw "$info")"
  mkdir -p "$app/Contents/MacOS"
  for arch in arm64 x86_64; do
    xcrun swiftc -O -swift-version 6 -target "$arch-apple-macos13.0" -o "$program-$arch" "$@"
  done
  lipo -create -output "$program" "$program-arm64" "$program-x86_64"
  rm "$program-arm64" "$program-x86_64"
  cp "$info" "$app/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string "$number" "$app/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$number" "$app/Contents/Info.plist"
}

build_installer() {
  local macos=$agents/packaging/macos root="$work/root" package="$output/time-kiosk-agent-macos.pkg" folder cover menu app
  folder="$root/Library/Time Kiosk"
  cover="$folder/Time Kiosk Cover.app" menu="$folder/Time Kiosk.app"
  mkdir -p "$folder" "$root/Library/LaunchDaemons" "$root/Library/LaunchAgents"
  go_build time-kiosk-agent darwin arm64 "$work/agent-arm64"
  go_build time-kiosk-agent darwin amd64 "$work/agent-amd64"
  lipo -create -output "$folder/time-kiosk-agent" "$work/agent-arm64" "$work/agent-amd64"
  install -m 755 "$macos/uninstall.sh" "$folder/uninstall.sh"
  install -m 755 "$macos/scripts/menu.sh" "$folder/menu.sh"
  install -m 644 "$macos/$label.plist" "$root/Library/LaunchDaemons/$label.plist"
  install -m 644 "$macos/com.flanksource.timekiosk.menu.plist" "$root/Library/LaunchAgents/com.flanksource.timekiosk.menu.plist"
  swift_app "$agents/apple/MacCover/Info.plist" "$cover" "$agents"/apple/MacCover/*.swift
  mkdir -p "$cover/Contents/Resources/pictures"
  cp "$agents"/pictures/*.json "$agents"/pictures/*.png "$cover/Contents/Resources/pictures/"
  swift_app "$agents/apple/MacMenu/Info.plist" "$menu" "$agents/apple/MacMenu/App/main.swift" "$agents"/apple/MacMenu/Sources/MenuKit/*.swift

  if [[ -n "$app_identity" ]]; then
    codesign --force --options runtime --timestamp --sign "$app_identity" "$cover" "$menu"
    codesign --force --options runtime --timestamp --identifier "$label" --sign "$app_identity" "$folder/time-kiosk-agent"
  else
    codesign --force --sign - "$cover" "$menu"
  fi

  # Otherwise the installer may update another copy of an app, wherever that is.
  pkgbuild --quiet --analyze --root "$root" "$work/components.plist"
  for app in 0 1; do plutil -replace "$app.BundleIsRelocatable" -bool NO "$work/components.plist"; done
  pkgbuild --quiet --root "$root" --component-plist "$work/components.plist" --scripts "$macos/scripts" --identifier "$label" \
    --version "$number" --ownership recommended "$work/unsigned.pkg"
  if [[ -n "$app_identity" ]]; then
    productsign --timestamp --sign "Developer ID Installer" "$work/unsigned.pkg" "$package"
  else
    cp "$work/unsigned.pkg" "$package"
  fi
  if [[ -n "${NOTARY_KEY_FILE:-}" ]]; then
    xcrun notarytool submit "$package" --wait --key "$NOTARY_KEY_FILE" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"
    xcrun stapler staple "$package"
  fi
}

# archive <command> <os> <arch>
archive() {
  local name="${1}_${2}_${3}" binary=$1
  if [[ "$2" == windows ]]; then binary=$1.exe; fi
  mkdir "$work/$name"
  go_build "$1" "$2" "$3" "$work/$name/$binary"
  if [[ "$2" == darwin && -n "$app_identity" ]]; then
    codesign --force --options runtime --timestamp --sign "$app_identity" "$work/$name/$binary"
  fi
  if [[ "$2" == windows ]]; then
    (cd "$work/$name" && zip -q "$output/$name.zip" "$binary")
  else
    tar -czf "$output/$name.tar.gz" -C "$work/$name" "$binary"
  fi
}

build_archives() {
  local arch os
  for arch in amd64 arm64; do
    for os in darwin windows; do archive time-kiosk-agent "$os" "$arch"; done
    for os in darwin windows linux; do archive time-kiosk-protocol "$os" "$arch"; done
  done
  go_build time-kiosk-protocol wasip1 wasm "$output/time-kiosk-protocol.wasm"
}

# Compiles the app for a phone and for the simulator. It is not signed, so no iPhone can
# install it. Then checks that it stays open in the simulator, and leaves a picture.
try_iphone() {
  local id=com.flanksource.timekiosk phone running xcode
  xcode=(xcodebuild build -quiet -project "$agents/apple/TimeKiosk.xcodeproj" -scheme TimeKiosk -derivedDataPath "$work/derived"
    AGENT_TAG="$tag" MARKETING_VERSION="$number")
  (cd "$agents/apple" && xcodegen generate)
  "${xcode[@]}" -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
  "${xcode[@]}" -configuration Debug -destination 'generic/platform=iOS Simulator' CODE_SIGN_IDENTITY=-

  phone=$(xcrun simctl list devices available -j |
    jq -er '[.devices | to_entries[] | select(.key | contains("iOS")) | .value[] | select(.name | startswith("iPhone"))] | last | .udid')
  xcrun simctl boot "$phone"
  # shellcheck disable=SC2064 # The phone is known only here.
  trap "xcrun simctl shutdown '$phone'" EXIT
  xcrun simctl bootstatus "$phone" -b > /dev/null
  xcrun simctl install "$phone" "$work/derived/Build/Products/Debug-iphonesimulator/TimeKiosk.app"
  xcrun simctl launch "$phone" "$id"
  sleep 5
  xcrun simctl io "$phone" screenshot "$output/iphone.png"
  running=$(xcrun simctl spawn "$phone" launchctl list)
  if [[ "$running" != *"$id"* ]]; then
    echo "the app closed by itself:" >&2
    xcrun simctl spawn "$phone" log show --last 1m --style compact --predicate 'process == "TimeKiosk"' | tail -30 >&2
    exit 1
  fi
  echo "the app stayed open"
}

case "$target" in
  test) run_tests ;;
  mac)
    build_installer
    build_archives
    ;;
  iphone) try_iphone ;;
  *) echo "time-kiosk has no target '$target': use test, mac or iphone" >&2; exit 2 ;;
esac
