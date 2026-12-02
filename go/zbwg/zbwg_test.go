package main

import (
	"bufio"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"
)

const testConfig = `[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
Address = 10.2.0.2/32
DNS = 10.2.0.1
%MTU%

[Peer]
PublicKey = AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=
%ALLOWED%
Endpoint = vpn.example:51820
`

func config(mtu, allowed string) string {
	text := strings.Replace(testConfig, "%MTU%", mtu, 1)
	return strings.Replace(text, "%ALLOWED%", allowed, 1)
}

func fakeResolve(value string) (string, error) {
	return "192.0.2.1:51820", nil
}

func TestAValidConfigParses(t *testing.T) {
	cfg, err := parseConfigWith(config("", "AllowedIPs = 0.0.0.0/0, ::/0"), fakeResolve)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.mtu != defaultMTU {
		t.Errorf("mtu = %d, want %d", cfg.mtu, defaultMTU)
	}
	if !strings.Contains(cfg.uapi, "allowed_ip=0.0.0.0/0") || !strings.Contains(cfg.uapi, "endpoint=192.0.2.1:51820") {
		t.Errorf("uapi missing peer settings:\n%s", cfg.uapi)
	}
}

func TestAConfigWithoutAllowedIPsIsRefused(t *testing.T) {
	if _, err := parseConfigWith(config("", ""), fakeResolve); err == nil {
		t.Fatal("expected an error for a config with no AllowedIPs")
	}
}

func TestTheMTUIsReadAndKeptInRange(t *testing.T) {
	for _, c := range []struct {
		line string
		want int
	}{
		{"MTU = 1380", 1380},
		{"MTU = 9000", maxMTU},
		{"MTU = 500", minMTU},
	} {
		cfg, err := parseConfigWith(config(c.line, "AllowedIPs = 0.0.0.0/0"), fakeResolve)
		if err != nil {
			t.Fatal(err)
		}
		if cfg.mtu != c.want {
			t.Errorf("%s: mtu = %d, want %d", c.line, cfg.mtu, c.want)
		}
	}
	if _, err := parseConfigWith(config("MTU = lots", "AllowedIPs = 0.0.0.0/0"), fakeResolve); err == nil {
		t.Error("expected an error for a non-numeric MTU")
	}
}

func TestPortsOutOfRangeAreRefused(t *testing.T) {
	for _, endpoint := range []string{"192.0.2.1:0", "192.0.2.1:65536", "192.0.2.1:-1", "192.0.2.1:http"} {
		if _, err := resolveEndpoint(endpoint); err == nil {
			t.Errorf("%s: expected an error", endpoint)
		}
	}
	got, err := resolveEndpoint("192.0.2.1:51820")
	if err != nil || got != "192.0.2.1:51820" {
		t.Errorf("got %q, %v", got, err)
	}
}

func TestIPv4IsPreferredOnlyWhenReachable(t *testing.T) {
	v4 := netip.MustParseAddr("192.0.2.1")
	v6 := netip.MustParseAddr("2001:db8::1")
	ips := []netip.Addr{v6, v4}
	all := func(netip.AddrPort) bool { return true }
	if got := pickAddress(ips, 51820, all); got != v4 {
		t.Errorf("both reachable: got %v, want %v", got, v4)
	}
	onlyV6 := func(a netip.AddrPort) bool { return a.Addr().Is6() }
	if got := pickAddress(ips, 51820, onlyV6); got != v6 {
		t.Errorf("IPv6-only network: got %v, want %v", got, v6)
	}
}

func TestTheProxyRefusesAWrongPassword(t *testing.T) {
	server, client := net.Pipe()
	defer client.Close()
	tun := &tunnel{user: "user", pass: "secret"}
	go tun.handle(server)

	reader := bufio.NewReader(client)
	write := func(b []byte) {
		if _, err := client.Write(b); err != nil {
			t.Fatal(err)
		}
	}
	read := func(n int) []byte {
		b := make([]byte, n)
		if _, err := io.ReadFull(reader, b); err != nil {
			t.Fatal(err)
		}
		return b
	}
	write([]byte{5, 1, 2})
	if got := read(2); got[1] != 2 {
		t.Fatalf("method = %v", got)
	}
	auth := append([]byte{1, 4}, "user"...)
	auth = append(auth, 5)
	auth = append(auth, "wrong"...)
	write(auth)
	if got := read(2); got[1] == 0 {
		t.Fatal("a wrong password was accepted")
	}
}

// tcpPair: two connected TCP ends on this machine.
func tcpPair(t *testing.T) (net.Conn, net.Conn) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	accepted := make(chan net.Conn, 1)
	go func() {
		c, _ := listener.Accept()
		accepted <- c
	}()
	dialled, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	return dialled, <-accepted
}

func TestTheAnswerStillArrivesAfterTheClientStopsSending(t *testing.T) {
	browser, proxyClientSide := tcpPair(t)
	proxyRemoteSide, server := tcpPair(t)
	defer browser.Close()
	defer server.Close()
	go relay(proxyClientSide, proxyClientSide, proxyRemoteSide)

	browser.Write([]byte("ping"))
	browser.(*net.TCPConn).CloseWrite()

	server.SetDeadline(time.Now().Add(5 * time.Second))
	got, err := io.ReadAll(server)
	if err != nil || string(got) != "ping" {
		t.Fatalf("server got %q, %v", got, err)
	}
	// The server answers only after the request is complete.
	server.Write([]byte("pong"))
	server.Close()

	browser.SetDeadline(time.Now().Add(5 * time.Second))
	answer, err := io.ReadAll(browser)
	if err != nil || string(answer) != "pong" {
		t.Fatalf("browser got %q, %v", answer, err)
	}
}
