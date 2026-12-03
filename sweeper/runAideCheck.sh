#!/usr/bin/env bash
set -euo pipefail

# Wrapper for myosSweeper-aide.service
# AIDE exit codes:
#   0     = no changes
#   1..7  = bitmask (1=added, 2=removed, 4=changed) -> integrity diff alert (NOT service crash)
#   >= 14 = config / DB / I/O error -> propagate non-zero so systemd OnFailure triggers

LOG_DIR="${LOG_DIR:-/var/log/myosSweeper}"
LOG_FILE="$LOG_DIR/aide-last.log"
AIDE_CONF="${AIDE_CONF:-/etc/myosSweeper/aide.conf}"
TARGET_USER="${TARGET_USER:-raybeak}"

mkdir -p "$LOG_DIR"

set +e
/usr/bin/aide --config "$AIDE_CONF" --check >"$LOG_FILE" 2>&1
rc=$?
set -e

if (( rc == 0 )); then
    echo "[AIDE] Clean (exit 0)."
    exit 0
fi

if (( rc >= 1 && rc <= 7 )); then
    summary="$(grep -E '^(Total number of entries|Added entries|Removed entries|Changed entries):' "$LOG_FILE" | tr '\n' ' ' | sed 's/  */ /g')"
    msg="${summary:-AIDE detected filesystem changes (exit $rc). Check $LOG_FILE}"
    echo "[AIDE] Diff detected (exit $rc): $msg"
    if id "$TARGET_USER" >/dev/null 2>&1; then
        uid="$(id -u "$TARGET_USER")"
        if [[ -S "/run/user/$uid/bus" ]]; then
            systemd-run --quiet --machine="${TARGET_USER}@.host" --user --collect --wait \
                /usr/bin/notify-send -u normal "[SEC: AIDE DIFF]" "$msg" || true
        fi
    fi
    exit 0
fi

echo "[AIDE] Fatal error (exit $rc). See $LOG_FILE" >&2
tail -n 20 "$LOG_FILE" >&2 || true
exit "$rc"
