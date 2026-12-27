# Deploying VPNTunnel

Operator guide for the container deploy on `vault`: the release pipeline, the
host layout, rotation, rollback, and the log streams. For what the service *is*
and how to use it as a client, see [README.md](./README.md).

## Pipeline

This repository builds and publishes the image. It does not deploy. The vault
repository (`services/vpntunnel/`) holds the compose file, pins the image by
digest, and deploys with its `make deploy`.

- **CI** — every push to `main` or `dev` and every PR against them runs
  `.github/workflows/ci.main.yml`. Lint + tests + sanity `go build`. No image.
- **Release** — every `v*` tag push runs `.github/workflows/release.yml`: lint +
  tests of the tagged commit, then `docker build` from the `Dockerfile` and a push
  of `ghcr.io/prorochestvo/vpntunnel:<tag>`. The job has `contents: read` and
  `packages: write`, logs in to GHCR with `GITHUB_TOKEN`, sets the
  `org.opencontainers.image.source` label, and prints the image digest in the log
  and the job summary. There is no SSH step and no GitHub Environment.
- **Deploy** — copy the printed `ghcr.io/prorochestvo/vpntunnel@sha256:...`
  digest into `services/vpntunnel/compose.yml` in the vault repository, then run
  `make deploy` there. A release is therefore two steps: a tag here, and a digest
  bump there.

The first push of a package creates it as private. Make
`ghcr.io/prorochestvo/vpntunnel` public once (GitHub → Packages → Package
settings), so that vault pulls it without a credential.

## The image

- Multi-stage `Dockerfile`: `CGO_ENABLED=0` build, final stage
  `gcr.io/distroless/static-debian12:nonroot`, `USER 10001:10001`, entrypoint
  `/vpntunnel`.
- Nothing secret is baked in. Config, tokens and tunnel `.conf` files are mounted.
- The container runs with a read-only rootfs, `cap_drop: [ALL]`,
  `no-new-privileges` and `mem_limit: 128m`. Writable paths are `/tmp` (tmpfs),
  `/data/state` and `/data/logs`.
- The daemon requires its token files to be owned by the process UID, so the
  mounted `configs/` tree is owned by `10001`.

Check an image locally:

```bash
docker build -t vpntunnel:local .
docker run --rm --read-only --cap-drop ALL --user 10001 vpntunnel:local -h
```

## Host layout (vault)

| Path | Purpose |
|---|---|
| `/opt/vault/state/vpntunnel/` | Root-only seeds: `auth/{token,proxy_token,admin_token,tunnel-id.key}`, `tunnels/*.conf`, `telegram.env` (`VPNTUNNEL_TELEGRAMBOT_DSN` only). |
| run dir `configs/` | Rebuilt by the vault apply script from the seeds and `services/vpntunnel/proxy.json`. Mounted read-only at `/etc/vpntunnel`. |
| `/var/lib/vault/vpntunnel/state` | `async.db`, mounted at `/data/state`. Not backed up. |
| `/var/lib/vault/vpntunnel/logs` | `access.log`, mounted at `/data/logs`. |

Ports: the proxy listens on `10.77.0.1:17400` (WireGuard peers only, container
port `7788`); the API listens on `127.0.0.1:8888`. Neither is public. The public
API hostname is a Cloudflare Tunnel ingress to `http://127.0.0.1:8888`, plain
HTTP: TLS on a loopback hop gives no authentication, and `-tls-cert-dir` needs a
writable directory, which the read-only rootfs forbids.

The daemon reads `proxy.json`, the tokens and the tunnel files only at startup.
The vault apply script recreates the container when their hash changes. To change
a secret or a tunnel, edit the seed on vault, then run `make deploy` in the vault
repository.

`tunnel-id.key` must exist in the seed. If it is lost, every tunnel ID changes.
Keep the owner's copy, see [Security](./README.md#security).

## Session budget

The Mullvad account allows 5 concurrent sessions and this service may use at most
2. The vault apply script recreates the container with stop-then-start, which is
break-before-make. Never run two replicas, and never run the old host and vault
together.

## Debugging

```bash
docker ps --filter name=vpntunnel
journalctl CONTAINER_NAME=vpntunnel --since '10 minutes ago'
# health, from vault; keep the token out of shell history (header file, mode 0400)
curl -sS -H @/root/vpntunnel-admin.hdr http://127.0.0.1:8888/v1/admin/health
```

## Rotating the exit

