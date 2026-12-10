#!/usr/bin/env bash
# TC-B5 / REQ-18 regression guard.
# backup-local.sh must reject a missing, non-integer or non-positive
# --retain-days during argument parsing (exit 2), before any backup set is
# created or pruned. Every invocation is a dry run against a throwaway backup
# directory with all data sources skipped: no real backup, PostgreSQL,
# Qdrant, git archive or network request is involved.
# On failure only an error code is emitted: argument values, paths and raw
# script output are deliberately withheld.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo/infra/scripts/backup-local.sh"

tmp="$(mktemp -d)" || { printf 'FAIL: TMP_UNAVAILABLE\n'; exit 1; }
trap 'rm -rf "$tmp"' EXIT

# A synthetic old set that retention would prune if it ever ran. Its name and
# contents are fixed literals; the temporary path is never printed.
backup_dir="$tmp/backups"
old_set="guard-sentinel-20000101-000000"
sentinel="$backup_dir/$old_set/manifest.txt"
mkdir -p "$backup_dir/$old_set"
printf '# created_at=2000-01-01T00:00:00Z\n' > "$sentinel"
printf 'complete 2000-01-01T00:00:00Z\n' > "$backup_dir/$old_set/COMPLETE"

ok=0; fail=0

check_case() { # case_id expected_exit exit_err_code args...
  local case_id="$1" expected="$2" exit_err="$3"; shift 3
  local code=0 sets err=''

  if bash "$script" --backup-dir "$backup_dir" --skip-db --skip-qdrant --skip-git "$@" \
       >/dev/null 2>&1; then
    code=0
  else
    code=$?
  fi
  sets="$(find "$backup_dir" -mindepth 1 -maxdepth 1 -type d | wc -l)"

  if [ "$code" -ne "$expected" ]; then
    err="$exit_err"
  elif [ ! -f "$sentinel" ] || [ ! -f "$backup_dir/$old_set/COMPLETE" ]; then
    err='EXISTING_SET_LOST'
  elif [ "$sets" -ne 1 ]; then
    err='UNEXPECTED_SET_COUNT'
  fi

  if [ -n "$err" ]; then
    # Error code only: no value, no path, no captured script output.
    printf 'FAIL: %s\n' "$err"
    fail=$((fail+1))
  else
    printf 'PASS: %s\n' "$case_id"
    ok=$((ok+1))
  fi
}

# Missing value, empty string and non-integer text must be rejected.
check_case 'TC-B5-missing' 2 EXIT_NOT_2 --retain-days
check_case 'TC-B5-empty' 2 EXIT_NOT_2 --retain-days ''
check_case 'TC-B5-noninteger' 2 EXIT_NOT_2 --retain-days abc
# Zero and negative values are not greater than zero.
check_case 'TC-B5-zero' 2 EXIT_NOT_2 --retain-days 0
check_case 'TC-B5-negative' 2 EXIT_NOT_2 --retain-days -1
# Control: a valid opt-in value must still be accepted in dry-run mode, so a
# blanket rejection of --retain-days cannot satisfy the negative cases above.
check_case 'TC-B5-valid' 0 EXIT_NOT_0 --retain-days 7

# TC-B7 (I83-B): a bare --backup-dir must be rejected while parsing arguments
# (exit 2). No argument value is echoed and the pre-existing set is untouched.
backup_dir_missing_value_guard() { # args...
  local out code sets
  out=$(bash "$script" --backup-dir "$backup_dir" --skip-db --skip-qdrant \
          --skip-git "$@" 2>&1) && code=0 || code=$?
  [ "$code" -eq 2 ] || return 1
  case "$out" in
    *'ERROR: --backup-dir requires a value'*) ;;
    *) return 1 ;;
  esac
  case "$out" in
    *"$backup_dir"*|*'unbound variable'*) return 1 ;;
  esac
  [ -f "$sentinel" ] && [ -f "$backup_dir/$old_set/COMPLETE" ] || return 1
  sets="$(find "$backup_dir" -mindepth 1 -maxdepth 1 -type d | wc -l)"
  [ "$sets" -eq 1 ] || return 1
  return 0
}

if backup_dir_missing_value_guard --backup-dir; then
  printf 'PASS: TC-B7-backup-dir-missing\n'; ok=$((ok+1))
else
  printf 'FAIL: TC-B7-backup-dir-missing\n'; fail=$((fail+1))
fi

# I97-A (confirmed high, Runtime Proof): --retain-days is bounded at parse time
# to INT64_MAX/86400 = 106751991167300, before the int64 multiplication in the
# retention step. The boundary value itself must still be accepted; the next
# integer must be rejected with exit 2, no echoed value and the pre-existing
# set untouched.
retain_days_bound_guard() { # value expected_exit
  local value="$1" expected="$2"
  local out code sets
  out="$(bash "$script" --backup-dir "$backup_dir" --skip-db --skip-qdrant \
          --skip-git --retain-days "$value" 2>&1)" && code=0 || code=$?
  [ "$code" -eq "$expected" ] || return 1
  case "$out" in
    *"$value"*|*'unbound variable'*) return 1 ;;
  esac
  [ -f "$sentinel" ] && [ -f "$backup_dir/$old_set/COMPLETE" ] || return 1
  sets="$(find "$backup_dir" -mindepth 1 -maxdepth 1 -type d | wc -l)"
  [ "$sets" -eq 1 ] || return 1
  return 0
}

