#!/usr/bin/env bash
# Real Git fixtures for reservation ownership, retries, and publication guards.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
helper="${script_dir}/release-tag.sh"
scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME='Release fixture' GIT_AUTHOR_EMAIL='fixture@example.invalid'
export GIT_COMMITTER_NAME="${GIT_AUTHOR_NAME}" GIT_COMMITTER_EMAIL="${GIT_AUTHOR_EMAIL}"
sequence=0
assertions=0

assert_equal() {
  local expected="$1" actual="$2" label="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    printf 'FAIL: %s\nExpected: %s\nActual: %s\n' "${label}" "${expected}" "${actual}" >&2
    exit 1
  fi
  assertions=$((assertions + 1))
}

refs() {
  git -C "${remote}" for-each-ref --format='%(refname) %(objectname)' | sort
}

commit() {
  git -C "${clone}" -c commit.gpgSign=false commit --quiet --allow-empty -m "$1"
  sha="$(git -C "${clone}" rev-parse HEAD)"
}

fixture() {
  sequence=$((sequence + 1))
  directory="${scratch}/${sequence}"
  remote="${directory}/remote.git"
  clone="${directory}/clone"
  mkdir -p "${directory}"
  git init --quiet --bare --initial-branch=main "${remote}"
  git init --quiet --initial-branch=main "${clone}"
  git -C "${clone}" remote add origin "file://${remote}"
  commit baseline
  base="${sha}"
  commit source-A
  git -C "${clone}" push --quiet origin main
  releases_file="${directory}/releases.json"
  jq -n '[]' > "${releases_file}"
  repository='Open-Component-Model/signing-server'
  run=100
  attempt=1
  bump='bump-patch'
}

historical_fixture() {
  fixture
  git -C "${clone}" tag 0.3.0 "${base}"
  local tree side
  tree="$(git -C "${clone}" rev-parse "${base}^{tree}")"
  side="$(git -C "${clone}" commit-tree "${tree}" -p "${base}" -m side-release)"
  git -C "${clone}" tag 0.4.0 "${side}"
  git -C "${clone}" -c tag.gpgSign=false tag -a 0.4.1 "${side}" -m 'Incomplete legacy release'
  git -C "${clone}" push --quiet origin --tags
  jq -n '[{tag_name:"0.3.0",draft:false,prerelease:false}]' > "${releases_file}"
}

fresh_clone() {
  local target_sha="${sha}" destination="${directory}/clone-${attempt}-${run}"
  git clone --quiet "file://${remote}" "${destination}"
  clone="${destination}"
  git -C "${clone}" checkout --quiet --detach "${target_sha}"
}

# Run the real helper in an isolated context. Output files model GitHub's
# command-file contract; diagnostics are separate so failed calls cannot pass
# by merely printing a matching message.
invoke() {
  status=0
  output_file="${directory}/outputs"
  log_file="${directory}/diagnostics"
  : > "${output_file}"
  if (
    cd "${clone}"
    env -i HOME="${scratch}" PATH="${PATH}" \
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
      GITHUB_REPOSITORY="${repository}" GITHUB_RUN_ID="${run}" \
      GITHUB_SHA="${sha}" GITHUB_RUN_ATTEMPT="${attempt}" \
      BUMP="${bump}" GITHUB_OUTPUT="${output_file}" \
      bash "${helper}" "$@"
  ) > "${log_file}" 2>&1; then
    status=0
  else
    status=$?
  fi
}

success() {
  if [[ ${status} != 0 ]]; then
    cat "${log_file}" >&2
    echo "FAIL: helper exited ${status}" >&2
    exit 1
  fi
}

field() {
  local key="$1" line
  while IFS= read -r line; do
    if [[ "${line}" == "${key}="* ]]; then
      printf '%s\n' "${line#*=}"
      return
    fi
  done < "${output_file}"
  echo "FAIL: missing output ${key}" >&2
  printf '<missing output %s>\n' "${key}"
  return 1
}

expect_rejection() {
  local before
  before="$(refs)"
  invoke "$@"
  if [[ ${status} == 0 ]]; then
    echo "FAIL: helper allowed $*" >&2
    exit 1
  fi
  assert_equal '' "$(cat "${output_file}")" 'no success outputs on rejection'
  assert_equal "${before}" "$(refs)" 'remote refs unchanged on rejection'
}

annotation() {
  jq -cn --arg repository "${repository}" --arg run "${run}" --arg sha "${sha}" \
    '{type:"signing-server.release/v1",repository:$repository,run_id:$run,commit:$sha,bump:"bump-patch",previous_tag:""}'
}

tag_with_message() {
  git -C "${clone}" -c tag.gpgSign=false tag -a "$1" "${sha}" -m "$2"
  git -C "${clone}" push --quiet origin "refs/tags/$1"
}

