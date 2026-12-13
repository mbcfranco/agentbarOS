# shellcheck shell=bash
# SDK_FLAGS is filled here and read by the caller that sources this file.
# shellcheck disable=SC2034
# Sourced by build.sh and tests/run_swift_tests.sh. Not meant to run alone.
#
# select_sdk <target-triple>
#   Fills the SDK_FLAGS array with an SDK that this swiftc can really compile
#   SwiftUI against, or returns 1 when none can.
#
# Why probe instead of trusting a path: with only the Command Line Tools
# installed, the newest SDK can be ahead of the installed swiftc (seen with
# MacOSX27.sdk next to Swift 6.3: its interfaces do not even typecheck), and
# SwiftUI in newer SDKs declares @State as a macro whose plugin ships only with
# full Xcode. Code that compiled last week then fails because the tool moved.
# A ~0.3s typecheck of a tiny SwiftUI view catches that before the real build.
#
# Order: SDKROOT when set (an explicit pin, used by CI, is honored as is), then
# the CLT MacOSX.sdk symlink, the xcrun default, and finally every installed
# macOS SDK from newest to oldest. Ported from ClaudeStatus 89f6aa2.

select_sdk() {
  local target="$1"
  SDK_FLAGS=()

  if [ -n "${SDKROOT:-}" ] && [ -d "$SDKROOT" ]; then
    SDK_FLAGS=(-sdk "$SDKROOT")
    return 0
  fi

  local candidates=()
  local clt="/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
  [ -d "$clt" ] && candidates+=("$clt")
  local default_sdk
  if default_sdk="$(xcrun --show-sdk-path 2>/dev/null)" && [ -n "$default_sdk" ]; then
    candidates+=("$default_sdk")
  fi
  local dev_dir sdk
  dev_dir="$(xcode-select -p 2>/dev/null || true)"
  while IFS= read -r sdk; do
    [ -n "$sdk" ] && candidates+=("$sdk")
  done < <(ls -d "$dev_dir"/SDKs/MacOSX*.sdk \
                 "$dev_dir"/Platforms/MacOSX.platform/Developer/SDKs/MacOSX*.sdk \
                 2>/dev/null | sort -rV)

  local probe_dir
  probe_dir="$(mktemp -d)"
  printf 'import SwiftUI\nstruct Probe: View {\n  @State private var x = 0\n  var body: some View { Text("\\(x)") }\n}\n' \
    > "$probe_dir/probe.swift"

  for sdk in ${candidates[@]+"${candidates[@]}"}; do
    if swiftc -typecheck -parse-as-library -target "$target" -sdk "$sdk" \
         "$probe_dir/probe.swift" >/dev/null 2>&1; then
      SDK_FLAGS=(-sdk "$sdk")
      [ "$sdk" = "${candidates[0]}" ] || echo "Default SDK cannot build SwiftUI here; using $(basename "$sdk")." >&2
      rm -rf "$probe_dir"
      return 0
    fi
  done

  rm -rf "$probe_dir"
  echo "No installed macOS SDK can build SwiftUI with this swiftc." >&2
  echo "Install Xcode (or reinstall the Command Line Tools) and try again." >&2
  return 1
}
