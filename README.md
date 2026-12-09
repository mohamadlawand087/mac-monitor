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
