#!/usr/bin/env bash
# OpenCode permission drift gate (issue #8).
#
# opencode.jsonc and infra/config/opencode/opencode.jsonc keep hand-maintained
# deny lists. This gate keeps them parseable (JSONC: line and block comments,
# trailing commas), keeps the deny set of every path-matching tool identical in
# both files and equal to the top-level deny set of the same tool, keeps the
# required credential markers present, and keeps the policy-audit subagent
# unable to patch or delegate. Only fixed failure codes are printed: no
# patterns, values, or paths beyond the fixed target list are emitted.
#
# A per-agent tool value of "deny" (or a map whose "*" is "deny") denies every
# target, so it is accepted where an equal deny set is otherwise required; that
# deny-all form is the read-only contract of jarvis-policy-audit.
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
# task matches subagent_type, not a path, and its top-level patterns are
# deliberately narrower than the path tools; the effective stop for task is the
# per-agent `"task": "deny"`, so only path tools are required to share one deny
# set.
UNIFORM = ("bash", "read", "edit", "glob", "grep", "list", "patch")
REQUIRED = ("*id_ed25519*", "*.netrc*", "*.pgpass*", "*printenv*")
AUDIT_TOOLS = ("patch", "task")
DENY_ALL = "*"


def fail(code):
    sys.stderr.write(f"FAIL: {code}\n")
    sys.exit(1)


def string_end(text, start):
    # Return the index just past the closing quote, honouring backslash escapes
    # so a quoted "//" or comma is never treated as syntax.
    index = start + 1
    while index < len(text):
        if text[index] == "\\":
            index += 2
            continue
        if text[index] == '"':
            return index + 1
        index += 1
    fail("OpenCodePermissionParse")


def strip_comments(text):
    out = []
    index = 0
    while index < len(text):
        char = text[index]
        if char == '"':
            end = string_end(text, index)
            out.append(text[index:end])
            index = end
            continue
        if text.startswith("//", index):
            newline = text.find("\n", index)
            index = len(text) if newline < 0 else newline
            continue
        if text.startswith("/*", index):
            end = text.find("*/", index + 2)
            if end < 0:
                fail("OpenCodePermissionParse")
            out.append(" ")
            index = end + 2
            continue
        out.append(char)
        index += 1
    return "".join(out)


def strip_trailing_commas(text):
    out = []
    index = 0
    while index < len(text):
        char = text[index]
        if char == '"':
            end = string_end(text, index)
            out.append(text[index:end])
            index = end
            continue
        if char == ",":
            lookahead = index + 1
            while lookahead < len(text) and text[lookahead] in " \t\r\n":
                lookahead += 1
            if lookahead < len(text) and text[lookahead] in "}]":
                index += 1
                continue
        out.append(char)
        index += 1
    return "".join(out)


def deny_set(mapping, tool):
    value = mapping.get(tool)
    if isinstance(value, dict):
        return frozenset(key for key, effect in value.items() if effect == "deny")
    if value == "deny":
        return frozenset([DENY_ALL])
    if value == "allow":
        return frozenset()
    return None


def top_level_sets(document):
    permission = document.get("permission")
    if not isinstance(permission, dict):
        fail("OpenCodePermissionParse")
    sets = {}
    for tool in TOOLS:
        deny = deny_set(permission, tool)
        if deny is None:
            fail("OpenCodePermissionParse")
        sets[tool] = deny
    return sets


def agent_sets(document):
    agents = document.get("agents")
    if not isinstance(agents, dict):
        fail("OpenCodeAuditPermissions")
    sets = {}
    for name, agent in agents.items():
        permission = agent.get("permission") if isinstance(agent, dict) else None
        if not isinstance(permission, dict):
            fail("OpenCodeAuditPermissions")
        tools = {}
        for tool in UNIFORM:
            if tool not in permission:
                continue
            deny = deny_set(permission, tool)
            if deny is None:
                fail("OpenCodePermissionParse")
            tools[tool] = deny
        sets[name] = tools
    return sets


def check_audit_contract(document, agents):
    if "jarvis-policy-audit" not in agents:
        fail("OpenCodeAuditPermissions")
    permission = document["agents"]["jarvis-policy-audit"].get("permission")
    for tool in AUDIT_TOOLS:
        deny = deny_set(permission, tool)
        if deny is None or DENY_ALL not in deny:
            fail("OpenCodeAuditPermissions")


with open(sys.argv[1], encoding="utf-8") as list_file:
    targets = [line.strip() for line in list_file if line.strip()]

documents = []
for path in targets:
    try:
        with open(path, encoding="utf-8") as handle:
            raw = handle.read()
    except OSError:
        fail("OpenCodePermissionParse")
    try:
        documents.append(json.loads(strip_trailing_commas(strip_comments(raw))))
    except ValueError:
        fail("OpenCodePermissionParse")

reference = None
agent_reference = {}
for document in documents:
    sets = top_level_sets(document)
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

    agents = agent_sets(document)
    for name, tools in agents.items():
        for tool, deny in tools.items():
            if deny != sets[tool] and DENY_ALL not in deny:
                fail("OpenCodeDenySetMismatch")
        previous = agent_reference.get(name)
        if previous is not None:
            if set(previous) != set(tools):
                fail("OpenCodeDenySetMismatch")
            for tool, deny in tools.items():
                if previous[tool] != deny:
                    fail("OpenCodeDenySetMismatch")
        agent_reference[name] = tools

    check_audit_contract(document, agents)

print(f"== opencode permission check: ok ({len(documents)} files) ==")
PY
