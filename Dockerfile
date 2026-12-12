# Remote (HTTP) deployment image: ghost-mcp behind supergateway.
#
# ghost-mcp itself only speaks MCP over stdio. supergateway runs it as a child
# process and exposes it over Streamable HTTP, so remote MCP clients can reach
# it. See docs/remote-deployment.md before exposing this to a network: the
# container has no authentication of its own.

FROM node:22-alpine AS build
WORKDIR /src
COPY package.json package-lock.json tsconfig.json ./
COPY src ./src
COPY types ./types
COPY scripts ./scripts
# `npm ci` runs `prepare`, which builds. The guard test then starts the real
# server and fails the image build if a denied tool is reachable.
RUN npm ci \
 && node scripts/check-denied-tools.mjs \
 && npm prune --omit=dev

FROM node:22-alpine
ARG SUPERGATEWAY_VERSION=4.4.0
RUN npm install -g "supergateway@${SUPERGATEWAY_VERSION}" \
 && npm cache clean --force
WORKDIR /app
COPY --from=build /src/package.json ./
COPY --from=build /src/build ./build
COPY --from=build /src/node_modules ./node_modules

USER node
# Must stay a v5.x value even on Ghost 6, see README.
ENV GHOST_API_VERSION=v5.0
EXPOSE 8000
HEALTHCHECK --interval=60s --timeout=5s \
  CMD wget -qO- http://127.0.0.1:8000/healthz >/dev/null || exit 1

# --stateful: one ghost-mcp child process per MCP session, reaped after
# --sessionTimeout ms of inactivity (here 1 hour).
CMD ["supergateway", \
     "--stdio", "node /app/build/server.js", \
     "--outputTransport", "streamableHttp", \
     "--stateful", "--sessionTimeout", "3600000", \
     "--port", "8000", \
     "--streamableHttpPath", "/mcp", \
     "--healthEndpoint", "/healthz", \
     "--logLevel", "info"]
