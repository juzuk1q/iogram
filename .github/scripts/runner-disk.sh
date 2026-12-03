#!/usr/bin/env bash
set -euo pipefail

report() {
  printf '\nRunner disk: %s (%s)\n' "$1" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  df -h "$RUNNER_TEMP" "$GITHUB_WORKSPACE" "$HOME"
  local path
  for path in "$HOME/telegram-bazel-cache" "$RUNNER_TEMP/iogram-bazel/output" \
    "$GITHUB_WORKSPACE" "$HOME/Library/Developer" /Library/Developer/CoreSimulator \
    /Library/Developer/CoreSimulator/{Volumes,Images}/* /Applications/Xcode*.app; do
    [[ -e "$path" && ! -L "$path" ]] || continue
    du -sh "$path" || true
  done
}

require_ios_runtime() {
  local runtime_json
  echo "Simulator runtimes $1"
  xcrun simctl list runtimes || true
  if ! runtime_json="$(xcrun simctl list runtimes -j)" || ! python3 -c '
import json, sys
runtimes = json.load(sys.stdin)["runtimes"]
sys.exit(not any(
    runtime.get("isAvailable") is True
    and runtime.get("identifier", "").startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
    for runtime in runtimes
))
' <<< "$runtime_json"; then
    echo "::error::No available iOS Simulator runtime $1. actool needs one even for iphoneos builds. Check the runner image and Xcode selection."
    return 1
  fi
}

prune() {
  local selected app physical runtime_json removable
  selected="$(cd -- "$(xcode-select -p)/../.." && pwd -P)"
  [[ "$selected" == /Applications/Xcode*.app && -x "$selected/Contents/Developer/usr/bin/xcodebuild" ]]

  require_ios_runtime "before cleanup"
  # Older runtimes can live inside an Xcode bundle. Keep every bundle referenced
  # by CoreSimulator and skip pruning altogether if the inventory has no paths.
  if runtime_json="$(xcrun simctl list runtimes -j)" && removable="$(python3 -c '
import json, os, sys
from pathlib import Path

runtimes = json.load(sys.stdin)["runtimes"]
if not runtimes or any(not os.path.isabs(runtime.get("bundlePath") or "") for runtime in runtimes):
    sys.exit(1)
paths = set()
for runtime in runtimes:
    for key in ("bundlePath", "runtimeRoot"):
        value = runtime.get(key)
        if value and os.path.isabs(value):
            paths.update((Path(value), Path(value).resolve()))
for app in map(Path, sys.argv[2:]):
    if str(app) != sys.argv[1] and not any(app == path or app in path.parents for path in paths):
        print(app)
' "$selected" /Applications/Xcode*.app <<< "$runtime_json")"; then
    while IFS= read -r app; do
      [[ "$app" == /Applications/Xcode*.app && -d "$app" && ! -L "$app" ]] || continue
      physical="$(cd -- "$app" && pwd -P)"
      [[ "$physical" == "$app" && "$physical" != "$selected" ]] || continue
      printf 'Removing unused Xcode: %s\n' "$physical"
      rm -rf -- "$physical" || echo "::warning::Could not fully remove $physical"
    done <<< "$removable"
  else
    echo '::warning::Simulator runtime paths are unavailable. Keeping all Xcode installations.'
  fi
  require_ios_runtime "after cleanup (cleanup may have removed a required runtime)"
  xcodebuild -version
}

case "$1" in
  report) report "$2" ;;
  prune) prune ;;
  *) exit 2 ;;
esac