echo '1. Historical ceiling and completed-release baseline'
historical_fixture
invoke reserve "${releases_file}"
success
assert_equal 0.4.2 "$(field version)" 'side tags consume versions'
assert_equal 0.3.0 "$(field previous-tag)" 'side tags do not become notes baseline'
assert_equal open-component-model "$(field owner)" 'owner normalized'
assert_equal false "$(field released)" 'reservation unpublished'
assert_equal tag "$(git -C "${remote}" cat-file -t refs/tags/0.4.2)" 'remote reservation annotated'
assert_equal "${sha}" "$(git -C "${remote}" rev-parse 'refs/tags/0.4.2^{commit}')" 'tag pins source commit'

echo '2. Fresh-runner retry and recovery after output loss'
before="$(refs)"
attempt=2
fresh_clone
invoke reserve "${releases_file}"
success
assert_equal 0.4.2 "$(field version)" 'retry keeps version'
assert_equal 0.3.0 "$(field previous-tag)" 'retry keeps baseline'
assert_equal "${before}" "$(refs)" 'retry keeps exact remote objects'
attempt=3
fresh_clone
invoke reserve "${releases_file}"
success
assert_equal 0.4.2 "$(field version)" 'recovery does not rely on saved job outputs'
assert_equal "${before}" "$(refs)" 'output-loss recovery has no remote mutation'

echo '3. A fails, B releases, A retries without overwriting B'
source_a="${sha}"
commit source-B
git -C "${clone}" push --quiet origin HEAD:main
run=200
invoke reserve "${releases_file}"
success
assert_equal 0.4.3 "$(field version)" 'B gets its own version'
assert_equal 0.3.0 "$(field previous-tag)" 'unpublished A is not a baseline'
source_b="${sha}"
jq -n '[{tag_name:"0.3.0",draft:false,prerelease:false},{tag_name:"0.4.3",draft:false,prerelease:false}]' > "${releases_file}"
before="$(refs)"
run=100 sha="${source_a}" attempt=4
fresh_clone
invoke reserve "${releases_file}"
success
assert_equal 0.4.2 "$(field version)" 'A retains its reservation after B completes'
assert_equal "${before}" "$(refs)" 'A never moves B or its own tag'
invoke check 0.4.2 "${releases_file}"
success
assert_equal '' "$(cat "${output_file}")" 'unpublished owned tag permits publication without outputs'
invoke inspect 0.4.2 "${releases_file}"
success
assert_equal false "$(field latest)" 'late A cannot demote newer Latest release'
expect_rejection check 0.4.3 "${releases_file}"

echo '4. Published versions are immutable; finalization retries are no-ops'
run=200 sha="${source_b}" attempt=5
fresh_clone
before="$(refs)"
invoke reserve "${releases_file}"
success
assert_equal 0.4.3 "$(field version)" 'completed run retains version'
assert_equal true "$(field released)" 'completed reserve is a no-op'
invoke inspect 0.4.3 "${releases_file}"
success
assert_equal true "$(field released)" 'completed finalization is a no-op'
assert_equal true "$(field latest)" 'highest completed version remains Latest'
assert_equal "${before}" "$(refs)" 'completed retries do not mutate refs'
expect_rejection check 0.4.3 "${releases_file}"
jq 'map(if .tag_name == "0.4.3" then .prerelease = true else . end)' "${releases_file}" > "${directory}/prerelease.json"
expect_rejection check 0.4.3 "${directory}/prerelease.json"
jq 'map(if .tag_name == "0.4.3" then .draft = true else . end)' "${releases_file}" > "${directory}/draft.json"
expect_rejection reserve "${directory}/draft.json"
[[ "$(cat "${log_file}")" == *'exists as a draft; resolve it before retrying'* ]]

echo '5. Ownership, source identity, malformed and duplicate reservations'
run=999
expect_rejection inspect 0.4.3 "${releases_file}"
run=200 sha="${source_a}"
git -C "${clone}" checkout --quiet --detach "${sha}"
expect_rejection inspect 0.4.3 "${releases_file}"
expect_rejection reserve "${releases_file}"
sha="${source_b}"
git -C "${clone}" checkout --quiet --detach "${sha}"
bump='bump-minor'
expect_rejection reserve "${releases_file}"
bump='bump-patch' repository='Other-Org/signing-server'
expect_rejection inspect 0.4.3 "${releases_file}"
repository='Open-Component-Model/signing-server'
git -C "${clone}" tag 0.9.9 "${sha}"
git -C "${clone}" push --quiet origin refs/tags/0.9.9
expect_rejection inspect 0.9.9 "${releases_file}"
expect_rejection inspect 9.9.9 "${releases_file}"
fixture
tag_with_message 0.8.0 '{"type":"signing-server.release/v1","repository":"incomplete"}'
expect_rejection reserve "${releases_file}"
fixture
message="$(annotation)"
tag_with_message 0.1.0 "${message}"
tag_with_message 0.2.0 "${message}"
expect_rejection reserve "${releases_file}"
[[ "$(cat "${log_file}")" == *'multiple release reservations found'* ]]

