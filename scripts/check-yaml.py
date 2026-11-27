#!/usr/bin/env python3
"""Parse every YAML file in the repository, refusing duplicate keys.

This exists because of a bug it would have caught while this repository was
being written: two `webhook:` keys in one Helm values block. YAML's rule is
last-one-wins, silently, so the first block's settings vanished and the manifest
rendered without them. Nothing complains -- not the parser, not Helm, not
kubectl. The cluster just runs something slightly different from what the file
appears to say.

That failure mode is why this is a blocking check rather than a linting
nicety: a silently discarded key in an admission-control or scheduling block is
a security setting that is simply not there.

One dependency, pinned: PyYAML. There is no YAML parser in the Python standard
library, so the claim this docstring used to make -- "standard library only" --
was simply false, and a comment that contradicts its code is worse than no
comment. The version is pinned in scripts/requirements.txt and CI installs it
into a throwaway virtualenv, because a parser version is an input to a gate
that decides whether a manifest is acceptable.

Nothing is hand-rolled to avoid that dependency on purpose. A duplicate-key
detector written by hand would also have to handle anchors and merge keys --
charts/platform/values.yaml uses anchors -- and getting one of those subtly
wrong makes this check quietly weaker while reading as if it were stronger.
Overriding PyYAML's own mapping constructor is the version of this that cannot
drift from the parser the rest of the toolchain uses.

Usage:
  check-yaml.py [path ...]      default: the whole repository
"""

from __future__ import annotations

import pathlib
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    # Loud and non-zero, which is what keeps this from being a gate that can
    # disappear: a missing parser fails the build rather than checking nothing.
    sys.exit("PyYAML is required: pip install --require-hashes -r scripts/requirements.txt")

# `.claude` holds agent worktrees: complete checkouts of this repository. Being
# listed in .gitignore does not help here, because this script walks the
# filesystem rather than asking git what it tracks -- without this entry it
# checked 326 files instead of 49, most of them the same files again.
SKIP_DIRS = {".git", ".terraform", "node_modules", ".claude"}

# Helm templates are Go templates that happen to end in .yaml; they are not
# YAML until rendered. `helm template` in the validate workflow covers those.
SKIP_PARTS = {("charts", "platform", "templates")}


class StrictLoader(yaml.SafeLoader):
    pass


def no_duplicate_keys(loader: StrictLoader, node, deep: bool = False) -> dict:
    mapping: dict = {}
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in mapping:
            raise yaml.YAMLError(f"duplicate key {key!r} at {key_node.start_mark}")
        mapping[key] = loader.construct_object(value_node, deep=deep)
    return mapping


StrictLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, no_duplicate_keys
)


def candidates(roots: list[str]):
    for root in roots:
        base = pathlib.Path(root)
        paths = [base] if base.is_file() else sorted(base.rglob("*"))
        for path in paths:
            if path.suffix not in {".yaml", ".yml"}:
                continue
            if SKIP_DIRS & set(path.parts):
                continue
            if any(tuple(path.parts[i:i + len(p)]) == p for p in SKIP_PARTS for i in range(len(path.parts))):
                continue
            yield path


def main() -> int:
    roots = sys.argv[1:] or ["."]
    failures = 0
    checked = 0

    for path in candidates(roots):
        checked += 1
        try:
            # Multi-document, because Kubernetes manifests usually are.
            list(yaml.load_all(path.read_text(), StrictLoader))
        except yaml.YAMLError as error:
            failures += 1
            print(f"{path}: {error}", file=sys.stderr)

    print(f"checked {checked} YAML file(s), {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
