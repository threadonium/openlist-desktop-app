#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/checks .build/clang-cache
swiftc -module-cache-path .build/clang-cache Sources/DesktopCore/DesktopCore.swift \
    Tests/DesktopCoreTests/main.swift -o .build/checks/DesktopCoreTests
.build/checks/DesktopCoreTests
