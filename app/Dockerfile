# syntax=docker/dockerfile:1.20@sha256:26147acbda4f14c5add9946e2fd2ed543fc402884fd75146bd342a7f6271dc1d
# ---------------------------------------------------------------------------
# Checkout service image.
#
# Three things are pinned by digest here: the Dockerfile frontend above, the
# builder, and the runtime base. The tags are kept alongside the digests only so
# a human can see what they are -- it is the digest that selects the bytes. A
# tag, however precise it looks, is a mutable pointer the publisher can move,
# and signing an image built from bytes that can change underneath the build
# would be signing nothing.
#
# The Dockerfile lives next to the code it builds, and the build context is this
# directory -- see the second root cause in docs/part3-pipeline-debug.md, where
# the pipeline ran `docker build .` from the repository root and there was no
# Dockerfile to read.
# ---------------------------------------------------------------------------

FROM golang:1.26-alpine@sha256:ecb67f987aa1a57794c91d19ade7ae0209f2f0f5496aaef9e6ae85ddf92d02ab AS build

WORKDIR /src

# Everything in one COPY, because there is nothing to cache separately: the
# dependency graph is empty (see main.go), so there is no `go mod download`
# layer to keep warm. The usual go.mod-first trick would be theatre here.
#
# The consequence worth stating is that this build needs no network access at
# all. Nothing is resolved, nothing is fetched, and the build cannot be affected
# by what a module proxy served today.
COPY go.mod ./
COPY *.go ./

ARG TARGETOS
ARG TARGETARCH
ARG BUILD_REVISION=""

# CGO off and a static link, because the runtime stage has no libc.
#
# -trimpath and an emptied -buildid are what make the *binary* a function of the
# source alone: without them it embeds the build directory and a build id, so
# two builds of one commit differ for reasons that have nothing to do with the
# code. The image digest is a weaker claim -- layer timestamps still come from
# the build unless the exporter is asked to rewrite them -- which is why the
# pipeline asserts that the digest it pushed is the digest it built rather than
# assuming two builds would agree.
ENV CGO_ENABLED=0
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build \
      -trimpath \
      -ldflags="-s -w -buildid= -X main.buildRevision=${BUILD_REVISION}" \
      -o /out/checkout .

# ---------------------------------------------------------------------------
# Runtime: distroless static, nonroot variant.
#
# No shell, no package manager, no libc, and uid 65532. The reasons, in order of
# how much they matter:
#
#   - There is nothing for an attacker with code execution to pivot into. No
#     sh, no curl, no apk.
#   - The Gatekeeper constraint that requires runAsNonRoot is satisfied by the
#     image itself, not only by a manifest that someone could edit.
#   - Its package inventory is a handful of Debian files (base-files, netbase,
#     tzdata, ca-certificates) rather than a distribution, so a HIGH/CRITICAL
#     Trivy finding on this image is overwhelmingly likely to be about this
#     service's own code -- which is the point of putting the scan in the
#     blocking path.
# ---------------------------------------------------------------------------

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

COPY --from=build /out/checkout /usr/local/bin/checkout

# Documentation only -- the Service and the Rollout decide the real ports. Two
# of them: 8080 is what the Ingress exposes, 9090 is the scrape target, and the
# split is the reason /metrics is not reachable from the internet (main.go).
EXPOSE 8080
EXPOSE 9090

# Already this base image's default. Stated anyway, so that a reader does not
# have to know that, and so that a future base image change cannot quietly make
# this container root.
USER 65532:65532

# Exec form, so PID 1 is the service itself and the SIGTERM Kubernetes sends on
# a rollout arrives at the process that implements the drain in main.go. The
# shell form would put a shell at PID 1 between the two -- and there is no shell
# in this image, so it would not start at all. The base image makes the right
# answer the only one available.
ENTRYPOINT ["/usr/local/bin/checkout"]
