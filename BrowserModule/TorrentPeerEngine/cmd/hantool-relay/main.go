package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

const (
	defaultMaxPeers = 64
	defaultTTL      = time.Hour
	minTTL          = 10 * time.Second
	maxTTL          = 24 * time.Hour
	maxBodyBytes    = 4096
	reapInterval    = 5 * time.Second
)

type config struct {
	listenAddr        netip.AddrPort
	endpointAddr      netip.AddrPort
	certPath          string
	keyPath           string
	tokenFile         string
	authorizedDevices string
	pendingDevices    string
	pool              netip.Prefix
	dnsAddr           netip.Addr
	tunFD             int
	loopbackLab       bool
	trackerTarget     netip.AddrPort
	peerTarget        netip.AddrPort
	maxPeers          int
	deviceTTL         time.Duration
}

type session struct {
	pubKeyHex   string
	ip          netip.Addr
	expiresAt   time.Time
	isV2        bool
	ownerDevice [32]byte
}

type sessionRequest struct {
	PublicKey  string `json:"public_key"`
	TTLSeconds int64  `json:"ttl_seconds,omitempty"`
}

type sessionResponse struct {
	Address           string `json:"address"`
	DNS               string `json:"dns"`
	ServerPublicKey   string `json:"server_public_key"`
	WireGuardEndpoint string `json:"wireguard_endpoint"`
	ExpiresUnix       int64  `json:"expires_unix"`
}

type relayServer struct {
	cfg       config
	token     []byte
	devAuth   *deviceAuth
	serverPub string
	dev       *device.Device

	mu       sync.Mutex
	sessions map[[32]byte]*session
	usedIPs  map[netip.Addr]bool
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "relay_server: %v\n", err)
		os.Exit(1)
	}
}

func parseFlags() (config, error) {
	var (
		listenStr         = flag.String("listen", "", "TLS 1.3 listen numericIP:port")
		endpointStr       = flag.String("endpoint", "", "WireGuard endpoint numericIP:udpPort")
		certPath          = flag.String("cert", "", "TLS certificate PEM path")
		keyPath           = flag.String("key", "", "TLS private key PEM path")
		tokenFile         = flag.String("token-file", "", "Bearer token file (mode 0600, owned by current user)")
		authorizedDevices = flag.String("authorized-devices", "", "Authorized Ed25519 device public keys file (mode 0600)")
		pendingDevices    = flag.String("pending-devices", "", "Pending Ed25519 device public keys snapshot file (mode 0600)")
		poolStr           = flag.String("pool", "", "IPv4 CIDR pool (e.g. 10.230.0.0/24)")
		dnsStr            = flag.String("dns", "", "DNS numeric IP (e.g. 10.230.0.1)")
		tunFD             = flag.Int("tun-fd", -1, "Pre-opened isolated operator-managed native TUN file descriptor")
		loopbackLab       = flag.Bool("loopback-lab", false, "Enable offline controlled loopback lab mode")
		trackerStr        = flag.String("tracker-target", "", "Loopback tracker target ip:port (lab mode)")
		peerStr           = flag.String("peer-target", "", "Loopback peer target ip:port (lab mode)")
		deviceTTL         = flag.Duration("device-lease", v2MaxTTL, "Signed device reservation lifetime (20s to 15m)")
		maxPeersFlag      = flag.Int("max-peers", defaultMaxPeers, "Maximum concurrent peers")
	)
	flag.Parse()

	var cfg config
	var err error

	if cfg.listenAddr, err = parseNumericAddrPort(*listenStr); err != nil {
		return cfg, fmt.Errorf("invalid -listen: %w", err)
	}
	if cfg.endpointAddr, err = parseNumericAddrPort(*endpointStr); err != nil {
		return cfg, fmt.Errorf("invalid -endpoint: %w", err)
	}
	if *certPath == "" || *keyPath == "" {
		return cfg, errors.New("-cert and -key are required")
	}
	if *tokenFile == "" && *authorizedDevices == "" {
		return cfg, errors.New("at least one of -token-file or -authorized-devices is required")
	}
	if *authorizedDevices != "" {
		if *pendingDevices == "" {
			return cfg, errors.New("a separate pending snapshot path is required")
		}
		pendingParent, err := filepath.EvalSymlinks(filepath.Dir(*pendingDevices))
		if err != nil {
			return cfg, errors.New("pending directory unavailable")
		}
		pending, _ := filepath.Abs(filepath.Join(pendingParent, filepath.Base(*pendingDevices)))
		for _, v := range []string{*authorizedDevices, *tokenFile, *certPath, *keyPath} {
			if v == "" {
				continue
			}
			real, err := filepath.EvalSymlinks(v)
			if err != nil {
				return cfg, errors.New("operator input missing")
			}
			absolute, _ := filepath.Abs(real)
			if absolute == pending {
				return cfg, errors.New("pending snapshot must be separate from trusted operator files")
			}
		}
	}
	cfg.certPath = *certPath
	cfg.keyPath = *keyPath
	cfg.tokenFile = *tokenFile
	cfg.authorizedDevices = *authorizedDevices
	cfg.pendingDevices = *pendingDevices

	prefix, err := netip.ParsePrefix(*poolStr)
	if err != nil || !prefix.Addr().Is4() || prefix.Bits() > 30 {
		return cfg, errors.New("invalid -pool: must be IPv4 CIDR with prefix <= 30")
	}
	cfg.pool = prefix.Masked()

	dnsAddr, err := netip.ParseAddr(*dnsStr)
	if err != nil || !dnsAddr.IsValid() {
		return cfg, errors.New("invalid -dns: must be a numeric IP")
	}
	cfg.dnsAddr = dnsAddr

	if *maxPeersFlag <= 0 {
		return cfg, errors.New("-max-peers must be > 0")
	}
	if *deviceTTL < 20*time.Second || *deviceTTL > v2MaxTTL {
		return cfg, errors.New("device lease outside permitted range")
	}
	cfg.deviceTTL = *deviceTTL
	cfg.maxPeers = *maxPeersFlag

	hasTunFD := *tunFD >= 0
	if hasTunFD == *loopbackLab {
		return cfg, errors.New("specify exactly one of -tun-fd (>= 0) or -loopback-lab")
	}
	cfg.tunFD = *tunFD
	cfg.loopbackLab = *loopbackLab

	if cfg.loopbackLab {
		loopbackV4 := netip.MustParseAddr("127.0.0.1")
		if cfg.listenAddr.Addr() != loopbackV4 || cfg.endpointAddr.Addr() != loopbackV4 {
			return cfg, errors.New("-loopback-lab requires -listen and -endpoint on 127.0.0.1")
		}
		if cfg.trackerTarget, err = parseLoopbackTarget(*trackerStr); err != nil {
			return cfg, fmt.Errorf("invalid -tracker-target: %w", err)
		}
		if cfg.peerTarget, err = parseLoopbackTarget(*peerStr); err != nil {
			return cfg, fmt.Errorf("invalid -peer-target: %w", err)
		}
	}

	return cfg, nil
}