echo '6. Rejected pushes, invalid input, and non-force collision handling'
fixture
expect_rejection reserve "${directory}/missing.json"
printf 'not JSON\n' > "${directory}/invalid.json"
expect_rejection reserve "${directory}/invalid.json"
jq -n '[{tag_name:"0.0.1",draft:"false",prerelease:false}]' > "${directory}/invalid-shape.json"
expect_rejection reserve "${directory}/invalid-shape.json"
expect_rejection unknown "${releases_file}"
assert_equal 2 "${status}" 'unknown mode is a usage error'
expect_rejection inspect
assert_equal 2 "${status}" 'wrong argument count is a usage error'
expect_rejection check invalid "${releases_file}"
run=''
expect_rejection reserve "${releases_file}"
run=100
# This hook is a real Git server rejection, not a mocked Git executable.
printf '#!/usr/bin/env bash\nexit 1\n' > "${remote}/hooks/pre-receive"
chmod +x "${remote}/hooks/pre-receive"
expect_rejection reserve "${releases_file}"
local_tag="$(git -C "${clone}" rev-parse refs/tags/0.0.1)"
rm "${remote}/hooks/pre-receive"
invoke reserve "${releases_file}"
success
assert_equal 0.0.1 "$(field version)" 'rejected local reservation can be retried'
assert_equal "${local_tag}" "$(git -C "${remote}" rev-parse refs/tags/0.0.1)" 'retry pushes the same object'
fixture
printf '#!/usr/bin/env bash\nexit 1\n' > "${remote}/hooks/pre-receive"
chmod +x "${remote}/hooks/pre-receive"
expect_rejection reserve "${releases_file}"
rm "${remote}/hooks/pre-receive"
# Another actor creates a different object at that name while our local tag
# still holds the failed reservation. Fetch/push must not overwrite either.
git -C "${remote}" update-ref refs/tags/0.0.1 "${base}"
expect_rejection reserve "${releases_file}"
assert_equal "${base}" "$(git -C "${remote}" rev-parse refs/tags/0.0.1)" 'conflicting remote tag preserved'

echo '7. Empty-repository bump policies, draft candidates, and completed baseline'
for bump_case in bump-patch:0.0.1 bump-minor:0.1.0; do
  fixture
  bump="${bump_case%%:*}"
  invoke reserve "${releases_file}"
  success
  assert_equal "${bump_case#*:}" "$(field version)" 'first reservation uses chosen bump'
  assert_equal '' "$(field previous-tag)" 'first release has no baseline'
done
fixture
jq -n '[{tag_name:"0.0.1",draft:true,prerelease:false}]' > "${releases_file}"
expect_rejection reserve "${releases_file}"
historical_fixture
git -C "${clone}" tag 0.4.3 "${base}"
git -C "${clone}" push --quiet origin refs/tags/0.4.3
jq -n '[{tag_name:"0.4.3",draft:false,prerelease:false}]' > "${releases_file}"
invoke reserve "${releases_file}"
success
assert_equal 0.4.4 "$(field version)" 'patch follows completed 0.4.3'
assert_equal 0.4.3 "$(field previous-tag)" 'notes follow completed reachable release'

echo '8. Snapshot calculator needs neither reservation metadata nor credentials'
fixture
git -C "${clone}" tag 0.4.3 "${base}"
git -C "${clone}" push --quiet origin refs/tags/0.4.3
before="$(refs)"
snapshot="$(cd "${clone}" && env -i HOME="${scratch}" PATH="${PATH}" \
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null OWNER=Open-Component-Model BUMP=snapshot \
  bash "${script_dir}/release-version.sh")"
[[ "${snapshot}" =~ version=0\.5\.0-[0-9]+ ]]
[[ "${snapshot}" == *'owner=open-component-model'* ]]
assert_equal "${before}" "$(refs)" 'snapshot calculation leaves remote unchanged'

echo '9. Actual shallow checkout reads the stored baseline without full history'
historical_fixture
invoke reserve "${releases_file}"
success
clone="${directory}/shallow"
git clone --quiet --depth=1 --no-tags "file://${remote}" "${clone}"
assert_equal true "$(git -C "${clone}" rev-parse --is-shallow-repository)" 'guard fixture really is shallow'
assert_equal '' "$(git -C "${clone}" tag --list)" 'guard has no baseline tag'
invoke check 0.4.2 "${releases_file}"
success
invoke inspect 0.4.2 "${releases_file}"
success
assert_equal 0.3.0 "$(field previous-tag)" 'shallow inspection reads annotation baseline'
assert_equal false "$(field released)" 'shallow inspection detects unpublished reservation'
jq '. + [{tag_name:"0.4.2",draft:false,prerelease:false}]' "${releases_file}" > "${directory}/published.json"
expect_rejection check 0.4.2 "${directory}/published.json"
invoke inspect 0.4.2 "${directory}/published.json"
success
assert_equal true "$(field released)" 'shallow completed finalization becomes a no-op'

printf 'PASS: all nine scenario groups (%s equality assertions)\n' "${assertions}"
