#!/bin/bash
# Test script for AFP server
# Usage: ./test-afp-server.sh [interface]
# Default interface: en0

SERVER_INTERFACE="${1:-en0}"
CLIENT_INTERFACE="en0"

# Check if server interface exists
if ! ifconfig "$SERVER_INTERFACE" > /dev/null 2>&1; then
    echo "Error: Server interface $SERVER_INTERFACE not found."
    echo "Available interfaces:"
    ifconfig | grep -E '^[a-z]' | cut -d: -f1 | grep -E '^(en|vmenet|bridge)' | head -10
    exit 1
fi

# Create test volume
mkdir -p /tmp/test_afp_volume
echo "Test file content $(date)" > /tmp/test_afp_volume/TestFile.txt
mkdir -p /tmp/test_afp_volume/SubFolder

echo "=== Starting AFP Server on $SERVER_INTERFACE ==="
.build/debug/csafp --debug afp serve \
    --name "Test" \
    --volume "/tmp/test_afp_volume:Test" \
    --transport ethertalk \
    --interface "$SERVER_INTERFACE" \
    --local-node 128 &

SERVER_PID=$!
echo "Server PID: $SERVER_PID"

# Wait for server to start
sleep 2

echo ""
echo "=== Testing with client on $CLIENT_INTERFACE ==="
echo ""

# Run client to connect and list files
.build/debug/csafp --debug afp connect \
    --host 65280.128.250 \
    --interface "$CLIENT_INTERFACE" \
    --transport ethertalk \
    --command ls || echo "Client exited with error"

# Clean up server
echo ""
echo "=== Stopping server ==="
kill $SERVER_PID 2>/dev/null || true
wait $SERVER_PID 2>/dev/null || true
echo "Done."
