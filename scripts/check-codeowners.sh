#!/usr/bin/env bash
#
# Every owner in .github/CODEOWNERS has to exist.
#
# This exists because of GitHub's quietest failure mode. A CODEOWNERS entry
# naming a team or a user that GitHub cannot resolve is **silently ignored**:
# no warning, no annotation, no error in the pull request. The line stays in the
# file, review of it keeps looking like a requirement, and the requirement is
# nobody. On this repository the lines that resolve to nobody are the ones on
# tf/modules/cicd-identity -- the trust policies for a role holding
# PowerUserAccess -- and on /.github/, which is where a one-line change can give
# a workflow a cloud credential. The ruleset's require_code_owner_review turns
# CODEOWNERS into a merge requirement; it does not turn an unresolvable owner
# into an error.
#
# So this check makes it an error. It is deliberately fail-closed: an owner this
# script cannot confirm exists is treated exactly like one that does not,
# because from the merge requirement's point of view those are the same thing.
#
# ## What it can and cannot confirm, and with which token
#
# Users and organisations are public, so any token resolves them. **Teams are
# not.** `GET /orgs/{org}/teams/{slug}` needs `read:org`, which the Actions
# GITHUB_TOKEN does not have, and GitHub answers a request it will not serve
# with 404 -- indistinguishable from "no such team". That is why this script
# probes whether it can list the organisation's teams at all before drawing any
# conclusion from a team lookup, and says which of the two situations it is in.
#
# Run it locally, as yourself, to get the strong answer:
#
#   gh auth login --scopes read:org
#   scripts/check-codeowners.sh
#
# This used to say CI would "usually report that it cannot confirm the teams,
# and fail", which was true of the placeholder `@zenith-ai/*` entries: the
# organisation did not exist (`gh api orgs/zenith-ai` -> 404), GitHub ignores an
# unresolvable CODEOWNERS line without saying so, and the review requirement on
# the files that mint credentials therefore resolved to nobody. A check that
# failed loudly was the honest result.
#
# CODEOWNERS now names `@sudores`, the account that actually owns this
# repository, so every pattern resolves and this exits 0 -- and with the stated
# reason for excluding it gone, the `codeowners` job is a required status check.
# A user resolves through the public `users/{login}` endpoint, so the default
# `GITHUB_TOKEN` is enough and no `read:org` scope is needed; the team path
# below still is, which is why that code and this comment both stay.
#
# One consequence of being required, stated here because it is easy to meet by
# surprise: a single owner plus `require_code_owner_review` and
# `required_approving_review_count: 1` means no pull request can be merged by
# review, because GitHub does not count an author approving their own. That is a
# property of a one-person repository rather than of this check. The
# team-per-path mapping is recorded in .github/CODEOWNERS so that creating real
# teams is a substitution rather than a redesign.
#
# Usage:
#   check-codeowners.sh [path to CODEOWNERS]

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_gh

file="${1:-.github/CODEOWNERS}"

if [ ! -s "${file}" ]; then
  echo "${file} is missing or empty, so no path in this repository has an owner" >&2
  exit 1
fi

if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  annotate="::error::"
else
  annotate=""
fi

failed=0

fail() {
  echo "${annotate}$*" >&2
  failed=1
}

# ---------------------------------------------------------------------------
# Parse: collect the distinct owners, and check the shape of every line.
# ---------------------------------------------------------------------------

declare -A owners=()
patterns=0

while IFS= read -r line; do
  line="${line%%#*}"
  read -ra fields <<< "${line}"
  [ "${#fields[@]}" -gt 0 ] || continue

  patterns=$((patterns + 1))

  if [ "${#fields[@]}" -lt 2 ]; then
    fail "${file}: '${fields[0]}' has no owner. A pattern with no owner silently *removes* ownership from every path it matches, because the last match wins."
    continue
  fi

  for owner in "${fields[@]:1}"; do
    case "${owner}" in
      @*/*) owners["${owner}"]=team ;;
      @*) owners["${owner}"]=user ;;
      *@*.*) owners["${owner}"]=email ;;
      *) fail "${file}: '${owner}' is not a @user, a @org/team or an email address." ;;
    esac
  done
done < "${file}"

echo "${patterns} pattern(s), ${#owners[@]} distinct owner(s)"

# ---------------------------------------------------------------------------
# Resolve.
# ---------------------------------------------------------------------------

# Whether this token can see teams at all, decided once per organisation rather
# than re-guessed per owner.
declare -A org_teams_readable=()

can_read_teams() {
  local org="$1"
  if [ -z "${org_teams_readable[${org}]:-}" ]; then
    if gh api "orgs/${org}/teams?per_page=1" > /dev/null 2>&1; then
      org_teams_readable["${org}"]=yes
    else
      org_teams_readable["${org}"]=no
    fi
  fi
  [ "${org_teams_readable[${org}]}" = yes ]
}

for owner in "${!owners[@]}"; do
  case "${owners[${owner}]}" in
    user)
      login="${owner#@}"
      if gh api "users/${login}" > /dev/null 2>&1; then
        echo "ok    ${owner} (user)"
      else
        fail "${owner} does not resolve to a GitHub account, so every CODEOWNERS line naming it requires nobody."
      fi
      ;;

    team)
      org="${owner#@}"
      org="${org%%/*}"
      slug="${owner##*/}"

      if ! gh api "orgs/${org}" > /dev/null 2>&1; then
        fail "${owner}: the organisation '${org}' does not exist (or is invisible to this token), so this team cannot. GitHub ignores the line without saying so."
        continue
      fi

      if gh api "orgs/${org}/teams/${slug}" > /dev/null 2>&1; then
        echo "ok    ${owner} (team)"
      elif can_read_teams "${org}"; then
        fail "${owner}: no such team in '${org}'. GitHub ignores the line without saying so."
      else
        fail "${owner}: cannot be confirmed. This token cannot list ${org}'s teams, and GitHub answers a team lookup it will not serve with the same 404 as a missing team -- so 'exists' and 'invisible' are indistinguishable from here. Re-run with a token that has read:org."
      fi
      ;;

    email)
      # GitHub resolves an email owner by matching a verified account address,
      # which no API endpoint will confirm for somebody else. An entry nobody
      # can check is an entry nobody should rely on.
      fail "${owner}: an email owner cannot be verified through the API. Name the @user or @org/team instead."
      ;;
  esac
done

if [ "${failed}" -ne 0 ]; then
  echo >&2
  echo "A CODEOWNERS entry GitHub cannot resolve is ignored silently, so the review" >&2
  echo "requirement on those paths is satisfied by nobody. The ruleset's" >&2
  echo "require_code_owner_review cannot help: it enforces the file, not the file's" >&2
  echo "truthfulness. Create the missing owners, or stop pretending those paths are" >&2
  echo "owned." >&2
  exit 1
fi

echo "every owner in ${file} resolves"
