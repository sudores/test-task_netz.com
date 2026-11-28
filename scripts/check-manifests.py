#!/usr/bin/env python3
"""Assert the things a Kubernetes misconfiguration scanner cannot see.

This exists because of a gap that looked like coverage. `validate.yml` ran
`trivy config` over `helm template charts/platform`, and that render contains
one AppProject, twelve Applications, an ApplicationSet and a ServiceAccount --
ArgoCD custom resources, for which Trivy has no policies at all. So an
AppProject with `clusterResourceWhitelist: {group: "*", kind: "*"}` -- a
project allowed to create any cluster-scoped object in the cluster, including
ClusterRoleBindings -- passed every gate in the pipeline, because nothing in
the pipeline had an opinion about it. The scan was green over a file nobody
was scanning.

Two kinds of check live here, and the division is the point:

  ArgoCD trust boundaries   Nobody's scanner knows what an AppProject means.
                            `sourceRepos`, `clusterResourceWhitelist`,
                            `namespaceResourceBlacklist` and the project's
                            roles *are* the authorisation model for everything
                            GitOps deploys, and `*` in any of them is the
                            whole model switched off.

  workload hardening        Trivy's Kubernetes checks key on `kind`, so they
                            cover a Deployment and skip an Argo `Rollout` --
                            which is the only workload this platform runs. The
                            pod-template checks below are the same assertions
                            Gatekeeper makes at admission and Pod Security
                            Admission makes per namespace, moved to where they
                            fail on a pull request instead of during a deploy.

The parameters are not re-typed here. The image patterns and the required
labels are read out of `policy/constraints/`, so this check and the admission
controller cannot drift apart: widening the allowed registries in one place
widens them in both, visibly, in one diff. Anything this script hard-codes
instead is noted where it is hard-coded, with why.

What this is not: a replacement for admission control. It reads rendered
manifests in CI, so it is a gate on the pull request, not on the cluster. The
cluster still has to refuse what reaches it by other means, because CI is not
in the admission path.

Usage:
  check-manifests.py <rendered.yaml> [...]      files, each possibly multi-doc

Exits non-zero on the first set of findings, printing every one of them -- a
check that stops at the first problem makes somebody run it five times.
"""

from __future__ import annotations

import fnmatch
import os
import pathlib
import re
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("PyYAML is required: pip install --require-hashes -r scripts/requirements.txt")

REPO = pathlib.Path(__file__).resolve().parent.parent

# Kinds that carry a pod template, and where the template's spec lives. A
# Rollout is in here and that is the reason this file exists; the rest are
# present so that a future workload of an ordinary kind is covered too, rather
# than silently skipped because nobody updated the list.
POD_SPEC_PATHS = {
    "Pod": ("spec",),
    "Deployment": ("spec", "template", "spec"),
    "StatefulSet": ("spec", "template", "spec"),
    "DaemonSet": ("spec", "template", "spec"),
    "ReplicaSet": ("spec", "template", "spec"),
    "Job": ("spec", "template", "spec"),
    "Rollout": ("spec", "template", "spec"),
    "CronJob": ("spec", "jobTemplate", "spec", "template", "spec"),
}

# ArgoCD's built-in `default` project permits every source, every destination
# and every cluster-scoped resource. An Application that names it has opted out
# of the trust boundary this chart spends its whole AppProject building.
FORBIDDEN_PROJECT = "default"

# An exact chart version. A range or a floating value means the cluster's
# contents can change without a commit, which is the property GitOps exists to
# have.
EXACT_VERSION = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")


def dig(obj, path):
    """Walk a path of mapping keys, returning None at the first missing one."""
    for key in path:
        if not isinstance(obj, dict):
            return None
        obj = obj.get(key)
    return obj


def load(path: pathlib.Path):
    for index, doc in enumerate(yaml.safe_load_all(path.read_text())):
        if isinstance(doc, dict) and doc.get("kind"):
            yield index, doc