`POST /v1/admin/rotate` asks the always-on streaming supervisor to swap its
current WireGuard exit for a fresh random one, without a restart. The default
(gated) form only rotates once no streaming client sessions are in flight;
`?force=true` rotates immediately and drops whatever is in flight. No
scheduler is installed: the old cron job is retired. Call it by hand when needed.

```bash
# gated: rotates only when no streaming client sessions are in flight.
curl -X POST -H @/root/vpntunnel-admin.hdr http://127.0.0.1:8888/v1/admin/rotate

# forced: rotates immediately.
curl -X POST -H @/root/vpntunnel-admin.hdr "http://127.0.0.1:8888/v1/admin/rotate?force=true"
```

Response bodies:

```json
{"status": "rotated", "country": "se"}
{"status": "skipped_active", "active_sessions": 2}
{"status": "unavailable"}
```

`rotated` — the exit was swapped. `skipped_active` — streaming sessions are in
flight; retry later or pass `?force=true`. `unavailable` — no streaming device was
live (mid-reconnect), the new exit failed to come up, or the daemon was shutting
down.

The call returns after a full break-before-make-plus-settle sequence of roughly
15-20 seconds. Do not call it more often than about once a minute.

## Rollback

Put the previous image digest back into `services/vpntunnel/compose.yml` in the
vault repository and run `make deploy`. Old tags stay in GHCR, so any earlier
release can be pinned again. To publish a fix, push a new tag; never re-push an
existing one.

## Local smoke test

```bash
make build
./build/vpntunnel -config ./configs/proxy.json
# in another terminal:
curl -sS -H "X-Vpntunnel-Token: $(cat ./configs/auth/admin_token)" \
  http://127.0.0.1:8888/v1/admin/health | jq .
# expected: {"status":"ok","tunnels":[{"id":"...","healthy":true,"handshake_age_seconds":N}]}
```

`make examination` runs the same checks plus the role/routing contract against a
locally running daemon. It is a local sanity check only.

## Observability

The daemon emits two log streams:

**Operational log** (stdout → the Docker `journald` log driver on vault):

- Lifecycle: startup, config load, tunnel handshake, graceful shutdown.
- Auth failures: `client_addr`, `method`, `target`, `reason` (one of
  `missing`, `wrong_scheme`, `wrong_token`, `malformed`). **Never** the
  token itself.
- **Auth bypass (loopback)**. One line per request when `auth` is configured and
  the client connects from `127.0.0.0/8` or `::1`. Shape: `msg="auth bypassed"`,
  fields `reason=loopback`, `client_addr=<RemoteAddr>`. Expected during normal
  local use; spot-check `client_addr` if you see unexpectedly high volume —
  every value must be an actual loopback address, since the log line only
  fires when `isLoopbackRemote` returns true.

```bash
journalctl CONTAINER_NAME=vpntunnel -f
```

**Access log** (rotating JSONL file via lumberjack):

```json
{
  "ts": "2026-06-08T12:34:56Z",
  "method": "CONNECT",
  "target": "example.com:443",
  "client_addr": "127.0.0.1:54321",
  "status_code": 200,
  "bytes_in": 1234,
  "bytes_out": 5678,
  "duration_ms": 142,
  "upstream_error": ""
}
```

```bash
tail -F /var/lib/vault/vpntunnel/logs/access.log
```

The access log has no `Authorization` or `Proxy-Authorization` field by
design. The Bearer token never appears in any log stream.

**Health endpoint** — `GET /v1/admin/health` on `api.listen` (in the container
`0.0.0.0:8888`, published on vault as `127.0.0.1:8888`) returns the aggregated multi-tunnel health snapshot.
Requires the `X-Vpntunnel-Token` header with the admin token — there is no
loopback bypass on the API server. The API is plain HTTP unless the daemon was
started with `-tls-cert-dir`. The container does not pass that flag: TLS ends at
Cloudflare and cloudflared forwards plain HTTP over loopback.

Response body shape:

```json
{
  "status": "ok",
  "tunnels": [
    {"id": "se-sto-wg-001", "healthy": true,  "handshake_age_seconds": 42},
    {"id": "de-ber-wg-001", "healthy": false, "handshake_age_seconds": -1}
  ]
}
```

`status` values: `ok` (all tunnels healthy, HTTP 200), `degraded` (some healthy,
HTTP 200 — automation must parse the body), `down` (none healthy or empty pool, HTTP 503).
`handshake_age_seconds` is `-1` when no handshake has been observed or an error
occurred reading tunnel state. The staleness threshold is a fixed 180s (not
configurable).
