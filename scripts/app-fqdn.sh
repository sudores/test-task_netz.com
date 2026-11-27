#!/usr/bin/env bash
#
# The hostname one environment serves on, read from the manifest that sets it.
#
# This exists so that the health gate and the rollback do not need a GitHub
# Environment variable for the hostname. Two reasons, and the second is the real
# one:
#
#   * It is not configuration. The overlay already has to carry the hostname,
#     because the Ingress host differs per environment. A copy in GitHub's
#     settings would be a second place to change it, and the copy that is wrong
#     is always the one the probe uses -- so the gate would pass by probing the
#     old environment.
#
#   * Environment-scoped variables are only visible to a job that declares
#     `environment:`, and the rollback job deliberately does not, so that
#     production's approval gate cannot stand between an incident and its fix.
#     Reading the hostname from Git keeps that property.
#
# Usage:
#   app-fqdn.sh <environment>

set -euo pipefail

environment="${1:?environment}"
manifest="gitops/apps/checkout/overlays/${environment}/ingress.yaml"

if [ ! -f "${manifest}" ]; then
  echo "no overlay ingress at ${manifest}" >&2
  exit 1
fi

fqdn="$(yq -r '.spec.rules[0].host' "${manifest}")"

case "${fqdn}" in
  ""|"null")
    echo "no .spec.rules[0].host in ${manifest}" >&2
    exit 1
    ;;
esac

echo "${fqdn}"
