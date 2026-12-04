package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	pp "github.com/anacrolix/torrent/peer_protocol"
	"io"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	dht "github.com/anacrolix/dht/v2"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
)

// The outer process operates the overlay; only the Unix-socket-only child opens torrent data.
const overlaySandbox = `(version 1)(allow default)(deny network*)(allow network* (local unix-socket (subpath %s)) (remote unix-socket (subpath %s)))`

var overlaySession *overlayRoute
var observeOverlayPeers bool

type overlayRoute struct {
	health                             peerHealth
	dir                                string
	key                                [32]byte
	next                               atomic.Uint32
	socketPrefix                       string
	exitIP                             [4]byte
	country                            string // the supervisor's verified READY country of this exit
	exitDigest, sourceDigest           [32]byte
	mu                                 sync.Mutex
	seen                               map[string]bool
	exitCount, sourceCount, otherCount int
}

func runOverlaySupervisor() error {
	if runtime.GOOS != "darwin" {
		return errors.New("지원되지 않는 공개 중계 환경입니다")
	}
	exe, e := os.Executable()
	if e != nil {
		return e
	}
	dir, e := os.MkdirTemp("/tmp", "ht-ov-")
	if e != nil {
		return e
	}
	defer os.RemoveAll(dir)
	var key [32]byte
	if _, e = rand.Read(key[:]); e != nil {
		return e
	}
	program := filepath.Join(filepath.Dir(exe), "..", "Resources", "HanToolOverlay", "HanToolOverlay")
	audit := openOverlayAudit()
	helperArgs := []string{dir}
	if audit != nil {
		defer audit.file.Close()
		helperArgs = append(helperArgs, "--audit-retire")
	}
	helper := exec.Command(program, helperArgs...)
	helper.Env = []string{"PATH=/usr/bin:/bin", "LANG=en_US.UTF-8"}
	helper.Dir = dir
	input, e := helper.StdinPipe()
	if e != nil {
		return e
	}
	defer input.Close()
	output, e := helper.StdoutPipe()
	if e != nil {
		return e
	}
	if e = helper.Start(); e != nil {
		return errors.New("공개 중계 구성요소를 시작할 수 없습니다")
	}
	defer func() { input.Close(); helper.Process.Kill(); helper.Wait() }()
	if _, e = input.Write(key[:]); e != nil {
		return e
	}
	emitJSON(ProgressMessage{Type: "info", NoUploadEnforced: true, Message: "자원봉사망에서 토렌트 중계 두 곳을 연결하고 있습니다."})
	commands := make(chan string, 1)
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGTERM, os.Interrupt)
	defer signal.Stop(signals)
	go func() {
		scan := bufio.NewScanner(os.Stdin)
		for scan.Scan() {
			v := strings.ToUpper(strings.TrimSpace(scan.Text()))
			if v == "PAUSE" || v == "CANCEL" {
				commands <- v
				return
			}
		}
		commands <- "PAUSE" // Closing the app closes its control pipe.
	}()
	stopWaiting := func(command string) error {
		state := "paused"
		if command == "CANCEL" {
			state = "cancelled"
		}
		emitJSON(ProgressMessage{Type: "info", State: state, Message: "중계 연결을 중단했습니다.", NoUploadEnforced: true})
		return nil
	}
	events := make(chan string, 4)
	done := make(chan struct{})
	defer close(done)
	go func() {
		defer close(events)
		s := bufio.NewScanner(output)
		for s.Scan() {
			select {
			case events <- s.Text():
			case <-done:
				return
			}
		}
	}()
	canonicalDir, e := filepath.EvalSymlinks(dir)
	if e != nil {
		return e
	}
	quoted := fmt.Sprintf("%q", canonicalDir)
	sandbox := fmt.Sprintf(overlaySandbox, quoted, quoted)
	resuming := false
	for {
		var line string
		select {
		case command := <-commands:
			return stopWaiting(command)
		case <-signals:
			return stopWaiting("PAUSE")
		case line = <-events:
		case <-time.After(145 * time.Second):
			return errors.New("공개 토렌트 중계 연결 시간이 초과되었습니다.")
		}
		if line == "GEO_UNAVAILABLE" {
			return errors.New("출구 국가 자료를 확인할 수 없어 다운로드를 멈췄습니다.")
		}
		if line == "SEARCHING" {
			emitJSON(ProgressMessage{Type: "info", State: "relay_wait", NoUploadEnforced: true, Message: "한국 밖의 토렌트 출구가 연결될 때까지 기다립니다."})
			continue
		}
		fields := strings.Fields(line)
		if len(fields) != 6 || fields[0] != "READY" || len(fields[5]) != 2 || strings.Trim(fields[5], "ABCDEFGHIJKLMNOPQRSTUVWXYZ") != "" || fields[5] == "KR" || fields[5] == "ZZ" {
			return errors.New("공개 토렌트 중계가 응답하지 않았습니다. 받은 조각을 보존했습니다.")
		}
		witness, e := hex.DecodeString(fields[1] + fields[2] + fields[3])
		if e != nil || len(witness) != 68 {
			return errors.New("중계 정보를 확인할 수 없습니다.")
		}
		emitJSON(ProgressMessage{Type: "info", State: "tunnel_ready", NoUploadEnforced: true, Message: fmt.Sprintf("국가 자료에서 출구의 공개 주소를 %s로 확인했습니다.", fields[5])})
		secret, err := hex.DecodeString(fields[4])
		if err != nil || len(secret) != 32 {
			return errors.New("보호 세션 키를 확인할 수 없습니다")
		}
		if audit != nil {
			audit.begin(witness[64:68])
		}
		// The two country letters travel to the child on the same private pipe as the witness.
		rotate, err := runOverlayChild(exe, dir, sandbox, [32]byte(secret), append(witness[:68:68], fields[5]...), resuming, commands, signals, events, audit, func() error { return helper.Process.Signal(syscall.SIGUSR1) })
		if err != nil || !rotate {
			return err
		}
		resuming = true
	}
}

