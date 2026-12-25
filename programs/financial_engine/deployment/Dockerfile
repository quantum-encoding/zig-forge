# Multi-stage build for Quantum Synapse Engine
#
#   docker build -f programs/financial_engine/deployment/Dockerfile .     # from the repository's root
#
# DOES NOT BUILD: src/multi_tenant_engine.zig has not been moved to Zig 0.17. See "What does not
# build with Zig 0.17" in ../README.md.
# Stage 1: Builder
FROM ubuntu:22.04 AS builder

# Install build dependencies
RUN apt-get update && apt-get install -y \
    curl \
    patch \
    xz-utils \
    build-essential \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Install the forge's Zig: the official 0.17.0, checked by checksum, with the forge's patches
WORKDIR /opt
COPY scripts/patch-zig-0.17.sh scripts/zig-toolchain.sh scripts/sha256.sh scripts/zig-0.17.0-*.patch /opt/scripts/
RUN /opt/scripts/patch-zig-0.17.sh --prefix /opt/zig

ENV PATH="/opt/zig:${PATH}"

# Copy source code
WORKDIR /build
COPY programs/financial_engine/src/ ./src/

# Build the engine with optimizations
RUN zig build-exe src/multi_tenant_engine.zig -lc \
    -O ReleaseSafe \
    -femit-bin=quantum-synapse-engine

# Stage 2: Runtime (distroless for security)
FROM gcr.io/distroless/cc-debian12:nonroot

# Labels for container metadata
LABEL org.opencontainers.image.title="Quantum Synapse Engine" \
      org.opencontainers.image.description="Production-grade multi-tenant algorithmic trading platform" \
      org.opencontainers.image.vendor="Quantum Encoding Ltd" \
      org.opencontainers.image.version="1.0.0" \
      org.opencontainers.image.created="2025-01-11" \
      maintainer="engineering@quantumencoding.com"

# Create necessary directories
WORKDIR /app

# Copy the binary from builder
COPY --from=builder /build/quantum-synapse-engine /app/quantum-synapse-engine

# Copy configuration
COPY programs/financial_engine/config/production.json /app/config/production.json

# Create volume mount points for persistent data
VOLUME ["/var/log/quantum-synapse", "/var/lib/quantum-synapse"]

# Health check endpoint
EXPOSE 8080

# Prometheus metrics endpoint
EXPOSE 9090

# Set user to non-root for security
USER nonroot:nonroot

# Health check
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD ["/app/quantum-synapse-engine", "--health-check"]

# Default configuration file path
ENV QSE_CONFIG_PATH=/app/config/production.json

# Runtime configuration via environment variables
ENV APCA_API_KEY_ID="" \
    APCA_API_SECRET_KEY="" \
    QSE_LOG_LEVEL="info" \
    QSE_ENVIRONMENT="production"

# Entrypoint
ENTRYPOINT ["/app/quantum-synapse-engine"]

# Default arguments (can be overridden)
CMD ["--config", "/app/config/production.json"]