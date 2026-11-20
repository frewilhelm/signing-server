#!/usr/bin/env bash
# Derives the version to build from the highest release tag (X.Y.Z) in the
# repository. Requires tags to be fetched.
#
#   BUMP=bump-minor  X.(Y+1).0
#   BUMP=bump-patch  X.Y.(Z+1)
#   BUMP=snapshot    X.(Y+1).0-<unix time>, for builds of main and PRs
#
# Writes version, previous-tag (last final release tag reachable from HEAD,
# for the release notes) and owner (lower-cased) to $GITHUB_OUTPUT when set,
# else prints them. The version is always above every existing release tag.
set -euo pipefail

: "${BUMP:?BUMP must be bump-minor, bump-patch or snapshot}"

last="$(git tag --list | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1 || true)"
last="${last:-0.0.0}"
IFS=. read -r major minor patch <<< "${last}"

case "${BUMP}" in
  bump-minor) version="${major}.$((minor + 1)).0" ;;
  bump-patch) version="${major}.${minor}.$((patch + 1))" ;;
  snapshot) version="${major}.$((minor + 1)).0-$(date +%s)" ;;
  *) echo "::error::unknown BUMP '${BUMP}'"; exit 1 ;;
esac

# Tags of releases whose commit is not on main are skipped here.
previous_tag="$(git describe --tags --abbrev=0 --match '[0-9]*.[0-9]*.[0-9]*' --exclude '*-*' HEAD 2>/dev/null || true)"

echo "Version ${version} (highest release tag: ${last}, previous release on this branch: ${previous_tag:-none})" >&2
owner="${OWNER:-}"
outputs="version=${version}
previous-tag=${previous_tag}
owner=${owner,,}"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "${outputs}" >> "${GITHUB_OUTPUT}"
else
  echo "${outputs}"
fi
