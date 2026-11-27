#!/usr/bin/env bash
#
# Commit one file through the GitHub Contents API.
#
# The API rather than `git push` for the same reason as gitops-set-image.sh:
# commits created this way are signed with GitHub's web-flow key, which is what
# the ArgoCD AppProject's signatureKeys check verifies against -- so the
# pipeline needs no signing key of its own.
#
# Create-or-update, idempotent, and it re-reads the branch head on a conflict
# instead of forcing over it.
#
# Usage:
#   gitops-commit-file.sh <repo-path> <local-file> <message>
#
# Environment:
#   GH_TOKEN            a token with contents:write on this repository
#   GITHUB_REPOSITORY   owner/repo (set by Actions)
#   GITOPS_BRANCH       branch to commit to (default: main)

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_jq
require_gh

path="${1:?path in the repository}"
local_file="${2:?local file to commit}"
message="${3:?commit message}"

branch="${GITOPS_BRANCH:-main}"

# This script takes the path as an argument, which made it the loose end of the
# bypass: a generic "commit any file" helper running with a token that can
# write to a protected branch. The allow-list lives in scripts/lib.sh so that
# both committing scripts answer to the same list, and so that widening it is
# one reviewed diff rather than a new caller passing a different argument.
assert_writable_path "${path}"

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

for attempt in 1 2 3; do
  # A missing file is not an error: the first confirmed deploy in a new
  # environment creates it.
  if gh api "repos/${GITHUB_REPOSITORY}/contents/${path}?ref=${branch}" > "${workdir}/response.json" 2>/dev/null; then
    blob_sha="$(jq -r '.sha' "${workdir}/response.json")"
    jq -r '.content' "${workdir}/response.json" | base64 -d > "${workdir}/before"

    if cmp -s "${workdir}/before" "${local_file}"; then
      echo "${path} is already up to date"
      exit 0
    fi
  else
    blob_sha=""
  fi

  jq -n \
    --arg message "${message}" \
    --arg content "$(base64 -w0 < "${local_file}")" \
    --arg sha "${blob_sha}" \
    --arg branch "${branch}" \
    '{message: $message, content: $content, branch: $branch}
     + (if $sha == "" then {} else {sha: $sha} end)' \
    > "${workdir}/request.json"

  if gh api --method PUT "repos/${GITHUB_REPOSITORY}/contents/${path}" \
       --input "${workdir}/request.json" > "${workdir}/commit.json"; then
    echo "committed ${path}"
    echo "commit $(jq -r '.commit.sha' "${workdir}/commit.json")" \
         "signed=$(jq -r '.commit.verification.verified' "${workdir}/commit.json")"
    exit 0
  fi

  echo "conflict on attempt ${attempt}; re-reading ${path} from ${branch}" >&2
  sleep $((attempt * 5))
done

echo "could not commit ${path} after 3 attempts" >&2
exit 1
