package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const (
	maxManagedRelayFileBytes = 8192
	maxManagedRelayRespBytes = 16384
	minManagedRelayTTL       = 10 * time.Second
	maxManagedRelayTTL       = 24 * time.Hour
)

type managedRelayConfig struct {
	Version     int    `json:"version"`
	Endpoint    string `json:"endpoint"`
	SPKISHA256  string `json:"spki_sha256"`
	AccessToken string `json:"access_token"`
}

type managedRelaySessionReq struct {
	PublicKey string `json:"public_key"`
}

type managedRelaySessionResp struct {
	Address           string `json:"address"`
	DNS               string `json:"dns"`
	ServerPublicKey   string `json:"server_public_key"`
	WireGuardEndpoint string `json:"wireguard_endpoint"`
	ExpiresUnix       int64  `json:"expires_unix"`
}

type managedRelayHandle struct {
	pn          *protectedNetwork
	httpClient  *http.Client
	sessionURL  string
	accessToken string
	pubKeyB64   string
	device      *deviceSession
	closeOnce   sync.Once
	expiresAt   time.Time
	reservation managedRelaySessionResp
}

func (h *managedRelayHandle) Close() {
	if h == nil {
		return
	}
	h.closeOnce.Do(func() {
		if h.pn != nil {
			h.pn.Close()
		}
		if h.httpClient != nil && h.sessionURL != "" && h.pubKeyB64 != "" {
			revokeCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			if resp, err := h.sessionRequest(revokeCtx, http.MethodDelete); err == nil {
				resp.Body.Close()
			}
		}
		if h.device != nil {
			clear(h.device.key)
		}

		h.accessToken = ""
	})
}

func isValidBearerToken(tok string) bool {
	if len(tok) < 32 || len(tok) > 512 {
		return false
	}
	for i := 0; i < len(tok); i++ {
		b := tok[i]
		ok := (b >= 'A' && b <= 'Z') ||
			(b >= 'a' && b <= 'z') ||
			(b >= '0' && b <= '9') ||
			b == '-' || b == '_' || b == '.' || b == '~'
		if !ok {
			return false
		}
	}
	return true
}

func decodeStrictJSON(data []byte, dst any) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return errors.New("trailing data")
	}
	return nil
}

func readAndValidateManagedRelayConfig(path string, public bool) (*managedRelayConfig, netip.AddrPort, []byte, error) {
	if strings.TrimSpace(path) == "" {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 경로가 비어 있습니다")
	}
	clean := filepath.Clean(path)
	if !filepath.IsAbs(clean) {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 경로는 절대 경로여야 합니다")
	}

	fd, err := unix.Open(clean, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 파일을 열 수 없습니다")
	}
	f := os.NewFile(uintptr(fd), clean)
	if f == nil {
		_ = unix.Close(fd)
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 파일 핸들을 생성할 수 없습니다")
	}
	defer f.Close()

	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정은 일반 파일이어야 합니다")
	}
	if !public && fi.Mode().Perm() != 0600 {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 파일 권한은 0600이어야 합니다")
	}
	if sysSt, ok := fi.Sys().(*syscall.Stat_t); !ok || (!public && int(sysSt.Uid) != os.Getuid()) || sysSt.Nlink != 1 {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 파일의 소유권 또는 링크 상태가 안전하지 않습니다")
	}
	if fi.Size() <= 0 || fi.Size() > maxManagedRelayFileBytes {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 파일 크기가 허용 범위를 벗어났습니다")
	}

	raw, err := io.ReadAll(io.LimitReader(f, maxManagedRelayFileBytes+1))
	if err != nil || len(raw) == 0 || len(raw) > maxManagedRelayFileBytes {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 파일을 읽지 못했습니다")
	}
	defer zeroStringBytes(raw)

	var cfg managedRelayConfig
	if err := decodeStrictJSON(raw, &cfg); err != nil {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 설정 JSON 형식이 올바르지 않습니다")
	}
	if (!public && cfg.Version != 1) || (public && cfg.Version != 2) {
		return nil, netip.AddrPort{}, nil, errors.New("지원하지 않는 관리형 릴레이 설정 버전입니다")
	}

	u, err := url.Parse(cfg.Endpoint)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Path != "" || u.RawQuery != "" || u.Fragment != "" {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 엔드포인트 형식이 올바르지 않습니다")
	}
	provEP, err := netip.ParseAddrPort(u.Host)
	if err != nil || !provEP.IsValid() || provEP.Port() == 0 {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 엔드포인트는 숫자 IP와 포트여야 합니다")
	}

	if len(cfg.SPKISHA256) != 64 || cfg.SPKISHA256 != strings.ToLower(cfg.SPKISHA256) {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 SPKI 지문 형식이 올바르지 않습니다")
	}
	spkiBytes, err := hex.DecodeString(cfg.SPKISHA256)
	if err != nil || len(spkiBytes) != 32 {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 SPKI 지문이 올바르지 않습니다")
	}

	if (public && cfg.AccessToken != "") || (!public && !isValidBearerToken(cfg.AccessToken)) {
		return nil, netip.AddrPort{}, nil, errors.New("관리형 릴레이 액세스 토큰 형식이 올바르지 않습니다")
	}

	return &cfg, provEP, spkiBytes, nil
}

