# ---------------------------------------------------------------------------
# The toolchain, and where each tool comes from.
#
# Three mechanisms are in use here, and the choice between them is made per
# tool on one question: *does a version difference change the verdict?*
#
#   publisher's release artifact (fetchurl + unpack)
#       terraform, golangci-lint, crane
#       For these, CI pins an exact version and the tool's output is the gate.
#       `terraform fmt` reflows HCL differently between minor versions, so a
#       1.11.4 shell and a 1.12 gate disagree about a file neither of them has
#       changed -- which is the precise failure this flake exists to remove.
#       Pulling the publisher's own binary makes the version a property of this
#       repository rather than of whichever nixpkgs revision happens to be
#       pinned, so bumping the workflow bumps the shell and nothing else moves.
#       Cost: a hash per tool per platform, and no nixpkgs patching, so what
#       runs is upstream's binary exactly -- which is also what CI runs.
#
#   nixpkgs, with the exact version asserted at evaluation time
#       go
#       Go is different from the three above because the nixpkgs package is not
#       merely a repackaged tarball: it wires GOROOT, the cgo toolchain and
#       cross-compilation into the rest of the shell, and `go test -race` needs
#       that C toolchain. Dropping in an unpacked go.dev tarball would give an
#       exact version and quietly lose the integration. So nixpkgs provides it
#       and the version is checked against app/go.mod at eval -- a mismatch is
#       a hard error naming the fix, never a shell that silently hands you a
#       different gofmt.
#
#   nixpkgs, version not asserted
#       helm, shellcheck, python3+PyYAML, yq-go, jq, gh, git, curl, kubectl,
#       cosign, trivy, and the GNU userland
#       Not laziness: for most of these CI states no version at all. They come
#       from the ubuntu-24.04 runner image, which GitHub rebuilds continuously,
#       so "the version CI runs" is a moving target and no pin can match it.
#       Asserting a version against a target that moves would be theatre. What
#       this flake can do instead is be explicit about which tools are in that
#       category (nix/versions.nix, `fromRunnerImage`) and have the parity
#       check print the versions it provides, so a disagreement is explainable
#       in one command rather than being a mystery. docs/nix.md says so too.
#
# Still not evaluated here, but no longer placeheld: every checksum below is
# the hex sha256 from the publisher's own checksum file, read at the version
# this repository pins. They are not hashes a build printed -- a hash from a
# build proves only what was downloaded, while these say what the publisher
# says the artifact is. Crane's Linux checksum is the strongest of them,
# because CI re-verifies that exact value on every run; it was cross-checked
# against the release's checksums.txt and matched.
#
# What a first evaluation can still fail on is layout, not identity: the
# sourceRoot and installPhase assumptions about each archive. Those fail loudly
# at unpack or install and cannot install the wrong thing quietly.
# ---------------------------------------------------------------------------
{
  pkgs,
  lib,
  versions,
}:

