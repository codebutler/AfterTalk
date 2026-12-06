# Dockerfile for building and testing AfterTalk on Linux
# Usage: docker build -t aftertalk-linux-test .

FROM swift:6.2

WORKDIR /app

# Copy package manifests first to leverage Docker layer caching
COPY Package.swift Package.resolved ./
RUN swift package resolve

# Copy source and test files
COPY Libraries/ ./Libraries/
COPY Apps/AfterTalkCLI/ ./Apps/AfterTalkCLI/
COPY Tests/ ./Tests/

# Build and run the full test suite (fails the build if any test fails)
RUN swift build && swift test
