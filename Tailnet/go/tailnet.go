// Package tailnet is Trike's in-process Tailscale node: a tsnet.Server (userspace networking,
// no VPN profile) behind a SOCKS5 proxy on loopback. Only the app's own connections use the
// proxy; the proxy dials through the node, which resolves MagicDNS names itself.
//
// The API is shaped for gomobile: only strings, ints, bools and errors cross the boundary.
// Structured results are JSON strings.
//
// Privacy: log lines never carry the proxy password, and URLs in them (the login URL among
// them) are cut down to their scheme and host. The backend's own verbose log, which names
// peers and addresses, is dropped unless TRIKE_TAILNET_VERBOSE=1. Nothing is uploaded to
// log.tailscale.com: build.sh compiles logtail and netlog out, and Start sets no-logs-no-support.
package tailnet

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"tailscale.com/envknob"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/socks5"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

// Node is one running Tailscale node and its loopback SOCKS5 proxy.
type Node struct {
	server  *tsnet.Server
	verbose bool

	mu       sync.Mutex
	proxy    net.Listener // nil while the proxy is down
	username string
	password string
	closed   bool
}

// Start runs the node with its state under dir. hostname is the tailnet device name. ephemeral
// nodes are removed from the tailnet when they go offline (the Mac CLI uses it; the app does not).
// It returns at once; State() reports progress and the login URL.
func Start(dir, hostname string, ephemeral bool) (*Node, error) {
	if dir == "" {
		return nil, errors.New("tailnet: no state directory")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("tailnet: state directory: %w", err)
	}
	installLogRedaction()
	// No log upload to log.tailscale.com. build.sh also compiles logtail out (ts_omit_logtail);
	// this covers a build without the tags. tsnet's own logger ignores the env knob, so the
	// build tag is what really guarantees it.
	envknob.SetNoLogsNoSupport()
	n := &Node{verbose: os.Getenv("TRIKE_TAILNET_VERBOSE") == "1"}
	n.server = &tsnet.Server{
		Dir:       dir,
		Hostname:  hostname,
		Ephemeral: ephemeral,
		UserLogf:  func(format string, args ...any) { logLine(fmt.Sprintf(format, args...)) },
		Logf:      n.backendLogf,
	}
	if err := n.server.Start(); err != nil {
		n.server.Close()
		return nil, err
	}
	if err := n.listen(); err != nil {
		n.server.Close()
		return nil, err
	}
	return n, nil
}

// ProxyPort is the port of the SOCKS5 proxy on 127.0.0.1; 0 if the proxy is down.
func (n *Node) ProxyPort() int {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.proxy == nil {
		return 0
	}
	return n.proxy.Addr().(*net.TCPAddr).Port
}

// ProxyUsername is the proxy's user name, random per Start and per RestartProxy.
func (n *Node) ProxyUsername() string {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.username
}

// ProxyPassword is the proxy's password, random per Start and per RestartProxy. Never logged.
func (n *Node) ProxyPassword() string {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.password
}

// State is the node's state as JSON (see stateJSON). It never fails: before the backend can
// answer, it reports "NoState" with an "error".
func (n *Node) State() string {
	lc, err := n.server.LocalClient()
	if err != nil {
		return encode(errorState(err))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	st, err := lc.Status(ctx)
	if err != nil {
		return encode(errorState(err))
	}
	return encode(makeState(st))
}

// Ping sends one disco ping to target (a Tailscale IP, a MagicDNS name, or a peer's host name)
// and reports the path traffic takes, as JSON (see pingJSON). It never fails: errors go in
// the JSON.
func (n *Node) Ping(target string, timeoutMillis int) string {
	if timeoutMillis <= 0 {
		timeoutMillis = 5000
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMillis)*time.Millisecond)
	defer cancel()
	lc, err := n.server.LocalClient()
	if err != nil {
		return encode(pingJSON{Error: err.Error()})
	}
	addr, err := netip.ParseAddr(target)
	if err != nil {
		st, err := lc.Status(ctx)
		if err != nil {
			return encode(pingJSON{Error: err.Error()})
		}
		var ok bool
		if addr, ok = resolvePeer(st, target); !ok {
			return encode(pingJSON{Error: "no such peer"})
		}
	}
	res, err := lc.Ping(ctx, addr, tailcfg.PingDisco)
	if err != nil {
		return encode(pingJSON{Error: err.Error()})
	}
	return encode(makePing(res))
}