func newPinnedRelayHTTPClient(expectedSPKI []byte) *http.Client {
	tlsCfg := &tls.Config{
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true,
		VerifyConnection: func(cs tls.ConnectionState) error {
			if len(cs.PeerCertificates) == 0 {
				return errors.New("서버 인증서가 없습니다")
			}
			sum := sha256.Sum256(cs.PeerCertificates[0].RawSubjectPublicKeyInfo)
			if subtle.ConstantTimeCompare(sum[:], expectedSPKI) != 1 {
				return errors.New("서버 인증서 SPKI 피닝 검증에 실패했습니다")
			}
			return nil
		},
	}
	tr := &http.Transport{
		Proxy:           nil,
		TLSClientConfig: tlsCfg,
		DialContext: (&net.Dialer{
			Timeout: 10 * time.Second,
		}).DialContext,
	}
	return &http.Client{
		Transport: tr,
		Timeout:   15 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return errors.New("리다이렉트는 허용되지 않습니다")
		},
	}
}

func startManagedRelay(ctx context.Context, configPath, identityDir string) (*managedRelayHandle, error) {
	cfg, provEP, spkiBytes, err := readAndValidateManagedRelayConfig(configPath, identityDir != "")
	if err != nil {
		return nil, err
	}

	privKey, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, errors.New("WireGuard 키 쌍을 생성하지 못했습니다")
	}
	privBytes := privKey.Bytes()
	privKeyHex := hex.EncodeToString(privBytes)
	zeroStringBytes(privBytes)
	pubKeyB64 := base64.StdEncoding.EncodeToString(privKey.PublicKey().Bytes())

	httpClient := newPinnedRelayHTTPClient(spkiBytes)
	sessionURL := "https://" + provEP.String() + "/v1/session"

	handle := &managedRelayHandle{httpClient: httpClient, sessionURL: sessionURL, accessToken: cfg.AccessToken, pubKeyB64: pubKeyB64}
	reqCtx, cancelReq := context.WithTimeout(ctx, 26*time.Second)
	defer cancelReq()
	if identityDir != "" {
		origin := "https://" + provEP.String()
		handle.device, err = fetchDeviceSession(reqCtx, httpClient, origin, cfg.SPKISHA256, identityDir)
		if err != nil {
			return nil, err
		}
		handle.sessionURL = origin + "/v2/session"
	}
	resp, err := handle.reserve(reqCtx)
	if err != nil {
		return nil, err
	}
	respBytes, readErr := io.ReadAll(io.LimitReader(resp.Body, maxManagedRelayRespBytes+1))
	_ = resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, errors.New("관리형 릴레이 세션 인증 또는 발급에 실패했습니다")
	}

	ready := false
	defer func() {
		if !ready {
			handle.Close()
		}
	}()
	if readErr != nil || len(respBytes) == 0 || len(respBytes) > maxManagedRelayRespBytes {
		return nil, errors.New("관리형 릴레이 세션 응답을 읽지 못했습니다")
	}

	var sResp managedRelaySessionResp
	if err := decodeStrictJSON(respBytes, &sResp); err != nil {
		return nil, errors.New("관리형 릴레이 세션 응답 형식이 올바르지 않습니다")
	}

	addrPrefix, err := netip.ParsePrefix(strings.TrimSpace(sResp.Address))
	if err != nil || !addrPrefix.IsValid() || !addrPrefix.Addr().Is4() || addrPrefix.Bits() != 32 {
		return nil, errors.New("관리형 릴레이 클라이언트 주소가 올바르지 않습니다")
	}
	dnsAddr, err := netip.ParseAddr(strings.TrimSpace(sResp.DNS))
	if err != nil || !dnsAddr.IsValid() || !dnsAddr.Is4() {
		return nil, errors.New("관리형 릴레이 DNS 주소가 올바르지 않습니다")
	}
	serverPubHex, err := decodeWGKeyBase64ToHex(sResp.ServerPublicKey)
	if err != nil {
		return nil, errors.New("관리형 릴레이 서버 공개키가 올바르지 않습니다")
	}
	wgEP, err := netip.ParseAddrPort(strings.TrimSpace(sResp.WireGuardEndpoint))
	if err != nil || !wgEP.IsValid() || wgEP.Port() == 0 || wgEP.Addr().Unmap() != provEP.Addr().Unmap() {
		return nil, errors.New("관리형 릴레이 WireGuard 엔드포인트가 올바르지 않습니다")
	}
	ttl := time.Until(time.Unix(sResp.ExpiresUnix, 0))
	if ttl < minManagedRelayTTL || ttl > maxManagedRelayTTL {
		return nil, errors.New("관리형 릴레이 세션 유효 기간이 허용 범위를 벗어났습니다")
	}

	prof := &wireGuardProfile{
		PrivateKeyHex:       privKeyHex,
		Addresses:           []netip.Addr{addrPrefix.Addr()},
		AddressPrefixes:     []netip.Prefix{addrPrefix},
		DNS:                 []netip.Addr{dnsAddr},
		MTU:                 defaultWGMTU,
		PeerPublicKeyHex:    serverPubHex,
		EndpointHost:        wgEP.Addr().String(),
		EndpointPort:        wgEP.Port(),
		AllowedIPs:          []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0")},
		PersistentKeepalive: 25,
		HasIPv4:             true,
		HasIPv6:             false,
	}

	pn, err := startProtectedProfile(ctx, prof)
	if err != nil {
		return nil, err
	}
	handle.pn = pn
	handle.reservation = sResp
	handle.expiresAt = time.Unix(sResp.ExpiresUnix, 0)
	ready = true
	return handle, nil
}