func runOverlayChild(exe, dir, sandbox string, key [32]byte, witness []byte, resuming bool, commands <-chan string, signals <-chan os.Signal, events <-chan string, audit *overlayAudit, retire func() error) (bool, error) {
	r, w, e := os.Pipe()
	if e != nil {
		return false, e
	}
	defer r.Close()
	if _, e = w.Write(append(key[:], witness...)); e != nil {
		w.Close()
		return false, e
	}
	w.Close()
	args := []string{"-p", sandbox, exe}
	// Start a fresh network identity on every accepted circuit. Existing staging is
	// reopened only by the engine's owner-marker, infohash and destination checks.
	for _, arg := range os.Args[1:] {
		if arg != "-public-overlay" {
			args = append(args, arg)
		}
	}
	if resuming && !slices.Contains(args, "-resume") && !slices.Contains(args, "-resolve-magnet") {
		if staging := flag.Lookup("staging"); staging != nil {
			if _, e := os.Lstat(staging.Value.String()); e == nil {
				args = append(args, "-resume")
			}
		}
	}
	if audit != nil {
		args = append(args, "-observe-public-peers")
	}
	args = append(args, "-overlay-session", dir)
	child := exec.Command("/usr/bin/sandbox-exec", args...)
	child.ExtraFiles = []*os.File{r}
	child.Stderr = os.Stderr
	input, e := child.StdinPipe()
	if e != nil {
		return false, e
	}
	defer input.Close()
	output, e := child.StdoutPipe()
	if e != nil {
		return false, e
	}
	if e = child.Start(); e != nil {
		return false, errors.New("토렌트 네트워크 격리를 시작하지 못했습니다")
	}
	overlayUpload.open()
	type childResult struct {
		err          error
		completed    bool
		optionalSafe bool
	}
	finished := make(chan childResult, 1)
	go func() {
		scan := bufio.NewScanner(output)
		scan.Buffer(make([]byte, 4096), 1024*1024)
		complete := false
		optionalSafe := false
		var upload *uploadTally
		for scan.Scan() {
			line := scan.Bytes()
			if audit != nil {
				audit.record(line, retire)
			}
			var header struct {
				Type  string `json:"type"`
				State string `json:"state"`
			}
			if json.Unmarshal(line, &header) == nil {
				if header.Type == uploadTallyType {
					upload = parseUploadTally(line) // Summed here; the app gets one report per run.
					continue
				}
				if header.Type == "optional_receipt" {
					optionalSafe = header.State == "safe_pause"
					continue
				}
				if header.Type == "complete" || header.Type == "metadata_resolved" || header.Type == "verified_piece" {
					complete = true
				}
			}
			os.Stdout.Write(append(line, '\n'))
		}
		waitErr := child.Wait()
		overlayUpload.childDone(upload)
		finished <- childResult{waitErr, complete, optionalSafe}
	}()
	stop := func(command string) childResult {
		fmt.Fprintln(input, command)
		select {
		case r := <-finished:
			return r
		case <-time.After(2 * time.Second):
			killed := child.Process.Kill() == nil
			r := <-finished
			if killed && command == "PAUSE" && r.optionalSafe && child.ProcessState != nil && child.ProcessState.Sys().(syscall.WaitStatus).Signal() == syscall.SIGKILL {
				r.err = nil
			}
			return r
		}
	}
	select {
	case command := <-commands:
		return false, stop(command).err
	case <-signals:
		return false, stop("PAUSE").err
	case result := <-finished:
		return false, result.err
	case status := <-events:
		result := stop("PAUSE")
		if result.completed {
			return false, result.err
		}
		if status != "WAIT" {
			return false, errors.New("공개 중계가 종료되어 통신을 중단했습니다. 다시 시작할 수 있습니다.")
		}
		if result.err != nil {
			return false, errors.New("중계 교체 중 다운로드를 안전하게 중지하지 못했습니다. 이어받기를 선택해 주세요.")
		}
		emitJSON(ProgressMessage{Type: "info", State: "relay_wait", NoUploadEnforced: true, Message: "중계가 종료되어 새 보호 회로를 찾고 있습니다. 받은 조각은 보존됩니다."})
		return true, nil
	}
}