// NetworkChanged tells the node the network changed under it: magicsock gets fresh sockets
// (rebind) and finds its new endpoints (restun). Call it only when the network really changed;
// a needless rebind can drop a direct path back to DERP for a while.
func (n *Node) NetworkChanged() {
	if nm, ok := n.server.Sys().NetMon.GetOK(); ok && nm != nil {
		nm.InjectEvent()
	}
	lc, err := n.server.LocalClient()
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := lc.DebugAction(ctx, "rebind"); err != nil {
		logLine("tailnet: rebind: " + err.Error())
	}
	if err := lc.DebugAction(ctx, "restun"); err != nil {
		logLine("tailnet: restun: " + err.Error())
	}
}

// RestartProxy closes the SOCKS5 listener and listens again on a new port with new
// credentials. iOS can take a loopback listener away while the app is suspended
// (tailscale/tailscale#20060); this gets a working one back without restarting the node.
// Connections already open through the old listener keep running.
func (n *Node) RestartProxy() error {
	return n.listen()
}

// Healthy reports whether the backend is Running and the proxy accepts a TCP connection.
func (n *Node) Healthy() bool {
	lc, err := n.server.LocalClient()
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	st, err := lc.StatusWithoutPeers(ctx)
	if err != nil || st.BackendState != "Running" {
		return false
	}
	port := n.ProxyPort()
	if port == 0 {
		return false
	}
	c, err := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", fmt.Sprint(port)), time.Second)
	if err != nil {
		return false
	}
	c.Close()
	return true
}

// Logout logs the node out of the tailnet; the next Start asks for a login again.
func (n *Node) Logout() error {
	lc, err := n.server.LocalClient()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return lc.Logout(ctx)
}

// Close stops the proxy and the node. Safe to call more than once.
func (n *Node) Close() {
	n.mu.Lock()
	if n.closed {
		n.mu.Unlock()
		return
	}
	n.closed = true
	if n.proxy != nil {
		n.proxy.Close()
		n.proxy = nil
	}
	n.mu.Unlock()
	n.server.Close()
}

// listen opens the SOCKS5 listener on a fresh loopback port with fresh credentials, closing
// the previous listener if there is one. The swap happens under mu, so concurrent calls never
// leave a listener open and unreferenced.
func (n *Node) listen() error {
	username, err := newCredential()
	if err != nil {
		return err
	}
	password, err := newCredential()
	if err != nil {
		return err
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return fmt.Errorf("tailnet: proxy listener: %w", err)
	}
	n.mu.Lock()
	if n.closed {
		n.mu.Unlock()
		ln.Close()
		return errors.New("tailnet: node is closed")
	}
	if n.proxy != nil {
		n.proxy.Close()
	}
	n.proxy, n.username, n.password = ln, username, password
	n.mu.Unlock()

	srv := &socks5.Server{
		Username: username,
		Password: password,
		Dialer:   n.server.Dial,
		Logf:     n.backendLogf, // per-connection errors name the target address
	}
	go srv.Serve(ln) // returns when ln is closed
	return nil
}

// backendLogf takes the backend's and the proxy's verbose log, which names peers and addresses.
// It is dropped unless TRIKE_TAILNET_VERBOSE=1.
func (n *Node) backendLogf(format string, args ...any) {
	if n.verbose {
		logLine(fmt.Sprintf(format, args...))
	}
}

// --- pure helpers (unit-tested) ---

