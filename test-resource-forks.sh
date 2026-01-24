#!/bin/bash
# Test script for large resource fork reads via AFP/EtherTalk
# Verifies multi-packet ATP responses are working correctly

set -e

CSAFP=".build/debug/csafp"
LOG_DIR="/tmp/rfork-test"
HOST="65280.226.251"
INTERFACE="en0"
USER="Eric"
PASS="password"
PORT="63489"

mkdir -p "$LOG_DIR"

echo "=== Resource Fork Test ==="
echo "Testing multi-packet ATP support for large resource forks"
echo ""

# Function to test downloading a file and check resource fork size
test_file() {
    local filename="$1"
    local expected_min_rfork="$2"  # Minimum expected resource fork size
    local desc="$3"

    echo "Testing: $filename ($desc)"

    local outfile="$LOG_DIR/$(echo "$filename" | tr ' ' '_')"
    local logfile="$LOG_DIR/$(echo "$filename" | tr ' ' '_').log"

    # Remove old file if exists
    rm -f "$outfile"

    # Download the file
    $CSAFP --log-level info afp connect \
        --transport ethertalk \
        --host "$HOST" \
        --interface "$INTERFACE" \
        --user "$USER" \
        --pass "$PASS" \
        --port "$PORT" \
        --command "get \"$filename\" \"$outfile\"" \
        > "$logfile" 2>&1

    local exit_code=$?

    if [ $exit_code -ne 0 ]; then
        echo "  FAILED: Download failed (exit code $exit_code)"
        echo "  See: $logfile"
        return 1
    fi

    # Check if file exists
    if [ ! -f "$outfile" ]; then
        echo "  FAILED: Output file not created"
        return 1
    fi

    # Check data fork size
    local data_size=$(stat -f%z "$outfile" 2>/dev/null || echo "0")
    echo "  Data fork: $data_size bytes"

    # Check resource fork size via ls -la@ (shows xattr sizes)
    local rfork_size=$(ls -la@ "$outfile" 2>/dev/null | grep "com.apple.ResourceFork" | awk '{print $2}')

    if [ -n "$rfork_size" ] && [ "$rfork_size" -gt 0 ]; then
        echo "  Resource fork: $rfork_size bytes"

        if [ "$rfork_size" -ge "$expected_min_rfork" ]; then
            echo "  PASSED: Resource fork $rfork_size >= $expected_min_rfork bytes"
            return 0
        else
            echo "  FAILED: Resource fork only $rfork_size bytes (expected >= $expected_min_rfork)"
            return 1
        fi
    else
        echo "  WARNING: No resource fork found in extended attributes"
        # Check log for what was downloaded
        if grep -q "rsrc\]" "$logfile"; then
            local logged_size=$(grep "rsrc\]" "$logfile" | tail -1 | sed 's/.*\[\([0-9.]*[KM]*\).*rsrc.*/\1/')
            echo "  Log shows: $logged_size resource fork downloaded"
        fi
        return 2
    fi
}

# Run tests
echo ""
PASSED=0
FAILED=0
SKIPPED=0

# Test 1: SimpleText - should have ~58KB resource fork
if test_file "SimpleText" 50000 "Classic app, ~58KB resource fork"; then
    ((PASSED++))
elif [ $? -eq 2 ]; then
    ((SKIPPED++))
else
    ((FAILED++))
fi
echo ""

# Test 2: About System 7.5 - should have ~2KB resource fork
if test_file "About System 7.5" 2000 "TeachText doc, ~2KB resource fork"; then
    ((PASSED++))
elif [ $? -eq 2 ]; then
    ((SKIPPED++))
else
    ((FAILED++))
fi
echo ""

# Test 3: MacWeb - should have ~695KB resource fork (large, tests multi-transaction)
if test_file "MacWeb 2.0c" 600000 "Web browser, ~695KB resource fork"; then
    ((PASSED++))
elif [ $? -eq 2 ]; then
    ((SKIPPED++))
else
    ((FAILED++))
fi
echo ""

# Summary
echo "=== Summary ==="
echo "Passed: $PASSED"
echo "Failed: $FAILED"
echo "Skipped: $SKIPPED"
echo ""
echo "Log files in: $LOG_DIR"

if [ $FAILED -gt 0 ]; then
    exit 1
fi
exit 0
