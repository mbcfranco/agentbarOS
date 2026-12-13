#!/bin/bash
# Compiles and runs the priority-rule unit tests (no provider modules needed).
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:-}"' EXIT
ARCH="$(uname -m)"
# shellcheck source=../select-sdk.sh
source ./select-sdk.sh
select_sdk "${ARCH}-apple-macos13.0" || exit 1
swiftc -parse-as-library "${SDK_FLAGS[@]}" -target "${ARCH}-apple-macos13.0" \
  -o "$WORK/tests" Sources/Priority.swift tests/test_priority.swift
"$WORK/tests"
