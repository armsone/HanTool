package main

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"math"
	"math/bits"
	"net"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/anacrolix/dht/v2"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/sys/unix"
)

const EngineDisplayName = "Copyright Act, Article 30 (Reproduction for Private Use)"

type ProgressMessage struct {
	PeerHealth       *peerHealthSummary `json:"peer_health,omitempty"`
	Type             string             `json:"type"` // "info", "progress", "metadata_resolved", "complete", "error"
	State            string             `json:"state,omitempty"`
	BytesCompleted   int64              `json:"bytes_completed"`
	TotalBytes       int64              `json:"total_bytes"`
	Progress         float64            `json:"progress"`
	DownloadRate     int64              `json:"download_rate"`
	PeersCount       int                `json:"peers_count"`
	TargetFile       string             `json:"target_file,omitempty"`
	InfoHash         string             `json:"info_hash,omitempty"`
	InfoHashV2       string             `json:"info_hash_v2,omitempty"`
	Title            string             `json:"title,omitempty"`
	Message          string             `json:"message,omitempty"`
	NoUploadEnforced bool               `json:"no_upload_enforced"`
	PublicIPVisible  bool               `json:"public_ip_visible"`
	EngineName       string             `json:"engine_name,omitempty"`
}

// directConsent is set only by an unambiguous -allow-direct: peers and trackers see this Mac's address.
var directConsent bool

func emitJSON(msg ProgressMessage) {
	if directConsent {
		// Every message of a direct run says so, errors included.
		msg.PublicIPVisible, msg.NoUploadEnforced = true, true
	}
	if msg.EngineName == "" {
		msg.EngineName = EngineDisplayName
	}
	data, err := json.Marshal(msg)
	if err == nil {
		fmt.Println(string(data))
	}
}

func sanitizeSingleName(name string) (string, error) {
	clean := filepath.Clean(name)
	if clean == "" || clean == "." || clean == ".." || filepath.IsAbs(clean) {
		return "", fmt.Errorf("invalid empty or traversal name: %q", name)
	}
	if strings.Contains(clean, "/") || strings.Contains(clean, "\\") {
		return "", fmt.Errorf("name cannot contain directory separators: %q", clean)
	}
	if strings.TrimSpace(clean) != clean {
		return "", fmt.Errorf("name contains leading/trailing whitespace: %q", clean)
	}
	return clean, nil
}

func sanitizeRelativePath(p string) (string, error) {
	clean := filepath.Clean(p)
	if filepath.IsAbs(clean) || strings.HasPrefix(clean, "..") || clean == "." || clean == "" {
		return "", fmt.Errorf("invalid path traversal element: %q", p)
	}
	parts := strings.Split(clean, string(filepath.Separator))
	for _, part := range parts {
		if part == ".." || part == "." || part == "" || strings.Contains(part, "/") || strings.Contains(part, "\\") {
			return "", fmt.Errorf("unsafe path element: %q", part)
		}
	}
	return clean, nil
}

type loopbackDialer struct{}

func (loopbackDialer) Dial(ctx context.Context, addr string) (net.Conn, error) {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, fmt.Errorf("invalid peer address: %w", err)
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return nil, fmt.Errorf("non-loopback peer connection blocked in local test mode: %s", host)
	}
	var d net.Dialer
	return d.DialContext(ctx, "tcp", addr)
}

func (loopbackDialer) DialerNetwork() string {
	return "tcp"
}

