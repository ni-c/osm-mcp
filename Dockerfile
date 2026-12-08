# Build stage
#
# node:26-alpine is the ACTIVE LTS line, not the newest tag — roughly half of all
# Node majors never become LTS, so "newest" and "supported" are different things.
# Only the major belongs in this note. A patch version written here would be
# falsified by the next digest bump, which would arrive red for a reason nobody
# needs to act on. CI checks the claim instead, on every run
# (.github/scripts/check-base-image-pin.sh): `node:lts-alpine` and
# `node:26-alpine` must resolve to the same digest, and the digest pinned below
# must be a Node 26 image. The day 26 leaves LTS, that fails.
FROM node:26-alpine@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --ignore-scripts
COPY tsconfig.json ./
COPY src ./src
RUN npm run build && npm prune --omit=dev --ignore-scripts

# Runtime
FROM node:26-alpine@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb

# The pinned base ships openssl 3.5.9-r0, which has CVE-2026-124709 (HIGH).
# Named packages rather than `apk upgrade`, so the rest of the image stays
# what the digest says. The marker is read by
# .github/scripts/check-base-image-workarounds.sh, which fails CI once the
# base digest carries 3.5.9-r2 itself; marker and RUN line go in that change.
# base-image-workaround: CVE-2026-124709 libcrypto3>=3.5.9-r2 libssl3>=3.5.9-r2
RUN apk add --no-cache --upgrade libcrypto3 libssl3
WORKDIR /app
ENV NODE_ENV=production

# The runtime only ever executes `node dist/index.js` — remove the bundled npm,
# and the yarn and corepack the base image ships beside it, instead of chasing
# CVEs in their vendored dependencies.
RUN rm -rf /usr/local/lib/node_modules/npm /usr/local/bin/npm /usr/local/bin/npx \
    /usr/local/lib/node_modules/corepack /usr/local/bin/corepack \
    /opt/yarn-v* /usr/local/bin/yarn /usr/local/bin/yarnpkg

COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/dist ./dist
# The server reports its version from package.json at runtime; the lockfile
# stays out of the image.
COPY package.json ./

# Ownership proof for the MCP Registry: must match server.json's name exactly.
LABEL io.modelcontextprotocol.server.name="io.github.ni-c/osm-mcp"

# Drop root: the node image ships an unprivileged `node` user (uid 1000).
USER node

# stdio transport only — no port, no healthcheck. The server needs no
# credentials at all; ORS_API_KEY merely switches the routing engine.
ENTRYPOINT ["node", "dist/index.js"]