func readOverlaySession(dir string) error {
	// Refuse an accidentally unconfined inner invocation before it handles torrent metadata.
	raw, denial := net.ListenPacket("udp4", "127.0.0.1:0")
	if denial == nil {
		raw.Close()
		return errors.New("토렌트 프로세스의 네트워크 격리를 확인할 수 없습니다")
	}
	if !errors.Is(denial, syscall.EPERM) && !errors.Is(denial, syscall.EACCES) {
		return errors.New("토렌트 프로세스 격리 검증에 실패했습니다")
	}

	key := os.NewFile(3, "overlay-session")
	if key == nil {
		return errors.New("중계 세션 연결을 확인할 수 없습니다")
	}
	defer key.Close()
	var label [4]byte
	if _, e := rand.Read(label[:]); e != nil {
		return e
	}
	route := &overlayRoute{dir: dir, socketPrefix: hex.EncodeToString(label[:])}
	if _, e := io.ReadFull(key, route.key[:]); e != nil {
		return e
	}
	if _, e := io.ReadFull(key, route.exitDigest[:]); e != nil {
		return e
	}
	if _, e := io.ReadFull(key, route.sourceDigest[:]); e != nil {
		return e
	}
	route.seen = make(map[string]bool)
	if _, e := io.ReadFull(key, route.exitIP[:]); e != nil {
		return e
	}
	var country [2]byte
	if _, e := io.ReadFull(key, country[:]); e == nil && country[0] >= 'A' && country[0] <= 'Z' && country[1] >= 'A' && country[1] <= 'Z' {
		route.country = string(country[:])
	}

	overlaySession = route
	return nil
}

type overlayPacket struct {
	*net.UnixConn
	route       *overlayRoute
	path        string
	readBuffers sync.Pool
}

