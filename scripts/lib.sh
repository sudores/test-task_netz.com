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
