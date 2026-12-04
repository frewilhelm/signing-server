#!/usr/bin/env bash
# Derives the next release version from the highest release tag (X.Y.Z) in the
# repository. Requires tags to be fetched.
#
#   BUMP=bump-minor  X.(Y+1).0
#   BUMP=bump-patch  X.Y.(Z+1)
#
# Writes version and owner (lower-cased) to $GITHUB_OUTPUT when set, else prints
# them. The version is always above every existing release tag.
set -euo pipefail

: "${BUMP:?BUMP must be bump-minor or bump-patch}"

last="$(git tag --list | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1 || true)"
last="${last:-0.0.0}"
IFS=. read -r major minor patch <<< "${last}"

case "${BUMP}" in
  bump-minor) version="${major}.$((minor + 1)).0" ;;
  bump-patch) version="${major}.${minor}.$((patch + 1))" ;;
  *) echo "::error::unknown BUMP '${BUMP}'"; exit 1 ;;
esac

echo "Version ${version} (highest release tag: ${last})" >&2
owner="${OWNER:-}"
outputs="version=${version}
owner=${owner,,}"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "${outputs}" >> "${GITHUB_OUTPUT}"
else
  echo "${outputs}"
fi