func (r *overlayRoute) listen(network, _ string) (net.PacketConn, error) {
	if network != "udp" && network != "udp4" {
		return nil, errors.New("공개 중계는 IPv4 UDP만 지원합니다")
	}
	path := filepath.Join(r.dir, fmt.Sprintf("s%s-%d", r.socketPrefix, r.next.Add(1)))
	s, e := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: path, Net: "unixgram"})
	if e != nil {
		return nil, e
	}
	_ = s.SetReadBuffer(256 << 10) // Keep short uTP bursts in the private packet queue.
	packet := &overlayPacket{UnixConn: s, route: r, path: path}
	packet.readBuffers.New = func() any { return new([]byte) }
	return packet, nil
}
func (s *overlayPacket) LocalAddr() net.Addr { return &net.UDPAddr{IP: net.IPv4zero, Port: 49000} }
func (s *overlayPacket) Close() error        { e := s.UnixConn.Close(); os.Remove(s.path); return e }
func (s *overlayPacket) ReadFrom(dst []byte) (int, net.Addr, error) {
	scratch := s.readBuffers.Get().(*[]byte)
	defer s.readBuffers.Put(scratch)
	size := len(dst) + 38
	if cap(*scratch) < size {
		*scratch = make([]byte, size)
	}
	buf := (*scratch)[:size]
	for {
		n, src, e := s.ReadFromUnix(buf)
		if e != nil {
			return 0, nil, e
		}
		if src == nil || src.Name != filepath.Join(s.route.dir, "relay") || n < 39 || !bytes.Equal(buf[:32], s.route.key[:]) {
			continue
		}
		return copy(dst, buf[38:n]), &net.UDPAddr{IP: net.IPv4(buf[32], buf[33], buf[34], buf[35]), Port: int(binary.BigEndian.Uint16(buf[36:38]))}, nil
	}
}
func (s *overlayPacket) WriteTo(data []byte, addr net.Addr) (int, error) {
	udp, ok := addr.(*net.UDPAddr)
	if !ok || udp.IP.To4() == nil || udp.Port < 1 || udp.Port > 65535 {
		return 0, errors.New("중계 목적지를 확인할 수 없습니다")
	}
	buf := make([]byte, 38+len(data))
	copy(buf, s.route.key[:])
	copy(buf[32:36], udp.IP.To4())
	binary.BigEndian.PutUint16(buf[36:38], uint16(udp.Port))
	copy(buf[38:], data)
	_, e := s.WriteToUnix(buf, &net.UnixAddr{Name: filepath.Join(s.route.dir, "relay"), Net: "unixgram"})
	if e != nil {
		return 0, e
	}
	return len(data), nil
}
func (r *overlayRoute) configure(cfg *torrent.ClientConfig) {
	r.health.configure(&cfg.Callbacks)
	if verifyOverlayPiece || observeOverlayPeers {
		cfg.Callbacks.ReadExtendedHandshake = r.observe
	}
	// A read-only BEP 43 node has no publicly reachable listen port at a volunteer exit.
	cfg.ConfigureAnacrolixDhtServer = func(c *dht.ServerConfig) {
		c.Passive = true
		c.NodeId = dht.RandomNodeID()
		dht.SecureNodeId(&c.NodeId, net.IP(r.exitIP[:]))
	}
	cfg.AnonymousMode = true
	cfg.DisableTCP = true
	cfg.DisableIPv6 = true
	cfg.DisableWebtorrent = true
	cfg.AcceptPeerConnections = false
	cfg.ListenPacket = r.listen
	cfg.TrackerListenPacket = r.listen
	cfg.HeaderObfuscationPolicy.Preferred = false
	block := func(context.Context, string, string) (net.Conn, error) {
		return nil, errors.New("중계가 지원하지 않는 TCP 연결입니다")
	}
	cfg.HTTPDialContext = block
	cfg.TrackerDialContext = block
	cfg.DhtStartingNodes = func(string) dht.StartingNodesGetter {
		return func() ([]dht.Addr, error) {
			// Numeric addresses for the upstream bootstrap routers; never resolve private torrent hostnames on the Mac.
			var out []dht.Addr
			for _, endpoint := range []string{"82.221.103.244:6881", "67.215.246.10:6881", "212.129.33.59:6881", "87.98.162.88:6881", "54.156.25.148:6881", "185.157.221.247:25401"} {
				out = append(out, dht.NewAddr(net.UDPAddrFromAddrPort(netip.MustParseAddrPort(endpoint))))
			}
			return out, nil
		}
	}
	cfg.MetainfoSourcesMerger = func(t *torrent.Torrent, meta *metainfo.MetaInfo) error {
		spec, e := torrent.TorrentSpecFromMetaInfoErr(meta)
		if e != nil {
			return e
		}
		cleanOverlaySpec(spec)
		return t.MergeSpec(spec)
	}
}

