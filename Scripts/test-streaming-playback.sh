#!/bin/bash
# Exercise the shared (macOS and iOS) streaming playback and caching on the Mac host with muted output.
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TASK_HARNESS="$(mktemp -d /tmp/coda-audio-deck.XXXXXX)"
trap 'rm -rf "$TASK_HARNESS"' EXIT
export TASK_ROOT TASK_HARNESS
python3 - <<'PY'
import json, os, pathlib, shutil
root = pathlib.Path(os.environ['TASK_ROOT'])
harness = pathlib.Path(os.environ['TASK_HARNESS'])
# ZZProbe*Tests.swift are local, git-ignored debugging probes.
shutil.copytree(root / 'Tests/StreamingPlaybackTests', harness / 'Tests/DeckTests',
                ignore=shutil.ignore_patterns('ZZProbe*Tests.swift'))
(harness / 'Package.swift').write_text('''// swift-tools-version: 6.1
import PackageDescription
let package = Package(name: "DeckHarness", platforms: [.macOS(.v15)], dependencies: [
    .package(name: "Coda", path: %s)
], targets: [
    .testTarget(name: "DeckTests", dependencies: [.product(name: "CodaCore", package: "Coda")],
                resources: [.copy("Fixtures")], swiftSettings: [.swiftLanguageMode(.v5)])
])
''' % json.dumps(str(root)))
PY
swift test --package-path "$TASK_HARNESS" --scratch-path "${TASK_SCRATCH:-/tmp/coda-audio-deck-build}" "$@"
