#!/usr/bin/env bash
#
# The health gate: does this digest actually serve traffic?
#
# It asks from outside, over the real hostname, through Cloudflare and the
# ingress -- the same path a merchant's browser takes. That is a deliberate
# choice with a cost and a benefit.
#
#   Benefit: the pipeline needs no cluster credentials and no ArgoCD API token.
#   Nothing in CI can talk to Kubernetes, so nothing in CI can be used to talk
#   to Kubernetes. It also tests the whole path, including the two components an
#   in-cluster check would skip (the edge and the load balancer), which is where
#   a surprising share of "it works in the cluster" incidents live.
#
#   Cost: it is a smoke-level signal, not a statistical one. It cannot see
#   per-pod metrics and it cannot distinguish the canary's errors from the
#   stable version's. That job belongs to the Argo Rollouts AnalysisTemplate,
#   which queries the metrics backend in-cluster and aborts the canary on its
#   own -- before this script would notice. This gate is the second opinion that
#   decides whether promotion continues, not the thing protecting the canary.
#
# Three phases, each failing for a different reason:
#
#   1. the new digest never appears      -> ArgoCD did not sync, or the pods
#                                           never became ready
#   2. errors exceed the budget          -> it is serving, and serving badly
#   3. the new digest is gone at the end -> Rollouts aborted the canary and
#                                           rolled back underneath us, which
#                                           must not read as a pass
#
# Phase 3 is the one that is easy to leave out and the one that matters most: a
# gate that only checks "did the new version appear" passes an aborted canary,
# and then promotes to production a digest that staging already rejected.
#
# Usage:
#   healthgate.sh <fqdn> <expected-digest> [window-seconds] [max-error-percent]

set -euo pipefail

fqdn="${1:?fqdn, e.g. api.staging.zenith-ai.example}"
expected="${2:?expected image digest, sha256:...}"
window="${3:-300}"
max_error_percent="${4:-2}"

appear_timeout="${APPEAR_TIMEOUT:-180}"
probe_interval="${PROBE_INTERVAL:-2}"
final_sample="${FINAL_SAMPLE:-20}"
final_required_percent="${FINAL_REQUIRED_PERCENT:-90}"

# Cache-busting is not paranoia: the edge is configured to cache aggressively,
# and a cached 200 is a gate that cannot fail. Every request below carries a
# unique query string and asks the edge not to serve from cache.
probe() {
  local path="$1"
  curl --silent --show-error --fail-with-body \
       --max-time 5 \
       --header 'Cache-Control: no-cache' \
       --header 'Pragma: no-cache' \
       "https://${fqdn}${path}?gate=${RANDOM}${RANDOM}"
}

reported_digest() {
  probe /version 2>/dev/null | jq -r '.digest // ""' 2>/dev/null || true
}

echo "::group::phase 1 -- waiting for ${expected} to appear at https://${fqdn}/version"
deadline=$(( $(date +%s) + appear_timeout ))
seen=false
while [ "$(date +%s)" -lt "${deadline}" ]; do
  if [ "$(reported_digest)" = "${expected}" ]; then
    seen=true
    break
  fi
  sleep "${probe_interval}"
done
echo "::endgroup::"

if [ "${seen}" != true ]; then
  echo "::error::${expected} never answered at https://${fqdn}/version within ${appear_timeout}s."
  echo "Either ArgoCD has not synced the overlay commit, or the new pods are not becoming ready."
  exit 1
fi
echo "phase 1 ok: ${expected} is serving"

echo "::group::phase 2 -- ${window}s error-budget window, budget ${max_error_percent}%"
total=0
failed=0
deadline=$(( $(date +%s) + window ))
while [ "$(date +%s)" -lt "${deadline}" ]; do
  total=$(( total + 1 ))
  if ! probe /healthz > /dev/null 2>&1; then
    failed=$(( failed + 1 ))
    echo "probe ${total}: FAILED"
  fi
  sleep "${probe_interval}"
done
echo "::endgroup::"

if [ "${total}" -eq 0 ]; then
  echo "::error::no probes were sent; window=${window}s interval=${probe_interval}s"
  exit 1
fi

# Integer arithmetic throughout, because the only shell tool guaranteed to be
# present for floating point is awk, and a gate should not depend on more than
# it has to.
#
# The comparison is cross-multiplied rather than done on the percentage, and
# that is the whole point of this block. `failed * 100 / total` floors, so the
# gate used to be more permissive than the number it printed: at staging's ~150
# probes, 4 failures floored to 2 and passed, which is 2.7% getting through a
# 2% budget, and 5 failures floored to 3 to fail -- so the real threshold was
# 3.3% there and about 3% in production. A gate whose effective limit depends
# on the sample size is not the limit anybody agreed to, and this one shares
# its number with an alert and an AnalysisTemplate by design.
#
# The percentage is still computed, for the log line only.
error_percent=$(( failed * 100 / total ))
echo "phase 2: ${failed}/${total} probes failed (~${error_percent}%)"

if [ $(( failed * 100 )) -gt $(( total * max_error_percent )) ]; then
  echo "::error::error rate ${failed}/${total} exceeds the ${max_error_percent}% budget over ${window}s"
  exit 1
fi

echo "::group::phase 3 -- confirming the rollout completed, not aborted"
matching=0
for _ in $(seq 1 "${final_sample}"); do
  if [ "$(reported_digest)" = "${expected}" ]; then
    matching=$(( matching + 1 ))
  fi
  sleep 1
done
echo "::endgroup::"

matching_percent=$(( matching * 100 / final_sample ))
echo "phase 3: ${matching}/${final_sample} responses report ${expected} (${matching_percent}%)"

if [ "${matching_percent}" -lt "${final_required_percent}" ]; then
  echo "::error::only ${matching_percent}% of traffic is served by ${expected}; expected at least ${final_required_percent}%."
  echo "The canary was most likely aborted by its AnalysisTemplate, or the rollout is still progressing --"
  echo "either way this digest has not been promoted by the cluster, so it must not be promoted by the pipeline."
  exit 1
fi

echo "health gate passed for ${expected} at https://${fqdn}"