func parseNumericAddrPort(s string) (netip.AddrPort, error) {
	ap, err := netip.ParseAddrPort(s)
	if err != nil {
		return netip.AddrPort{}, err
	}
	if !ap.Addr().IsValid() || ap.Port() == 0 {
		return netip.AddrPort{}, errors.New("address and non-zero port required")
	}
	return ap, nil
}

func parseLoopbackTarget(s string) (netip.AddrPort, error) {
	ap, err := parseNumericAddrPort(s)
	if err != nil {
		return netip.AddrPort{}, err
	}
	if !ap.Addr().IsLoopback() {
		return netip.AddrPort{}, errors.New("must be loopback address")
	}
	return ap, nil
}

func loadTokenFile(path string) ([]byte, error) {
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, errors.New("cannot open token file")
	}
	f := os.NewFile(uintptr(fd), "token")
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() {
		return nil, errors.New("token file must be a regular file")
	}
	if fi.Mode().Perm() != 0600 {
		return nil, errors.New("token file must have mode 0600")
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return nil, errors.New("unable to verify token file ownership")
	}
	if int(st.Uid) != os.Geteuid() || st.Nlink != 1 || fi.Size() > 514 {
		return nil, errors.New("token file must be owned by current user")
	}

	raw, err := io.ReadAll(io.LimitReader(f, 515))
	if err != nil {
		return nil, err
	}
	tok := strings.TrimSpace(string(raw))
	if len(tok) < 32 || len(tok) > 512 {
		return nil, errors.New("token must be at least 32 bytes")
	}
	for i := 0; i < len(tok); i++ {
		c := tok[i]
		isAlphaNum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !isAlphaNum && c != '-' && c != '_' && c != '.' && c != '~' {
			return nil, errors.New("token must be URL-safe")
		}
	}
	return []byte(tok), nil
}