def policy_parameters():
    """Read the admission parameters this check shares with Gatekeeper.

    Fails rather than falling back to a default. A missing constraint file
    means the cluster's rules and this gate have diverged, and guessing which
    one is right is how a gate ends up enforcing something nobody chose.
    """
    patterns: list[str] = []
    labels: list[str] = []

    for path in sorted((REPO / "policy" / "constraints").glob("*.yaml")):
        for _, doc in load(path):
            parameters = dig(doc, ("spec", "parameters")) or {}
            if doc["kind"] == "K8sAllowedRepositories":
                patterns.extend(parameters.get("patterns", []))
            if doc["kind"] == "K8sRequiredLabels":
                labels.extend(parameters.get("labels", []))

    if not patterns:
        sys.exit("no K8sAllowedRepositories patterns found in policy/constraints/")
    if not labels:
        sys.exit("no K8sRequiredLabels labels found in policy/constraints/")

    return [re.compile(p) for p in patterns], labels


def check_appproject(doc, report):
    spec = doc.get("spec") or {}
    name = dig(doc, ("metadata", "name"))

    for entry in spec.get("clusterResourceWhitelist") or []:
        if entry.get("group") == "*" and entry.get("kind") == "*":
            report(
                f"AppProject/{name}: clusterResourceWhitelist allows every cluster-scoped "
                "resource (group: '*', kind: '*'). An Application in this project can then "
                "create a ClusterRoleBinding, which is cluster-admin by another name. List "
                "the cluster-scoped kinds the platform actually installs -- CRDs, "
                "ClusterRole, ClusterRoleBinding for the controllers that need them, "
                "ValidatingWebhookConfiguration, Namespace -- and nothing else."
            )

    if "*" in (spec.get("sourceRepos") or []):
        report(
            f"AppProject/{name}: sourceRepos contains '*'. A project that accepts any "
            "repository accepts any author."
        )

    for destination in spec.get("destinations") or []:
        if destination.get("server") == "*":
            report(
                f"AppProject/{name}: a destination with server '*' lets this project deploy "
                "into any registered cluster, not only this one."
            )

    # Cluster RBAC. This check asserted the wrong thing in its first version,
    # in the exact way the defect it was written for did: it required
    # ClusterRole and ClusterRoleBinding to appear in
    # `namespaceResourceBlacklist`. Those kinds are cluster-scoped, and ArgoCD
    # resolves a cluster-scoped kind against the *cluster* lists -- so an entry
    # in the namespace blacklist is never consulted for them. Demanding it was
    # demanding a control that does nothing, which is worse than demanding
    # nothing, because it reads in review as though the hole were closed.
    #
    # The real question is which project may create them at all. A project with
    # no cluster-resource whitelist cannot, whatever any blacklist says; that is
    # what is checked above. A project that must create them -- the add-ons do,
    # because a controller with no ClusterRole cannot watch what it exists for
    # -- cannot be protected by a list here at all, and is protected by the
    # Gatekeeper constraint on roleRefs instead.
    namespace_blacklist = {
        (entry.get("group", ""), entry.get("kind"))
        for entry in spec.get("namespaceResourceBlacklist") or []
    }
    cluster_whitelist = {
        (entry.get("group", ""), entry.get("kind"))
        for entry in spec.get("clusterResourceWhitelist") or []
    }
    cluster_rbac = {
        ("rbac.authorization.k8s.io", "ClusterRole"),
        ("rbac.authorization.k8s.io", "ClusterRoleBinding"),
    }
    for group, kind in sorted(cluster_rbac & namespace_blacklist):
        report(
            f"AppProject/{name}: {kind} is listed in namespaceResourceBlacklist, where it has "
            "no effect -- it is a cluster-scoped kind, so ArgoCD consults the cluster lists. "
            "Remove it and rely on clusterResourceWhitelist, or blacklist it there."
        )

    # Secret, and only where a committed Secret would actually be aimed. A
    # project that installs upstream charts cannot blacklist it: those charts
    # ship Secrets of their own (a generated admin password, a webhook
    # certificate placeholder), so the blacklist would not tighten the project,
    # it would fail the install at its first sync. The control belongs on the
    # projects that deploy this repository's own manifests, where credentials
    # are supposed to arrive through External Secrets.
    #
    # "Owns no upstream charts" is read from the project's own cluster
    # whitelist rather than from its name: a project that cannot create CRDs is
    # not installing an operator.
    #
    # And a project can refuse Secret two ways round. ArgoCD supports either an
    # allow-list or a deny-list per scope, and an allow-list that simply omits
    # Secret refuses it *more* strongly than a blacklist does -- it also refuses
    # every kind nobody thought to name. Checking only the blacklist would have
    # reported a project using the stricter model as the one with the hole,
    # which is how a gate teaches people to weaken a configuration to make it
    # green.
    namespace_whitelist = {
        (entry.get("group", ""), entry.get("kind"))
        for entry in spec.get("namespaceResourceWhitelist") or []
    }
    installs_upstream_charts = ("apiextensions.k8s.io", "CustomResourceDefinition") in cluster_whitelist

    if namespace_whitelist:
        if ("", "Secret") in namespace_whitelist:
            report(
                f"AppProject/{name}: namespaceResourceWhitelist permits Secret, so a manifest "
                "in Git could mint its own credentials instead of taking them from External "
                "Secrets. Remove it from the whitelist."
            )
    elif not installs_upstream_charts and ("", "Secret") not in namespace_blacklist:
        report(
            f"AppProject/{name}: this project has no namespaceResourceWhitelist and its "
            "blacklist does not refuse Secret, and it installs no upstream charts that would "
            "need to ship one. A manifest in Git could then mint its own credentials instead "
            "of taking them from External Secrets."
        )

    if not spec.get("signatureKeys"):
        report(
            f"AppProject/{name}: no signatureKeys, so ArgoCD will sync any revision that "
            "reaches the branch and the only signature check left is the pipeline's own, "
            "before the merge. Note what this is not: the key this would hold is GitHub's "
            "web-flow key, so it proves a commit took GitHub's API path, not who wrote it "
            "-- one trust root observed twice. What it does buy is that a commit pushed "
            "over Git with a stolen deploy key cannot be synced. Expected to fail until "
            "tf/modules/gitops's var.gpg_public_keys has the key; see README's deliberately "
            "red gates."
        )

    for role in spec.get("roles") or []:
        for policy in role.get("policies") or []:
            fields = [field.strip() for field in policy.split(",")]
            # p, <subject>, <resource>, <action>, <object>, <effect>
            if len(fields) < 6:
                continue
            _, _, resource, action, obj, effect = fields[:6]
            if effect != "allow":
                continue
            if action == "*" or obj in ("*", "*/*"):
                report(
                    f"AppProject/{name}: role '{role.get('name')}' grants "
                    f"'{action}' on '{obj}' for {resource}. A project role with a wildcard "
                    "verb or scope is an admin role with a modest name."
                )


