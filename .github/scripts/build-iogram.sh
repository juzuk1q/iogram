#!/usr/bin/env bash
set -euo pipefail

bash .github/scripts/runner-disk.sh report "before compilation"
(
  while sleep 60; do
    printf '\nRunner disk during compilation (%s)\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    df -h "$RUNNER_TEMP"
  done
) &
monitor_pid=$!
trap 'kill "$monitor_pid" 2>/dev/null || true' EXIT

BAZELRC="$IOGRAM_BAZEL_WORK_DIR/bazelrc" python3 -u build-system/Make/Make.py \
  --overrideXcodeVersion \
  --overrideBazelVersion \
  --bazelUserRoot="$IOGRAM_BAZEL_WORK_DIR/output" \
  --cacheDir="$HOME/telegram-bazel-cache" \
  build \
  --configurationPath="build-config.json" \
  --codesigningInformationPath="build-system/fake-codesigning" \
  --configuration="$IOGRAM_BUILD_CONFIGURATION" \
  --buildNumber="$BUILD_NUMBER" \
  "$@"
