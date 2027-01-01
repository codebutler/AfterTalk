#!/usr/bin/env bash
#
# test-docker-image.sh: start a container from an image of the AfterTalk daemon and check that it works.
#
# Usage: ./scripts/test-docker-image.sh <image> [version]
#
# With a version, the image must also say that it is this version and that it came from Docker.

set -euo pipefail

IMAGE="$1"
VERSION="${2:-}"
NAME="aftertalk-image-test-$$"
PLATFORM="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$IMAGE")"

cleanup() {
  docker rm -fv "$NAME" >/dev/null 2>&1 || true
  docker volume rm "${NAME}-config" "${NAME}-state" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
  echo "Error: $*" >&2
  docker logs "$NAME" >&2 || true
  exit 1
}

# Without a network: a test must not reach old Macs or public relays.
start() {
  docker run -d --name "$NAME" --platform "$PLATFORM" --network none \
    --cap-add NET_RAW --cap-add NET_BIND_SERVICE \
    -v "${NAME}-config:/etc/aftertalk" -v "${NAME}-state:/var/lib/aftertalk" "$IMAGE" >/dev/null
  for _ in $(seq 60); do
    if docker exec "$NAME" aft daemon status >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  fail "The daemon did not start."
}

echo "==> Testing ${IMAGE} (${PLATFORM})"
if docker run --rm --platform "$PLATFORM" --entrypoint ldd "$IMAGE" /usr/local/bin/aft | grep "not found"; then
  echo "Error: aft needs libraries that the image does not have." >&2
  exit 1
fi

start
docker exec "$NAME" aft daemon config add-service afp_server --config-json '{
  "server_name": "Image Test", "enable_tcp": true, "tcp_port": 5548, "allow_guest": true,
  "volumes": [{"local_path": "/srv/shares", "name": "Shares"}]}' >/dev/null
docker exec "$NAME" sh -c 'echo hello > /srv/shares/hello.txt'

# A new container with the same volumes has the settings of the old one.
docker rm -fv "$NAME" >/dev/null
start
docker exec "$NAME" sh -c 'echo hello > /srv/shares/hello.txt'
listing=""
for _ in $(seq 30); do
  listing="$(docker exec "$NAME" aft afp connect --host 127.0.0.1 --port 5548 --volume Shares --command ls 2>&1 || true)"
  if grep -q "hello.txt" <<<"$listing"; then
    break
  fi
  sleep 1
done
grep -q "hello.txt" <<<"$listing" || fail "The shared folder can't be opened: ${listing}"

if [[ -n "$VERSION" ]]; then
  info="$(docker exec "$NAME" cat /usr/local/share/aftertalk/build-info.json)"
  [[ "$(jq -r '.version + " " + .channel' <<<"$info")" == "${VERSION} docker" ]] || fail "Wrong build-info.json: ${info}"
fi
echo "  OK: ${IMAGE} starts, keeps its settings and shares a folder."
