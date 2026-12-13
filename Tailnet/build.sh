#!/bin/bash
# Builds Tailnet/Tailnet.xcframework (iOS, iOS Simulator, macOS) with gomobile.
# Needs gomobile and gobind in ~/go/bin (see Tailnet/README.md). The output is gitignored.
set -euo pipefail
cd "$(dirname "$0")/go"
export PATH="$HOME/go/bin:$PATH"
for tool in gomobile gobind; do
  if ! command -v "$tool" >/dev/null; then
    echo "error: $tool not found; install it first (see Tailnet/README.md)" >&2
    exit 1
  fi
done
# Features Trike never uses, trimmed for size, plus logtail/netlog so nothing is uploaded to
# log.tailscale.com. Keep in sync with Tailnet/README.md.
TAGS="ts_omit_aws,ts_omit_bird,ts_omit_tap,ts_omit_kube,ts_omit_completion,ts_omit_ssh,ts_omit_wakeonlan,ts_omit_capture,ts_omit_relayserver,ts_omit_taildrop,ts_omit_tpm,ts_omit_syspolicy,ts_omit_debugeventbus,ts_omit_webclient,ts_omit_logtail,ts_omit_netlog"
# gomobile runs `go mod tidy`, which downloads modules. Where proxy.golang.org is unreachable, fall
# back to the goproxy.cn mirror on any error ("|"), unless the caller set GOPROXY themselves.
export GOPROXY="${GOPROXY:-https://proxy.golang.org|https://goproxy.cn|direct}"
# Build into a scratch path and replace the old framework only on success, so a failed build
# (offline, a timeout) leaves the last good one in place.
out="$(mktemp -d)/Tailnet.xcframework"
gomobile bind -target=ios,iossimulator,macos -iosversion=18.0 -tags="$TAGS" -ldflags="-s -w" \
  -o "$out" .
rm -rf ../Tailnet.xcframework
mv "$out" ../Tailnet.xcframework
du -sh ../Tailnet.xcframework
for slice in ../Tailnet.xcframework/*/; do
  [ -d "$slice" ] && du -sh "$slice"
done
