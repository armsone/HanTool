package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

const (
	maxWGProfileBytes      = 16384
	maxWGProfileLines      = 256
	maxWGProfileLineLength = 512
	defaultWGMTU           = 1420
	wgHandshakeProbeWait   = 8 * time.Second
)

type wireGuardProfile struct {
	PrivateKeyHex       string
	Addresses           []netip.Addr
	AddressPrefixes     []netip.Prefix
	DNS                 []netip.Addr
	MTU                 int
	PeerPublicKeyHex    string
	PeerPresharedKeyHex string
	EndpointHost        string
	EndpointPort        uint16
	AllowedIPs          []netip.Prefix
	PersistentKeepalive int
	HasIPv4             bool
	HasIPv6             bool
}

type protectedNetwork struct {
	profile      *wireGuardProfile
	tnet         *netstack.Net
	dev          *device.Device
	endpointAddr netip.AddrPort
	handshakeOK  bool
	closeOnce    sync.Once
}

func readPrivateWGProfileFile(path string) ([]byte, error) {
	if strings.TrimSpace(path) == "" {
		return nil, errors.New("WireGuard 프로필 경로가 비어 있습니다")
	}
	clean := filepath.Clean(path)
	if !filepath.IsAbs(clean) {
		return nil, errors.New("WireGuard 프로필 경로는 절대 경로여야 합니다")
	}

	fd, err := unix.Open(clean, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, errors.New("WireGuard 프로필 파일을 열 수 없습니다")
	}
	f := os.NewFile(uintptr(fd), clean)
	if f == nil {
		_ = unix.Close(fd)
		return nil, errors.New("WireGuard 프로필 파일 핸들을 생성할 수 없습니다")
	}
	defer f.Close()

	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() {
		return nil, errors.New("WireGuard 프로필은 일반 파일이어야 합니다")
	}
	if fi.Mode().Perm() != 0600 {
		return nil, errors.New("WireGuard 프로필 파일 권한은 0600이어야 합니다")
	}
	if sysSt, ok := fi.Sys().(*syscall.Stat_t); ok {
		if int(sysSt.Uid) != os.Getuid() || sysSt.Nlink != 1 {
			return nil, errors.New("WireGuard 프로필 파일의 소유권 또는 링크 상태가 안전하지 않습니다")
		}
	}
	if fi.Size() <= 0 || fi.Size() > maxWGProfileBytes {
		return nil, errors.New("WireGuard 프로필 파일 크기가 허용 범위를 벗어났습니다")
	}

	buf := make([]byte, fi.Size())
	if _, err := io.ReadFull(f, buf); err != nil {
		return nil, errors.New("WireGuard 프로필 파일을 읽지 못했습니다")
	}
	return buf, nil
}

func decodeWGKeyBase64ToHex(val string) (string, error) {
	trimmed := strings.TrimSpace(val)
	if len(trimmed) != 44 {
		return "", errors.New("키 길이가 올바르지 않습니다")
	}
	raw, err := base64.StdEncoding.DecodeString(trimmed)
	if err != nil || len(raw) != 32 {
		return "", errors.New("키 형식이 올바르지 않습니다")
	}
	return hex.EncodeToString(raw), nil
}

func zeroStringBytes(b []byte) {
	for i := range b {
		b[i] = 0
	}
}

