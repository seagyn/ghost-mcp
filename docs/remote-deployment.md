# Remote deployment (HTTP)

ghost-mcp speaks MCP over stdio, which is all a local client needs. Hosted
agents and other remote MCP clients usually need an HTTPS URL instead. This
guide runs the server in Docker behind
[supergateway](https://github.com/supercorp-ai/supergateway), which bridges
stdio to MCP's Streamable HTTP transport, and puts an authenticating HTTPS
reverse proxy in front of it.

```
MCP client ──HTTPS + bearer token──► reverse proxy ──HTTP, localhost──► container
                                                                         supergateway
                                                                           └─ stdio ─► node build/server.js ──► Ghost Admin API
```

## Read this first

- **The container has no authentication.** Anyone who can reach port 8000 gets
  every tool, with your Ghost Admin key behind it. Bind it to localhost and
  only expose it through a proxy that checks a credential (step 4).
- **The Admin key cannot be scoped** (see the README). Anything reachable over
  HTTP can do whatever the registered tools allow. If a deployment should not
  see subscriber data, add `members_browse`, `members_read`, `members_add` and
  `members_edit` to `DENIED_TOOLS` in `src/policy.ts` before building. The
  guard test still runs during the image build.
- **One container serves one Ghost site.** Run one per site, each with its own
  key and its own client credential.
- **Logs contain request bodies.** supergateway at `--logLevel info` logs
  every JSON-RPC message, including post content. Rotate the logs (the compose
  example does), or set `--logLevel none`.

## 1. Create a Ghost integration

In Ghost Admin, go to **Settings → Integrations → Add custom integration**
and copy the **Admin API key** (`<id>:<secret>`). Use one integration per
deployment, so you can revoke a single client instantly by deleting it.

## 2. Build the image

```sh
docker build -t ghost-mcp:local .
```

The build compiles the TypeScript, runs `scripts/check-denied-tools.mjs`
against the built server, and fails if a denied tool is reachable. The
supergateway version is pinned with a build argument:
`--build-arg SUPERGATEWAY_VERSION=4.4.0`.

## 3. Run it

With Compose (recommended): copy `docker-compose.example.yml` to
`docker-compose.yml`, edit the site URLs, and put the keys in `.env`
(`chmod 600 .env`):

```sh
docker compose up -d
docker compose ps        # turns "healthy" after the first 60s check
```

Or with a single container:

```sh
docker run -d --name ghost-mcp --restart unless-stopped \
  --read-only --tmpfs /tmp --security-opt no-new-privileges:true \
  -p 127.0.0.1:8611:8000 \
  -e GHOST_API_URL=https://yoursite.example.com \
  --env-file ghost-mcp.env \
  ghost-mcp:local
```

Here `ghost-mcp.env` holds `GHOST_ADMIN_API_KEY=<id>:<secret>`. Using
`--env-file` instead of `-e` keeps the key out of your shell history and out
of `ps`.

Endpoints inside the container:

| Path | Purpose |
| --- | --- |
| `/mcp` | MCP Streamable HTTP endpoint |
| `/healthz` | Returns `ok`. Shows only that supergateway is up; it does not contact Ghost. |

`GHOST_API_VERSION` defaults to `v5.0` in the image. Leave it there even on
Ghost 6 (see the README).

## 4. HTTPS and authentication with a reverse proxy

Any proxy that terminates TLS and checks a credential works. This nginx
example checks one random bearer token per site, and serves several sites
under one hostname by path.

Generate the tokens with `openssl rand -hex 32`. Keep them in a root-only
file, `/etc/nginx/snippets/ghost-mcp-tokens.conf` (`chmod 600`), which nginx
includes at `http` level:

```nginx
# 64-character tokens overflow the default map hash bucket size.
map_hash_bucket_size 128;
map $http_authorization $ghost_mcp_site_a_ok { default 0; "Bearer <token-a>" 1; }
map $http_authorization $ghost_mcp_site_b_ok { default 0; "Bearer <token-b>" 1; }
```

The site configuration:

```nginx
include /etc/nginx/snippets/ghost-mcp-tokens.conf;

server {
    listen 443 ssl;
    server_name mcp.example.com;
    # ssl_certificate / ssl_certificate_key: e.g. certbot --nginx -d mcp.example.com

    # Streamable HTTP answers with server-sent events: do not buffer them,
    # and allow long-lived streams.
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_set_header Host $host;
    proxy_buffering off;
    proxy_cache off;
    proxy_read_timeout 1h;
    proxy_send_timeout 1h;
    client_max_body_size 20m;

    location = /site-a/mcp {
        if ($ghost_mcp_site_a_ok = 0) { return 401; }
        proxy_pass http://127.0.0.1:8611/mcp;
    }
    location = /site-b/mcp {
        if ($ghost_mcp_site_b_ok = 0) { return 401; }
        proxy_pass http://127.0.0.1:8612/mcp;
    }

    # Optional, unauthenticated, for an uptime monitor.
    location = /site-a/healthz { proxy_pass http://127.0.0.1:8611/healthz; }
    location = /site-b/healthz { proxy_pass http://127.0.0.1:8612/healthz; }

    location / { return 404; }
}
```

Run `nginx -t` before reloading. With an invalid config, `systemctl reload`
leaves the old config running and does not tell you.

For an uptime monitor, point it at `/healthz`, not at an MCP `initialize`.
Each initialized session starts a ghost-mcp child process that lives until
the client sends `DELETE` or the session times out (1 hour in this image),
so a check every few minutes piles up processes.

## 5. Verify

Without a token you should get `401`:

```sh
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://mcp.example.com/site-a/mcp
```

With a token: initialize a session, then list the tools.

```sh
URL=https://mcp.example.com/site-a/mcp
TOKEN=<token-a>
H=(-H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'
   -H 'Accept: application/json, text/event-stream')

SID=$(curl -s -D - -o /dev/null "${H[@]}" "$URL" -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}' \
  | awk 'tolower($1)=="mcp-session-id:"{print $2}' | tr -d '\r')

curl -s -o /dev/null "${H[@]}" -H "Mcp-Session-Id: $SID" "$URL" -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'
curl -s "${H[@]}" -H "Mcp-Session-Id: $SID" "$URL" -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
curl -s "${H[@]}" -H "Mcp-Session-Id: $SID" "$URL" -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"posts_browse","arguments":{"limit":1}}}'
curl -s -o /dev/null -X DELETE "${H[@]}" -H "Mcp-Session-Id: $SID" "$URL"   # end the session
```

The `posts_browse` call proves that the key and the site URL work. Check that
`tools/list` contains no `_delete`, `webhooks_` or `invites_` tool.

## 6. Connect a client

Give the client the HTTPS URL (`https://mcp.example.com/site-a/mcp`), the
transport (Streamable HTTP), and bearer authentication with the site's token.
Clients that only support the older SSE transport need supergateway's SSE
output instead (`--outputTransport sse`).

Approval tiers that work well: let the read tools and the `*_draft_*` tools
run without confirmation, and keep `posts_add`, `posts_edit`, `pages_add`
and `pages_edit` behind human approval, because they can publish.

## Updating and revoking

- **Update:** pull, `docker compose build`, then `docker compose up -d`. The
  guard test runs again during the build.
- **Rotate a client token:** change it in the nginx snippet, run
  `nginx -t && systemctl reload nginx`, then update the client.
- **Revoke Ghost access:** delete the integration in Ghost Admin. The key
  stops working immediately, wherever it was copied.
