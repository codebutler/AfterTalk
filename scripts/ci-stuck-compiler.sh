#!/bin/bash
# Temporary: aborts a swift-frontend that has run for four minutes. Its crash report names the
# file and function it was stuck on.
while sleep 20; do
  ps -Ao pid=,etime=,comm= | awk '/swift-frontend/ { n = split($2, t, ":"); if (n > 2 || t[1] + 0 >= 4) print $1 }' |
  while read -r pid; do
    echo "=== swift-frontend $pid is stuck"
    ps -ww -o args= -p "$pid" | tr ' ' '\n' | grep -A1 -E '^(-primary-file|-module-name)$|^@' | grep -v -E '^-' | head -60
    sample "$pid" 2 -mayDie 2>/dev/null | head -150 | cut -c1-260
    kill -ABRT "$pid"
  done
done