func parseWireGuardProfileBytes(data []byte) (*wireGuardProfile, error) {
	text := string(data)
	lines := strings.Split(text, "\n")
	if len(lines) > maxWGProfileLines {
		return nil, errors.New("WireGuard 프로필 줄 수가 허용 한도를 초과합니다")
	}

	const (
		secNone = iota
		secInterface
		secPeer
	)
	section := secNone
	seenInterface := false
	seenPeer := false

	var prof wireGuardProfile
	prof.MTU = defaultWGMTU

	seenIfaceKeys := make(map[string]bool)
	seenPeerKeys := make(map[string]bool)

	for _, rawLine := range lines {
		if len(rawLine) > maxWGProfileLineLength {
			return nil, errors.New("WireGuard 프로필에 너무 긴 줄이 포함되어 있습니다")
		}
		line := strings.TrimSpace(strings.TrimSuffix(rawLine, "\r"))
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if idx := strings.IndexAny(line, "#;"); idx >= 0 {
			line = strings.TrimSpace(line[:idx])
			if line == "" {
				continue
			}
		}

		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			secName := strings.TrimSpace(line[1 : len(line)-1])
			switch {
			case strings.EqualFold(secName, "Interface"):
				if seenInterface {
					return nil, errors.New("[Interface] 섹션이 중복되었습니다")
				}
				seenInterface = true
				section = secInterface
			case strings.EqualFold(secName, "Peer"):
				if seenPeer {
					return nil, errors.New("[Peer] 섹션이 중복되었습니다")
				}
				seenPeer = true
				section = secPeer
			default:
				return nil, errors.New("지원하지 않는 WireGuard 섹션이 포함되어 있습니다")
			}
			continue
		}

		if section == secNone {
			return nil, errors.New("섹션 헤더 없이 설정 항목이 나타났습니다")
		}

		eqIdx := strings.IndexByte(line, '=')
		if eqIdx <= 0 {
			return nil, errors.New("WireGuard 설정 줄 형식이 올바르지 않습니다")
		}
		key := strings.TrimSpace(line[:eqIdx])
		val := strings.TrimSpace(line[eqIdx+1:])
		if val == "" {
			return nil, errors.New("WireGuard 설정 값이 비어 있습니다")
		}

		switch section {
		case secInterface:
			normKey := strings.ToLower(key)
			if seenIfaceKeys[normKey] {
				return nil, errors.New("[Interface] 섹션에 중복된 키가 있습니다")
			}
			seenIfaceKeys[normKey] = true

			switch normKey {
			case "privatekey":
				hexKey, err := decodeWGKeyBase64ToHex(val)
				if err != nil {
					return nil, errors.New("[Interface] PrivateKey 형식이 올바르지 않습니다")
				}
				prof.PrivateKeyHex = hexKey
			case "address":
				parts := strings.Split(val, ",")
				for _, p := range parts {
					p = strings.TrimSpace(p)
					if p == "" {
						continue
					}
					pfx, err := netip.ParsePrefix(p)
					if err != nil || !pfx.IsValid() {
						return nil, errors.New("[Interface] Address CIDR 형식이 올바르지 않습니다")
					}
					prof.AddressPrefixes = append(prof.AddressPrefixes, pfx)
					prof.Addresses = append(prof.Addresses, pfx.Addr())
				}
				if len(prof.Addresses) == 0 {
					return nil, errors.New("[Interface] Address 항목이 비어 있습니다")
				}
			case "dns":
				parts := strings.Split(val, ",")
				for _, p := range parts {
					p = strings.TrimSpace(p)
					if p == "" {
						continue
					}
					addr, err := netip.ParseAddr(p)
					if err != nil || !addr.IsValid() {
						return nil, errors.New("[Interface] DNS IP 형식이 올바르지 않습니다")
					}
					prof.DNS = append(prof.DNS, addr.Unmap())
				}
				if len(prof.DNS) == 0 {
					return nil, errors.New("[Interface] DNS 항목이 비어 있습니다")
				}
			case "mtu":
				mtu, err := strconv.Atoi(val)
				if err != nil || mtu < 576 || mtu > 65535 {
					return nil, errors.New("[Interface] MTU 값이 올바르지 않습니다 (576~65535)")
				}
				prof.MTU = mtu
			default:
				return nil, errors.New("[Interface] 섹션에 지원하지 않는 키가 포함되어 있습니다")
			}

		case secPeer:
			normKey := strings.ToLower(key)
			if seenPeerKeys[normKey] {
				return nil, errors.New("[Peer] 섹션에 중복된 키가 있습니다")
			}
			seenPeerKeys[normKey] = true

			switch normKey {
			case "publickey":
				hexKey, err := decodeWGKeyBase64ToHex(val)
				if err != nil {
					return nil, errors.New("[Peer] PublicKey 형식이 올바르지 않습니다")
				}
				prof.PeerPublicKeyHex = hexKey
			case "presharedkey":
				hexKey, err := decodeWGKeyBase64ToHex(val)
				if err != nil {
					return nil, errors.New("[Peer] PresharedKey 형식이 올바르지 않습니다")
				}
				prof.PeerPresharedKeyHex = hexKey
			case "endpoint":
				host, portStr, err := net.SplitHostPort(val)
				if err != nil || strings.TrimSpace(host) == "" {
					return nil, errors.New("[Peer] Endpoint 형식이 올바르지 않습니다 (호스트:포트 필요)")
				}
				port, err := strconv.Atoi(portStr)
				if err != nil || port < 1 || port > 65535 {
					return nil, errors.New("[Peer] Endpoint 포트 번호가 올바르지 않습니다")
				}
				prof.EndpointHost = strings.TrimSpace(host)
				prof.EndpointPort = uint16(port)
			case "allowedips":
				parts := strings.Split(val, ",")
				for _, p := range parts {
					p = strings.TrimSpace(p)
					if p == "" {
						continue
					}
					pfx, err := netip.ParsePrefix(p)
					if err != nil || !pfx.IsValid() {
						return nil, errors.New("[Peer] AllowedIPs CIDR 형식이 올바르지 않습니다")
					}
					prof.AllowedIPs = append(prof.AllowedIPs, pfx.Masked())
				}
				if len(prof.AllowedIPs) == 0 {
					return nil, errors.New("[Peer] AllowedIPs 항목이 비어 있습니다")
				}
			case "persistentkeepalive":
				ka, err := strconv.Atoi(val)
				if err != nil || ka < 0 || ka > 65535 {
					return nil, errors.New("[Peer] PersistentKeepalive 값이 올바르지 않습니다")
				}
				prof.PersistentKeepalive = ka
			default:
				return nil, errors.New("[Peer] 섹션에 지원하지 않는 키가 포함되어 있습니다")
			}
		}
	}

	if !seenInterface || !seenPeer {
		return nil, errors.New("WireGuard 프로필에는 [Interface]와 [Peer] 섹션이 각각 하나씩 필요합니다")
	}
	if prof.PrivateKeyHex == "" || len(prof.Addresses) == 0 || len(prof.DNS) == 0 {
		return nil, errors.New("[Interface] 필수 항목(PrivateKey, Address, DNS)이 누락되었습니다")
	}
	if prof.PeerPublicKeyHex == "" || prof.EndpointHost == "" || prof.EndpointPort == 0 || len(prof.AllowedIPs) == 0 {
		return nil, errors.New("[Peer] 필수 항목(PublicKey, Endpoint, AllowedIPs)이 누락되었습니다")
	}

	var hasAddrV4, hasAddrV6 bool
	for _, a := range prof.Addresses {
		if a.Is4() {
			hasAddrV4 = true
		} else if a.Is6() {
			hasAddrV6 = true
		}
	}

	var hasDefaultV4, hasDefaultV6 bool
	for _, p := range prof.AllowedIPs {
		if p.Bits() == 0 {
			if p.Addr().Is4() {
				hasDefaultV4 = true
			} else if p.Addr().Is6() {
				hasDefaultV6 = true
			}
		}
	}

	prof.HasIPv4 = hasAddrV4 && hasDefaultV4
	prof.HasIPv6 = hasAddrV6 && hasDefaultV6
	if !prof.HasIPv4 && !prof.HasIPv6 {
		return nil, errors.New("지원되는 주소 패밀리(IPv4 또는 IPv6)에 대한 Address 및 0/0 AllowedIPs가 필요합니다")
	}

	return &prof, nil
}

