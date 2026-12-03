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

prune() {
  local selected app physical xc_pid='' sim_pid
  selected="$(cd -- "$(xcode-select -p)/../.." && pwd -P)"
  [[ "$selected" == /Applications/Xcode*.app && -x "$selected/Contents/Developer/usr/bin/xcodebuild" ]]

  (
    for app in /Applications/Xcode*.app; do
      [[ -d "$app" && ! -L "$app" ]] || continue
      physical="$(cd -- "$app" && pwd -P)"
      [[ "$physical" == "$app" && "$physical" != "$selected" ]] || continue
      printf 'Removing unused Xcode: %s\n' "$physical"
      rm -rf -- "$physical" || echo "::warning::Could not fully remove $physical"
    done
  ) &
  xc_pid=$!
  (
    # This workflow builds iPhoneOS or watchOS device binaries. No simulator is booted or used.
    xcrun simctl runtime list
    xcrun simctl runtime delete all
  ) &
  sim_pid=$!
  wait "$xc_pid" || echo '::warning::Xcode cleanup failed'
  wait "$sim_pid" || echo '::warning::Simulator runtime cleanup failed'
  xcodebuild -version
}

case "$1" in
  report) report "$2" ;;
  prune) prune ;;
  *) exit 2 ;;
esac
