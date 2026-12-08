#!/bin/bash
# Offline regression tests. No real credentials, account access or inference.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
swiftc -o build/usage-tests \
  Sources/Support.swift Sources/CodexProvider.swift Sources/CodexRateLimits.swift \
  Sources/OpenAIAPIProvider.swift Sources/OpenAIAPISettings.swift \
  Tests/*.swift
build/usage-tests
