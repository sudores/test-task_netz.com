# ---------------------------------------------------------------------------
# A development shell holding the toolchain this repository's CI runs.
#
# The problem it solves is narrow and specific: a check that passes on a laptop
# and fails in the gate. `terraform fmt` reflows HCL differently between
# versions, gofmt's output is a function of the toolchain that produced it, and
# a golangci-lint release adds checks -- so a developer with "terraform" and
# "go" from a package manager is running different programs from the ones that
# decide whether their pull request merges. The cost of that is not the failed
# run; it is the twenty minutes spent believing the gate is broken.
#
# So the shell's contract is: every tool in it is the version
# .github/workflows/ reads, and the versions are not written down here at all.
# nix/versions.nix extracts them at evaluation time from the files CI itself
# consumes -- the workflow's `terraform_version`, app/go.mod's `go` line, the
# `version:` input to golangci-lint-action, the crane tag and sha256 in
# .github/actions/ecr-session. Bumping a version in a workflow bumps this shell
# in the same commit, because there is no second copy to forget. That is the
# drift guard; docs/nix.md states its limits.
#
# What this is not:
#
#   * not an entrypoint. There is no wrapper, no Makefile and no `nix run`
#     target that applies anything. Terraform in this design runs in CI only
#     (docs/decisions/0008-terraform-runs-only-in-ci.md); a convenience that
#     ran it from a laptop would be a second path to production, and the
#     shell deliberately offers no way to acquire credentials.
#   * not a reimplementation of the pipeline. The gates stay in
#     .github/workflows/, which is the authority. This provides the binaries
#     those gates use, and nothing else.
#
# Honest status, because it is the whole point of the register in README: this
# flake has never been evaluated. No `nix` command has been run in the
# environment it was written in, by explicit constraint. The nixpkgs revision
# is a marked placeholder, two of the three release-artifact hashes are
# lib.fakeHash, and flake.lock does not exist. docs/nix.md lists every one of
# those and the exact command that resolves it.
# ---------------------------------------------------------------------------
{
  description = "Developer shell pinned to the toolchain versions this repository's CI gates run";

  inputs = {
    # One input, pinned by revision, and nothing follows anything.
    #
    # `nixos-unstable` or a release branch would be a moving pointer -- the
    # same class of mistake as a floating action tag, which this repository
    # already refuses everywhere else (docs/supply-chain-pins.md). A revision
    # is immutable, and flake.lock records its narHash, so the shell two people
    # get is the same shell.
    #
    # The revision below is a PLACEHOLDER. It was not resolved, because
    # resolving it means a network fetch of nixpkgs metadata and that was
    # forbidden in the environment this was written in. A plausible-looking
    # 40-hex string here would be a fabrication: it would either not exist or,
    # worse, exist and be something nobody chose. See docs/nix.md for how to
    # pick one deliberately: it has to be a revision carrying the exact Go
    # patch release app/go.mod pins, because that is the one nixpkgs-provided
    # version this flake asserts and refuses to approximate.
    nixpkgs.url = "github:NixOS/nixpkgs/PLACEHOLDER-NIXPKGS-REVISION"; # PLACEHOLDER
  };

  outputs =
    { self, nixpkgs }:
    let
      lib = nixpkgs.lib;

      # x86_64-linux because that is what every job in .github/workflows/ runs
      # on (`runs-on: ubuntu-24.04`) and what the image is built for
      # (`--platform linux/amd64`). aarch64-darwin because that is the other
      # platform this repository already commits to: the provider lock file is
      # generated for linux_amd64 and darwin_arm64, which is the repository's
      # own statement about whose laptops matter.
      #
      # flake-utils would supply this in one line and is not worth a second
      # input: another flake to pin, update and audit, for `genAttrs`.
      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];

      forAllSystems = f: lib.genAttrs systems (system: f system);

      # Derived once, from the repository, for every system.
      versions = import ./nix/versions.nix {
        inherit lib;
        root = ./.;
      };

      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          # Terraform is BUSL-licensed since 1.6 and therefore unfree. The
          # predicate allows exactly one package by name rather than setting
          # allowUnfree, which would also silently permit anything else unfree
          # that a future change pulled in. Narrow, and visible in a diff.
          config = {
            allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "terraform" ];
          };
        };

      toolchainFor =
        system:
        import ./nix/toolchain.nix {
          pkgs = pkgsFor system;
          inherit lib versions;
        };
    in
    {
      # Individual tools, so a placeholder hash can be resolved one at a time:
      # `nix build .#terraform` fails with the hash it actually downloaded,
      # which is the value to paste into nix/toolchain.nix.
      packages = forAllSystems (
        system:
        let
          tools = toolchainFor system;
        in
        {
          inherit (tools) terraform crane go;
          golangci-lint = tools.golangciLint;
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        import ./nix/checks.nix {
          inherit pkgs lib versions;
          tools = toolchainFor system;
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          tools = toolchainFor system;
        in
        {
          default = pkgs.mkShell {
            name = "checkout-platform";

            # mkShell, not mkShellNoCC, and that is a decision rather than a
            # default: `go test -race` requires cgo, so without a C compiler in
            # the shell the race detector fails locally while passing in CI --
            # the exact disagreement this flake exists to remove, in the one
            # check that catches this service's most likely class of bug.
            packages = [
              tools.terraform
              tools.go
              tools.golangciLint
              tools.crane
              tools.python
            ]
            ++ lib.attrValues tools.unpinned;

            # GOTOOLCHAIN=local is the important one. Left at its default, the
            # Go command downloads and runs a different toolchain when a
            # go.mod asks for a newer one than the installed Go -- so a pinned
            # shell would quietly stop being pinned, over the network, at the
            # first bump of app/go.mod. `local` turns that into a plain error
            # naming the version it wanted, which is the signal to move the
            # nixpkgs revision.
            #
            # CHECKPOINT_DISABLE stops Terraform phoning HashiCorp to ask
            # whether it is current. Nothing here needs that, it is one more
            # outbound connection from a developer machine, and the answer
            # would be "there is a newer version" for a pin that is deliberate.
            env = {
              GOTOOLCHAIN = "local";
              CHECKPOINT_DISABLE = "1";
            };

            # Deliberately only a statement of fact. No menu of commands, no
            # dispatch table: the commands are in the workflows, which are the
            # authority, and a banner that listed them would become a second
            # place for them to be wrong.
            shellHook = ''
              echo "checkout-platform toolchain, versions read from this repository's CI:"
              echo "  terraform      ${versions.terraform}   (.github/workflows/validate.yml)"
              echo "  go             ${versions.go}   (app/go.mod)"
              echo "  golangci-lint  ${versions.golangciLint}  (.github/workflows/validate.yml)"
              echo "  crane          ${versions.crane.version}  (.github/actions/ecr-session/action.yml)"
              echo
              echo 'trivy, helm, shellcheck, python3, yq, jq, gh and git are present but are'
              echo 'NOT version-matched: CI takes them from the ubuntu-24.04 runner image or'
              echo 'from a pinned action, neither of which states a version here. docs/nix.md'
              echo 'has the detail; `nix flake check` prints what this shell provides.'
              echo
              echo 'Terraform here is for `fmt` and `validate -backend=false`. Terraform runs'
              echo 'in CI only (docs/decisions/0008); there are no credentials in this shell.'
            '';
          };
        }
      );
    };
}
