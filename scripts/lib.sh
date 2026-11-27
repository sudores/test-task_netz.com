# Shared preconditions for the scripts in this directory.
#
# Sourced, not executed. Kept separate because the alternative is the same
# fifteen lines copied into four scripts, where three of the copies drift.

# shellcheck shell=bash

# There are two unrelated programs called `yq` and they take different
# languages.
#
#   mikefarah/yq (Go)   yq '.a.b = "c"' file      -- what this repository uses,
#                       and what the GitHub-hosted runner image ships
#   python-yq (jq)      yq -y '.a.b = "c"' file   -- a jq wrapper; different
#                       expression syntax, different flags, and it needs -y to
#                       emit YAML at all
#
# Installed one of these expecting the other and the failure is not a clean
# error: a `strenv()` or a `del()` expression goes to python-yq's jq, which
# fails *per expression*, and in a pipeline that is a deploy writing nothing
# while reporting success. So it is checked once, up front, by name.
require_yq() {
  if ! command -v yq > /dev/null 2>&1; then
    echo "yq is required: mikefarah/yq v4 (https://github.com/mikefarah/yq)" >&2
    return 1
  fi

  if ! yq --version 2>&1 | grep -q mikefarah; then
    echo "the wrong yq is installed." >&2
    echo "found:    $(yq --version 2>&1)" >&2
    echo "required: mikefarah/yq v4 -- python-yq is a jq wrapper and takes a different language" >&2
    return 1
  fi
}

require_jq() {
  if ! command -v jq > /dev/null 2>&1; then
    echo "jq is required" >&2
    return 1
  fi
}

# The only paths in this repository the pipeline's write token may change.
#
# This is the restriction GitHub cannot express. main is protected, so the
# promotion commit only lands because the GitHub Actions app is a bypass actor
# on that ruleset -- and a bypass is all-or-nothing: there is no way to say
# "this actor may write only under gitops/apps/**/overlays/**"
# (.github/rulesets/README.md). What is left is to put the restriction where it
# can be stated, which is here, in the two scripts that hold the token.
#
# It is not a security boundary and should not be read as one: a workflow with
# contents: write does not have to call these scripts. It is the difference
# between a mistake and an incident -- a wrong argument, a reused helper, a
# path assembled from an input -- and it makes the claim in the ruleset README
# ("the script only ever touches one path") true rather than aspirational. The
# preventive answer is a separate GitOps repository, where the token's reach is
# bounded by the repository it is scoped to instead of by this function.
#
# Anchored at both ends, and the components are constrained rather than
# globbed: `[a-z0-9-]+` cannot contain a dot, so no argument can walk out of
# the overlay directory with `..` and have the Contents API normalise it into
# somewhere else. A `case` glob would not give that, because `*` in a glob
# matches `/` too.
GITOPS_WRITABLE_PATHS='^gitops/apps/[a-z0-9-]+/overlays/(staging|prod)/(kustomization\.yaml|known-good\.json)$'

# A second use case belongs in the pattern above, deliberately and in a diff
# CODEOWNERS has to approve -- not in a caller that passes something else.
assert_writable_path() {
  if ! printf '%s' "${1}" | grep -qE "${GITOPS_WRITABLE_PATHS}"; then
    echo "refusing to commit '${1}'" >&2
    echo "the pipeline writes only the GitOps overlay files: ${GITOPS_WRITABLE_PATHS}" >&2
    echo "if this path is legitimate, widen the pattern in scripts/lib.sh in its own change" >&2
    return 1
  fi
}

require_gh() {
  if ! command -v gh > /dev/null 2>&1; then
    echo "the GitHub CLI (gh) is required" >&2
    return 1
  fi

  if [ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ] && ! gh auth status > /dev/null 2>&1; then
    echo "gh is not authenticated, and no GH_TOKEN is set" >&2
    return 1
  fi
}