func generateWireGuardKeypair() (priv [32]byte, pub [32]byte, err error) {
	if _, err = rand.Read(priv[:]); err != nil {
		return priv, pub, err
	}
	priv[0] &= 248
	priv[31] &= 127
	priv[31] |= 64
	derived, err := curve25519.X25519(priv[:], curve25519.Basepoint)
	if err != nil {
		return priv, pub, err
	}
	copy(pub[:], derived)
	return priv, pub, nil
}

func run() error {
	cfg, err := parseFlags()
	if err != nil {
		return err
	}

	var token []byte
	if cfg.tokenFile != "" {
		token, err = loadTokenFile(cfg.tokenFile)
		if err != nil {
			return fmt.Errorf("token-file: %w", err)
		}
	}

	tlsCert, err := tls.LoadX509KeyPair(cfg.certPath, cfg.keyPath)
	if err != nil {
		return fmt.Errorf("tls keypair: %w", err)
	}

	var devAuth *deviceAuth
	if cfg.authorizedDevices != "" {
		devAuth, err = newDeviceAuth(cfg.authorizedDevices, cfg.pendingDevices, tlsCert)
		if err != nil {
			return fmt.Errorf("authorized-devices: %w", err)
		}
	}

	privKey, pubKey, err := generateWireGuardKeypair()
	if err != nil {
		return fmt.Errorf("keygen: %w", err)
	}

	gatewayIP := cfg.pool.Addr().Next()
	usedIPs := map[netip.Addr]bool{
		cfg.pool.Addr(): true, // network address
		gatewayIP:       true, // gateway
	}
	if cfg.pool.Contains(cfg.dnsAddr) {
		usedIPs[cfg.dnsAddr] = true
	}

	var (
		tunDev     tun.Device
		tnet       *netstack.Net
		labClosers []io.Closer
	)

	if cfg.loopbackLab {
		tunDev, tnet, err = netstack.CreateNetTUN(
			[]netip.Addr{gatewayIP},
			[]netip.Addr{cfg.dnsAddr},
			device.DefaultMTU,
		)
		if err != nil {
			return fmt.Errorf("create netstack tun: %w", err)
		}
	} else {
		tunFile := os.NewFile(uintptr(cfg.tunFD), "tun")
		if tunFile == nil {
			return errors.New("invalid -tun-fd")
		}
		tunDev, err = tun.CreateTUNFromFile(tunFile, device.DefaultMTU)
		if err != nil {
			_ = tunFile.Close()
			return fmt.Errorf("create tun from fd: %w", err)
		}
	}

	dev := device.NewDevice(tunDev, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	uapiConf := fmt.Sprintf("private_key=%s\nlisten_port=%d\n", hex.EncodeToString(privKey[:]), cfg.endpointAddr.Port())
	if err := dev.IpcSet(uapiConf); err != nil {
		dev.Close()
		return fmt.Errorf("wireguard ipcset: %w", err)
	}
	if err := dev.Up(); err != nil {
		dev.Close()
		return fmt.Errorf("wireguard up: %w", err)
	}

	srv := &relayServer{
		cfg:       cfg,
		token:     token,
		devAuth:   devAuth,
		serverPub: base64.StdEncoding.EncodeToString(pubKey[:]),
		dev:       dev,
		sessions:  make(map[[32]byte]*session),
		usedIPs:   usedIPs,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	var wg sync.WaitGroup
	if cfg.loopbackLab {
		for _, target := range []netip.AddrPort{cfg.trackerTarget, cfg.peerTarget} {
			ln, err := tnet.ListenTCP(&net.TCPAddr{IP: gatewayIP.AsSlice(), Port: int(target.Port())})
			if err != nil {
				for _, c := range labClosers {
					_ = c.Close()
				}
				dev.Close()
				return fmt.Errorf("lab tcp listen: %w", err)
			}
			labClosers = append(labClosers, ln)
			wg.Add(1)
			go func(l net.Listener, dst netip.AddrPort) {
				defer wg.Done()
				serveLabForwarder(ctx, l, dst)
			}(ln, target)
		}
	}

	wg.Add(1)
	go func() {
		defer wg.Done()
		srv.reapLoop(ctx)
	}()

	mux := http.NewServeMux()
	if len(token) > 0 {
		mux.HandleFunc("/v1/session", srv.handleSession)
	}
	if devAuth != nil {
		mux.HandleFunc("/v2/epoch", srv.handleEpoch)
		mux.HandleFunc("/v2/session", srv.handleSessionV2)
	}

	httpSrv := &http.Server{
		Addr:    cfg.listenAddr.String(),
		Handler: mux,
		TLSConfig: &tls.Config{
			MinVersion:   tls.VersionTLS13,
			MaxVersion:   tls.VersionTLS13,
			Certificates: []tls.Certificate{tlsCert},
		},
		ErrorLog:    log.New(io.Discard, "", 0),
		ReadTimeout: 15 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 8192,
		ReadHeaderTimeout: 10 * time.Second,
	}

	ln, err := tls.Listen("tcp", cfg.listenAddr.String(), httpSrv.TLSConfig)
	if err != nil {
		stop()
		for _, c := range labClosers {
			_ = c.Close()
		}
		dev.Close()
		wg.Wait()
		return fmt.Errorf("tls listen: %w", err)
	}

	// Emit only nonsecret readiness.
	fmt.Println("ready")

	errCh := make(chan error, 1)
	go func() {
		if err := httpSrv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
		close(errCh)
	}()

	select {
	case <-ctx.Done():
	case serveErr := <-errCh:
		if serveErr != nil {
			stop()
			for _, c := range labClosers {
				_ = c.Close()
			}
			dev.Close()
			wg.Wait()
			return serveErr
		}
	}

	shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = httpSrv.Shutdown(shutCtx)
	for _, c := range labClosers {
		_ = c.Close()
	}
	dev.Close()
	wg.Wait()
	return nil
}

func serveLabForwarder(ctx context.Context, ln net.Listener, target netip.AddrPort) {
	go func() {
		<-ctx.Done()
		_ = ln.Close()
	}()
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go func(src net.Conn) {
			defer src.Close()
			dst, err := net.DialTimeout("tcp", target.String(), 10*time.Second)
			if err != nil {
				return
			}
			defer dst.Close()
			// Lab-only synthetic tunnel and loopback socket tuples allow correlating both observers.
			fmt.Fprintf(os.Stderr, "LAB_FORWARD %s %s %s\n", src.RemoteAddr(), dst.LocalAddr(), dst.RemoteAddr())
			done := make(chan struct{}, 2)
			go func() {
				_, _ = io.Copy(dst, src)
				done <- struct{}{}
			}()
			go func() {
				_, _ = io.Copy(src, dst)
				done <- struct{}{}
			}()
			<-done
		}(c)
	}
}

func (s *relayServer) handleSession(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/v1/session" {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodPost && r.Method != http.MethodDelete {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !s.authorized(r.Header.Get("Authorization")) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	var req sessionRequest
	if err := dec.Decode(&req); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	if dec.Decode(&struct{}{}) != io.EOF {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}

	rawPub, err := base64.StdEncoding.DecodeString(req.PublicKey)
	if err != nil || len(rawPub) != 32 {
		http.Error(w, "invalid public_key", http.StatusBadRequest)
		return
	}
	var pubKey [32]byte
	copy(pubKey[:], rawPub)

	if r.Method == http.MethodDelete {
		s.handleDeleteOwned(w, pubKey, false, [32]byte{})
		return
	}

	ttl := defaultTTL
	if req.TTLSeconds != 0 {
		if req.TTLSeconds < 10 || req.TTLSeconds > 86400 {
			http.Error(w, "invalid ttl_seconds", http.StatusBadRequest)
			return
		}
		ttl = time.Duration(req.TTLSeconds) * time.Second
	}

	s.handleCreateOwned(w, pubKey, ttl, false, [32]byte{})
}

func (s *relayServer) authorized(header string) bool {
	const prefix = "Bearer "
	if !strings.HasPrefix(header, prefix) {
		return false
	}
	got := []byte(header[len(prefix):])
	return subtle.ConstantTimeCompare(got, s.token) == 1
}

func (s *relayServer) handleCreateOwned(w http.ResponseWriter, pubKey [32]byte, ttl time.Duration, isV2 bool, ownerDevice [32]byte) {
	now := time.Now()
	expiresAt := now.Add(ttl)

	s.mu.Lock()
	defer s.mu.Unlock()

	if existing, ok := s.sessions[pubKey]; ok {
		if existing.isV2 != isV2 || (isV2 && existing.ownerDevice != ownerDevice) {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		if isV2 && s.cfg.loopbackLab {
			fmt.Fprintln(os.Stderr, "LAB_RENEWED")
		}
		existing.expiresAt = expiresAt
		s.writeSessionResponse(w, existing)
		return
	}

	if isV2 {
		count := 0
		for _, existing := range s.sessions {
			if existing.isV2 && existing.ownerDevice == ownerDevice {
				count++
			}
		}
		if count >= 4 {
			http.Error(w, "device capacity reached", http.StatusTooManyRequests)
			return
		}
	}
	if len(s.sessions) >= s.cfg.maxPeers {
		http.Error(w, "peer capacity reached", http.StatusServiceUnavailable)
		return
	}

	ip, ok := s.allocateIPLocked()
	if !ok {
		http.Error(w, "pool exhausted", http.StatusServiceUnavailable)
		return
	}

	pubHex := hex.EncodeToString(pubKey[:])
	ipc := fmt.Sprintf("public_key=%s\nreplace_allowed_ips=true\nallowed_ip=%s/32\n", pubHex, ip.String())
	if err := s.dev.IpcSet(ipc); err != nil {
		delete(s.usedIPs, ip)
		http.Error(w, "wireguard error", http.StatusInternalServerError)
		return
	}

	sess := &session{
		pubKeyHex:   pubHex,
		ip:          ip,
		expiresAt:   expiresAt,
		isV2:        isV2,
		ownerDevice: ownerDevice,
	}
	s.sessions[pubKey] = sess
	s.writeSessionResponse(w, sess)
}

func (s *relayServer) handleDeleteOwned(w http.ResponseWriter, pubKey [32]byte, isV2 bool, ownerDevice [32]byte) {
	s.mu.Lock()
	defer s.mu.Unlock()

	sess, ok := s.sessions[pubKey]
	if !ok {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if sess.isV2 != isV2 || (isV2 && sess.ownerDevice != ownerDevice) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}

	ipc := fmt.Sprintf("public_key=%s\nremove=true\n", sess.pubKeyHex)
	if err := s.dev.IpcSet(ipc); err != nil {
		http.Error(w, "wireguard error", http.StatusInternalServerError)
		return
	}

	delete(s.usedIPs, sess.ip)
	delete(s.sessions, pubKey)
	w.WriteHeader(http.StatusNoContent)
}

func (s *relayServer) allocateIPLocked() (netip.Addr, bool) {
	broadcast := broadcastAddr(s.cfg.pool)
	for addr := s.cfg.pool.Addr().Next(); s.cfg.pool.Contains(addr); addr = addr.Next() {
		if addr == broadcast {
			break
		}
		if !s.usedIPs[addr] {
			s.usedIPs[addr] = true
			return addr, true
		}
	}
	return netip.Addr{}, false
}

func broadcastAddr(p netip.Prefix) netip.Addr {
	b := p.Addr().As4()
	mask := ^uint32(0) >> p.Bits()
	ipVal := uint32(b[0])<<24 | uint32(b[1])<<16 | uint32(b[2])<<8 | uint32(b[3])
	bcast := ipVal | mask
	return netip.AddrFrom4([4]byte{byte(bcast >> 24), byte(bcast >> 16), byte(bcast >> 8), byte(bcast)})
}

func (s *relayServer) writeSessionResponse(w http.ResponseWriter, sess *session) {
	resp := sessionResponse{
		Address:           sess.ip.String() + "/32",
		DNS:               s.cfg.dnsAddr.String(),
		ServerPublicKey:   s.serverPub,
		WireGuardEndpoint: s.cfg.endpointAddr.String(),
		ExpiresUnix:       sess.expiresAt.Unix(),
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(resp)
}

func (s *relayServer) reapLoop(ctx context.Context) {
	ticker := time.NewTicker(reapInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-ticker.C:
			s.reapExpired(now)
		}
	}
}

func (s *relayServer) reapExpired(now time.Time) {
	if s.devAuth != nil {
		_ = s.devAuth.reloadAuthorized()
		s.devAuth.mu.Lock()
		changed := s.devAuth.pruneLocked(now)
		var keys [][32]byte
		if changed {
			keys = s.devAuth.pendingKeysLocked()
		}
		if changed {
			s.devAuth.writePendingSnapshot(keys)
		}
		s.devAuth.mu.Unlock()
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	for k, sess := range s.sessions {
		revoked := sess.isV2 && s.devAuth != nil && !s.devAuth.isAuthorized(sess.ownerDevice)
		if !now.Before(sess.expiresAt) || revoked {
			ipc := fmt.Sprintf("public_key=%s\nremove=true\n", sess.pubKeyHex)
			if err := s.dev.IpcSet(ipc); err != nil {
				continue
			}
			delete(s.usedIPs, sess.ip)
			delete(s.sessions, k)
		}
	}
}
