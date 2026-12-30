# syntax=docker/dockerfile:1.7
# Multi-stage headless AfterTalk daemon image (Ubuntu 24.04 + Swift 6.2).
#
# Build:
#   docker build -f deploy/docker/Dockerfile -t aftertalk-daemon:latest .
#
# Run (host networking required for EtherTalk / Bonjour / LToUDP / NetBoot):
#   docker run --rm --network host --cap-add NET_RAW --cap-add NET_BIND_SERVICE \
#     -v aftertalk-config:/etc/aftertalk \
#     -v /srv/shares:/srv/shares \
#     aftertalk-daemon:latest

FROM swift:6.2.3-noble AS builder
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
    && mkdir -p /etc/aftertalk /srv/shares && chmod 0700 /etc/aftertalk

ENV AFTERTALK_DAEMON_CONFIG=/etc/aftertalk/daemon.json
VOLUME ["/etc/aftertalk", "/srv/shares"]

ENTRYPOINT ["/usr/local/bin/aft", "daemon", "run", "--config", "/etc/aftertalk/daemon.json", "--auto-init"]
