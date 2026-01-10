#!/bin/bash
# Test helper for csafp that captures both client logs and server vlog

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOGDIR="${LOGDIR:-./logs}"
mkdir -p "$LOGDIR"

CSAFP_LOG="$LOGDIR/csafp_${TIMESTAMP}.log"
VLOG_LOG="$LOGDIR/vlog_${TIMESTAMP}.log"
VLOG_FILE="${HOME}/macemu/shared/vlog.txt"

# Get current size of vlog.txt to only capture new content
if [ -f "$VLOG_FILE" ]; then
    VLOG_START_SIZE=$(stat -f%z "$VLOG_FILE" 2>/dev/null || stat -c%s "$VLOG_FILE" 2>/dev/null || echo 0)
else
    VLOG_START_SIZE=0
fi

echo "Starting test at $TIMESTAMP"
echo "csafp log: $CSAFP_LOG"
echo "vlog capture: $VLOG_LOG"
echo "---"

# Start tail -f on vlog.txt, capturing only new content
# Use tail -c +$((VLOG_START_SIZE+1)) to start from current position
tail -c +$((VLOG_START_SIZE + 1)) -f "$VLOG_FILE" > "$VLOG_LOG" 2>/dev/null &
TAIL_PID=$!

# Run csafp with all passed arguments, capturing output
/Users/eric/Code/ClassicShare/.build/debug/csafp "$@" 2>&1 | tee "$CSAFP_LOG"
CSAFP_EXIT=$?

# Kill the tail process
kill $TAIL_PID 2>/dev/null
wait $TAIL_PID 2>/dev/null

echo "---"
echo "csafp exited with code: $CSAFP_EXIT"
echo "Logs saved:"
echo "  Client: $CSAFP_LOG"
echo "  Server: $VLOG_LOG"