let
  system = pkgs.stdenv.hostPlatform.system;

  # Release artifacts are named per platform by each publisher, in three
  # different spellings. Keyed by nix system so an unsupported platform fails
  # with a sentence rather than with a 404 at build time.
  #
  # Only the two platforms this repository already commits to are here:
  # docs/supply-chain-pins.md generates the provider lock file for
  # linux_amd64 and darwin_arm64, so those are the platforms the design says
  # matter. Adding a third means adding its artifact hashes, and a hash has to
  # be verified rather than guessed -- which is why none are invented here.
  forThisSystem =
    what: table:
    table.${system} or (throw ''
      ${what} has no release artifact mapping for ${system}.

      This flake supports x86_64-linux and aarch64-darwin, which are the two
      platforms the Terraform provider lock file targets
      (docs/supply-chain-pins.md). Adding another means adding its artifact
      name and its hash, and the hash must come from a real download -- do not
      guess one.
    '');

  # -------------------------------------------------------------------------
  # Terraform, from releases.hashicorp.com.
  #
  # The licence is the reason this is not simply `pkgs.terraform`. Terraform
  # moved to the BUSL at 1.6, so nixpkgs marks it unfree; a consumer of this
  # flake would need allowUnfree set in their own configuration, which a flake
  # cannot do on their behalf and should not try to. Fetching the publisher's
  # own binary and declaring `meta.license = bsl11` keeps the licence visible,
  # and flake.nix allows exactly this one unfree package by name rather than
  # opening the gate for everything.
  #
  # Being BUSL also means there is a real question to answer at adoption time:
  # the BUSL forbids offering the software as a competing service, which
  # internal platform use does not do, but it is a licence a legal review
  # should see rather than discover. OpenTofu is the alternative and it is not
  # a drop-in for this purpose, because CI runs Terraform -- a shell that gave
  # a developer `tofu fmt` while the gate ran `terraform fmt` would reintroduce
  # the disagreement this flake exists to remove.
  # -------------------------------------------------------------------------
  # Platform *and* checksum, from one lookup. They were two before, with a
  # single `hash` literal shared by both platforms -- which cannot be right for
  # more than one of them, because the URL below varies by platform. The pair
  # is kept together so the next person to add a platform cannot add the URL
  # and forget the checksum.
  #
  # Values are the hex sha256 from HashiCorp's own
  # terraform_1.11.4_SHA256SUMS, written in hex rather than converted to SRI
  # for exactly one reason: in this form a reviewer can grep the published
  # checksum file for the string in front of them. Nix accepts either.
  terraformArtifact = forThisSystem "terraform" {
    x86_64-linux = {
      platform = "linux_amd64";
      sha256 = "1ce994251c00281d6845f0f268637ba50c0005657eb3cf096b92f753b42ef4dc";
    };
    aarch64-darwin = {
      platform = "darwin_arm64";
      sha256 = "867e0808fa971217043e25b7a792b10720c79b1546f8a68479b74f138be73e18";
    };
  };

  terraform = pkgs.stdenvNoCC.mkDerivation {
    pname = "terraform";
    version = versions.terraform;

    src = pkgs.fetchurl {
      url = "https://releases.hashicorp.com/terraform/${versions.terraform}/terraform_${versions.terraform}_${terraformArtifact.platform}.zip";
      inherit (terraformArtifact) sha256;
    };

    nativeBuildInputs = [ pkgs.unzip ];

    # The zip is flat -- one `terraform` binary, no top-level directory.
    sourceRoot = ".";

    dontConfigure = true;
    dontBuild = true;

    # A prebuilt, release-signed binary. Stripping it would rewrite the bytes
    # the publisher shipped, which on darwin also invalidates the signature.
    dontStrip = true;

    # No autoPatchelfHook: HashiCorp's Linux builds are statically linked pure
    # Go, so there is no interpreter to rewrite. That is an assumption, not
    # something verified here -- if a future release links against libc, the
    # symptom is `terraform: no such file or directory` on a binary that
    # plainly exists, and the fix is to add autoPatchelfHook to this
    # derivation.
    installPhase = ''
      runHook preInstall
      install -D -m 0755 terraform "$out/bin/terraform"
      runHook postInstall
    '';

    meta = {
      description = "Terraform ${versions.terraform}, the build this repository's CI gate runs";
      homepage = "https://www.terraform.io";
      license = lib.licenses.bsl11;
      mainProgram = "terraform";
      platforms = [
        "x86_64-linux"
        "aarch64-darwin"
      ];
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    };
  };

  # -------------------------------------------------------------------------
  # golangci-lint, from its GitHub release.
  #
  # Exact-match is load-bearing twice over: a linter release adds checks, and
  # app/.golangci.yml is `version: "2"` schema, which a v1 binary cannot read
  # at all. A shell that linted with a different release would either pass code
  # the gate rejects or refuse to start.
  # -------------------------------------------------------------------------
  # Platform and checksum together, for the reason given above terraform.
  # Values are the hex sha256 from that release's own
  # golangci-lint-2.15.0-checksums.txt.
  golangciArtifact = forThisSystem "golangci-lint" {
    x86_64-linux = {
      platform = "linux-amd64";
      sha256 = "9b7fe6a6bf6334b98decf8d86b11415ea7889afdabdd1959fdce23af2a9ebcea";
    };
    aarch64-darwin = {
      platform = "darwin-arm64";
      sha256 = "d1e409481a8ca846c4bc97e781eb5cb1bd5c23353a0b3977a1cbda1b1b6447d5";
    };
  };

  golangciLint = pkgs.stdenvNoCC.mkDerivation rec {
    pname = "golangci-lint";
    version = versions.golangciLint;

    src = pkgs.fetchurl {
      url = "https://github.com/golangci/golangci-lint/releases/download/v${version}/golangci-lint-${version}-${golangciArtifact.platform}.tar.gz";
      inherit (golangciArtifact) sha256;
    };

    # The archive is expected to hold a single `golangci-lint-<version>-<plat>`
    # directory containing the binary, which is how this project has shipped
    # its releases. Unverified here. If the layout differs the unpack or the
    # install fails loudly -- it cannot install the wrong thing silently, which
    # is the property that matters when the claim cannot be checked.
    dontConfigure = true;
    dontBuild = true;
    dontStrip = true;

    installPhase = ''
      runHook preInstall
      install -D -m 0755 golangci-lint "$out/bin/golangci-lint"
      runHook postInstall
    '';

    meta = {
      description = "golangci-lint ${version}, the release golangci-lint-action installs in CI";
      homepage = "https://golangci-lint.run";
      license = lib.licenses.gpl3Only;
      mainProgram = "golangci-lint";
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    };
  };

  # -------------------------------------------------------------------------
  # crane, from the go-containerregistry release -- the one tool in here whose
  # artifact this repository has already verified.
  #
  # .github/actions/ecr-session/action.yml downloads this exact tarball and
  # checks it against a sha256 taken from the release's own checksums.txt. That
  # hash is read out of the action (nix/versions.nix), so on Linux this
  # derivation and CI fetch the same bytes and prove it the same way. It is the
  # only `verified` row in the version table in docs/nix.md, and it is only
  # verified on Linux: CI runs on linux/amd64 only, so the darwin hash has no
  # source in this repository and is a placeholder.
  #
  # Why crane is in a developer shell at all, given it needs registry
  # credentials for ECR: `crane digest`, `crane manifest` and `crane config`
  # against a public registry need none, and the question they answer -- "which
  # digest does this tag point at" -- is the first question in every promotion
  # or rollback incident. The pipeline's own crane use is not reproducible from
  # a laptop and is not meant to be.
  # -------------------------------------------------------------------------
  craneAsset = forThisSystem "crane" {
    x86_64-linux = {
      file = "go-containerregistry_Linux_x86_64.tar.gz";
      # Real, and already trusted by CI: published in that release's
      # checksums.txt and checked on every pipeline run.
      hashAttrs = {
        sha256 = versions.crane.sha256Linux;
      };
    };
    aarch64-darwin = {
      file = "go-containerregistry_Darwin_arm64.tar.gz";
      # From that release's published checksums.txt, not from a build. CI never
      # downloads this artifact -- it is linux/amd64 only -- so unlike the
      # Linux checksum above, nothing in the pipeline re-verifies this one on
      # every run. The Linux value in versions.nix was confirmed against the
      # same file and matched, which is the evidence that the file and the
      # repository agree.
      hashAttrs = {
        sha256 = "2231fc8df8806d20d680ff1225db44e095a55dd6ac1ae8eced4faf4b278b78fb";
      };
    };
  };

  crane = pkgs.stdenvNoCC.mkDerivation {
    pname = "crane";
    version = versions.crane.version;

    src = pkgs.fetchurl (
      {
        url = "https://github.com/google/go-containerregistry/releases/download/${versions.crane.tag}/${craneAsset.file}";
      }
      // craneAsset.hashAttrs
    );

    # Flat archive: crane, gcrane, krane and the licence at the top level.
    sourceRoot = ".";

    dontConfigure = true;
    dontBuild = true;
    dontStrip = true;

    # Only crane, because only crane is what CI installs. gcrane and krane are
    # in the same tarball and are not in the pipeline, so they are not in the
    # shell either -- a tool in the shell that CI does not have is another way
    # for local and CI to disagree.
    installPhase = ''
      runHook preInstall
      install -D -m 0755 crane "$out/bin/crane"
      runHook postInstall
    '';

    meta = {
      description = "crane ${versions.crane.version}, the binary .github/actions/ecr-session installs";
      homepage = "https://github.com/google/go-containerregistry";
      license = lib.licenses.asl20;
      mainProgram = "crane";
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    };
  };

  # -------------------------------------------------------------------------
  # Go, from nixpkgs, with the patch version asserted.
  #
  # `go-version-file: app/go.mod` makes setup-go install exactly the patch
  # version that file names, and three gates read its output: gofmt -l, go vet
  # and go test -race. So the assertion is hard. A shell that hands a developer
  # a different patch release of gofmt is the original failure mode wearing a
  # hat, and the honest way to handle "nixpkgs at one revision may not carry
  # this exact patch" is to stop at eval and say so -- not to hand over a
  # near-enough toolchain.
  #
  # The remedy is one of: move the nixpkgs revision in flake.nix to one that
  # carries this patch, or (if that revision does not exist) switch this tool
  # to the fetchurl mechanism the three above use, accepting the loss of the
  # nixpkgs wrapper. Both are a line or two; neither is guessing.
  # -------------------------------------------------------------------------
  goAttrName = "go_" + lib.replaceStrings [ "." ] [ "_" ] (lib.versions.majorMinor versions.go);

  goFromNixpkgs =
    pkgs.${goAttrName} or (throw ''
      nixpkgs does not provide `${goAttrName}`, and app/go.mod asks for Go ${versions.go}.

      Either the pinned nixpkgs revision predates that Go minor release, or it
      has already dropped it. Move the nixpkgs revision in flake.nix.
    '');

  go =
    if goFromNixpkgs.version == versions.go then
      goFromNixpkgs
    else
      throw ''
        Go version mismatch: app/go.mod pins ${versions.go}, the pinned nixpkgs
        provides ${goFromNixpkgs.version}.

        CI installs the patch version app/go.mod names, and gofmt, go vet and
        `go test -race` are all gates. A shell with a different patch release
        can produce a diff CI rejects, which is exactly what this flake exists
        to prevent, so it refuses to open rather than hand over a near miss.

        Fix by moving the nixpkgs revision in flake.nix to one carrying Go
        ${versions.go}, or by switching Go to the release-artifact mechanism
        used for terraform in nix/toolchain.nix.
      '';

  # PyYAML is not optional and not standard library. scripts/check-yaml.py's
  # docstring says "standard library only", and that is very nearly true -- it
  # imports `yaml`, which is PyYAML and ships preinstalled on GitHub's runner
  # image, which is why the gate passes there. A bare python3 here would make
  # `python3 scripts/check-yaml.py` exit with the script's own "PyYAML is
  # required" message locally while the same check passes in CI.
  python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);