func main() {
	if len(os.Args) > 1 && (os.Args[1] == "--version" || os.Args[1] == "-version" || os.Args[1] == "version") {
		fmt.Println(EngineDisplayName)
		return
	}

	torrentFile := flag.String("torrent", "", "Path to .torrent file")
	stagingDir := flag.String("staging", "", "Staging directory for download (created by helper)")
	destDir := flag.String("dest", "", "Final destination directory")
	localTestMode := flag.Bool("local-test", false, "Disable DHT/port forwarding/public trackers and restrict to loopback")
	resumeMode := flag.Bool("resume", false, "Verify and resume existing owned staging directory")
	taskID := flag.String("task-id", "", "Stable task UUID for staging ownership and publish journal")
	publishJournalPath := flag.String("publish-journal", "", "Optional path to crash-recoverable publish journal JSON")
	resolveMagnetFlag := flag.Bool("resolve-magnet", false, "Resolve magnet metadata to -torrent output path and exit")
	magnetFile := flag.String("magnet-file", "", "Path to private file containing magnet URI")
	expectedBTIH := flag.String("expected-btih", "", "Expected 40-char hex v1 infohash")
	expectedBTMH := flag.String("expected-btmh", "", "Expected 64-char hex v2 infohash")
	magnetURI := flag.String("magnet", "", "Direct magnet URI (prefer -magnet-file)")
	flag.BoolVar(&observeOverlayPeers, "observe-public-peers", false, "Print aggregate peer address checks without a transfer cap")
	flag.BoolVar(&verifyOverlayPiece, "verify-public-piece", false, "Internal verification: request only the first hashed piece and do not publish a file")
	publicOverlay := flag.Bool("public-overlay", false, "Use the embedded volunteer BitTorrent circuit")
	innerOverlay := flag.String("overlay-session", "", "Internal sandboxed session")
	wireguardProfile := flag.String("wireguard-profile", "", "Absolute path to private 0600 WireGuard profile")
	allowDirect := flag.Bool("allow-direct", false, "Allow peer-visible direct traffic after user consent")
	catalog := flag.String("relay-catalog", "", "Public relay operator catalog")
	identity := flag.String("relay-identity-dir", "", "Private local directory for device identity")
	managedRelay := flag.String("managed-relay", "", "Absolute path to private 0600 managed relay provisioning JSON")
	validateWGProfile := flag.String("validate-wireguard-profile", "", "Validate WireGuard profile offline and exit")
	versionFlag := flag.Bool("version", false, "Print engine name and exit")
	flag.Parse()

	if *versionFlag {
		fmt.Println(EngineDisplayName)
		return
	}

	if *validateWGProfile != "" {
		if _, err := validateWireGuardProfileFile(*validateWGProfile); err != nil {
			fmt.Fprintln(os.Stderr, err.Error())
			os.Exit(1)
		}
		fmt.Println("WireGuard 프로필 검증에 성공했습니다")
		return
	}

	if (*catalog == "") != (*identity == "") || (*catalog != "" && *managedRelay != "") {
		emitJSON(ProgressMessage{Type: "error", Message: "중계 설정을 확인할 수 없습니다."})
		os.Exit(1)
	}
	if *catalog != "" {
		*managedRelay = *catalog
	}
	if (verifyOverlayPiece || observeOverlayPeers) && !*publicOverlay && *innerOverlay == "" {
		emitJSON(ProgressMessage{Type: "error", Message: "공개 중계 검증 모드가 필요합니다."})
		os.Exit(1)
	}
	if *publicOverlay || *innerOverlay != "" {
		if *allowDirect || *localTestMode || *wireguardProfile != "" || *managedRelay != "" || (*publicOverlay && *innerOverlay != "") {
			emitJSON(ProgressMessage{Type: "error", Message: "중계 설정이 충돌합니다."})
			os.Exit(1)
		}
		if *publicOverlay {
			e := runOverlaySupervisor()
			// Every child has been waited for; this is the one sum the app receives.
			overlayUpload.report()
			if e != nil {
				if _, reported := e.(*exec.ExitError); !reported {
					emitJSON(ProgressMessage{Type: "error", Message: e.Error(), NoUploadEnforced: true})
				}
				os.Exit(1)
			}
			return
		}
		if e := readOverlaySession(*innerOverlay); e != nil {
			emitJSON(ProgressMessage{Type: "error", Message: "보호 세션을 사용할 수 없습니다."})
			os.Exit(1)
		}
	}
	// Direct consent is narrow: it never combines with another route, and no flag at all is never direct.
	noOtherRoute := overlaySession == nil && !*localTestMode && *wireguardProfile == "" && *managedRelay == ""
	// flag.NArg catches "-allow-direct false", which would otherwise consent and drop the remaining flags.
	directConsent = *allowDirect && noOtherRoute && flag.NArg() == 0
	if (*allowDirect && !directConsent) || (!*allowDirect && noOtherRoute) {
		emitJSON(ProgressMessage{Type: "error", Message: "보호 중계가 준비되지 않아 연결을 중단했습니다."})
		os.Exit(1)
	}
	if *localTestMode && *wireguardProfile != "" {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: "로컬 테스트 모드(-local-test)와 WireGuard 보호 모드(-wireguard-profile)는 함께 사용할 수 없습니다",
		})
		os.Exit(1)
	}
	if *localTestMode && *managedRelay != "" {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: "로컬 테스트 모드(-local-test)와 관리형 릴레이 모드(-managed-relay)는 함께 사용할 수 없습니다",
		})
		os.Exit(1)
	}
	if *wireguardProfile != "" && *managedRelay != "" {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: "WireGuard 보호 모드(-wireguard-profile)와 관리형 릴레이 모드(-managed-relay)는 함께 사용할 수 없습니다",
		})
		os.Exit(1)
	}

	finish := func(err error) {
		// Covers runs that never created a client; a run that did has already reported at close.
		processUpload.report()
		if (verifyOverlayPiece || observeOverlayPeers) && overlaySession != nil {
			overlaySession.reportWitnesses()
			if err != nil {
				emitJSON(ProgressMessage{Type: "error", Message: err.Error(), NoUploadEnforced: true})
			}
		}
		if err != nil {
			os.Exit(1)
		}
	}
	if *resolveMagnetFlag {
		if *torrentFile == "" || (*magnetFile == "" && *magnetURI == "") {
			emitJSON(ProgressMessage{
				Type:    "error",
				Message: "마그넷 메타데이터 조회에 필요한 인자가 누락되었습니다 (-torrent, -magnet-file)",
			})
			os.Exit(1)
		}
		finish(resolveMagnet(*magnetFile, *magnetURI, *expectedBTIH, *expectedBTMH, *torrentFile, *localTestMode, *wireguardProfile, *managedRelay, *identity, *taskID))
		return
	}

	if *torrentFile == "" || *stagingDir == "" || *destDir == "" {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: "필수 인자가 누락되었습니다 (-torrent, -staging, -dest)",
		})
		os.Exit(1)
	}

	finish(run(*torrentFile, *stagingDir, *destDir, *localTestMode, *wireguardProfile, *managedRelay, *identity, *resumeMode, *taskID, *publishJournalPath))
}

