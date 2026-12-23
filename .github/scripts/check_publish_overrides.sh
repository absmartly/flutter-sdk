#!/usr/bin/env bash
# Usage: check_publish_overrides.sh <workflow>
#
# Fails unless the publish_flutter job of <workflow> touches
# pubspec_overrides.yaml only by calling clear_pubspec_overrides.sh, once. The
# validate job rehearses that script before anything is uploaded; a command
# typed into publish_flutter instead would first run after absmartly_dart is
# on pub.dev, as the deletion that stopped 2.2.0 halfway did.
set -euo pipefail

workflow="$1"

# The publish_flutter job, from its key to the next job key, without comments.
job=$(awk '/^  [A-Za-z0-9_-]+:/ { inside = ($1 == "publish_flutter:") } inside' "$workflow" | sed 's/#.*//')
if [ -z "$job" ]; then
  echo "::error::$workflow has no publish_flutter job"
  exit 1
fi

calls=$(grep -c 'clear_pubspec_overrides\.sh' <<<"$job" || true)
other=$(sed 's/clear_pubspec_overrides\.sh//g' <<<"$job" | grep -n 'pubspec_overrides' || true)
if [ "$calls" != 1 ] || [ -n "$other" ]; then
  echo "::error::publish_flutter must touch pubspec_overrides.yaml only through one call of .github/scripts/clear_pubspec_overrides.sh (calls: $calls)"
  [ -z "$other" ] || echo "$other"
  exit 1
fi
