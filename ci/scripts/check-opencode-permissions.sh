#!/usr/bin/env bash
# OpenCode permission drift gate (issue #8).
#
# opencode.jsonc and infra/config/opencode/opencode.jsonc keep hand-maintained
# deny lists. This gate keeps them parseable, keeps the deny set of every
# path-matching tool identical in both files, keeps the required credential
# markers present, and keeps the policy-audit subagent unable to patch or
# delegate. Only fixed failure codes are printed: no patterns, values, or paths
# beyond the fixed target list are emitted.
#
# Fixed fail-closed vocabulary:
#   OpenCodePermissionParse, OpenCodeDenySetMismatch,
#   OpenCodeRequiredDenyMissing, OpenCodeAuditPermissions
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo" || exit 1

# Scratch files come from a private mktemp -d and the EXIT trap removes them on
# success, failure, or early exit, so no predictable /tmp path is used.
tmpdir="$(mktemp -d)" || { echo "FAIL: OpenCodePermissionParse" >&2; exit 1; }
trap 'rm -rf "$tmpdir"' EXIT
target_list="$tmpdir/targets"

if ! command -v python3 >/dev/null 2>&1; then
  echo "FAIL: OpenCodePermissionParse" >&2
  exit 1
fi

# The target list is fixed rather than discovered so a missing file fails
# closed instead of shrinking the checked surface.
if ! printf '%s\n' opencode.jsonc infra/config/opencode/opencode.jsonc >"$target_list"; then
  echo "FAIL: OpenCodePermissionParse" >&2
  exit 1
fi
while IFS= read -r target; do
  if [ ! -f "$target" ]; then
    echo "FAIL: OpenCodePermissionParse" >&2
    exit 1
  fi
done <"$target_list"

python3 - "$target_list" <<'PY'
import json
import sys

TOOLS = ("bash", "read", "edit", "task", "glob", "grep", "list", "patch")
UNIFORM = ("bash", "read", "edit", "glob", "grep", "list", "patch")
REQUIRED = ("*id_ed25519*", "*.netrc*", "*.pgpass*", "*printenv*")
AUDIT_TOOLS = ("patch", "task")


def fail(code):
    sys.stderr.write(f"FAIL: {code}\n")
    sys.exit(1)


def strip_line_comments(text):
    # String aware: a "//" inside a value such as http://127.0.0.1 must survive.
    out = []
    i = 0
    in_string = False
    escaped = False
    while i < len(text):
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and text.startswith("//", i):
            while i < len(text) and text[i] != "\n":
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def deny_set(mapping, tool):
    value = mapping.get(tool)
    if not isinstance(value, dict):
        return None
    return frozenset(key for key, effect in value.items() if effect == "deny")


with open(sys.argv[1], encoding="utf-8") as list_file:
    targets = [line.strip() for line in list_file if line.strip()]

documents = []
for path in targets:
    try:
        with open(path, encoding="utf-8") as handle:
            documents.append(json.loads(strip_line_comments(handle.read())))
    except (OSError, ValueError):
        fail("OpenCodePermissionParse")

reference = None
for document in documents:
    permission = document.get("permission")
    if not isinstance(permission, dict):
        fail("OpenCodePermissionParse")
    sets = {}
    for tool in TOOLS:
        deny = deny_set(permission, tool)
        if deny is None:
            fail("OpenCodePermissionParse")
        sets[tool] = deny
    base = sets["bash"]
    for tool in UNIFORM:
        if sets[tool] != base:
            fail("OpenCodeDenySetMismatch")
    for key in REQUIRED:
        if key not in base:
            fail("OpenCodeRequiredDenyMissing")
    if reference is None:
        reference = base
    elif base != reference:
        fail("OpenCodeDenySetMismatch")

    agents = document.get("agents")
    if not isinstance(agents, dict):
        fail("OpenCodeAuditPermissions")
    audit = agents.get("jarvis-policy-audit")
    audit_permission = audit.get("permission") if isinstance(audit, dict) else None
    if not isinstance(audit_permission, dict):
        fail("OpenCodeAuditPermissions")
    for tool in AUDIT_TOOLS:
        value = audit_permission.get(tool)
        denied = value == "deny" or (
            isinstance(value, dict) and value.get("*") == "deny"
        )
        if not denied:
            fail("OpenCodeAuditPermissions")

print(f"== opencode permission check: ok ({len(documents)} files) ==")
PY
