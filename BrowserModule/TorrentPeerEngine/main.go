package main

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/sys/unix"
)

const EngineDisplayName = "Copyright Act, Article 30 (Reproduction for Private Use)"

type ProgressMessage struct {
	Type             string  `json:"type"` // "info", "progress", "metadata_resolved", "complete", "error"
	State            string  `json:"state,omitempty"`
	BytesCompleted   int64   `json:"bytes_completed"`
	TotalBytes       int64   `json:"total_bytes"`
	Progress         float64 `json:"progress"`
	DownloadRate     int64   `json:"download_rate"`
	PeersCount       int     `json:"peers_count"`
	TargetFile       string  `json:"target_file,omitempty"`
	InfoHash         string  `json:"info_hash,omitempty"`
	InfoHashV2       string  `json:"info_hash_v2,omitempty"`
	Title            string  `json:"title,omitempty"`
	Message          string  `json:"message,omitempty"`
	NoUploadEnforced bool    `json:"no_upload_enforced"`
	PublicIPVisible  bool    `json:"public_ip_visible"`
	EngineName       string  `json:"engine_name,omitempty"`
}

func emitJSON(msg ProgressMessage) {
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
	versionFlag := flag.Bool("version", false, "Print engine name and exit")
	flag.Parse()

	if *versionFlag {
		fmt.Println(EngineDisplayName)
		return
	}

	if *resolveMagnetFlag {
		if *torrentFile == "" || (*magnetFile == "" && *magnetURI == "") {
			emitJSON(ProgressMessage{
				Type:    "error",
				Message: "마그넷 메타데이터 조회에 필요한 인자가 누락되었습니다 (-torrent, -magnet-file)",
			})
			os.Exit(1)
		}
		if err := resolveMagnet(*magnetFile, *magnetURI, *expectedBTIH, *expectedBTMH, *torrentFile, *localTestMode, *taskID); err != nil {
			os.Exit(1)
		}
		return
	}

	if *torrentFile == "" || *stagingDir == "" || *destDir == "" {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: "필수 인자가 누락되었습니다 (-torrent, -staging, -dest)",
		})
		os.Exit(1)
	}

	if err := run(*torrentFile, *stagingDir, *destDir, *localTestMode, *resumeMode, *taskID, *publishJournalPath); err != nil {
		os.Exit(1)
	}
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

func newConfiguredClient(dataDir string, customStorage storage.ClientImplCloser, localTestMode bool) (*torrent.Client, error) {
	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = dataDir
	if customStorage != nil {
		cfg.DefaultStorage = customStorage
	}
	cfg.NoUpload = true
	cfg.Seed = false
	cfg.DisableWebseeds = true
	cfg.NoDefaultPortForwarding = true
	cfg.ListenPort = 0

	if localTestMode {
		cfg.DialForPeerConns = false
		cfg.DisableUTP = true
		cfg.NoDHT = true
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
	}

	c, err := torrent.NewClient(cfg)
	if err != nil {
		return nil, err
	}
	if localTestMode {
		c.AddDialer(loopbackDialer{})
	}
	return c, nil
}

func run(torrentFile, stagingDir, destDir string, localTestMode, resumeMode bool, taskID, publishJournalPath string) error {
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

	closeClient := func() {
		clientCloseOnce.Do(func() {
			stateMu.Lock()
			c := client
			stateMu.Unlock()
			if c != nil {
				c.Close()
			}
		})
	}

	defer func() {
		closeClient()
		stagingHandle.Unlock()
		stateMu.Lock()
		shouldDiscardFreshEmpty := !committed && stopRequested == stopCancel
		stateMu.Unlock()
		if shouldDiscardFreshEmpty {
			_ = os.RemoveAll(stagingClean)
		}
	}()

	// Disk free space check (account for any bytes already present in staging on resume)
	var statfs unix.Statfs_t
	if serr := unix.Statfs(destReal, &statfs); serr == nil {
		freeBytes := int64(statfs.Bavail) * int64(statfs.Bsize)
		requiredBytes := totalLength + 50*1024*1024
		if !stagingHandle.createdFresh {
			// On resume, partials already occupy disk space inside staging; subtract existing staging size.
			var existingBytes int64
			_ = filepath.WalkDir(stagingClean, func(_ string, d os.DirEntry, werr error) error {
				if werr == nil && d.Type().IsRegular() {
					if fi, ierr := d.Info(); ierr == nil {
						existingBytes += fi.Size()
					}
				}
				return nil
			})
			if existingBytes < requiredBytes {
				requiredBytes -= existingBytes
			} else {
				requiredBytes = 50 * 1024 * 1024
			}
		}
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

	c, clientErr := newConfiguredClient(stagingClean, customStorage, localTestMode)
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

	t, err := c.AddTorrent(meta)
	if err != nil {
		emitJSON(ProgressMessage{
			Type:    "error",
			Message: fmt.Sprintf("토렌트 등록 실패: %v", err),
		})
		return err
	}
	activeTorrent = t

	handleStop := func() error {
		var finalBytes int64
		if activeTorrent != nil {
			finalBytes = activeTorrent.BytesCompleted()
		}
		closeClient()
		stagingHandle.Unlock()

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
			_ = os.RemoveAll(stagingClean)
			emitJSON(ProgressMessage{
				Type:             "info",
				State:            "cancelled",
				BytesCompleted:   finalBytes,
				TotalBytes:       totalLength,
				Progress:         prog,
				NoUploadEnforced: true,
				PublicIPVisible:  true,
				Message:          "사용자에 의해 취소됨",
			})
			return nil
		}

		emitJSON(ProgressMessage{
			Type:             "info",
			State:            "paused",
			BytesCompleted:   finalBytes,
			TotalBytes:       totalLength,
			Progress:         prog,
			NoUploadEnforced: true,
			PublicIPVisible:  true,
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
			PublicIPVisible:  true,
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
			PublicIPVisible:  true,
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
			PublicIPVisible:  true,
			Message:          fmt.Sprintf("[%s] 다운로드 시작 준비 (다운로드 전용, 업로드 차단됨)", EngineDisplayName),
		})
	}

	t.DownloadAll()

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
			emitJSON(ProgressMessage{
				Type:             "progress",
				State:            "completing",
				BytesCompleted:   bytesCompleted,
				TotalBytes:       totalLength,
				Progress:         1.0,
				DownloadRate:     0,
				PeersCount:       len(t.PeerConns()),
				NoUploadEnforced: true,
				PublicIPVisible:  true,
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

			// Release lock and remove staging directory after client is closed and output committed
			stagingHandle.Unlock()
			_ = os.RemoveAll(stagingClean)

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
				PublicIPVisible:  true,
				Message:          "다운로드 완료 및 검증 성공",
			})
			return nil

		case <-ticker.C:
			bytes := t.BytesCompleted()
			now := time.Now()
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
				State:            "downloading",
				BytesCompleted:   bytes,
				TotalBytes:       totalLength,
				Progress:         prog,
				DownloadRate:     rate,
				PeersCount:       len(t.PeerConns()),
				NoUploadEnforced: true,
				PublicIPVisible:  true,
			})
		}
	}
}
