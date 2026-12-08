#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cm170-protocol-tests.XXXXXX")"
trap 'rm -rf "$CORE_DIR"' EXIT

mkdir -p "$CORE_DIR/Sources/CM170Core" "$CORE_DIR/Tests/CM170CoreTests"
cp "$ROOT_DIR/Sources/CM170Monitor/CM170HIDFraming.swift" "$CORE_DIR/Sources/CM170Core/"
cp "$ROOT_DIR/Sources/CM170Monitor/CM170Protocol.swift" "$CORE_DIR/Sources/CM170Core/"
cp "$ROOT_DIR/Sources/CM170Monitor/CM170ProtocolSession.swift" "$CORE_DIR/Sources/CM170Core/"
sed 's/@testable import CM170Monitor/@testable import CM170Core/' \
  "$ROOT_DIR/Tests/CM170MonitorTests/CM170ProtocolTests.swift" \
  > "$CORE_DIR/Tests/CM170CoreTests/CM170ProtocolTests.swift"

cat > "$CORE_DIR/Package.swift" <<'PACKAGE'
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CM170Core",
    products: [.library(name: "CM170Core", targets: ["CM170Core"])],
    targets: [
        .target(name: "CM170Core"),
        .testTarget(name: "CM170CoreTests", dependencies: ["CM170Core"])
    ]
)
PACKAGE

swift test --package-path "$CORE_DIR"