func validateWireGuardProfileFile(path string) (*wireGuardProfile, error) {
	raw, err := readPrivateWGProfileFile(path)
	if err != nil {
		return nil, err
	}
	defer zeroStringBytes(raw)
	return parseWireGuardProfileBytes(raw)
}

func bootstrapEndpointAddr(ctx context.Context, host string, port uint16) (netip.AddrPort, error) {
	if ip, err := netip.ParseAddr(host); err == nil && ip.IsValid() {
		return netip.AddrPortFrom(ip.Unmap(), port), nil
	}
	// Resolve solely the configured WireGuard endpoint using the OS resolver before overriding net.DefaultResolver.
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil || len(ips) == 0 {
		return netip.AddrPort{}, errors.New("WireGuard 엔드포인트 호스트 주소를 확인할 수 없습니다")
	}
	for _, ip := range ips {
		if ip.Is4() {
			return netip.AddrPortFrom(ip.Unmap(), port), nil
		}
	}
	return netip.AddrPortFrom(ips[0].Unmap(), port), nil
}

func filterSupportedDNS(dnsList []netip.Addr, hasV4, hasV6 bool) ([]netip.Addr, error) {
	var out []netip.Addr
	for _, d := range dnsList {
		if d.Is4() && hasV4 {
			out = append(out, d)
		} else if d.Is6() && hasV6 {
			out = append(out, d)
		}
	}
	if len(out) == 0 {
		return nil, errors.New("지원되는 주소 패밀리(IPv4/IPv6)와 일치하는 DNS 서버가 없습니다")
	}
	return out, nil
}