def check_application(doc, report):
    kind = doc["kind"]
    name = dig(doc, ("metadata", "name"))

    # An ApplicationSet describes Applications; the fields are in its template.
    spec = dig(doc, ("spec", "template", "spec")) if kind == "ApplicationSet" else doc.get("spec")
    spec = spec or {}

    project = spec.get("project")
    if project == FORBIDDEN_PROJECT:
        report(
            f"{kind}/{name}: project is '{FORBIDDEN_PROJECT}'. ArgoCD's default project "
            "permits every source, destination and cluster-scoped resource, so naming it "
            "opts out of the AppProject entirely."
        )
    elif not project:
        report(f"{kind}/{name}: no project, which ArgoCD resolves to '{FORBIDDEN_PROJECT}'.")

    sources = spec.get("sources") or ([spec["source"]] if spec.get("source") else [])
    for source in sources:
        revision = source.get("targetRevision")
        chart = source.get("chart")

        if chart:
            # On a chart source, targetRevision *is* the chart version.
            if not revision or not EXACT_VERSION.match(str(revision)):
                report(
                    f"{kind}/{name}: chart '{chart}' is pinned to '{revision}', which is not "
                    "an exact x.y.z version. A range means the cluster's contents change "
                    "without a commit."
                )
        elif revision in ("HEAD", "", None):
            report(
                f"{kind}/{name}: targetRevision '{revision}' on a Git source. HEAD follows "
                "whatever the branch points at, which is not a revision anyone reviewed."
            )