type stopReason int

const (
	stopNone stopReason = iota
	stopPause
	stopCancel
)

func startStopMonitor(runCtx context.Context, requestStop func(stopReason)) func() {
	sigChan := make(chan os.Signal, 1)
	signal.Notify(sigChan, os.Interrupt, syscall.SIGTERM)
	go func() {
		select {
		case <-sigChan:
			requestStop(stopPause)
		case <-runCtx.Done():
		}
	}()

	go func() {
		reader := bufio.NewReader(os.Stdin)
		for {
			line, rerr := reader.ReadString('\n')
			cmd := strings.ToUpper(strings.TrimSpace(line))
			if cmd == "CANCEL" {
				requestStop(stopCancel)
				return
			}
			if cmd == "PAUSE" {
				requestStop(stopPause)
				return
			}
			if rerr != nil {
				requestStop(stopPause)
				return
			}
		}
	}()

	return func() {
		signal.Stop(sigChan)
	}
}

func newConfiguredClient(dataDir string, customStorage storage.ClientImplCloser, localTestMode bool, pn *protectedNetwork, opts ...func(*torrent.ClientConfig)) (*torrent.Client, error) {
	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = dataDir
	if customStorage != nil {
		cfg.DefaultStorage = customStorage
	}
	cfg.NoUpload = true
	cfg.Seed = false
	cfg.DisableWebseeds = true
	cfg.NoDefaultPortForwarding = true
	cfg.LocalServiceDiscovery = nil
	cfg.HTTPProxy = nil
	cfg.ListenPort = 0

	if localTestMode {
		cfg.DialForPeerConns = false
		cfg.DisableUTP = true
		cfg.NoDHT = true
		cfg.TrackerListenPacket = func(network, addr string) (net.PacketConn, error) {
			return nil, fmt.Errorf("UDP tracker disabled for loopback test")
		}
		cfg.LookupTrackerIp = func(u *url.URL) ([]net.IP, error) {
			ip := net.ParseIP(u.Hostname())
			if ip == nil || !ip.IsLoopback() {
				return nil, fmt.Errorf("non-loopback tracker blocked")
			}
			return []net.IP{ip}, nil
		}
		cfg.DisablePEX = true
		cfg.DisableWebtorrent = true
		cfg.DisableIPv6 = true
		cfg.ListenHost = func(string) string { return "127.0.0.1" }
		cfg.DisableTrackers = false // Keep loopback HTTP tracker enabled
		cfg.TrackerDialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, _, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, fmt.Errorf("invalid tracker address: %w", err)
			}
			ip := net.ParseIP(host)
			if ip == nil || !ip.IsLoopback() {
				return nil, fmt.Errorf("non-loopback tracker dial blocked in local test mode: %s", host)
			}
			var d net.Dialer
			return d.DialContext(ctx, "tcp", addr)
		}
	} else if overlaySession != nil {
		overlaySession.configure(cfg)
	} else if pn != nil {
		if pn.tnet == nil || pn.profile == nil {
			return nil, fmt.Errorf("보호 네트워크(WireGuard)가 초기화되지 않았습니다")
		}
		cfg.AnonymousMode = true
		cfg.DisableTCP = true
		cfg.DisableWebtorrent = true
		cfg.HTTPDialContext = pn.tnet.DialContext
		cfg.TrackerDialContext = pn.tnet.DialContext
		cfg.ListenPacket = pn.listenPacket
		cfg.TrackerListenPacket = pn.listenPacket
		if !pn.profile.HasIPv6 {
			cfg.DisableIPv6 = true
		}
		if !pn.profile.HasIPv4 {
			cfg.DisableIPv4 = true
		}
	} else if directConsent {
		// Outgoing connections only; DHT stays read-only. NoUpload and DisableWebseeds are set above.
		cfg.AnonymousMode = true
		cfg.AcceptPeerConnections = false
		cfg.DisableWebtorrent = true
		cfg.ConfigureAnacrolixDhtServer = func(c *dht.ServerConfig) { c.Passive = true }
	} else {
		return nil, fmt.Errorf("보호 중계가 준비되지 않아 연결을 중단했습니다.")
	}

	// Applied last so a caller's restriction overrides every network mode above.
	for _, opt := range opts {
		opt(cfg)
	}

	c, err := torrent.NewClient(cfg)
	if err != nil {
		return nil, err
	}
	processUpload.open()
	if localTestMode {
		c.AddDialer(loopbackDialer{})
	} else if pn != nil {
		if pn.profile.HasIPv4 {
			c.AddDialer(wgTCPDialer{tnet: pn.tnet, network: "tcp4"})
		}
		if pn.profile.HasIPv6 {
			c.AddDialer(wgTCPDialer{tnet: pn.tnet, network: "tcp6"})
		}
	}
	return c, nil
}

