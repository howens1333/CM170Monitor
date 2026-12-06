# CM170 Monitor

A native macOS SwiftUI sound-level monitoring app for the Galaxy Audio CM170.

## Current status
The first version uses clearly labeled simulated SPL readings. USB communication is intentionally isolated until the CM170's data interface can be identified with a data-capable Mini-B cable.

## Build locally
Requires macOS and Xcode Command Line Tools:

```sh
swift build -c release
```

## Automated macOS build
Pushes to `main` and manual workflow dispatches run the GitHub Actions build. The workflow packages `CM170Monitor.app` as a downloadable ZIP artifact.

## Important
Demo readings are simulated and are not sound measurements. Do not use this build for safety or compliance decisions.