def check_source_is_permitted(doc, report, projects):
    """Assert an Application's repoURL is one its own AppProject permits.

    Two halves of the authorisation model that are edited in different places.
    `global.repoURL` in charts/platform/values.yaml is one line and sets the
    repository every Application clones; `projects.*.sourceRepos` is three
    more lists, further down the same file, and sets the repositories each
    AppProject will accept. Change the first without the others and ArgoCD
    refuses every Application in the project -- "application repo ... is not
    permitted in project" -- including the root Application that manages the
    project, so the fix cannot be delivered by the mechanism being fixed.

    This is not hypothetical and it is not caught anywhere else. Every other
    gate in this pipeline passed a render in exactly that state: helm
    templated it, kustomize built it, Trivy had no opinion on an ArgoCD
    custom resource, and the `*`-in-sourceRepos check above is satisfied by a
    list that permits one repository -- just not the one in use. The failure
    appears at the first sync, which is after every check has gone green.

    Matched with fnmatch rather than equality because ArgoCD glob-matches
    sourceRepos, so `https://github.com/org/*` legitimately permits a
    repository it does not name. Asserting equality would report a correct
    configuration as broken, which is how a gate teaches people to widen one.
    """
    kind = doc["kind"]
    name = dig(doc, ("metadata", "name"))

    spec = dig(doc, ("spec", "template", "spec")) if kind == "ApplicationSet" else doc.get("spec")
    spec = spec or {}

    project = spec.get("project")
    # A project this render does not define. Nothing can be concluded: its
    # sourceRepos are not in the input, and guessing would mean either a false
    # finding or a false pass. Reported as a gap rather than ignored silently,
    # because an Application whose project is absent from the render is itself
    # worth knowing about.
    if project and project not in projects:
        report(
            f"{kind}/{name}: project '{project}' is not defined in any file given to this "
            "check, so its sourceRepos could not be verified. Render the chart that defines "
            "the project alongside the manifests that use it."
        )
        return

    allowed = projects.get(project) or []
    sources = spec.get("sources") or ([spec["source"]] if spec.get("source") else [])
    for source in sources:
        repo = source.get("repoURL")
        if not repo:
            continue
        if not any(fnmatch.fnmatch(repo, pattern) for pattern in allowed):
            report(
                f"{kind}/{name}: repoURL '{repo}' is not permitted by AppProject/{project}, "
                f"whose sourceRepos are {allowed}. ArgoCD refuses the Application at sync "
                "with 'is not permitted in project'. Both halves live in "
                "charts/platform/values.yaml: global.repoURL and projects.*.sourceRepos "
                "have to move together."
            )


