package tailnet

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/netip"
	"strings"
	"testing"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

func TestNewCredential(t *testing.T) {
	seen := map[string]bool{}
	for range 100 {
		c, err := newCredential()
		if err != nil {
			t.Fatal(err)
		}
		if len(c) != 32 {
			t.Fatalf("length %d, want 32", len(c))
		}
		b, err := base64.RawURLEncoding.DecodeString(c)
		if err != nil || len(b) != 24 {
			t.Fatalf("not 24 bytes of base64url: %v", err)
		}
		if strings.ContainsAny(c, "+/=") {
			t.Fatalf("not URL-safe: %q", c)
		}
		if seen[c] {
			t.Fatal("repeated credential")
		}
		seen[c] = true
	}
}

func TestRedact(t *testing.T) {
	cases := map[string]string{
		"go to: https://login.tailscale.com/a/abc123def":   "go to: https://login.tailscale.com/…",
		"see https://example.com/x?key=secret&b=2 now":     "see https://example.com/… now",
		"plain http://example.com and https://h.example/p": "plain http://example.com and https://h.example/…",
		`quoted "https://login.tailscale.com/a/xyz" end`:   `quoted "https://login.tailscale.com/…" end`,
		"no url here":                                "no url here",
		"AuthLoop: state is Running; done":           "AuthLoop: state is Running; done",
		"proxy http://user:pw@proxy.example:8080 up": "proxy http://proxy.example:8080 up",
		`CONNECT response from http://localhost:8080 for target "c.example:443" (auth "Basic dXNlcjpwYXNz..."): 200`: `CONNECT response from http://localhost:8080 for target "c.example:443" (auth "…"): 200`,
		`(auth "")`: `(auth "")`,
	}
	for in, want := range cases {
		got := redact(in)
		if got != want {
			t.Errorf("redact(%q) = %q, want %q", in, got, want)
		}
		if again := redact(got); again != got {
			t.Errorf("redact is not idempotent: %q -> %q", got, again)
		}
	}
}

func TestRedactingWriter(t *testing.T) {
	var buf strings.Builder
	w := redactingWriter{out: &buf}
	line := "2026/12/13 go to: https://login.tailscale.com/a/secret\n"
	n, err := w.Write([]byte(line))
	if err != nil || n != len(line) {
		t.Fatalf("Write = %d, %v", n, err)
	}
	if got := buf.String(); got != "2026/12/13 go to: https://login.tailscale.com/…\n" {
		t.Fatalf("wrote %q", got)
	}
}

func decode(t *testing.T, s string) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal([]byte(s), &m); err != nil {
		t.Fatalf("bad JSON %q: %v", s, err)
	}
	return m
}

func TestErrorStateShape(t *testing.T) {
	m := decode(t, encode(errorState(errors.New("not started"))))
	if m["backendState"] != "NoState" || m["error"] != "not started" {
		t.Fatalf("got %v", m)
	}
	// Arrays are present (not null) so the Swift decoder never sees a missing list.
	if ips, ok := m["selfIPs"].([]any); !ok || len(ips) != 0 {
		t.Fatalf("selfIPs = %#v", m["selfIPs"])
	}
	if peers, ok := m["peers"].([]any); !ok || len(peers) != 0 {
		t.Fatalf("peers = %#v", m["peers"])
	}
	if _, ok := m["authURL"]; ok {
		t.Fatal("empty authURL should be omitted")
	}
}

func testStatus() *ipnstate.Status {
	k1, k2 := key.NewNode().Public(), key.NewNode().Public()
	return &ipnstate.Status{
		BackendState:   "Running",
		TailscaleIPs:   []netip.Addr{netip.MustParseAddr("100.64.0.1"), netip.MustParseAddr("fd7a:115c:a1e0::1")},
		CurrentTailnet: &ipnstate.TailnetStatus{Name: "example.org"},
		Self:           &ipnstate.PeerStatus{DNSName: "phone.tail0.ts.net.", HostName: "iPhone", UserID: 42},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			k1: {DNSName: "mac.tail0.ts.net.", HostName: "Mac", Online: true, UserID: 42,
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("fd7a:115c:a1e0::2"), netip.MustParseAddr("100.64.0.2")}},
			k2: {DNSName: "", HostName: "box", Online: false, UserID: 7,
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.3")}},
		},
	}
}