if retain_days_bound_guard 106751991167300 0; then
  printf 'PASS: TC-I97A-bound-valid\n'; ok=$((ok+1))
else
  printf 'FAIL: TC-I97A-bound-valid\n'; fail=$((fail+1))
fi

if retain_days_bound_guard 106751991167301 2; then
  printf 'PASS: TC-I97A-over-bound\n'; ok=$((ok+1))
else
  printf 'FAIL: TC-I97A-over-bound\n'; fail=$((fail+1))
fi

# 2026-11-28 R5 (b6-ops follow-up): the git-archive secret-path vocabulary must
# reject real secret-like member names without rejecting legitimate tracked
# sources (ci/scripts/secret_scan.py, infra/config/bws.env.example). Extract the
# live pattern from backup-local.sh so a future drift is caught here.
archive_pattern="$(sed -n "s/.*grep -Ei '\([^']*\)'.*/\1/p" "$script" | head -1)"
archive_pattern_guard() {
  [ -n "$archive_pattern" ] || return 1
  local positives negatives
  positives="$(printf '%s\n' '.env' 'bws.env' 'server.key' 'server.pem' \
    '.git/config' 'id_rsa' 'known_hosts' 'api_token.txt' \
    | grep -Eic "$archive_pattern" || true)"
  negatives="$(printf '%s\n' 'ci/scripts/secret_scan.py' \
    'infra/config/bws.env.example' 'README.md' 'todo.md' \
    | grep -Eic "$archive_pattern" || true)"
  [ "$positives" -eq 8 ] && [ "$negatives" -eq 0 ]
}

if archive_pattern_guard; then
  printf 'PASS: TC-ARCHIVE-secret-path-boundaries\n'; ok=$((ok+1))
else
  printf 'FAIL: TC-ARCHIVE-secret-path-boundaries\n'; fail=$((fail+1))
fi

# b6-ops / 2026-11-28: Qdrant calls must be time-bounded and a freshly created
# snapshot must be retried briefly instead of a fixed 2-second sleep.
backup_src="$repo/infra/scripts/backup-local.sh"
# shellcheck disable=SC2016
if grep -Fq 'qdrant_max_time="${JARVIS_QDRANT_TIMEOUT_SECS:-30}"' "$backup_src" \
   && [ "$(grep -Fc -- '--max-time "$qdrant_max_time"' "$backup_src")" -ge 3 ] \
   && grep -Fq 'for attempt in 1 2 3 4 5' "$backup_src" \
   && grep -Fq 'Qdrant snapshot download failed after 5 attempts' "$backup_src" \
   && ! grep -Eq '^[[:space:]]*sleep 2[[:space:]]*$' "$backup_src"; then
  printf 'PASS: TC-QDRANT-timeout-and-retry\n'; ok=$((ok+1))
else
  printf 'FAIL: TC-QDRANT-timeout-and-retry\n'; fail=$((fail+1))
fi

# Issue #10: fallback retention date parsing must extract both YYYYMMDD and
# HHMMSS from `<host>-<YYYYMMDD>-<HHMMSS>` (not just `${base##*-}`), and
# jarvis-backup.service must configure --retain-days.
fallback_date_ok=1
base_sample="kubuntu-20261101-031500"
if [[ "$base_sample" =~ ([0-9]{8})-([0-9]{6})$ ]]; then
  d_p="${BASH_REMATCH[1]}"
  t_p="${BASH_REMATCH[2]}"
  ep="$(date -d "${d_p} ${t_p:0:2}:${t_p:2:2}:${t_p:4:2}" +%s 2>/dev/null || echo 0)"
  [ "$ep" -gt 0 ] || fallback_date_ok=0
else
  fallback_date_ok=0
fi
# shellcheck disable=SC2016
if [ "$fallback_date_ok" -eq 1 ] \
   && grep -Fq '([0-9]{8})-([0-9]{6})$' "$backup_src" \
   && ! grep -Fq 'stamp="${base##*-}"' "$backup_src" \
   && grep -Fq -- '--retain-days 14' "$repo/infra/systemd/jarvis-backup.service"; then
  printf 'PASS: TC-ISSUE10-retention-fallback-and-service\n'; ok=$((ok+1))
else
  printf 'FAIL: TC-ISSUE10-retention-fallback-and-service\n'; fail=$((fail+1))
fi

printf 'result: ok=%d fail=%d\n' "$ok" "$fail"
[ "$fail" -eq 0 ]
