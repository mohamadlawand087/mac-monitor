# Mac Monitor

macOS menu bar app that watches process energy use and startup items.

## Requirements

- macOS 14+, Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Xcode command line tools point at CLT here, so set `DEVELOPER_DIR` first:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

## Test (core library)

```sh
swift test
```

## Build the app

```sh
xcodegen generate
xcodebuild -project MacMonitor.xcodeproj -scheme MacMonitor -configuration Debug build
```

`MacMonitor.xcodeproj` is generated and git-ignored.

## Install

```sh
brew install <owner>/tap/mac-monitor
```

Requires macOS 14 (Sonoma) or later. On first launch Mac Monitor records a baseline of the login and background items already on your Mac, so only items added afterwards are reported as new. macOS will ask for notification permission; allow it to receive alerts.

## Release

One-time setup:

1. Create a "Developer ID Application" certificate (Xcode > Settings > Accounts > Manage Certificates) and confirm `security find-identity -v -p codesigning` lists it.
2. Store notarization credentials once:
   ```sh
   xcrun notarytool store-credentials macmonitor-notary \
     --apple-id "<apple-id-email>" --team-id "<TEAM_ID>" --password "<app-specific-password>"
   ```
3. Create the GitHub repo for this project and a tap repo named `<owner>/homebrew-tap`.

Cut a release:

```sh
TEAM_ID=<TEAM_ID> GITHUB_REPO=<owner>/mac-monitor scripts/release.sh 0.2.0
gh release create v0.2.0 dist/MacMonitor-0.2.0.zip --repo <owner>/mac-monitor
```

The script runs preflight checks, archives, exports, signs with the hardened runtime, notarizes, staples, verifies with `spctl`, and writes `dist/MacMonitor-<version>.zip` and `dist/mac-monitor.rb`. The build number is `X*10000 + Y*100 + Z` for version `X.Y.Z`. `NOTARY_PROFILE` overrides the keychain profile name. Credentials are never stored in the repo.

## Updating the tap

Copy the rendered cask into the tap and push:

```sh
cp dist/mac-monitor.rb ../homebrew-tap/Casks/mac-monitor.rb
cd ../homebrew-tap && git add Casks/mac-monitor.rb && git commit -m "mac-monitor 0.2.0" && git push
```

Users then run `brew upgrade --cask mac-monitor`.
