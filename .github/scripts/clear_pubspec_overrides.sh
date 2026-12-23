#!/usr/bin/env bash
# Usage: clear_pubspec_overrides.sh (from packages/flutter_sdk)
#
# pubspec_overrides.yaml points absmartly_dart at the local path for
# development; empty it so the package resolves as a hosted dependency. The
# file is checked in, so it must stay: a deleted tracked file fails the publish
# dry-run ("checked-in file is ignored by a .gitignore"). The validate job and
# publish_flutter both call this, so the rehearsal cannot drift from the
# publish.
set -euo pipefail

echo 'dependency_overrides: {}' > pubspec_overrides.yaml
