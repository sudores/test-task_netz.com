# ---------------------------------------------------------------------------
# `nix flake check`: does this shell actually provide the versions CI pins?
#
# nix/versions.nix makes a second list of versions impossible, which removes
# the drift that comes from forgetting to update one of two files. It does not
# remove the other half of the problem: nixpkgs, or a release archive, can hand
# over something other than what the manifest asked for. An eval-time assertion
# catches that for Go because the nixpkgs package declares its version; it
# cannot catch it for a tarball, because a derivation's `version` attribute is
# a label this file wrote, not an observation of the binary inside.
#
# So this check runs the binaries and reads their own answer. That is the only
# statement about version parity in this repository that is evidence rather
# than assertion -- and the reason the version table in docs/nix.md can say
# "assumed" honestly: until somebody runs this, assumption is all it is.
#
# What it deliberately does not do: run the gates. It does not `terraform fmt
# -check` the tree or lint the Go. Those belong to CI, which is the authority;
# a flake check that duplicated them would be a second gate with a second
# opinion, and README's register records that Terraform formatting in this tree
# has certainly drifted -- so a check that ran it would fail for a reason that
# has nothing to do with the flake.
#
# Never executed here. `nix flake check` has not been run in this environment.
# ---------------------------------------------------------------------------
{
  pkgs,
  lib,
  versions,
  tools,
}:

{
  version-parity = pkgs.runCommand "ci-version-parity"
    {
      nativeBuildInputs = [
        tools.terraform
        tools.go
        tools.golangciLint
        tools.crane
        tools.python
        tools.unpinned.yq-go
        tools.unpinned.helm
        tools.unpinned.shellcheck
        tools.unpinned.jq
        tools.unpinned.gh
        tools.unpinned.git
        tools.unpinned.trivy
        tools.unpinned.cosign
        tools.unpinned.kubectl
      ];
    }
    ''
      set -euo pipefail

      # Every one of these exists because a tool otherwise writes to a home
      # directory the sandbox does not have, or tries to reach the network to
      # ask whether it is current. A check that fails for either reason teaches
      # people to ignore it.
      export HOME="$TMPDIR"
      export XDG_CACHE_HOME="$TMPDIR/cache"
      export CHECKPOINT_DISABLE=1
      export GOTOOLCHAIN=local
      export GOCACHE="$TMPDIR/go-build"
      export GOLANGCI_LINT_CACHE="$TMPDIR/golangci-lint"

      mkdir -p "$out"
      report="$out/versions.txt"
      failed=0

      # want: this is the version CI pins, so a difference is a defect.
      want() {
        if [ "$3" = "$2" ]; then
          printf 'ok     %-16s %s\n' "$1" "$3" | tee -a "$report"
        else
          printf 'FAIL   %-16s CI pins %s, this shell provides %s\n' "$1" "$2" "$3" | tee -a "$report"
          failed=1
        fi
      }

      # note: CI states no version for this tool -- it comes from the
      # ubuntu-24.04 runner image, which GitHub rebuilds continuously. Recorded
      # as evidence rather than judged, so that when a gate disagrees with a
      # laptop the two versions can be compared in one command instead of
      # guessed at.
      note() {
        printf 'note   %-16s %s\n' "$1" "$2" | tee -a "$report"
      }

      want terraform "${versions.terraform}" \
        "$(terraform version | head -n 1 | sed 's/^Terraform v//')"

      want go "${versions.go}" \
        "$(go version | awk '{ print $3 }' | sed 's/^go//')"

      # Extracted by pattern rather than by field position: golangci-lint has
      # changed the wording of this line between majors, and the first
      # dotted triple on it has always been the version.
      want golangci-lint "${versions.golangciLint}" \
        "$(golangci-lint version 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"

      want crane "${versions.crane.version}" \
        "$(crane version | sed 's/^v//')"

      # Not a version check. This is scripts/lib.sh's require_yq, enforced at
      # build time: there are two unrelated programs called yq, this repository
      # is written for mikefarah's Go one, and installing the other produces a
      # deploy that writes nothing and reports success. The flake pins yq-go;
      # this is what proves the pin did what it says.
      yq_banner="$(yq --version 2>&1)"
      if printf '%s' "$yq_banner" | grep -q mikefarah; then
        printf 'ok     %-16s %s\n' "yq (mikefarah)" "$yq_banner" | tee -a "$report"
      else
        printf 'FAIL   %-16s %s\n' "yq" "not mikefarah/yq: $yq_banner" | tee -a "$report"
        failed=1
      fi

      # scripts/check-yaml.py is a blocking gate and imports PyYAML, which is
      # not standard library however much its docstring would like to be. It
      # passes in CI because the runner image ships PyYAML preinstalled.
      if python3 -c 'import yaml' 2> /dev/null; then
        printf 'ok     %-16s %s\n' "PyYAML" "$(python3 -c 'import yaml; print(yaml.__version__)')" | tee -a "$report"
      else
        printf 'FAIL   %-16s %s\n' "PyYAML" "python3 cannot import yaml; scripts/check-yaml.py would refuse to run" | tee -a "$report"
        failed=1
      fi

      note python3    "$(python3 --version 2>&1 | awk '{ print $2 }')"
      note helm       "$(helm version --short 2>/dev/null || echo unknown)"
      note kubectl    "$(kubectl version --client=true -o yaml 2>/dev/null | yq '.clientVersion.gitVersion' || echo unknown)"
      note shellcheck "$(shellcheck --version | awk '/^version:/ { print $2 }')"
      note jq         "$(jq --version)"
      note gh         "$(gh --version | head -n 1 | awk '{ print $3 }')"
      note git        "$(git --version | awk '{ print $3 }')"
      note trivy      "$(trivy --version | head -n 1 | awk '{ print $2 }')"
      note cosign     "$(cosign version 2>&1 | awk '/GitVersion:/ { print $2 }')"

      echo
      cat "$report"

      if [ "$failed" -ne 0 ]; then
        echo
        echo "A tool in this shell is not the version CI runs."
        echo
        echo "The versions above marked FAIL came from nix/versions.nix, which reads"
        echo "them out of .github/workflows/validate.yml, app/go.mod and"
        echo ".github/actions/ecr-session/action.yml -- so the manifest is not the"
        echo "thing that is wrong. Either the pinned nixpkgs revision carries a"
        echo "different build, or a release archive's contents are not what this"
        echo "flake assumed. Fix nix/toolchain.nix; do not relax the check."
        exit 1
      fi
    '';
}