// The upstream UDP tracker library resolves hostnames before opening its socket.
// Retain only numeric UDP trackers (or a known numeric alias) to keep all lookup traffic on the circuit.
func cleanOverlaySpec(s *torrent.TorrentSpec) {
	var allowed [][]string
	for _, tier := range s.Trackers {
		var out []string
		for _, raw := range tier {
			u, e := url.Parse(raw)
			if e != nil || u.Scheme != "udp" || u.User != nil || u.Port() == "" {
				continue
			}
			host := strings.ToLower(u.Hostname())
			if host == "tracker.opentrackr.org" {
				host = "93.158.213.92"
			}
			ip, e := netip.ParseAddr(host)
			if e != nil || !ip.Is4() || !ip.IsGlobalUnicast() || ip.IsPrivate() {
				continue
			}
			u.Host = net.JoinHostPort(ip.String(), u.Port())
			out = append(out, u.String())
		}
		if len(out) > 0 {
			allowed = append(allowed, out)
		}
	}
	s.Trackers = allowed
	s.Sources = nil
	s.Webseeds = nil
	s.PeerAddrs = nil
	s.DhtNodes = nil
	s.DisallowDataUpload = true
}

// Used by installation acceptance to cap public test traffic to one verified piece.
var verifyOverlayPiece bool

func verifyFirstOverlayPiece(ctx context.Context, t *torrent.Torrent) error {
	if t.Info() == nil || t.Info().NumPieces() < 1 {
		return errors.New("검증할 조각이 없습니다")
	}
	t.DownloadPieces(0, 1)
	deadline := time.NewTimer(150 * time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-deadline.C:
			return errors.New("첫 조각 확인 시간이 초과됐습니다")
		case <-tick.C:
			if t.PieceState(0).Complete {
				stats := t.Stats()
				json.NewEncoder(os.Stdout).Encode(map[string]any{"type": "verified_piece", "verified_bytes": t.Info().Piece(0).Length(), "uploaded_payload_bytes": stats.BytesWrittenData.Int64()})
				return nil
			}
		}
	}
}

// BEP 10 reports the address observed by the remote peer. Keep only per-session digest comparisons.
func (r *overlayRoute) observe(pc *torrent.PeerConn, msg *pp.ExtendedHandshakeMessage) {
	if pc == nil || msg == nil || pc.Torrent() == nil {
		return
	}
	ip, ok := netip.AddrFromSlice(msg.YourIp)
	if !ok {
		return
	}
	peer := pc.RemoteAddr.String()
	digest := sha256.Sum256(append(r.key[:], []byte(ip.Unmap().String())...))
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.seen[peer] {
		return
	}
	r.seen[peer] = true
	switch digest {
	case r.exitDigest:
		r.exitCount++
	case r.sourceDigest:
		r.sourceCount++
	default:
		r.otherCount++
	}
}
func (r *overlayRoute) reportWitnesses() {
	r.mu.Lock()
	defer r.mu.Unlock()
	var zero [32]byte
	json.NewEncoder(os.Stdout).Encode(map[string]any{"type": "peer_observations", "reporting_peers": len(r.seen), "exit_matches": r.exitCount, "source_matches": r.sourceCount, "other": r.otherCount, "public_source_distinct": r.sourceDigest != zero && r.exitDigest != zero && r.sourceDigest != r.exitDigest})
}
