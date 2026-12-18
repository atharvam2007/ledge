#!/bin/bash
# Samples Ledge's CPU, memory and idle wakeups. Usage: scripts/measure.sh [seconds]
set -euo pipefail
SECS="${1:-10}"
PID="$(pgrep -x Ledge || true)"
[ -z "$PID" ] && { echo "Ledge is not running"; exit 1; }
echo "PID $PID — sampling ${SECS}s"
top -l "$((SECS + 1))" -s 1 -pid "$PID" -stats pid,cpu,mem,idlew,power | awk '/^PID/{n++} n>1 && $1 ~ /^[0-9]+$/' | tail -n "$SECS"
echo "RSS: $(( $(ps -o rss= -p "$PID") / 1024 )) MB"
footprint -p "$PID" 2>/dev/null | grep -E "Footprint|phys_footprint" | head -3 || true
