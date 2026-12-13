# Tailnet

Trike's built-in Tailscale node: a [tsnet](https://pkg.go.dev/tailscale.com/tsnet) server
(userspace networking, no VPN profile) behind a SOCKS5 proxy on `127.0.0.1:<random port>` with
a random user name and password. Only the app's own connections go through the proxy
(`ServerEndpoint.with(proxy:)` in TrikeClient); the proxy dials through the node, which resolves
MagicDNS names itself. The design is inspired by the `tailnet` module of
[RexPocket](https://github.com/leizhiyuan/rexpocket), an Android client for Rex.

```
Tailnet/go/            Go module trike/tailnet (tsnet + SOCKS5), gomobile-friendly API
Tailnet/build.sh       gomobile bind -> Tailnet/Tailnet.xcframework (gitignored)
Tailnet/Package.swift  binaryTarget Tailnet, library TailnetKit, executable trike-tailnet
Tailnet/Sources/TailnetKit/TailnetNode.swift   Swift wrapper (actor on its own serial queue)
Tailnet/Sources/trike-tailnet/main.swift       Mac CLI: up / status / ping / ls / down
```

## Versions

| | |
|---|---|
| Go | 1.27.5 (darwin/arm64) |
| tailscale.com | **v1.106.5** (needs Go >= 1.27.4) |
| golang.org/x/mobile | v0.0.0-20261210021432-8278c22f72ca: go.mod requires it (gobind is a `tool` there), which pins the bind packages gomobile compiles in. The `gomobile` and `gobind` executables build.sh runs come from `~/go/bin` and are **not** pinned by go.mod; install them at the same version (below). |

Build tags (`ts_omit_*`, all known to v1.106.5): `aws bird tap kube completion ssh wakeonlan
capture relayserver taildrop tpm syspolicy debugeventbus webclient logtail netlog`.
`ts_omit_relayserver` only drops *serving* as a peer relay; using other peers' relays still
works. `ts_omit_logtail` and `ts_omit_netlog` are there for privacy (see below), not size.

## Build

```bash
# once: gomobile on the Mac
go install golang.org/x/mobile/cmd/gomobile@v0.0.0-20261210021432-8278c22f72ca
go install golang.org/x/mobile/cmd/gobind@v0.0.0-20261210021432-8278c22f72ca
~/go/bin/gomobile init

bash Tailnet/build.sh
(cd Tailnet/go && go test -tags=<the tags above> .)
(cd Tailnet && swift build)                 # TailnetKit + trike-tailnet
```

Modules download directly from proxy.golang.org; no Go module mirror is needed.

### Size (`-ldflags="-s -w"`, the tags above)

| Slice | Framework on disk | Notes |
|---|---|---|
| ios-arm64 | 24 MB | static archive |
| ios-arm64_x86_64-simulator | 48 MB | two architectures |
| macos-arm64_x86_64 | 48 MB | two architectures |
| whole xcframework | 120 MB | gitignored, never committed |

What the app actually pays: a minimal iOS arm64 executable that calls `TailnetStart` and
`State()`, linked with `-dead_strip`, is **19.9 MB** (18.1 MB after `strip -x`). It links against
Foundation alone (no extra frameworks or `-lresolv` needed).

## API

Go (`tailnet.go`); gomobile turns it into `TailnetStart(dir, hostname, ephemeral, &error)` and the
ObjC class `TailnetNode`. TailnetKit wraps it in the actor `TailnetKit.TailnetNode`, which runs
on its own serial queue. Create it with `await TailnetNode.start(directory:hostname:ephemeral:)`,
which runs `TailnetStart` off the caller's thread. `proxy()` returns TrikeClient's
`ProxySettings`, whose description hides the password. `TailnetState`'s description hides the
login URL and the tailnet name. The actor's `deinit` closes the node.

- `Start(dir, hostname, ephemeral)` returns at once; `State()` reports progress and the login URL.
- `State()` JSON: `{backendState, authURL?, tailnet?, selfName?, selfUserID, selfIPs[], peers[{name,
  dnsName, ips[], online, userID}], error?}`. `selfUserID` / `userID` are Tailscale user IDs
  (`selfUserID` is 0 before login); Rex discovery offers only peers owned by the same user. It never fails; before the backend answers it reports `NoState` with
  an `error`. Read through tsnet's in-memory LocalAPI, so it keeps working when iOS reclaims
  loopback listeners (tailscale/tailscale#20060 is about libtailscale's loopback LocalAPI).
- `Ping(target, timeoutMillis)` JSON: `{ok, path: direct|peer-relay|derp, derpRegion?, latencyMs?,
  error?}`. `target` is a Tailscale IP, a MagicDNS name or a peer's short/host name.
- `ProxyPort/ProxyUsername/ProxyPassword`: credentials are 24 random bytes, base64url, new per
  `Start` and per `RestartProxy`.
- `RestartProxy()`: new listener, new port, new credentials (for a listener iOS took away while
  suspended). Open connections keep running.
- `Healthy()`: backend `Running` and the proxy accepts a TCP connection.
- `NetworkChanged()`: netmon event + `rebind` + `restun`. Call only when the network fingerprint
  really changed; a needless rebind can drop a direct path to DERP for a while.
- `Logout()`, `Close()` (idempotent).

Privacy: **nothing is uploaded to log.tailscale.com.** tsnet's logger ignores
`TS_NO_LOGS_NO_SUPPORT` and would upload the raw backend log (login URL, peers, addresses), so
build.sh compiles logtail and network flow logging out (`ts_omit_logtail,ts_omit_netlog`), and
`Start` also calls `envknob.SetNoLogsNoSupport()` for builds without the tags. The flip side:
Tailscale support cannot see this node's logs. The standard logger's output is redacted process-wide once `Start` runs: URLs are cut to
scheme + host (a login URL's secret is in its path), URL userinfo is dropped, and the
`(auth "…")` that tailscale's HTTP-proxy code logs is hidden. The proxy password is never logged.
The backend's own verbose log (peers, addresses) and the SOCKS server's per-connection errors
are dropped unless `TRIKE_TAILNET_VERBOSE=1`.

## Mac CLI

State lives in `~/Library/Application Support/trike-tailnet-cli/`. The node is **ephemeral**; each
command starts it from the saved login and closes it on exit.

```bash
cd Tailnet
# The whole check in one process (login if needed → 5 pings → session list → log out):
swift run trike-tailnet verify --ping <rex-node> --endpoint wss://<rex-node>.<tailnet>.ts.net
swift run trike-tailnet up --hostname trike-cli-test   # prints the login URL (stdout only), waits up to 15 min
swift run trike-tailnet status [--peers]               # state, device name, online peers
swift run trike-tailnet ping <peer> [--count 5]        # path and latency per ping
swift run trike-tailnet ls --endpoint wss://<rex-node> # Rex sessions through the SOCKS5 proxy
swift run trike-tailnet down                           # log out and close
```

The node must log into the **same Tailscale account that owns the Rex server** (Rex admits only
its owner). Because the node is ephemeral, the tailnet drops it as soon as `up` exits, so a later
`status`/`ping`/`ls` reports `NeedsLogin` again — use `verify`, which does everything in one process.

## Tests

- Go unit tests (JSON shapes, credentials, redaction, peer lookup), with and without the tags:
  `cd Tailnet/go && go test ./...`.
- `swift build` (macOS) and `xcodebuild -scheme TailnetKit` for iOS and the iOS Simulator.
- End to end on a Mac: `trike-tailnet verify` (above) logs in, pings the Rex node, lists its
  sessions through the SOCKS5 proxy and logs out.

## Known issues on iOS

- **Suspension** (tailscale/tailscale#21353): iOS reclaims sockets ~30 s after locking, and
  netmon's route socket / magicsock may not recover. The app health-checks on return to
  the foreground: `Healthy()` → `RestartProxy()` → if still unhealthy, `Close()` + `Start()`.
  After a long background, `Close()` and `Start()` again.
- **netns on iOS**: tsnet binds its sockets to the default-route interface. With a proxy VPN on,
  that is the VPN's utun: TCP (control, DERP) through it works, but UDP hole punching may only
  reach DERP, so connections can be relayed instead of direct. A netns hook that binds UDP to the
  physical interface would avoid this (RexPocket does so on Android); Trike does not have one yet.
