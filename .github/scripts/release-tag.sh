#!/usr/bin/env bash
# Reserve a release tag for one run, or validate it before publication.
set -euo pipefail

usage() {
  echo "Usage: $0 reserve <releases-json-file> | inspect|check <version> <releases-json-file>" >&2
  exit 2
}

fail() {
  echo "::error::$*" >&2
  exit 1
}

numeric_tag='^[0-9]+\.[0-9]+\.[0-9]+$'
mode="${1:-}"
case "${mode}" in
  reserve)
    [[ $# == 2 ]] || usage
    releases_file="$2"
    case "${BUMP:-}" in
      bump-minor|bump-patch) ;;
      *) fail 'BUMP must be bump-minor or bump-patch' ;;
    esac
    ;;
  inspect|check)
    [[ $# == 3 ]] || usage
    version="$2"
    [[ "${version}" =~ ${numeric_tag} ]] || fail "invalid release version ${version}"
    releases_file="$3"
    ;;
  *) usage ;;
esac

for variable in GITHUB_REPOSITORY GITHUB_RUN_ID GITHUB_SHA; do
  [[ -n "${!variable:-}" ]] || fail "${variable} must be set"
done
owner="${GITHUB_REPOSITORY%%/*}"
owner="${owner,,}"
[[ "$(git rev-parse --verify HEAD)" == "${GITHUB_SHA}" ]] || fail "HEAD does not match ${GITHUB_SHA}"
[[ -f "${releases_file}" ]] || fail "release metadata file not found: ${releases_file}"
releases="$(jq -ce 'select(type == "array" and all(.[];
  type == "object" and (.tag_name | type == "string") and
  (.draft | type == "boolean") and (.prerelease | type == "boolean")))' "${releases_file}")" \
  || fail 'invalid release metadata'

# Empty metadata identifies legacy/unrelated tags, which remain in the ceiling.
load_annotation() {
  local tag="$1" message
  metadata=''
  [[ "$(git cat-file -t "refs/tags/${tag}")" == tag ]] || return 0
  message="$(git for-each-ref --format='%(contents)' "refs/tags/${tag}")"
  if ! jq -e 'type == "object" and .type == "signing-server.release/v1"' >/dev/null 2>&1 <<< "${message}"; then
    [[ "${message}" != *'signing-server.release/v1'* ]] || fail "malformed release reservation ${tag}"
    return 0
  fi
  metadata="$(jq -ce 'select(
    (.repository | type == "string" and length > 0) and
    (.run_id | type == "string" and length > 0) and
    (.commit | type == "string" and length > 0) and
    (.bump == "bump-minor" or .bump == "bump-patch") and
    (.previous_tag | type == "string" and (. == "" or test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))))' <<< "${message}")" \
    || fail "malformed release reservation ${tag}"
}

validate_ownership() {
  [[ -n "${metadata}" ]] || fail "release ${version} has no run reservation"
  jq -e --arg repository "${GITHUB_REPOSITORY}" --arg run "${GITHUB_RUN_ID}" --arg commit "${GITHUB_SHA}" \
    '.repository == $repository and .run_id == $run and .commit == $commit' >/dev/null <<< "${metadata}" \
    || fail "release ${version} does not belong to ${GITHUB_REPOSITORY} run ${GITHUB_RUN_ID} commit ${GITHUB_SHA}"
  [[ "$(git rev-parse --verify "refs/tags/${version}^{commit}")" == "${GITHUB_SHA}" ]] \
    || fail "release ${version} does not target commit ${GITHUB_SHA}"
  previous_tag="$(jq -r '.previous_tag' <<< "${metadata}")"
}

release_status() {
  local status
  status="$(jq -r --arg version "${version}" '
    [.[] | select(.tag_name == $version)] |
    if any(.[]; .draft) then "draft"
    elif length > 0 then "published" else "absent" end' <<< "${releases}")"
  [[ "${status}" != draft ]] || fail "release ${version} exists as a draft; resolve it before retrying"
  released=false
  if [[ "${status}" == published ]]; then
    released=true
  fi
}

