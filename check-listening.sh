#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 5 -O ListeningCore.swift Checks/Listening/main.swift -o "$work/check"
"$work/check"
swiftc -swift-version 5 -O Rewind.swift Checks/Rewind/Check.swift -o "$work/rewind"
"$work/rewind"