def check_workload(doc, report, image_patterns, required_labels):
    kind = doc["kind"]
    name = dig(doc, ("metadata", "name"))
    pod = dig(doc, POD_SPEC_PATHS[kind]) or {}

    labels = dig(doc, ("metadata", "labels")) or {}
    for label in required_labels:
        if label not in labels:
            report(
                f"{kind}/{name}: no {label} label. Gatekeeper's K8sRequiredLabels refuses "
                "this at admission, so without the label the deploy fails after the commit "
                "rather than on the pull request."
            )

    pod_security = pod.get("securityContext") or {}
    if pod_security.get("runAsNonRoot") is not True:
        report(f"{kind}/{name}: pod securityContext does not set runAsNonRoot: true.")
    if not dig(pod_security, ("seccompProfile", "type")):
        report(f"{kind}/{name}: pod securityContext sets no seccompProfile.")

    containers = (pod.get("containers") or []) + (pod.get("initContainers") or [])
    if not containers:
        report(f"{kind}/{name}: no containers, which is not a workload.")

    for container in containers:
        cname = container.get("name")
        image = container.get("image", "")

        if "@sha256:" not in image:
            report(
                f"{kind}/{name}: container '{cname}' is not pinned by digest. A tag is a "
                "pointer somebody can move, and the digest is what Ratify verifies a "
                "signature against."
            )
        elif not any(pattern.match(image) for pattern in image_patterns):
            report(
                f"{kind}/{name}: container '{cname}' pulls from an image reference no "
                "K8sAllowedRepositories pattern in policy/constraints/ accepts."
            )

        resources = container.get("resources") or {}
        for field in ("cpu", "memory"):
            if not dig(resources, ("requests", field)):
                report(f"{kind}/{name}: container '{cname}' does not request {field}.")
            if not dig(resources, ("limits", field)):
                report(f"{kind}/{name}: container '{cname}' has no {field} limit.")

        # The `restricted` Pod Security level, which every namespace in
        # gitops/platform/namespaces enforces by label. Trivy would check these
        # on a Deployment and skips a Rollout, which is the only workload here.
        security = container.get("securityContext") or {}
        if security.get("allowPrivilegeEscalation") is not False:
            report(
                f"{kind}/{name}: container '{cname}' does not set "
                "allowPrivilegeEscalation: false."
            )
        if security.get("readOnlyRootFilesystem") is not True:
            report(
                f"{kind}/{name}: container '{cname}' does not set "
                "readOnlyRootFilesystem: true."
            )
        if "ALL" not in (dig(security, ("capabilities", "drop")) or []):
            report(f"{kind}/{name}: container '{cname}' does not drop ALL capabilities.")
        if security.get("privileged") is True:
            report(f"{kind}/{name}: container '{cname}' is privileged.")


def main() -> int:
    paths = [pathlib.Path(arg) for arg in sys.argv[1:]]
    if not paths:
        sys.exit("usage: check-manifests.py <rendered.yaml> [...]")

    image_patterns, required_labels = policy_parameters()

    annotate = "::error::" if os.environ.get("GITHUB_ACTIONS") == "true" else ""
    findings = 0
    checked = 0

    for path in paths:
        if not path.is_file():
            sys.exit(f"{path}: no such file. Render it before checking it.")

    # Read everything before checking anything, because one check is not about
    # a single object: an Application's repoURL is only wrong relative to the
    # AppProject that has to accept it, and the two are different documents
    # which may be in different files. Projects are indexed across all inputs
    # rather than per file so that a render split into chart and overlays still
    # resolves.
    documents = [(path, index, doc) for path in paths for index, doc in load(path)]
    projects = {
        dig(doc, ("metadata", "name")): (doc.get("spec") or {}).get("sourceRepos") or []
        for _, _, doc in documents
        if doc.get("kind") == "AppProject"
    }

    for path, index, doc in documents:
        checked += 1
        kind = doc["kind"]

        def report(message, _path=path, _index=index):
            nonlocal findings
            findings += 1
            print(f"{annotate}{_path}[{_index}]: {message}", file=sys.stderr)

        if kind == "AppProject":
            check_appproject(doc, report)
        elif kind in ("Application", "ApplicationSet"):
            check_application(doc, report)
            check_source_is_permitted(doc, report, projects)
        elif kind in POD_SPEC_PATHS:
            check_workload(doc, report, image_patterns, required_labels)

    print(f"checked {checked} object(s) in {len(paths)} file(s), {findings} finding(s)")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
