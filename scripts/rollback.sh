#!/usr/bin/env bash
#
# The one-command rollback.
#
#   scripts/rollback.sh prod "checkout 5xx after 14:02 deploy"
#
# It does not need a clone, a cluster, AWS credentials or kubectl -- only `gh`
# and an authenticated GitHub account. That is the point: the recovery path must
# work from a phone on a train, so everything it touches is the GitHub API.
#
# All the real work is in .github/workflows/rollback.yml. This wrapper exists
# for one reason: it shows you what you are about to do, and what the
# environment is on right now, before you do it. A rollback typed at 03:00 under
# pressure is the single most dangerous command in this repository, and the most
# common way it goes wrong is rolling back the environment that was fine.
#
# Add -y to skip the confirmation, for when it is being driven by something
# other than a human.

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_yq
require_jq
require_gh

usage() {
  cat >&2 <<'USAGE'
usage: rollback.sh [-y] <staging|prod> <reason> [digest]

  -y        do not ask for confirmation
  digest    optional; defaults to the recorded known-good digest. Must be a
            digest that has previously passed a health gate in that environment.
USAGE
  exit 2
}

assume_yes=false
if [ "${1:-}" = "-y" ]; then
  assume_yes=true
  shift
fi

environment="${1:-}"
reason="${2:-}"
digest="${3:-}"

# Not `A && B || usage`: shellcheck's SC2015 is right that it is not
# if-then-else, and here it genuinely differs -- if `usage` ever returned
# non-zero rather than exiting, the chain's value would be the surprise.
if [ -z "${environment}" ] || [ -z "${reason}" ]; then
  usage
fi

case "${environment}" in
  staging|prod) ;;
  *) echo "unknown environment '${environment}'" >&2; usage ;;
esac

repository="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"
overlay="gitops/apps/checkout/overlays/${environment}"

fetch() {
  gh api "repos/${repository}/contents/${1}" --jq '.content' 2>/dev/null | base64 -d
}

echo "repository:  ${repository}"
echo "environment: ${environment}"

# What is running now, from the overlay the cluster is reconciling against.
if current="$(fetch "${overlay}/kustomization.yaml" | yq '.images[0].digest')"; then
  echo "running now: ${current}"
else
  echo "running now: could not read ${overlay}/kustomization.yaml" >&2
fi

# Where it would go.
if known_good="$(fetch "${overlay}/known-good.json")"; then
  recorded="$(jq -r '.digest' <<<"${known_good}")"
  confirmed_at="$(jq -r '.confirmed_at' <<<"${known_good}")"
  echo "known good:  ${recorded} (confirmed ${confirmed_at})"
else
  echo "known good:  none recorded -- nothing has passed a health gate here yet" >&2
  recorded=""
fi

target="${digest:-${recorded}}"

if [ -z "${target}" ]; then
  echo >&2
  echo "There is no rollback target. Fix forward." >&2
  exit 1
fi

if [ -n "${current:-}" ] && [ "${current}" = "${target}" ]; then
  echo >&2
  echo "${environment} is already on ${target}. Rolling back would change nothing," >&2
  echo "which means the fault is not the image. See ON-CALL.md, first fifteen minutes." >&2
  exit 1
fi

echo
echo "would roll ${environment}: ${current:-unknown} -> ${target}"
echo "reason: ${reason}"

if [ "${assume_yes}" != true ]; then
  printf 'type the environment name to confirm: '
  read -r answer
  if [ "${answer}" != "${environment}" ]; then
    echo "aborted" >&2
    exit 1
  fi
fi

gh workflow run rollback.yml \
  --repo "${repository}" \
  --field "environment=${environment}" \
  --field "reason=${reason}" \
  --field "digest=${digest}"

echo
echo "dispatched. following the run:"

# The dispatch API does not return a run id, so give GitHub a moment to create
# the run and then watch the newest one for this workflow.
sleep 5
run_id="$(gh run list --repo "${repository}" --workflow rollback.yml --limit 1 --json databaseId --jq '.[0].databaseId')"
gh run watch "${run_id}" --repo "${repository}" --exit-status