select_baseline() {
  local tag status
  local -a matches=()
  local eligible
  eligible="$(jq -r '.[] | select(.draft == false and .prerelease == false) | .tag_name' <<< "${releases}")"
  while IFS= read -r tag; do
    [[ "${tag}" =~ ${numeric_tag} ]] || continue
    if git show-ref --verify --quiet "refs/tags/${tag}"; then
      git rev-parse --verify "refs/tags/${tag}^{commit}" >/dev/null
    else
      status=$?
      [[ ${status} == 1 ]] || fail "could not resolve release tag ${tag}"
      continue
    fi
    if git merge-base --is-ancestor "refs/tags/${tag}^{commit}" "${GITHUB_SHA}"; then
      matches+=(--match "${tag}")
    else
      status=$?
      [[ ${status} == 1 ]] || fail "could not check ancestry of release tag ${tag}"
    fi
  done <<< "${eligible}"
  previous_tag=''
  if [[ ${#matches[@]} -gt 0 ]]; then
    previous_tag="$(git describe --tags --abbrev=0 "${matches[@]}" "${GITHUB_SHA}")"
  fi
}

verify_remote() {
  local remote local_object
  remote="$(git ls-remote --refs origin "refs/tags/${version}")"
  local_object="$(git rev-parse --verify "refs/tags/${version}")"
  [[ -n "${remote}" && "${remote%%$'\t'*}" == "${local_object}" ]] \
    || fail "remote release reservation ${version} is missing or conflicts with the local tag"
}

emit_outputs() {
  local outputs
  outputs="version=${version}
previous-tag=${previous_tag}
owner=${owner}
released=${released}"
  if [[ "${mode}" == inspect ]]; then
    local latest=true highest
    highest="$(jq -r '.[] | select(.draft == false and .prerelease == false) | .tag_name' <<< "${releases}" \
      | { grep -E "${numeric_tag}" || [[ $? == 1 ]]; } | sort -V | tail -1)"
    if [[ -n "${highest}" && "${highest}" != "${version}" && \
      "$(printf '%s\n' "${highest}" "${version}" | sort -V | tail -1)" == "${highest}" ]]; then
      latest=false
    fi
    outputs+=$'\n'"latest=${latest}"
  fi
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s\n' "${outputs}" >> "${GITHUB_OUTPUT}"
  else
    printf '%s\n' "${outputs}"
  fi
}

if [[ "${mode}" == reserve ]]; then
  git fetch --tags origin
  tags="$(git tag --list)"
  version=''
  while IFS= read -r tag; do
    [[ "${tag}" =~ ${numeric_tag} ]] || continue
    load_annotation "${tag}"
    [[ -n "${metadata}" ]] || continue
    if jq -e --arg repository "${GITHUB_REPOSITORY}" --arg run "${GITHUB_RUN_ID}" \
      '.repository == $repository and .run_id == $run' >/dev/null <<< "${metadata}"; then
      [[ -z "${version}" ]] || fail "multiple release reservations found for run ${GITHUB_RUN_ID}"
      version="${tag}"
    fi
  done <<< "${tags}"

  if [[ -n "${version}" ]]; then
    load_annotation "${version}"
    validate_ownership
    [[ "$(jq -r '.bump' <<< "${metadata}")" == "${BUMP}" ]] || fail "release ${version} bump does not match ${BUMP}"
    release_status
  else
    calculator="$(GITHUB_OUTPUT='' OWNER="${owner}" bash "$(dirname "${BASH_SOURCE[0]}")/release-version.sh")"
    while IFS='=' read -r key value; do
      case "${key}" in
        version) version="${value}" ;;
        owner) owner="${value}" ;;
      esac
    done <<< "${calculator}"
    [[ "${version}" =~ ${numeric_tag} ]] || fail 'calculator did not return a numeric release version'
    release_status
    [[ "${released}" == false ]] || fail "release ${version} already exists without this run's reservation"
    select_baseline
    metadata="$(jq -cn --arg repository "${GITHUB_REPOSITORY}" --arg run "${GITHUB_RUN_ID}" \
      --arg commit "${GITHUB_SHA}" --arg bump "${BUMP}" --arg previous "${previous_tag}" \
      '{type:"signing-server.release/v1",repository:$repository,run_id:$run,commit:$commit,bump:$bump,previous_tag:$previous}')"
    git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
      -c tag.gpgSign=false tag -a "${version}" "${GITHUB_SHA}" -m "${metadata}"
  fi

  # A rejected push may have left an owned local tag. Never replace a remote one.
  remote="$(git ls-remote --refs origin "refs/tags/${version}")"
  if [[ -z "${remote}" ]]; then
    [[ "${released}" == false ]] || fail "published release ${version} is missing its remote tag"
    git push origin "refs/tags/${version}:refs/tags/${version}"
  fi
  verify_remote
  emit_outputs
else
  git fetch --no-tags origin "refs/tags/${version}:refs/tags/${version}"
  load_annotation "${version}"
  validate_ownership
  release_status
  if [[ "${mode}" == check ]]; then
    [[ "${released}" == false ]] || fail "release ${version} is already published; refusing to overwrite artifacts"
  else
    emit_outputs
  fi
fi