func startProtectedNetwork(ctx context.Context, profilePath string) (*protectedNetwork, error) {
	prof, err := validateWireGuardProfileFile(profilePath)
	if err != nil {
		return nil, err
	}
	return startProtectedProfile(ctx, prof)
}

func startProtectedProfile(ctx context.Context, prof *wireGuardProfile) (*protectedNetwork, error) {
	if prof == nil {
		return nil, errors.New("WireGuard 프로필이 비어 있습니다")
	}

	filteredDNS, err := filterSupportedDNS(prof.DNS, prof.HasIPv4, prof.HasIPv6)
	if err != nil {
		return nil, err
	}
	prof.DNS = filteredDNS

	bootCtx, cancelBoot := context.WithTimeout(ctx, 10*time.Second)
	defer cancelBoot()
	epAddr, err := bootstrapEndpointAddr(bootCtx, prof.EndpointHost, prof.EndpointPort)
	if err != nil {
		return nil, err
	}

	tun, tnet, err := netstack.CreateNetTUN(prof.Addresses, prof.DNS, prof.MTU)
	if err != nil {
		return nil, errors.New("가상 네트워크 스택(netstack)을 초기화하지 못했습니다")
	}

	dev := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))

	var uapi strings.Builder
	uapi.WriteString("private_key=")
	uapi.WriteString(prof.PrivateKeyHex)
	uapi.WriteByte('\n')
	uapi.WriteString("public_key=")
	uapi.WriteString(prof.PeerPublicKeyHex)
	uapi.WriteByte('\n')
	if prof.PeerPresharedKeyHex != "" {
		uapi.WriteString("preshared_key=")
		uapi.WriteString(prof.PeerPresharedKeyHex)
		uapi.WriteByte('\n')
	}
	uapi.WriteString("endpoint=")
	uapi.WriteString(epAddr.String())
	uapi.WriteByte('\n')
	for _, pfx := range prof.AllowedIPs {
		if (pfx.Addr().Is4() && prof.HasIPv4) || (pfx.Addr().Is6() && prof.HasIPv6) {
			uapi.WriteString("allowed_ip=")
			uapi.WriteString(pfx.String())
			uapi.WriteByte('\n')
		}
	}
	if prof.PersistentKeepalive > 0 {
		uapi.WriteString("persistent_keepalive_interval=")
		uapi.WriteString(strconv.Itoa(prof.PersistentKeepalive))
		uapi.WriteByte('\n')
	}

	ipcErr := dev.IpcSet(uapi.String())
	// Clear private key material from profile struct after IPC configuration.
	prof.PrivateKeyHex = ""
	prof.PeerPresharedKeyHex = ""
	if ipcErr != nil {
		dev.Close()
		return nil, errors.New("WireGuard 장치 설정 적용에 실패했습니다")
	}

	if err := dev.Up(); err != nil {
		dev.Close()
		return nil, errors.New("WireGuard 터널을 시작하지 못했습니다")
	}

	// Override process-wide default resolver to pure-Go dialing exclusively through the virtual stack
	// to the configured tunnel DNS IP(s), ignoring any OS nameserver address.
	dnsAddrs := append([]netip.Addr(nil), prof.DNS...)
	net.DefaultResolver = &net.Resolver{
		PreferGo: true,
		Dial: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
			var lastErr error
			for _, dnsIP := range dnsAddrs {
				target := net.JoinHostPort(dnsIP.String(), "53")
				c, dErr := tnet.DialContext(dialCtx, network, target)
				if dErr == nil {
					return c, nil
				}
				lastErr = dErr
			}
			if lastErr == nil {
				lastErr = errors.New("터널 DNS 서버에 연결할 수 없습니다")
			}
			return nil, lastErr
		},
	}

	// Clear proxy environment variables so no HTTP transport can ever pick up host proxy settings.
	for _, envKey := range []string{"HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"} {
		_ = os.Unsetenv(envKey)
	}

	pn := &protectedNetwork{
		profile:      prof,
		tnet:         tnet,
		dev:          dev,
		endpointAddr: epAddr,
	}

	// Bounded initial handshake check: a WireGuard peer only handshakes when traffic or keepalive is sent.
	// Send a tiny DNS query through the tunnel if keepalive is 0 to trigger an initial handshake,
	// and poll briefly without hanging forever.
	if prof.PersistentKeepalive == 0 {
		probeCtx, cancelProbe := context.WithTimeout(ctx, wgHandshakeProbeWait)
		var rnd [2]byte
		_, _ = rand.Read(rnd[:])
		if c, dErr := tnet.DialContext(probeCtx, "udp", net.JoinHostPort(dnsAddrs[0].String(), "53")); dErr == nil {
			_, _ = c.Write([]byte{rnd[0], rnd[1], 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01})
			_ = c.Close()
		}
		cancelProbe()
	}

	deadline := time.Now().Add(wgHandshakeProbeWait)
	for time.Now().Before(deadline) {
		if ctx.Err() != nil {
			break
		}
		if pn.checkHandshakeEstablished() {
			pn.handshakeOK = true
			break
		}
		time.Sleep(200 * time.Millisecond)
	}

	if !pn.handshakeOK {
		pn.Close()
		return nil, errors.New("WireGuard 보호 네트워크 초기 핸드셰이크를 완료하지 못했습니다")
	}

	return pn, nil
}