in
{
  inherit
    terraform
    golangciLint
    crane
    go
    python
    ;

  # Everything from nixpkgs whose exact version is not load-bearing, each with
  # the CI step that needs it. The ones CI does not pin at all are marked,
  # because "this version is not CI's version and cannot be" is a fact a reader
  # of this file should not have to work out.
  unpinned = {
    # validate.yml `helm`: `helm lint charts/platform` and `helm template`.
    # Version from the runner image. Chart.yaml is apiVersion v2, so any
    # Helm 3 renders it; the risk is a render difference, not a refusal.
    helm = pkgs.kubernetes-helm;

    # Not a CI gate. `kubectl kustomize` over both overlays is one of the three
    # local renderers this repository discloses in README's register -- and the
    # one that found a real defect (the Rollout's ConfigMap reference). It is
    # here so that disclosure is reproducible by a reviewer. Stated as
    # non-gating so nobody reads its presence as a claim that CI runs it.
    kubectl = pkgs.kubectl;

    # validate.yml: `shellcheck --severity=style scripts/*.sh`. A gate whose
    # version CI does not pin -- a newer shellcheck can add a style finding
    # that fails a pull request nobody changed. Nothing in this flake can fix
    # that; the fix is in the workflow, and it is in the report.
    shellcheck = pkgs.shellcheck;

    # mikefarah's Go yq -- `yq-go`, emphatically not `yq`.
    #
    # nixpkgs' `yq` is python-yq, a jq wrapper that takes a different
    # expression language. scripts/lib.sh checks for this by name because the
    # repository has already been bitten: `strenv()` and `del()` go to
    # python-yq's jq, which fails per expression, and in a pipeline that is a
    # deploy that writes nothing and then reports success. Putting `yq` in this
    # list would reintroduce that bug into the one place it is hardest to
    # notice -- a shell that looks correct.
    yq-go = pkgs.yq-go;

    # jq: build-image reads the OCI index with it, the health gate parses
    # /version with it, confirm writes known-good.json with it.
    jq = pkgs.jq;

    # gh: every script that writes to the repository goes through the Contents
    # API, because an API commit is signed with GitHub's web-flow key.
    gh = pkgs.gh;

    # git: rollback.yml walks every revision of known-good.json to build the
    # allow-list of digests it may roll back to.
    git = pkgs.git;

    # curl: scripts/healthgate.sh probes the public hostname. Needs no
    # credentials, which is the point of that gate's design.
    curl = pkgs.curl;

    # cosign, for `cosign verify` -- verifying a published signature needs no
    # key and no cloud session, so it is the one half of deploy.yml's signing
    # step that is reproducible from a laptop. CI's version is chosen by
    # sigstore/cosign-installer at its pinned commit and is not stated anywhere
    # in this repository, so there is nothing here to match it against.
    cosign = pkgs.cosign;

    # trivy. A gate: HIGH or CRITICAL fails the build, and the finding set
    # genuinely changes between releases and between vulnerability database
    # snapshots. The version CI runs is chosen inside aquasecurity/trivy-action
    # at its pinned commit and is not written down here, so this one cannot be
    # matched from this repository's contents at all. It is in the
    # shell because running it locally with .trivy.yaml is still worth more
    # than not running it, and the divergence is recorded in docs/nix.md and in
    # README's register rather than papered over.
    trivy = pkgs.trivy;

    # GNU userland, and this is not padding. The scripts are written for the
    # runner image's GNU tools and use `base64 -w0`, `sha256sum`, `date -u +%s`
    # and `seq`. On macOS, base64 has no -w, sha256sum does not exist, and the
    # scripts fail in ways that look like bugs in the scripts. Putting GNU
    # coreutils, grep and sed in the shell is what makes a developer on
    # aarch64-darwin run the same code CI runs.
    coreutils = pkgs.coreutils;
    gnugrep = pkgs.gnugrep;
    gnused = pkgs.gnused;
  };
}