// disablePublicDiscovery is for a client whose only torrent is already known to be private (BEP 27).
// Trackers and the protected network path are left as configured.
func disablePublicDiscovery(cfg *torrent.ClientConfig) {
	cfg.NoDHT = true
	cfg.DisablePEX = true
}

// cleanDirectSpec keeps a direct run to the torrent's trackers and DHT: no webseeds, extra sources or upload.
func cleanDirectSpec(s *torrent.TorrentSpec) {
	s.Sources = nil
	s.Webseeds = nil
	s.PeerAddrs = nil
	s.DisallowDataUpload = true
}

func run(torrentFile, stagingDir, destDir string, localTestMode bool, wireguardProfile, managedRelay, identityDir string, resumeMode bool, taskID, publishJournalPath string) error {
	publicIPVisible := overlaySession == nil && wireguardProfile == "" && managedRelay == ""
	destReal, err := validateDestinationDir(destDir)
	if err != nil {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: err.Error(),
		})
		return fmt.Errorf("invalid dest dir: %w", err)
	}

	// Parse torrent file and inspect metadata before creating or adopting staging
	f, err := os.Open(torrentFile)
	if err != nil {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: fmt.Sprintf("토렌트 파일을 열 수 없습니다: %v", err),
		})
		return err
	}
	defer f.Close()

	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() || fi.Size() > 20*1024*1024 {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: "토렌트 파일 크기가 안전 한도(20MB)를 초과하거나 읽을 수 없습니다",
		})
		return fmt.Errorf("invalid torrent file size")
	}

	meta, err := metainfo.Load(f)
	if err != nil {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: fmt.Sprintf("토렌트 메타정보를 읽을 수 없습니다: %v", err),
		})
		return err
	}

	summary, valErr := validateTorrentMetadataAndLayers(meta)
	if valErr != nil {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: valErr.Error(),
		})
		return valErr
	}
	totalLength := summary.TotalLength

	stagingHandle, stagingClean, err := prepareStaging(stagingDir, destReal, taskID, summary, resumeMode)
	if err != nil {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: err.Error(),
		})
		return err
	}

	var stateMu sync.Mutex
	committed := false
	stopRequested := stopNone

	var clientCloseOnce sync.Once
	var client *torrent.Client
	var activeTorrent *torrent.Torrent
	var retryWatch *retryObserver // set only for a public overlay torrent

	closeClient := func() {
		clientCloseOnce.Do(func() {
			stateMu.Lock()
			c := client
			stateMu.Unlock()
			if c != nil {
				retryWatch.finish(activeTorrent)
				processUpload.closeClient(c)
				retryWatch.sessionEnd(processUpload.tally())
				// Before any later checkpoint or publish step, which may be cut short.
				processUpload.report()
			}
		})
	}

	defer func() {
		closeClient()
		stateMu.Lock()
		shouldDiscardFreshEmpty := !committed && stopRequested == stopCancel
		stateMu.Unlock()
		if shouldDiscardFreshEmpty {
			// No-op if handleStop already retired or released the handle.
			if rerr := stagingHandle.Retire(); rerr != nil {
				emitJSON(ProgressMessage{Type: "error", Message: fmt.Sprintf("임시 데이터를 삭제하지 못했습니다: %v", rerr)})
			}
		}
		stagingHandle.Unlock()
	}()

	// Disk free space check (account for any bytes already present in staging on resume)
	var statfs unix.Statfs_t
	if serr := unix.Statfs(destReal, &statfs); serr == nil {
		// Saturate rather than wrap when converting the filesystem's block counts.
		overflow, freeBytes := bits.Mul64(statfs.Bavail, uint64(statfs.Bsize))
		if overflow != 0 {
			freeBytes = math.MaxUint64
		}
		// On resume, only blocks the storage will reuse reduce the payload still needed; the 50 MiB reserve is never reduced.
		var reusable int64
		if !stagingHandle.createdFresh {
			reusable = reusableStagingBytes(stagingClean, summary)
		}
		// totalLength and reusable are within [0, MaxInt64], so this cannot overflow uint64.
		requiredBytes := uint64(totalLength-reusable) + 50*1024*1024
		if freeBytes < requiredBytes {
			emitJSON(ProgressMessage{
				Type:    "error",
				Message: fmt.Sprintf("저장 공간이 부족합니다 (필요: %d 바이트, 여유: %d 바이트)", requiredBytes, freeBytes),
			})
			return fmt.Errorf("insufficient disk space")
		}
	}

	runCtx, cancelRun := context.WithCancel(context.Background())
	defer cancelRun()

	requestStop := func(reason stopReason) {
		stateMu.Lock()
		if committed {
			stateMu.Unlock()
			return
		}
		if stopRequested == stopNone {
			stopRequested = reason
		} else if reason == stopCancel {
			stopRequested = stopCancel
		}
		stateMu.Unlock()
		cancelRun()
	}

	stopMonitorCleanup := startStopMonitor(runCtx, requestStop)
	defer stopMonitorCleanup()

	var customStorage storage.ClientImplCloser
	if summary.HasV2 && !summary.HasV1 {
		payloadDir := filepath.Join(stagingClean, v2PayloadDirName)
		if stagingHandle.createdFresh {
			if mkErr := os.Mkdir(payloadDir, 0700); mkErr != nil {
				emitJSON(ProgressMessage{
					Type:    "error",
					Message: fmt.Sprintf("v2 전용 스테이징 데이터 폴더 생성 실패: %v", mkErr),
				})
				return mkErr
			}
			customStorage = storage.NewFile(payloadDir)
		} else if pInfo, pErr := os.Lstat(payloadDir); pErr == nil && pInfo.IsDir() && pInfo.Mode()&os.ModeSymlink == 0 {
			customStorage = storage.NewFile(payloadDir)
		}
	}

	var pn *protectedNetwork
	if managedRelay != "" {
		relayHandle, relayErr := startManagedRelay(runCtx, managedRelay, identityDir)
		if relayErr != nil {
			emitJSON(ProgressMessage{
				Type:             "error",
				PublicIPVisible:  false,
				NoUploadEnforced: true,
				Message:          fmt.Sprintf("관리형 릴레이 보호 네트워크 시작 실패: %v", relayErr),
			})
			return relayErr
		}
		defer relayHandle.Close()
		stopLease := relayHandle.monitorLease(runCtx, func() { requestStop(stopPause) })
		defer stopLease()
		pn = relayHandle.pn

		wgMsg := "관리형 릴레이 터널이 구성되었습니다 (첫 피어 통신 시 핸드셰이크 대기)"
		if pn.handshakeOK {
			wgMsg = "관리형 릴레이 터널 핸드셰이크가 완료되었습니다"
		}
		emitJSON(ProgressMessage{
			Type:             "info",
			State:            "tunnel_ready",
			NoUploadEnforced: true,
			PublicIPVisible:  false,
			Message:          wgMsg,
		})
	} else if wireguardProfile != "" {
		var wgErr error
		pn, wgErr = startProtectedNetwork(runCtx, wireguardProfile)
		if wgErr != nil {
			emitJSON(ProgressMessage{
				Type:             "error",
				PublicIPVisible:  false,
				NoUploadEnforced: true,
				Message:          fmt.Sprintf("WireGuard 보호 네트워크 시작 실패: %v", wgErr),
			})
			return wgErr
		}
		defer pn.Close()

		wgMsg := "WireGuard 터널이 구성되었습니다 (첫 피어 통신 시 핸드셰이크 대기)"
		if pn.handshakeOK {
			wgMsg = "WireGuard 터널 핸드셰이크가 완료되었습니다"
		}
		emitJSON(ProgressMessage{
			Type:             "info",
			State:            "tunnel_ready",
			NoUploadEnforced: true,
			PublicIPVisible:  false,
			Message:          wgMsg,
		})
	}

	meta.UrlList = nil

	var reconnect overlayReconnect
	var clientOptions []func(*torrent.ClientConfig)
	if overlaySession != nil && (summary.Info.Private == nil || !*summary.Info.Private) {
		retryWatch = newRetryObserver(overlaySession)
		reconnect.watch = retryWatch
		clientOptions = append(clientOptions, reconnect.trackNewBlocks, retryWatch.install)
	}
	if directConsent && summary.Info.Private != nil && *summary.Info.Private {
		clientOptions = append(clientOptions, disablePublicDiscovery)
	}
	c, clientErr := newConfiguredClient(stagingClean, customStorage, localTestMode, pn, clientOptions...)
	if clientErr != nil {
		if customStorage != nil {
			_ = customStorage.Close()
		}
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: fmt.Sprintf("BitTorrent 클라이언트 초기화 실패: %v", clientErr),
		})
		return clientErr
	}
	stateMu.Lock()
	client = c
	stateMu.Unlock()

	var t *torrent.Torrent
	if overlaySession != nil {
		var spec *torrent.TorrentSpec
		spec, err = torrent.TorrentSpecFromMetaInfoErr(meta)
		if err == nil {
			cleanOverlaySpec(spec)
			if summary.Info.Private != nil && *summary.Info.Private && len(spec.Trackers) == 0 {
				// Private torrents cannot fall back to DHT, so there is no way to find peers.
				err = fmt.Errorf("이 비공개 토렌트에는 현재 보호 경로가 지원하는 트래커가 없어 피어를 찾을 수 없습니다.")
			} else {
				t, _, err = c.AddTorrentSpec(spec)
			}
		}
	} else if directConsent {
		var spec *torrent.TorrentSpec
		spec, err = torrent.TorrentSpecFromMetaInfoErr(meta)
		if err == nil {
			cleanDirectSpec(spec)
			t, _, err = c.AddTorrentSpec(spec)
		}
	} else {
		t, err = c.AddTorrent(meta)
	}
	if err != nil {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: fmt.Sprintf("토렌트 등록 실패: %v", err),
		})
		return err
	}
	activeTorrent = t
	receiptEngine, patched := any(t).(partialEngine)
	partialEnabled := patched && overlaySession != nil && supportsPartial(summary) && taskID != ""
	transferReady := false

	handleStop := func() error {
		var finalBytes int64
		if activeTorrent != nil {
			finalBytes = activeTorrent.BytesCompleted()
		}
		stateMu.Lock()
		pause := stopRequested == stopPause
		stateMu.Unlock()
		var hints []partialBlock
		if partialEnabled && pause && transferReady {
			t.DisallowDataDownload()
			hints = savedBlocks(receiptEngine, transferReady)
		}
		closeClient()
		if len(hints) > 0 {
			emitJSON(ProgressMessage{Type: "optional_receipt", State: "safe_pause", NoUploadEnforced: true})
			partialCheckpoint(stagingHandle, summary, taskID, nil, hints, true)
		}

		stateMu.Lock()
		reason := stopRequested
		stateMu.Unlock()

		prog := 0.0
		if totalLength > 0 {
			prog = float64(finalBytes) / float64(totalLength)
			if prog > 1.0 {
				prog = 1.0
			}
		}

		if reason == stopCancel {
			if rerr := stagingHandle.Retire(); rerr != nil {
				emitJSON(ProgressMessage{Type: "error", Message: fmt.Sprintf("취소했지만 임시 데이터를 삭제하지 못했습니다: %v", rerr)})
				return rerr
			}
			emitJSON(ProgressMessage{
				Type:             "info",
				State:            "cancelled",
				BytesCompleted:   finalBytes,
				TotalBytes:       totalLength,
				Progress:         prog,
				NoUploadEnforced: true,
				PublicIPVisible:  publicIPVisible,
				Message:          "사용자에 의해 취소됨",
			})
			return nil
		}

		stagingHandle.Unlock()
		emitJSON(ProgressMessage{
			Type:             "info",
			State:            "paused",
			BytesCompleted:   finalBytes,
			TotalBytes:       totalLength,
			Progress:         prog,
			NoUploadEnforced: true,
			PublicIPVisible:  publicIPVisible,
			Message:          "일시 정지됨 (이어받기 보존)",
		})
		return nil
	}

	if !stagingHandle.createdFresh {
		emitJSON(ProgressMessage{
			Type:             "info",
			State:            "verifying",
			BytesCompleted:   0,
			TotalBytes:       totalLength,
			Progress:         0.0,
			NoUploadEnforced: true,
			PublicIPVisible:  publicIPVisible,
			Message:          "기존에 받은 데이터 무결성 확인 중...",
		})
	}

	// Rehash on-disk pieces against original metainfo BEFORE scheduling downloads
	if verifyErr := t.VerifyDataContext(runCtx); verifyErr != nil {
		if runCtx.Err() != nil {
			return handleStop()
		}
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: fmt.Sprintf("기존 데이터 검증 실패: %v", verifyErr),
		})
		return verifyErr
	}

	if runCtx.Err() != nil {
		return handleStop()
	}

	verifiedBytes := t.BytesCompleted()
	initialProg := 0.0
	if totalLength > 0 {
		initialProg = float64(verifiedBytes) / float64(totalLength)
		if initialProg > 1.0 {
			initialProg = 1.0
		}
	}

	if !stagingHandle.createdFresh && verifiedBytes > 0 {
		emitJSON(ProgressMessage{
			Type:             "progress",
			State:            "downloading",
			BytesCompleted:   verifiedBytes,
			TotalBytes:       totalLength,
			Progress:         initialProg,
			DownloadRate:     0,
			PeersCount:       0,
			NoUploadEnforced: true,
			PublicIPVisible:  publicIPVisible,
			Message:          fmt.Sprintf("[%s] 검증 완료 후 이어받기 시작", EngineDisplayName),
		})
	} else {
		emitJSON(ProgressMessage{
			Type:             "info",
			State:            "starting",
			BytesCompleted:   verifiedBytes,
			TotalBytes:       totalLength,
			Progress:         initialProg,
			NoUploadEnforced: true,
			PublicIPVisible:  publicIPVisible,
			Message:          fmt.Sprintf("[%s] 다운로드 시작 준비 (다운로드 전용, 업로드 차단됨)", EngineDisplayName),
		})
	}

	if verifyOverlayPiece {
		return verifyFirstOverlayPiece(runCtx, t)
	}
	if partialEnabled && !stagingHandle.createdFresh {
		t.DisallowDataDownload()
		emitJSON(ProgressMessage{Type: "optional_receipt", State: "safe_pause", NoUploadEnforced: true})
		partialCheckpoint(stagingHandle, summary, taskID, receiptEngine, nil, false)
		if runCtx.Err() != nil {
			return handleStop()
		}
		emitJSON(ProgressMessage{Type: "optional_receipt", State: "active", NoUploadEnforced: true})
		t.AllowDataDownload()
	}
	transferReady = true
	t.DownloadAll()

	var lastRouteSample time.Time
	var lastHealthSample time.Time
	ticker := time.NewTicker(400 * time.Millisecond)
	defer ticker.Stop()

	completeFlag := t.Complete()
	lastBytes := verifiedBytes
	lastTime := time.Now()

	for {
		select {
		case <-runCtx.Done():
			return handleStop()

		case <-completeFlag.On():
			stateMu.Lock()
			if stopRequested != stopNone {
				stateMu.Unlock()
				return handleStop()
			}
			stateMu.Unlock()

			bytesCompleted := t.BytesCompleted()
			if observeOverlayPeers && overlaySession != nil {
				stats := t.Stats()
				json.NewEncoder(os.Stdout).Encode(map[string]any{"type": "transfer_counters", "uploaded_payload_bytes": stats.BytesWrittenData.Int64(), "verified_bytes": bytesCompleted})
			}
			emitJSON(ProgressMessage{
				Type:             "progress",
				State:            "completing",
				BytesCompleted:   bytesCompleted,
				TotalBytes:       totalLength,
				Progress:         1.0,
				DownloadRate:     0,
				PeersCount:       len(t.PeerConns()),
				NoUploadEnforced: true,
				PublicIPVisible:  publicIPVisible,
			})

			// Stop and close/flush client before touching staging payload or publish rename
			closeClient()

			stateMu.Lock()
			if stopRequested != stopNone {
				stateMu.Unlock()
				return handleStop()
			}

			stagingSource, publishBaseName, resolveErr := resolveStagingPayloadSource(stagingClean, summary)
			if resolveErr != nil {
				stateMu.Unlock()
				emitJSON(ProgressMessage{
					Type:    "error",
					Message: resolveErr.Error(),
				})
				return resolveErr
			}
			if err := makeWritablePayloadTreeSafe(stagingSource); err != nil {
				stateMu.Unlock()
				emitJSON(ProgressMessage{
					Type:    "error",
					Message: fmt.Sprintf("다운로드된 스테이징 소스를 검증할 수 없습니다 (%s): %v", stagingSource, err),
				})
				return err
			}

			// Atomic commit to destReal using RenamexNp with RENAME_EXCL and publish journal
			ext := filepath.Ext(publishBaseName)
			base := strings.TrimSuffix(publishBaseName, ext)
			candidateName := publishBaseName
			var finalTarget string
			committedSuccessfully := false

			for attempt := 0; attempt < 1000; attempt++ {
				if attempt > 0 {
					stamp := time.Now().UnixNano()
					if ext != "" {
						candidateName = fmt.Sprintf("%s_%d%s", base, stamp, ext)
					} else {
						candidateName = fmt.Sprintf("%s_%d", base, stamp)
					}
				}
				finalTarget = filepath.Join(destReal, candidateName)

				if pjErr := writePublishJournalAtomic(publishJournalPath, PublishJournal{
					TaskID:          taskID,
					State:           "publishing",
					CandidateTarget: finalTarget,
					StagingSource:   stagingSource,
					TotalBytes:      totalLength,
				}); pjErr != nil {
					stateMu.Unlock()
					emitJSON(ProgressMessage{
						Type:    "error",
						Message: fmt.Sprintf("게시 저널 기록 실패: %v", pjErr),
					})
					return pjErr
				}

				rErr := unix.RenamexNp(stagingSource, finalTarget, unix.RENAME_EXCL)
				if rErr == nil {
					committedSuccessfully = true
					break
				}
				if rErr == unix.EEXIST {
					continue
				}
				stateMu.Unlock()
				emitJSON(ProgressMessage{
					Type:    "error",
					Message: fmt.Sprintf("최종 파일 이동(RENAME_EXCL) 실패: %v", rErr),
				})
				return rErr
			}

			if !committedSuccessfully {
				stateMu.Unlock()
				emitJSON(ProgressMessage{
					Type:    "error",
					Message: "고유한 최종 파일 이름을 찾지 못해 커밋에 실패했습니다",
				})
				return fmt.Errorf("failed to find unique target name")
			}

			committed = true
			_ = writePublishJournalAtomic(publishJournalPath, PublishJournal{
				TaskID:        taskID,
				State:         "committed",
				TargetFile:    finalTarget,
				StagingSource: stagingSource,
				TotalBytes:    totalLength,
			})
			stateMu.Unlock()

			// Retire staging after client is closed and output committed; a cleanup failure does not undo the commit.
			if rerr := stagingHandle.Retire(); rerr != nil {
				fmt.Fprintf(os.Stderr, "완료 후 임시 폴더 정리 실패: %v\n", rerr)
			}

			emitJSON(ProgressMessage{
				Type:             "complete",
				State:            "completed",
				BytesCompleted:   totalLength,
				TotalBytes:       totalLength,
				Progress:         1.0,
				DownloadRate:     0,
				PeersCount:       0,
				TargetFile:       finalTarget,
				InfoHash:         summary.V1Hex,
				InfoHashV2:       summary.V2Hex,
				NoUploadEnforced: true,
				PublicIPVisible:  publicIPVisible,
				Message:          "다운로드 완료 및 검증 성공",
			})
			return nil

		case <-ticker.C:
			if overlaySession != nil {
				if queued := retryWatch.step(&reconnect, t); queued > 0 && observeOverlayPeers {
					json.NewEncoder(os.Stdout).Encode(map[string]any{"type": "peer_reconnect", "queued": queued})
				}
			}
			if observeOverlayPeers && overlaySession != nil && time.Since(lastRouteSample) > 10*time.Second {
				lastRouteSample = time.Now()
				pieces, doneBytes := t.Stats().PiecesComplete, t.BytesCompleted()
				r := overlaySession
				r.mu.Lock()
				var zero [32]byte
				json.NewEncoder(os.Stdout).Encode(map[string]any{"type": "route_sample", "pieces_complete": pieces, "bytes_completed": doneBytes, "exit_matches": r.exitCount, "source_matches": r.sourceCount, "other": r.otherCount, "reporting_peers": len(r.seen), "public_source_distinct": r.sourceDigest != zero && r.exitDigest != zero && r.exitDigest != r.sourceDigest})
				r.mu.Unlock()
			}
			bytes := t.BytesCompleted()
			now := time.Now()
			var health *peerHealthSummary
			if overlaySession != nil && now.Sub(lastHealthSample) >= 2*time.Second {
				lastHealthSample = now
				summary := overlaySession.health.snapshotFor(t, now)
				health = &summary
			}
			dt := now.Sub(lastTime).Seconds()
			var rate int64
			if dt > 0 && bytes >= lastBytes {
				rate = int64(float64(bytes-lastBytes) / dt)
			}
			lastBytes = bytes
			lastTime = now

			prog := 0.0
			if totalLength > 0 {
				prog = float64(bytes) / float64(totalLength)
				if prog > 1.0 {
					prog = 1.0
				}
			}

			emitJSON(ProgressMessage{
				Type:             "progress",
				PeerHealth:       health,
				State:            "downloading",
				BytesCompleted:   bytes,
				TotalBytes:       totalLength,
				Progress:         prog,
				DownloadRate:     rate,
				PeersCount:       len(t.PeerConns()),
				NoUploadEnforced: true,
				PublicIPVisible:  publicIPVisible,
			})
		}
	}
}