func (pn *protectedNetwork) checkHandshakeEstablished() bool {
	if pn == nil || pn.dev == nil {
		return false
	}
	state, err := pn.dev.IpcGet()
	if err != nil {
		return false
	}
	for _, line := range strings.Split(state, "\n") {
		if strings.HasPrefix(line, "last_handshake_time_sec=") {
			val := strings.TrimPrefix(line, "last_handshake_time_sec=")
			if sec, convErr := strconv.ParseInt(strings.TrimSpace(val), 10, 64); convErr == nil && sec > 0 {
				return true
			}
		}
	}
	return false
}

func (pn *protectedNetwork) Close() {
	if pn == nil {
		return
	}
	pn.closeOnce.Do(func() {
		if pn.dev != nil {
			pn.dev.Close()
		}
	})
}

func (pn *protectedNetwork) listenPacket(network, addr string) (net.PacketConn, error) {
	if pn == nil || pn.tnet == nil {
		return nil, errors.New("가상 네트워크 스택이 초기화되지 않았습니다")
	}
	var ap netip.AddrPort
	if addr != "" {
		parsed, err := netip.ParseAddrPort(addr)
		if err == nil {
			ap = parsed
		} else if _, portStr, splitErr := net.SplitHostPort(addr); splitErr == nil {
			if p, pErr := strconv.Atoi(portStr); pErr == nil && p >= 0 && p <= 65535 {
				if strings.Contains(network, "6") {
					ap = netip.AddrPortFrom(netip.IPv6Unspecified(), uint16(p))
				} else {
					ap = netip.AddrPortFrom(netip.IPv4Unspecified(), uint16(p))
				}
			}
		}
	}
	if !ap.IsValid() {
		if strings.Contains(network, "6") {
			ap = netip.AddrPortFrom(netip.IPv6Unspecified(), 0)
		} else {
			ap = netip.AddrPortFrom(netip.IPv4Unspecified(), 0)
		}
	}
	return pn.tnet.ListenUDPAddrPort(ap)
}

type wgTCPDialer struct {
	tnet    *netstack.Net
	network string
}

func (d wgTCPDialer) Dial(ctx context.Context, addr string) (net.Conn, error) {
	if d.tnet == nil {
		return nil, errors.New("가상 네트워크 스택이 초기화되지 않았습니다")
	}
	return d.tnet.DialContext(ctx, d.network, addr)
}

func (d wgTCPDialer) DialerNetwork() string {
	return d.network
}