func TestStateShape(t *testing.T) {
	m := decode(t, encode(makeState(testStatus())))
	if m["backendState"] != "Running" || m["tailnet"] != "example.org" || m["selfName"] != "phone" || m["selfUserID"] != 42.0 {
		t.Fatalf("got %v", m)
	}
	if ips := m["selfIPs"].([]any); len(ips) != 2 || ips[0] != "100.64.0.1" {
		t.Fatalf("selfIPs = %v", ips)
	}
	peers := m["peers"].([]any)
	if len(peers) != 2 {
		t.Fatalf("peers = %v", peers)
	}
	byName := map[string]map[string]any{}
	for _, p := range peers {
		pm := p.(map[string]any)
		for _, k := range []string{"name", "dnsName", "ips", "online", "userID"} {
			if _, ok := pm[k]; !ok {
				t.Fatalf("peer misses %q: %v", k, pm)
			}
		}
		byName[pm["name"].(string)] = pm
	}
	if mac := byName["mac"]; mac == nil || mac["dnsName"] != "mac.tail0.ts.net" || mac["online"] != true || mac["userID"] != 42.0 {
		t.Fatalf("mac = %v", byName["mac"])
	}
	if box := byName["box"]; box == nil || box["online"] != false || box["userID"] != 7.0 {
		t.Fatalf("box (host name fallback) = %v", byName["box"])
	}
}

func TestStateBeforeLogin(t *testing.T) {
	st := &ipnstate.Status{BackendState: "NeedsLogin", AuthURL: "https://login.tailscale.com/a/x"}
	m := decode(t, encode(makeState(st)))
	if m["backendState"] != "NeedsLogin" || m["authURL"] != "https://login.tailscale.com/a/x" {
		t.Fatalf("got %v", m)
	}
	if _, ok := m["selfName"]; ok {
		t.Fatal("selfName before login should be omitted")
	}
	if m["selfUserID"] != 0.0 {
		t.Fatalf("selfUserID before login = %v, want 0", m["selfUserID"])
	}
	if m["peers"] == nil || m["selfIPs"] == nil {
		t.Fatalf("lists must be [] not null: %v", m)
	}
	if got := makeState(&ipnstate.Status{}).BackendState; got != "NoState" {
		t.Fatalf("empty backend state = %q", got)
	}
}

func TestResolvePeer(t *testing.T) {
	st := testStatus()
	for target, want := range map[string]string{
		"mac":               "100.64.0.2", // IPv4 preferred
		"MAC":               "100.64.0.2",
		"mac.tail0.ts.net":  "100.64.0.2",
		"mac.tail0.ts.net.": "100.64.0.2",
		"Mac":               "100.64.0.2",
		"box":               "100.64.0.3",
	} {
		got, ok := resolvePeer(st, target)
		if !ok || got.String() != want {
			t.Errorf("resolvePeer(%q) = %v %v, want %s", target, got, ok, want)
		}
	}
	if _, ok := resolvePeer(st, "nope"); ok {
		t.Error("unknown peer resolved")
	}
}

func TestPingShape(t *testing.T) {
	cases := []struct {
		in   ipnstate.PingResult
		want map[string]any
	}{
		{ipnstate.PingResult{LatencySeconds: 0.012, Endpoint: "192.0.2.1:41641"},
			map[string]any{"ok": true, "path": "direct", "latencyMs": 12.0}},
		{ipnstate.PingResult{LatencySeconds: 0.05, PeerRelay: "192.0.2.2:7777:vni:1"},
			map[string]any{"ok": true, "path": "peer-relay", "latencyMs": 50.0}},
		{ipnstate.PingResult{LatencySeconds: 0.18, DERPRegionID: tailcfg.DERPRegionID(7), DERPRegionCode: "tok"},
			map[string]any{"ok": true, "path": "derp", "derpRegion": "tok", "latencyMs": 180.0}},
		{ipnstate.PingResult{Err: "timeout"},
			map[string]any{"ok": false, "error": "timeout"}},
	}
	for _, c := range cases {
		m := decode(t, encode(makePing(&c.in)))
		if len(m) != len(c.want) {
			t.Errorf("%+v: got %v, want %v", c.in, m, c.want)
			continue
		}
		for k, v := range c.want {
			got := m[k]
			if f, ok := v.(float64); ok {
				g, _ := got.(float64)
				if g < f-0.001 || g > f+0.001 {
					t.Errorf("%+v: %s = %v, want %v", c.in, k, got, v)
				}
				continue
			}
			if got != v {
				t.Errorf("%+v: %s = %v, want %v", c.in, k, got, v)
			}
		}
	}
	if m := decode(t, encode(pingJSON{Error: "no such peer"})); m["ok"] != false {
		t.Fatalf("error ping = %v", m)
	}
}
