#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
dir="$(mktemp -d)"
trap 'rm -f "$dir/read-owner"; rmdir "$dir"' EXIT
swiftc -swift-version 5 Diagnostics/main.swift ExclusiveDevice.swift -o "$dir/read-owner"
"$dir/read-owner"
