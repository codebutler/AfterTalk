# syntax=docker/dockerfile:1.7
# Multi-stage headless AfterTalk daemon image (Ubuntu 24.04 + Swift 6.4).
#
# Build:
#   docker build -f deploy/docker/Dockerfile -t aftertalk-daemon:latest .
#
# Run (host networking required for EtherTalk / Bonjour / LToUDP / NetBoot):
#   docker run --rm --network host --cap-add NET_RAW --cap-add NET_BIND_SERVICE \
#     -v aftertalk-config:/etc/aftertalk \
#     -v aftertalk-state:/var/lib/aftertalk \
#     -v /srv/shares:/srv/shares \
#     aftertalk-daemon:latest

FROM swift:6.4.4-noble AS builder
WORKDIR /src

RUN apt-get update && apt-get install -y --no-install-recommends \
    cmake \
    libpcap-dev \
    ninja-build \
    pkg-config \
    && rm -rf /var/lib/apt/lists/*

COPY Package.swift Package.resolved ./
COPY Packages ./Packages
COPY Sources ./Sources
COPY Tests ./Tests

RUN swift build -c release --product aft --disable-index-store

FROM ubuntu:24.04 AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    cups-client \
    ghostscript \
    libatomic1 \
    libcurl4 \
    libpcap0.8 \
    libstdc++6 \
    libxml2 \
    tzdata \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /src/.build/release/aft /usr/local/bin/aft
COPY --from=builder /usr/lib/swift/linux /usr/lib/swift/linux

RUN echo "/usr/lib/swift/linux" > /etc/ld.so.conf.d/swift.conf && ldconfig \
    && mkdir -p /etc/aftertalk /var/lib/aftertalk /srv/shares \
    && chmod 0700 /etc/aftertalk /var/lib/aftertalk

# Trusted peers, the identity for peers and the file IDs of shared folders are in the home folder. It has
# to be in a volume, or a new container starts without them. aft takes it from /etc/passwd, not from HOME.
RUN sed -i 's|^\(root:.*\):/root:|\1:/var/lib/aftertalk:|' /etc/passwd \
    && getent passwd root | grep -q ':/var/lib/aftertalk:'

ENV AFTERTALK_DAEMON_CONFIG=/etc/aftertalk/daemon.json HOME=/var/lib/aftertalk
VOLUME ["/etc/aftertalk", "/var/lib/aftertalk", "/srv/shares"]

ENTRYPOINT ["/usr/local/bin/aft", "daemon", "run", "--config", "/etc/aftertalk/daemon.json", "--auto-init"]
