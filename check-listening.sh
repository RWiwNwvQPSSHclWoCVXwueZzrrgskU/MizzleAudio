#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 5 -O ListeningCore.swift Checks/Listening/main.swift -o "$work/check"
"$work/check"
swiftc -swift-version 5 -O Rewind.swift Checks/Rewind/Check.swift -o "$work/rewind"
"$work/rewind"
swiftc -swift-version 5 -O SongLength.swift ListeningExtras.swift Checks/Lengths/main.swift -o "$work/lengths"
"$work/lengths"
swiftc -swift-version 5 -O ListeningExtras.swift Checks/Extras/main.swift -o "$work/extras"
"$work/extras"
swiftc -swift-version 5 -O PlayOrder.swift Checks/Order/main.swift -o "$work/order"
"$work/order"
