# Client guide: the `/v1/tunnels/{id}/proxy/...` route

This guide is for a client that sends requests through the public API
(`https://vpntunnel.seilbekskindirov.dev`) with the proxy-role token.

## One on-demand exit at a time

The daemon keeps at most one on-demand WireGuard device. This is the host session
budget (see `AGENTS.md`), not a tuning choice.

- A request to the tunnel id that is live now is served at once.
- A request to a different id waits. The scheduler waits until the live id has no
  active requests, then for the grace delay (`api.vpn.demand.grace`, default 10s).
  It tears the live device down, waits the settle delay
  (`api.vpn.demand.settle_delay`, default 15s), and builds the new device.
- A request to a tunnel id when no device is live waits for the settle delay and
  the build.

Expected latency of the first request to an id: about 17-20 s from a cold state,
about 27-30 s when another id was live. Later requests to the same id have no
extra delay. The device stays up for `api.vpn.demand.idle_ttl` (default 168h)
after the last request.

## Pick one tunnel id per run

- Get the catalog with `GET /v1/tunnels` (optionally `?country=se`).
- Choose one id and use it for the whole run. Store the id in the client
  configuration, so that each run uses the same exit.
- Do not alternate ids or countries inside a run. Each change costs the switch
  delay above and starts a new provider session.
- If several clients use the API, agree on one id. Clients with different ids
  block each other.

## Request shape

```
GET /v1/tunnels/<id>/proxy/https/<host>/<path>?<query>
X-Vpntunnel-Token: <proxy token>
X-Proxy-Timeout: 90s
User-Agent: <client user agent>
X-Proxy-Forward-Headers: Accept-Language
Accept-Language: en-US,en;q=0.9
```

- `X-Proxy-Timeout` bounds the whole request, including the wait for the device.
  The default (`api.vpn.timeout`, 30s) is too short for the first request after a
  switch. Use `90s`: it covers the switch and stays below the Cloudflare edge
  timeout of 100s. The maximum is `api.vpn.max_timeout` (default 5m).
- `Content-Type`, `Accept`, `Authorization` and `User-Agent` are forwarded
  without a request. Name every other header in `X-Proxy-Forward-Headers`.
- Each daemon response has `X-Request-Id`. Error replies from the daemon also have
  `X-Proxy-Error` and a JSON body `{"error": "<code>"}`.

## Error replies

| Status | `X-Proxy-Error` | Meaning | Client action |
|---|---|---|---|
| 400 | `unknown_tunnel` | The id is not in the catalog. | Get the catalog again and pick an id. |
| 400 | `timeout_too_large` | `X-Proxy-Timeout` is above the maximum. | Use a smaller value. |
| 503 | `tunnel_unavailable` | The device was not ready before the timeout, or its build failed. | Wait and retry the same id. |
| 502 | `upstream_connect_failed`, `upstream_dns_failed` | The upstream is not reachable through the exit. | Retry later. |
| 504 | `upstream_timeout` | The upstream did not answer before the timeout. | Retry with the same id. |
