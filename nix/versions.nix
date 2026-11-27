# ---------------------------------------------------------------------------
# The version manifest, derived rather than written down.
#
# This file holds no version numbers. It reads them, at evaluation time, out of
# the same files CI reads -- the workflow that pins `terraform_version`, the
# `go.mod` that `setup-go` is pointed at, the composite action that installs
# crane against a published checksum.
#
# That is the whole drift guard. The failure this design exists to prevent is
# the ordinary one: somebody bumps a version in .github/workflows/validate.yml,
# the flake keeps its own copy of the old number, and from that moment the
# shell's `terraform fmt` and the gate's `terraform fmt` are different programs
# that disagree -- which is exactly the state this shell was built to eliminate,
# arrived at by the back door. Two lists kept in sync by hand are one list and
# one lie, so there is only one list here and the workflow owns it.
#
# The cost, stated: this couples flake evaluation to the *text* of files it does
# not own. A reviewer may reformat validate.yml and break the parse. That is
# deliberate and is the better of the two failure modes -- it stops with a named
# error that says which file and which pattern, rather than silently falling
# back to a stale literal. Every extractor below therefore fails loudly on no
# match, on an ambiguous match, and on two files that disagree with each other.
#
# Nothing in here has been evaluated. See docs/nix.md.
# ---------------------------------------------------------------------------
{ lib, root }:

let
  path = relative: root + ("/" + relative);

  readOrThrow =
    relative:
    let
      p = path relative;
    in
    if builtins.pathExists p then
      builtins.readFile p
    else
      throw ''
        nix/versions.nix: ${relative} does not exist.

        The flake derives CI's tool versions from that file rather than keeping a
        second copy of them. If the file moved, update the extractor in
        nix/versions.nix; do not paste the version in here.
      '';

  # Every line of a file that matches `pattern`, as its list of captures.
  # builtins.match anchors at both ends, so a pattern has to describe the whole
  # line -- which is why each one below tolerates leading space, optional
  # quoting and a trailing comment.
  matchesIn = pattern: relative: lib.filter (m: m != null) (
    map (line: builtins.match pattern line) (lib.splitString "\n" (readOrThrow relative))
  );

  # One fact, read from one or more files, which all have to agree. Returns the
  # first capture group -- every pattern below is written so that group is the
  # value and anything after it is tolerated noise (a trailing comment).
  #
  # The two outcomes other than success are both throws, on purpose: a missing
  # match means a file this flake derives from changed shape, and two lines
  # that disagree is a real defect in the repository which this happens to be
  # in a position to notice.
  capture =
    {
      what,
      pattern,
      files,
    }:
    let
      found = lib.concatMap (matchesIn pattern) files;
      distinct = lib.unique (map lib.head found);
      where = lib.concatStringsSep ", " files;
    in
    if found == [ ] then
      throw ''
        nix/versions.nix: could not read ${what} from ${where}.

        The extractor pattern no longer matches. Fix the pattern in
        nix/versions.nix so this flake keeps deriving the version CI uses --
        do not hardcode it here, because a hardcoded copy is the drift this
        file exists to prevent.
      ''
    else if lib.length distinct > 1 then
      throw ''
        nix/versions.nix: ${what} is stated inconsistently in ${where}:
        ${lib.concatStringsSep ", " distinct}

        Two different values for one fact means CI itself is ambiguous about
        which one it runs. Reconcile the repository; this flake deliberately
        will not pick one for you.
      ''
    else
      lib.head distinct;

  # -------------------------------------------------------------------------
  # Terraform. Three statements of the same version, cross-checked.
  #
  # The authority is validate.yml, because the version in the `setup-terraform`
  # input is the binary that actually runs `terraform fmt -check` in the gate.
  # `.terraform-version` and the root's `required_version` are what a human and
  # Terraform itself read, and all three are expected to be the same number;
  # docs/supply-chain-pins.md says so in prose, and this says so in code.
  # -------------------------------------------------------------------------
  terraformFromWorkflow = capture {
    what = "the Terraform version setup-terraform installs";
    files = [ ".github/workflows/validate.yml" ];
    pattern = "[[:space:]]*terraform_version:[[:space:]]*\"?([0-9]+\\.[0-9]+\\.[0-9]+)\"?[[:space:]]*(#.*)?";
  };

  terraformFromDotfile = lib.fileContents (path ".terraform-version");

  # Both roots, not just the main stack: tf/s3_state is a separate root with its
  # own required_version, and CI runs `validate` over both with one binary.
  terraformFromRequiredVersion = capture {
    what = "required_version in the Terraform roots";
    files = [
      "tf/versions.tf"
      "tf/s3_state/versions.tf"
    ];
    pattern = "[[:space:]]*required_version[[:space:]]*=[[:space:]]*\"=[[:space:]]*([0-9]+\\.[0-9]+\\.[0-9]+)\"[[:space:]]*";
  };

  terraform =
    if terraformFromWorkflow == terraformFromDotfile && terraformFromWorkflow == terraformFromRequiredVersion then
      terraformFromWorkflow
    else
      throw ''
        nix/versions.nix: this repository states three different Terraform versions.

          .github/workflows/validate.yml  ${terraformFromWorkflow}   <- what CI runs
          .terraform-version              ${terraformFromDotfile}
          tf/versions.tf                  ${terraformFromRequiredVersion}

        The gate is the workflow's binary, so a mismatch means `terraform fmt`
        locally and `terraform fmt -check` in CI are different programs --
        and that a `required_version` constraint may refuse the binary CI
        installs. Make all three agree.
      '';

  # -------------------------------------------------------------------------
  # Go. The patch version matters: `go-version-file: app/go.mod` makes
  # setup-go install exactly what this line says, and gofmt is a gate.
  # -------------------------------------------------------------------------
  go = capture {
    what = "the Go toolchain version";
    files = [ "app/go.mod" ];
    pattern = "go[[:space:]]+([0-9]+\\.[0-9]+\\.[0-9]+)[[:space:]]*";
  };

  # -------------------------------------------------------------------------
  # golangci-lint, from the action's `version:` input. The action downloads and
  # checksum-verifies that release, so this string is the linter CI runs.
  # -------------------------------------------------------------------------
  golangciLint = capture {
    what = "the golangci-lint version";
    files = [ ".github/workflows/validate.yml" ];
    pattern = "[[:space:]]*version:[[:space:]]*v([0-9]+\\.[0-9]+\\.[0-9]+)[[:space:]]*(#.*)?";
  };

  # -------------------------------------------------------------------------
  # crane. The one tool where this repository already holds everything needed
  # to reproduce CI's binary exactly: the release tag and the sha256 from that
  # release's own checksums.txt, both as environment variables in the composite
  # action that installs it.
  #
  # The hash is read from the action rather than copied here, so if the version
  # is bumped and the hash is not, the hash this flake uses is still the one CI
  # verifies against -- and the mismatch surfaces as a fetch failure rather
  # than as two tools that differ.
  # -------------------------------------------------------------------------
  craneTag = capture {
    what = "the crane release tag";
    files = [ ".github/actions/ecr-session/action.yml" ];
    pattern = "[[:space:]]*CRANE_VERSION:[[:space:]]*(v[0-9]+\\.[0-9]+\\.[0-9]+)[[:space:]]*(#.*)?";
  };

  craneSha256Linux = capture {
    what = "the crane Linux_x86_64 sha256";
    files = [ ".github/actions/ecr-session/action.yml" ];
    pattern = "[[:space:]]*CRANE_SHA256:[[:space:]]*([0-9a-f]{64})[[:space:]]*(#.*)?";
  };

  # -------------------------------------------------------------------------
  # Trivy and cosign are not in this list, and the reason is the interesting
  # part. Both are installed by a pinned third-party action -- trivy-action and
  # cosign-installer -- which chooses the tool version inside its own
  # repository at the pinned commit. The version CI runs is therefore real and
  # fixed, but it is *not stated anywhere in this repository*, so there is
  # nothing here to derive it from and this flake does not pretend otherwise.
  #
  # The pinned commits are read instead, so documentation and the parity check
  # can name exactly what would have to be inspected to close the gap. See
  # docs/nix.md.
  # -------------------------------------------------------------------------
  trivyActionCommit = capture {
    what = "the trivy-action commit pin";
    files = [ ".github/workflows/validate.yml" ];
    pattern = "[[:space:]]*-?[[:space:]]*uses:[[:space:]]*aquasecurity/trivy-action@([0-9a-f]{40})[[:space:]]*(#.*)?";
  };

  cosignInstallerCommit = capture {
    what = "the cosign-installer commit pin";
    files = [ ".github/workflows/deploy.yml" ];
    pattern = "[[:space:]]*-?[[:space:]]*uses:[[:space:]]*sigstore/cosign-installer@([0-9a-f]{40})[[:space:]]*(#.*)?";
  };

in
{
  inherit terraform go golangciLint;

  crane = {
    tag = craneTag;
    version = lib.removePrefix "v" craneTag;
    sha256Linux = craneSha256Linux;
  };

  # Not versions: pins to the actions that decide a version this repository
  # never states. Carried so the gap can be named precisely rather than
  # glossed over.
  unstated = {
    trivy = "aquasecurity/trivy-action@${trivyActionCommit}";
    cosign = "sigstore/cosign-installer@${cosignInstallerCommit}";
  };

  # The runner image is the only pin these have, and it is not a pin: GitHub
  # rebuilds ubuntu-24.04 continuously, so the version of each of these that
  # gates a pull request today is not the version that gated one last month.
  # Listed here because "which tools cannot be matched exactly, and why" is a
  # fact about this repository that belongs in the repository.
  fromRunnerImage = [
    "helm"
    "shellcheck"
    "python3"
    "PyYAML"
    "jq"
    "yq"
    "gh"
    "git"
    "curl"
    "kubectl"
  ];
}
