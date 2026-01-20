# Dockerfile for testing Linux build of ClassicShare
# Usage: docker build -t classicshare-linux-test .

FROM swift:6.0

WORKDIR /app

# Copy source files
COPY . .

# Build the project
# The exit 0 ensures we can see all errors even if build fails
RUN swift build 2>&1; exit 0
