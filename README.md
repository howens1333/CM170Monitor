# CM170 Monitor

A lightweight macOS menu bar utility for collecting Galaxy Audio CM170 sound-level readings and exporting booth-reference reports.

## Current status

- Menu bar controls for starting/stopping sessions and exporting today's report.
- Local newline-delimited JSON storage in `~/Library/Application Support/CM170 Monitor/Readings`.
- Excel workbook export with Date, Timestamp, dBA, and a Key Metrics panel.
- Raw CSV export for analysis.
- Sunday recording window: 7:00 AM–12:15 PM (local Mac time).
- Optional LaunchAgent installation, only when explicitly requested from the menu.
- Explicit demo mode for testing exports before the meter's USB protocol is identified.
- Operator name and training-session flag are captured with readings and included in CSV/Excel exports.

## Hardware integration

The current build does not yet read the CM170. The USB interface must first be detected with a data-capable USB Mini-B cable, and its actual communication protocol must be identified. Do not treat demo readings as measurements.

## Scheduling and installation

The app does not install a LaunchAgent automatically. Use the menu's **Automatic startup** option only when you intentionally want it to launch at login. The matching LaunchAgent is stored at:

`~/Library/LaunchAgents/com.howens1333.cm170monitor.plist`

Choose **Remove LaunchAgent** in the menu to unload and remove it. This does not delete recorded data.

The app must be running and the Mac must be awake/logged in for the Sunday schedule to trigger. A missed start is not silently started hours late.

## Build

Requires macOS and Xcode Command Line Tools:

```sh
swift build -c release
```

GitHub Actions builds and packages the menu bar app on pushes to `main`.