// newCredential returns 24 random bytes, base64url without padding (32 characters).
func newCredential() (string, error) {
	var b [24]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("tailnet: random: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(b[:]), nil
}

var (
	// scheme, optional userinfo, host[:port], rest (path, query, fragment)
	urlPattern = regexp.MustCompile(`(https?://)([^/\s"'@]*@)?([^/\s"'@]+)([^\s"']*)`)
	// tshttpproxy logs the first bytes of an HTTP proxy's Proxy-Authorization header.
	proxyAuthPattern = regexp.MustCompile(`\(auth "[^"]+"\)`)
)

// redact cuts every URL in line down to its scheme and host (a Tailscale login URL carries its
// secret in the path, other URLs may carry it in the query or the userinfo) and hides proxy
// credentials. Applying it twice changes nothing more.
func redact(line string) string {
	line = urlPattern.ReplaceAllStringFunc(line, func(u string) string {
		m := urlPattern.FindStringSubmatch(u)
		if m[4] == "" || m[4] == "/…" {
			return m[1] + m[3] + m[4]
		}
		return m[1] + m[3] + "/…"
	})
	return proxyAuthPattern.ReplaceAllString(line, `(auth "…")`)
}

// redactingWriter is the standard logger's output: tailscale.com also logs through log.Printf
// directly (the login URL, proxy details), so every line is redacted on its way out.
type redactingWriter struct{ out io.Writer }

func (w redactingWriter) Write(p []byte) (int, error) {
	if _, err := io.WriteString(w.out, redact(string(p))); err != nil {
		return 0, err
	}
	return len(p), nil
}

var installLogOnce sync.Once

func installLogRedaction() {
	installLogOnce.Do(func() { log.SetOutput(redactingWriter{out: os.Stderr}) })
}

func logLine(line string) { log.Print(redact(line)) }

type stateJSON struct {
	BackendState string     `json:"backendState"`
	AuthURL      string     `json:"authURL,omitempty"`
	Tailnet      string     `json:"tailnet,omitempty"`
	SelfName     string     `json:"selfName,omitempty"`
	SelfUserID   int64      `json:"selfUserID"` // 0 before login; discovery offers peers with the same user
	SelfIPs      []string   `json:"selfIPs"`
	Peers        []peerJSON `json:"peers"`
	Error        string     `json:"error,omitempty"`
}

type peerJSON struct {
	Name    string   `json:"name"`
	DNSName string   `json:"dnsName"`
	IPs     []string `json:"ips"`
	Online  bool     `json:"online"`
	UserID  int64    `json:"userID"` // the node's owner (tailcfg.UserID)
}

type pingJSON struct {
	OK         bool    `json:"ok"`
	Path       string  `json:"path,omitempty"` // "direct", "peer-relay" or "derp"
	DERPRegion string  `json:"derpRegion,omitempty"`
	LatencyMs  float64 `json:"latencyMs,omitempty"`
	Error      string  `json:"error,omitempty"`
}

func errorState(err error) stateJSON {
	return stateJSON{BackendState: "NoState", SelfIPs: []string{}, Peers: []peerJSON{}, Error: err.Error()}
}

func makeState(st *ipnstate.Status) stateJSON {
	out := stateJSON{BackendState: st.BackendState, AuthURL: st.AuthURL, SelfIPs: addrs(st.TailscaleIPs), Peers: []peerJSON{}}
	if out.BackendState == "" {
		out.BackendState = "NoState"
	}
	if st.CurrentTailnet != nil {
		out.Tailnet = st.CurrentTailnet.Name
	}
	if st.Self != nil {
		out.SelfName = shortName(st.Self)
		out.SelfUserID = int64(st.Self.UserID)
	}
	for _, key := range st.Peers() {
		p := st.Peer[key]
		if p == nil {
			continue
		}
		out.Peers = append(out.Peers, peerJSON{
			Name:    shortName(p),
			DNSName: strings.TrimSuffix(p.DNSName, "."),
			IPs:     addrs(p.TailscaleIPs),
			Online:  p.Online,
			UserID:  int64(p.UserID),
		})
	}
	return out
}

// shortName is the first label of a node's MagicDNS name, else its host name.
func shortName(p *ipnstate.PeerStatus) string {
	if name, _, _ := strings.Cut(p.DNSName, "."); name != "" {
		return name
	}
	return p.HostName
}

// resolvePeer finds a peer by MagicDNS name (with or without the trailing dot), short name or
// host name, case-insensitively, and returns its first Tailscale IP (IPv4 first).
func resolvePeer(st *ipnstate.Status, target string) (netip.Addr, bool) {
	want := strings.ToLower(strings.TrimSuffix(target, "."))
	for _, key := range st.Peers() {
		p := st.Peer[key]
		if p == nil || len(p.TailscaleIPs) == 0 {
			continue
		}
		dns := strings.ToLower(strings.TrimSuffix(p.DNSName, "."))
		if want == dns || want == strings.ToLower(shortName(p)) || want == strings.ToLower(p.HostName) {
			for _, a := range p.TailscaleIPs {
				if a.Is4() {
					return a, true
				}
			}
			return p.TailscaleIPs[0], true
		}
	}
	return netip.Addr{}, false
}

func makePing(r *ipnstate.PingResult) pingJSON {
	if r.Err != "" {
		return pingJSON{Error: r.Err}
	}
	out := pingJSON{OK: true, LatencyMs: r.LatencySeconds * 1000}
	switch {
	case r.Endpoint != "":
		out.Path = "direct"
	case r.PeerRelay != "":
		out.Path = "peer-relay"
	case r.DERPRegionID != 0:
		out.Path = "derp"
		out.DERPRegion = r.DERPRegionCode
	}
	return out
}

func addrs(list []netip.Addr) []string {
	out := make([]string, 0, len(list))
	for _, a := range list {
		out = append(out, a.String())
	}
	return out
}

func encode(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return `{"error":"encode"}`
	}
	return string(b)
}
