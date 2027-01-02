# syntax=docker/dockerfile:1.7
# The headless AfterTalk daemon. Releases publish it as ghcr.io/codebutler/aftertalk.
#
# Build it from this source code (Swift compiles for a while):
#   docker build -f deploy/docker/Dockerfile -t ghcr.io/codebutler/aftertalk .
#
# Releases put the Linux programs they have already built into it instead. The build context is then the
# folder with the archives AfterTalk-CLI-<version>-linux-<x86_64|aarch64>.tar.gz:
#   docker build -f deploy/docker/Dockerfile --build-arg AFT_FROM=release --build-arg VERSION=1.0.0 dist/linux
#
# Run (host networking is required for EtherTalk / Bonjour / LToUDP / NetBoot):
#   docker run -d --name aftertalk-daemon --network host --cap-add NET_RAW --cap-add NET_BIND_SERVICE \
#     -v aftertalk_config:/etc/aftertalk \
#     -v aftertalk_state:/var/lib/aftertalk \
#     -v /srv/shares:/srv/shares \
#     ghcr.io/codebutler/aftertalk
#
# NET_RAW and host networking are only needed for the raw-frame transports (EtherTalk AF_PACKET,
# LToUDP/Bonjour/SLP multicast, NetBoot). A TCP/IP-only deployment (AFP over DSI on 548, MacIP) needs
# neither: drop NET_RAW, replace `--network host` with a bridge network publishing just the ports you
# serve (e.g. `-p 548:548`), and keep NET_BIND_SERVICE only to bind ports below 1024. This narrows the
# container's reach to the services you actually expose.

# Where aft comes from, "source" or "release". Docker only builds the stage that is used.
ARG AFT_FROM=source

FROM swift:6.4.4-noble AS aft-source
WORKDIR /src

COPY Package.swift Package.resolved ./
COPY Packages ./Packages
COPY Sources ./Sources
COPY Tests ./Tests

RUN swift build -c release --product aft --static-swift-stdlib --disable-index-store \
    && install -D -m 0755 .build/release/aft /out/bin/aft

COPY LICENSE /out/share/doc/aftertalk/copyright

FROM ubuntu:24.04 AS aft-release
ARG VERSION
WORKDIR /in

COPY AfterTalk-CLI-*.tar.gz ./

# build-info.json tells `aft update` that a new version comes as a new image.
RUN tar -xzf "AfterTalk-CLI-${VERSION:?}-linux-$(uname -m).tar.gz" --strip-components=1 \
    && install -D -m 0755 bin/aft /out/bin/aft \
    && install -D -m 0644 LICENSE /out/share/doc/aftertalk/copyright \
    && mkdir -p /out/share/aftertalk \
    && printf '{ "version": "%s", "channel": "docker" }\n' "$VERSION" > /out/share/aftertalk/build-info.json

FROM aft-${AFT_FROM} AS aft

FROM ubuntu:24.04 AS runtime

# GitHub uses the source label to connect the image to the repository.
LABEL org.opencontainers.image.source="https://github.com/codebutler/AfterTalk" \
      org.opencontainers.image.title="AfterTalk" \
      org.opencontainers.image.description="Headless AfterTalk daemon: file sharing, printing and other services for classic Macs" \
      org.opencontainers.image.licenses="MIT"

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    cups-client \
    ghostscript \
    libcurl4 \
    libstdc++6 \
    tzdata \
    && rm -rf /var/lib/apt/lists/*

RUN mkdir -p /etc/aftertalk /var/lib/aftertalk /srv/shares \
    && chmod 0700 /etc/aftertalk /var/lib/aftertalk

# Trusted peers, the identity for peers and the file IDs of shared folders are in the home folder. It has
# to be in a volume, or a new container starts without them. aft takes it from /etc/passwd, not from HOME.
RUN sed -i 's|^\(root:.*\):/root:|\1:/var/lib/aftertalk:|' /etc/passwd \
    && getent passwd root | grep -q ':/var/lib/aftertalk:'

COPY --from=aft /out/ /usr/local/

ENV AFTERTALK_DAEMON_CONFIG=/etc/aftertalk/daemon.json HOME=/var/lib/aftertalk
VOLUME ["/etc/aftertalk", "/var/lib/aftertalk", "/srv/shares"]

ENTRYPOINT ["/usr/local/bin/aft", "daemon", "run", "--config", "/etc/aftertalk/daemon.json", "--auto-init"]
