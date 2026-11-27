#!/usr/bin/env bash
#
# Point one environment's GitOps overlay at an image digest, as a signed commit.
#
# This script is the only thing in the platform that changes what runs. It does
# not talk to Kubernetes, it does not talk to ArgoCD, and it does not need
# credentials for either: it writes a digest into a file in Git, and ArgoCD
# notices. That is the whole deployment mechanism, and it is why a compromised
# pipeline cannot deploy anything that is not also visible in the repository's
# history.
#
# Two details that are not decoration:
#
#   * The commit is created through the GitHub Contents API rather than with
#     `git commit && git push`. Commits made through the API are signed with
#     GitHub's own web-flow key, so the ArgoCD AppProject's `signatureKeys`
#     check passes without this pipeline holding a signing key -- there is no
#     bot private key to rotate, leak or steal.
#
#   * The current file is read from the API, not from the checkout, because the
#     branch can move between the checkout and this call. A conflict is retried
#     against the new head instead of being forced over.
#
# Usage:
#   gitops-set-image.sh <environment> <image-repository> <digest> <message>
#
# Environment:
#   GH_TOKEN            a token with contents:write on this repository
#   GITHUB_REPOSITORY   owner/repo (set by Actions)
#   GITOPS_BRANCH       branch to commit to (default: main)

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

require_yq
require_jq
require_gh

environment="${1:?environment}"
repository_url="${2:?image repository, without a tag or digest}"
digest="${3:?image digest, sha256:...}"
message="${4:?commit message}"

branch="${GITOPS_BRANCH:-main}"
path="gitops/apps/checkout/overlays/${environment}/kustomization.yaml"

case "${digest}" in
  sha256:*) ;;
  *) echo "refusing to deploy '${digest}': promotion is by digest only" >&2; exit 2 ;;
esac

# The environment arrives as an argument and is pasted into a path, so it is
# checked rather than trusted: this runs with a token that can write to a
# protected branch, and "gitops/apps/checkout/overlays/../../../.github/..."
# is a path the Contents API would happily normalise into somewhere else.
# Today's callers pass a literal or a `choice` input, which is exactly the
# state in which a check like this is cheap to add.
assert_writable_path "${path}"

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

for attempt in 1 2 3; do
  gh api "repos/${GITHUB_REPOSITORY}/contents/${path}?ref=${branch}" > "${workdir}/response.json"

  blob_sha="$(jq -r '.sha' "${workdir}/response.json")"
  jq -r '.content' "${workdir}/response.json" | base64 -d > "${workdir}/before.yaml"
  cp "${workdir}/before.yaml" "${workdir}/after.yaml"

  # `del` rather than setting newTag to null: kustomize reads a null newTag as
  # an empty tag and renders `image:` with a trailing colon -- a pull failure
  # that looks like a registry problem.
  #
  # Three fields, one file:
  #   images[0]                 what the Rollout's container runs
  #   configMapGenerator        the digest handed back to the process as
  #                             IMAGE_DIGEST, so /version can report what the
  #                             manifest claims is running -- and so that
  #                             kustomize's generated-name hash changes, which
  #                             is what guarantees a new pod template even if
  #                             nothing else in the manifest moved
  IMAGE_REPOSITORY="${repository_url}" IMAGE_DIGEST="${digest}" \
    yq -i '
      del(.images[0].newTag) |
      .images[0].newName = strenv(IMAGE_REPOSITORY) |
      .images[0].digest = strenv(IMAGE_DIGEST) |
      .configMapGenerator[0].literals = ["IMAGE_DIGEST=" + strenv(IMAGE_DIGEST)]
    ' "${workdir}/after.yaml"

  if cmp -s "${workdir}/before.yaml" "${workdir}/after.yaml"; then
    echo "${environment} already points at ${digest}; nothing to commit"
    exit 0
  fi

  jq -n \
    --arg message "${message}" \
    --arg content "$(base64 -w0 < "${workdir}/after.yaml")" \
    --arg sha "${blob_sha}" \
    --arg branch "${branch}" \
    '{message: $message, content: $content, sha: $sha, branch: $branch}' \
    > "${workdir}/request.json"

  if gh api --method PUT "repos/${GITHUB_REPOSITORY}/contents/${path}" \
       --input "${workdir}/request.json" > "${workdir}/commit.json"; then
    echo "${environment} -> ${digest}"
    echo "commit $(jq -r '.commit.sha' "${workdir}/commit.json")" \
         "signed=$(jq -r '.commit.verification.verified' "${workdir}/commit.json")"
    exit 0
  fi

  echo "conflict on attempt ${attempt}; re-reading ${path} from ${branch}" >&2
  sleep $((attempt * 5))
done

echo "could not commit ${path} after 3 attempts" >&2
exit 1
