# syntax=docker/dockerfile:1

# --- toolchain stage ------------------------------------------------------
FROM debian:bookworm-slim AS toolchain

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl xz-utils ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Dev-build tarballs are eventually pruned from ziglang.org/builds; if this
# 404s, override with --build-arg ZIG_URL=... (and matching ZIG_SHA256)
# pointing at a community mirror (e.g. https://pkg.hexops.org/zig/).
ARG ZIG_VERSION=0.18.0-dev.1385+f20d3fbca
ARG ZIG_URL=https://ziglang.org/builds/zig-x86_64-linux-${ZIG_VERSION}.tar.xz
ARG ZIG_SHA256=0f309cc4209ec23d27da5755a187d77eee889c3c38eab9f3e30922d71e494c34
RUN curl -fsSL "$ZIG_URL" -o /tmp/zig.tar.xz \
    && if [ -n "$ZIG_SHA256" ]; then echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c -; fi \
    && tar -xJf /tmp/zig.tar.xz -C /opt \
    && rm /tmp/zig.tar.xz \
    && mv /opt/zig-* /opt/zig

ENV PATH="/opt/zig:${PATH}"

# --- dev stage (isolated local development, does not touch prod) ----------
FROM toolchain AS dev

RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /cache/zig /data && chmod 1777 /cache/zig /data

ENV ZIG_GLOBAL_CACHE_DIR=/cache/zig \
    PORT=8080 \
    DB_PATH=/data/jlpt.duckdb
WORKDIR /src
CMD ["zig", "build", "test"]

# --- build stage ----------------------------------------------------------
FROM toolchain AS build

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
# Fetches the pinned libduckdb release zip via build.zig.zon.
RUN zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-gnu

# The package manager extracts dependencies into ./zig-pkg (or the global
# cache on older builds); stage libduckdb.so for the runtime image.
RUN cp "$(find /src/zig-pkg /root/.cache/zig -name libduckdb.so 2>/dev/null | head -1)" /src/libduckdb.so

# --- runtime stage --------------------------------------------------------
FROM debian:bookworm-slim AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
    libstdc++6 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=build /src/libduckdb.so /usr/local/lib/
COPY --from=build /src/zig-out/bin/jlpt-mcp-server /usr/local/bin/
RUN ldconfig \
    && useradd --system --uid 10001 --home-dir /data app \
    && mkdir -p /data && chown app /data

USER app
VOLUME /data
ENV PORT=8080 \
    DB_PATH=/data/jlpt.duckdb
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=3s CMD bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/${PORT} && printf "GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" >&3 && grep -q " 200 " <&3'

CMD ["jlpt-mcp-server"]
