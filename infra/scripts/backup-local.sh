#!/usr/bin/env bash
# Local-only JARVIS backup (ADR-0004; BK-1/BK-2 redesign).
# Runs as the postgres OS user so `pg_dump -d jarvis` works via peer auth.
# No OCI, rclone, 1Password, or secret values are read. Default is dry-run.
# The jarvis git repo is archived by default (--skip-git opts out); only
# committed, tracked HEAD content is read, never untracked secrets or .git/config.
set -euo pipefail

backup_dir="/var/lib/postgresql/jarvis-backups"
apply=0
retain_days=""
skip_db=0
skip_qdrant=0
skip_git=0
repo_dir=""
# Qdrant collection name mirrors the configurable jarvis-context
# `collection_name` (rust/jarvis-context/src/config.rs). The default preserves
# the existing backup timer behaviour; no unit change is needed.
qdrant_collection="${JARVIS_QDRANT_COLLECTION:-jarvis_memories}"
qdrant_collection_url="http://127.0.0.1:6333/collections/${qdrant_collection}"

usage() {
  cat <<'USAGE'
Usage: backup-local.sh [--backup-dir DIR] [--apply] [--retain-days N]
                       [--skip-db] [--skip-qdrant] [--skip-git] [--repo-dir DIR]
  Default is a non-destructive dry run. --apply performs the backup.
  --repo-dir DIR  absolute path to the jarvis git working tree to archive
                  (default: --backup-dir if it is a repo, else the repo
                  containing this script). Git is included unless --skip-git.
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --backup-dir)
      [ "$#" -ge 2 ] || { echo "ERROR: --backup-dir requires a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "ERROR: --backup-dir requires a non-empty value" >&2; exit 2; }
      backup_dir="$2"; shift 2 ;;
    --apply) apply=1; shift ;;
    --retain-days)
      [ "$#" -ge 2 ] || { echo "ERROR: --retain-days requires a value" >&2; exit 2; }
      case "$2" in
        ''|*[!0-9]*) echo "ERROR: --retain-days must be a positive integer" >&2; exit 2 ;;
      esac
      [ "$2" -gt 0 ] || { echo "ERROR: --retain-days must be greater than zero" >&2; exit 2; }
      # I97-A: bound the multiplier BEFORE any signed-64-bit arithmetic.
      # Bash $(( )) is int64; the largest multiplier whose product with 86400
      # still fits is INT64_MAX / 86400 = 9223372036854775807 / 86400
      # = 106751991167300 (integer floor, remainder 55807). At 106751991167301
      # the product wraps negative and `now - wrapped` can become a future
      # cutoff_ts, making `epoch < cutoff_ts` true for every backup set
      # (mass deletion). Adopted policy: reject out-of-range values here at
      # parse time, before any multiplication or destructive path, instead of
      # relying on downstream arithmetic to stay in range.
      [ "$2" -le 106751991167300 ] || {
        echo "ERROR: --retain-days exceeds the maximum supported value" >&2
        exit 2
      }
      retain_days="$2"; shift 2 ;;
    --skip-db) skip_db=1; shift ;;
    --skip-qdrant) skip_qdrant=1; shift ;;
    --skip-git) skip_git=1; shift ;;
    --repo-dir|--git-repo)
      [ "$#" -ge 2 ] || { echo "ERROR: --repo-dir requires a value" >&2; exit 2; }
      case "$2" in
        /*) ;;
        *) echo "ERROR: --repo-dir must be an absolute path" >&2; exit 2 ;;
      esac
      repo_dir="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# Resolve the jarvis git working tree. All queries are read-only git metadata.
# Order: explicit --repo-dir, --backup-dir if it is a repo, else the repo that
# contains this script. This keeps the existing timer invocation (which only
# passes --backup-dir and --apply) valid without changing the unit.
resolve_repo_dir() {
  local base work
  if [ -n "$repo_dir" ]; then
    printf '%s\n' "$repo_dir"
    return 0
  fi
  if [ -d "$backup_dir" ]; then
    work="$(git -C "$backup_dir" rev-parse --show-toplevel 2>/dev/null)" || work=""
    if [ -n "$work" ]; then
      printf '%s\n' "$work"
      return 0
    fi
  fi
  base="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd -P)" || return 1
  work="$(git -C "$base" rev-parse --show-toplevel 2>/dev/null)" || return 1
  [ -n "$work" ] || return 1
  printf '%s\n' "$work"
}

# Fail closed on a non-absolute path, a missing directory, or a non-repo.
validate_repo_dir() { # path -> resolved toplevel on stdout
  local path="$1" top
  case "$path" in
    /*) ;;
    *) echo "ERROR: git repository path must be absolute: $path" >&2; return 1 ;;
  esac
  [ -d "$path" ] || { echo "ERROR: git repository directory not found: $path" >&2; return 1; }
  [ "$(git -C "$path" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] \
    || { echo "ERROR: not a git working tree: $path" >&2; return 1; }
  top="$(git -C "$path" rev-parse --show-toplevel 2>/dev/null)" || return 1
  [ -e "$top/.git" ] || { echo "ERROR: no .git metadata in $top" >&2; return 1; }
  printf '%s\n' "$top"
}

stamp="$(date +%Y%m%d-%H%M%S)"
host="$(hostname)"
set_dir="${backup_dir}/${host}-${stamp}"

echo "JARVIS local backup: dest=${set_dir} apply=${apply}"

if [ "$apply" -ne 1 ]; then
  echo "DRY RUN: no files will be written (pass --apply to execute)"
  [ "$skip_db" -eq 0 ] && echo "DRY RUN: would dump PostgreSQL 'jarvis'"
  [ "$skip_qdrant" -eq 0 ] && echo "DRY RUN: would snapshot Qdrant '${qdrant_collection}'"
  if [ "$skip_git" -eq 0 ]; then
    dry_repo="$(resolve_repo_dir || true)"
    echo "DRY RUN: would backup git repo (path=${dry_repo:-<auto-detect>})"
  else
    echo "DRY RUN: would skip git repo (--skip-git)"
  fi
  echo "DRY RUN: would copy non-secret config allowlist"
  exit 0
fi

# Resolve and validate the git source before any write, so a bad path cannot
# leave a partial backup set behind.
git_top=""
if [ "$skip_git" -eq 0 ]; then
  git_top="$(resolve_repo_dir || true)"
  if [ -n "$git_top" ]; then
    git_top="$(validate_repo_dir "$git_top")"
  elif [ -n "$repo_dir" ]; then
    echo "ERROR: cannot resolve --repo-dir $repo_dir" >&2
    exit 1
  else
    # The installed unit runs from /opt/jarvis/scripts where no repo is nearby;
    # warn + skip so the existing timer still completes without re-application.
    echo "WARN: jarvis git repo not found; skipping git archive" >&2
    echo "WARN: pass --repo-dir ABS_DIR to include it, or --skip-git to silence" >&2
  fi
else
  echo "Git repo skipped (--skip-git)"
fi

mkdir -p "$set_dir"
chmod 0700 "$set_dir"

manifest="$set_dir/manifest.txt"
# Header line carries the creation time for precise, opt-in retention. The
# descriptor legend documents the row contract consumed by verify-backup.sh
# and restore-local.sh; both skip '#' lines when reading the manifest.
printf '# created_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$manifest"
printf '# descriptor=name size sha256 format encryption signature role\n' >> "$manifest"
printf '# descriptor_values=format: gzip|tar|raw encryption: none signature: none role: postgres|qdrant|config|git\n' >> "$manifest"

# Single source of truth for the manifest row shape. All four descriptors are
# written for every payload; the current default is unencrypted and unsigned,
# so legacy sets and the existing verify/restore flows stay valid.
# P1-6 encryption/signature is deliberately NOT implemented here: the key
# injection point and the decrypt timing are a user decision. When that
# decision is made, change this tuple and extend the descriptor allowlists in
# verify-backup.sh / restore-local.sh in the same change ("将来 P1-6 で
# 暗号化を適用する時にここへ接続する").
record() { # name path [format] [encryption] [signature] [role]
  local name="$1" path="$2" bytes sha
  local format="${3:-raw}" encryption="${4:-none}" signature="${5:-none}" role="${6:-other}"
  bytes="$(wc -c < "$path" | tr -d ' ')"
  sha="$(sha256sum "$path" | cut -d' ' -f1)"
  printf '%s %s %s %s %s %s %s\n' \
    "$name" "$bytes" "$sha" "$format" "$encryption" "$signature" "$role" >> "$manifest"
}

if [ "$skip_db" -eq 0 ]; then
  pg_dump -d jarvis | gzip > "$set_dir/postgres-jarvis.sql.gz"
  record postgres-jarvis.sql.gz "$set_dir/postgres-jarvis.sql.gz" gzip none none postgres
  echo "PostgreSQL dump OK"
fi

if [ "$skip_qdrant" -eq 0 ]; then
  # Use the name from the POST that creates the snapshot. Qdrant returns the
  # SnapshotDescription of the snapshot it just created; the snapshot list can
  # also hold older snapshots, so .result[0] may be a different one (I13-D).
  # b6-ops / 2026-11-28: bound every Qdrant call so an unresponsive host cannot
  # hang the timer indefinitely. Value is never printed.
  qdrant_max_time="${JARVIS_QDRANT_TIMEOUT_SECS:-30}"
  create_response="$(curl -fsS --max-time "$qdrant_max_time" -X POST "${qdrant_collection_url}/snapshots")" \
    || { echo "ERROR: Qdrant snapshot creation request failed" >&2; exit 1; }
  # Accept both the object form (.result.name) and the plain-string form
  # (.result) used by older Qdrant versions. Anything else is a hard error.
  snapshot_name="$(printf '%s' "$create_response" | jq -r '
    if (.result | type) == "string" then .result
    elif (.result.name? | type) == "string" then .result.name
    else empty end' 2>/dev/null || true)"
  if [ -z "$snapshot_name" ]; then
    echo "ERROR: Qdrant snapshot create response has no snapshot name; aborting" >&2
    exit 1
  fi
  # A freshly created snapshot is not always downloadable immediately (404).
  # Bounded retry with short exponential waits; a persistent failure is fatal.
  downloaded=0
  for attempt in 1 2 3 4 5; do
    if curl -fsS --max-time "$qdrant_max_time" \
        "${qdrant_collection_url}/snapshots/${snapshot_name}" \
        > "$set_dir/qdrant-snapshot.bin"; then
      downloaded=1
      break
    fi
    [ "$attempt" -lt 5 ] || break
    wait_secs=$((1 << (attempt - 1)))
    sleep "$wait_secs"
  done
  if [ "$downloaded" -ne 1 ]; then
    echo "ERROR: Qdrant snapshot download failed after 5 attempts" >&2
    exit 1
  fi
  record qdrant-snapshot.bin "$set_dir/qdrant-snapshot.bin" tar none none qdrant
  echo "Qdrant snapshot OK (collection=${qdrant_collection}, snapshot=${snapshot_name})"
  # Remove the Qdrant-side snapshot once the downloaded copy is recorded;
  # otherwise every daily timer run leaves another generation behind on the
  # Qdrant host. Cleanup is best-effort: a failed DELETE must not fail a backup
  # whose payload was already captured and verified. No values are printed.
  curl -fsS --max-time "$qdrant_max_time" -X DELETE "${qdrant_collection_url}/snapshots/${snapshot_name}" \
    || echo "WARN: Qdrant snapshot cleanup failed (collection=${qdrant_collection})" >&2
fi

# Non-secret config allowlist. Never include .env / bws.env / token files.
# Explicit files only: a recursive tar of /etc/jarvis/policy could capture
# unreviewed files. otelcol-config.yaml is intentionally excluded because it
# may carry credentials (e.g. Grafana Cloud auth). -f (not -e) also skips a
# same-named directory instead of archiving it.
for source in /etc/jarvis/mcp_allowlist.toml /etc/jarvis/pii_patterns.toml \
              /etc/jarvis/policy/casbin_model.conf \
              /etc/jarvis/policy/casbin_policy.csv \
              /etc/jarvis/policy/cedar_schema.cedarschema \
              /etc/jarvis/policy/policies.cedar; do
  if [ -f "$source" ]; then
    name="config-$(basename "$source")"
    cp "$source" "$set_dir/$name"
    record "$name" "$set_dir/$name" raw none none config
  fi
done
echo "Config copy OK"
# NOTE: the secret scan in test-verify-backup.sh cannot inspect strings inside
# compressed payloads (gzip dumps / tar snapshots). The explicit allowlist
# above is the primary control; do not add whole-directory archives here.
# The git archive below is a reviewed exception: it reads only committed,
# tracked content from the object DB, never a live directory tree.

# Git repository (closes the "Git bundles" gap in infra/README.md).
# git archive is read-only against the source repo and never includes .git/
# (so .git/config credentials are excluded) or untracked .env / *.key files.
if [ -n "$git_top" ]; then
  archive="$set_dir/git-jarvis-head.tar.gz"
  archive_tmp="$archive.tmp"
  git -C "$git_top" archive --format=tar HEAD | gzip > "$archive_tmp"
  # Fail closed if a tracked secret-like path ever enters the committed tree.
  # Vocabulary mirrors the read-side gate in the MCP gateway sandbox: .env /
  # .key / .git/ plus *.pem, *token*, *secret*, credentials, id_* keypairs,
  # known_hosts and bws.env. Only the refusal is reported; values are never
  # printed. Keep this list in sync with sandbox.rs.
  # Anchored forms avoid rejecting legitimate tracked sources such as
  # ci/scripts/secret_scan.py or infra/config/bws.env.example (2026-11-28 R5).
  # b4-scripts / 2026-11-28: `tar ... | grep ... || true` treated an unreadable
  # archive (empty listing) as a clean one. Check tar's own status first.
  archive_list="$(tar -tzf "$archive_tmp" 2>/dev/null)" || {
    echo "ERROR: git archive is not a readable tar.gz; refusing it" >&2
    rm -f "$archive_tmp"
    exit 1
  }
  bad_paths="$(printf '%s\n' "$archive_list" \
    | grep -Ei '(^|/)\.env$|(^|/)bws\.env$|\.key$|\.pem$|(^|/)\.git(/|$)|(^|/)known_hosts$|(^|/)credentials$|(^|/)id_(rsa|ed25519|ecdsa|dsa)(\.|$)|(^|/)[^/]*(token|secret)[^/]*\.(env|txt|json|ya?ml|toml|ini|conf|pem|key|credential)$' \
    || true)"
  if [ -n "$bad_paths" ]; then
    echo "ERROR: git archive contains secret-like paths; refusing it" >&2
    rm -f "$archive_tmp"
    exit 1
  fi
  mv -f "$archive_tmp" "$archive"
  record git-jarvis-head.tar.gz "$archive" gzip none none git
  echo "Git repo archive OK: $git_top"
fi

chmod 0700 "$set_dir"
# Completion marker: only written after every step succeeded. The verifier
# uses this to reject partially-written sets from a failed run.
printf 'complete %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$set_dir/COMPLETE"
echo "Backup complete: $set_dir"

if [ -n "$retain_days" ]; then
  echo "Retention: ${retain_days} days (opt-in, destructive)"
  now_ts="$(date +%s)"
  cutoff_ts="$(( now_ts - retain_days * 86400 ))"
  # I97-A defense in depth: the parse-time upper bound is the primary control.
  # If a future caller bypasses it and the product overflows, a cutoff later
  # than 'now' would match every manifest epoch and prune the whole backup
  # directory. Never run the destructive loop with a future cutoff.
  if [ "$cutoff_ts" -gt "$now_ts" ]; then
    echo "ERROR: retention cutoff is in the future; refusing to prune" >&2
    exit 1
  fi
  while IFS= read -r old; do
    # Prefer the manifest timestamp; fall back to the <host>-<YYYYMMDD-HHMMSS>
    # directory name used by this script and the earlier Rust implementation.
    created="$(sed -n 's/^# created_at=//p' "$old/manifest.txt" 2>/dev/null | head -1)"
    if [ -n "$created" ]; then
      epoch="$(date -u -d "$created" +%s 2>/dev/null || echo 0)"
    else
      base="$(basename "$old")"
      if [[ "$base" =~ ([0-9]{8})-([0-9]{6})$ ]]; then
        d_part="${BASH_REMATCH[1]}"
        t_part="${BASH_REMATCH[2]}"
        epoch="$(date -d "${d_part} ${t_part:0:2}:${t_part:2:2}:${t_part:4:2}" +%s 2>/dev/null || echo 0)"
      else
        epoch=0
      fi
    fi
    if [ "$epoch" -gt 0 ] && [ "$epoch" -lt "$cutoff_ts" ]; then
      echo "PRUNE: $old (created epoch=$epoch)"
      rm -rf "$old"
    fi
  done < <(find "$backup_dir" -mindepth 1 -maxdepth 1 -type d | sort)
fi
