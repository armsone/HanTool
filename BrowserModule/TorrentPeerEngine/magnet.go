package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base32"
	"encoding/hex"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/sys/unix"
)

const (
	maxRawMagnetBytes       = 16 * 1024
	maxMagnetBytes          = 8192
	maxMagnetQueryParams    = 128
	maxMagnetTrackers       = 64
	maxTrackerURLLength     = 2048
	maxDisplayNameRunes     = 120
	maxTorrentMetaBytes     = 20 * 1024 * 1024
	maxMagnetResolveTimeout = 45 * time.Second
)

type validatedMagnet struct {
	V1InfoHashHex   string
	V1InfoHashBytes [20]byte
	HasV1           bool
	V2InfoHashHex   string
	V2InfoHashBytes [32]byte
	HasV2           bool
	DisplayName     string
	Trackers        []string
	CanonicalURI    string
}

func readPrivateMagnetFile(path string) (string, error) {
	clean := filepath.Clean(path)
	fd, err := unix.Open(clean, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return "", fmt.Errorf("마그넷 입력 파일을 열 수 없습니다: %w", err)
	}
	f := os.NewFile(uintptr(fd), clean)
	if f == nil {
		_ = unix.Close(fd)
		return "", fmt.Errorf("마그넷 입력 파일 핸들 생성 실패")
	}
	defer f.Close()

	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() || fi.Size() <= 0 || fi.Size() > maxRawMagnetBytes {
		return "", fmt.Errorf("마그넷 입력 파일 크기가 올바르지 않습니다")
	}
	if sysSt, ok := fi.Sys().(*syscall.Stat_t); ok {
		if int(sysSt.Uid) != os.Getuid() || sysSt.Nlink != 1 {
			return "", fmt.Errorf("마그넷 입력 파일 소유권 또는 링크 상태가 안전하지 않습니다")
		}
	}
	buf := make([]byte, fi.Size())
	if _, err := ioReadFull(f, buf); err != nil {
		return "", fmt.Errorf("마그넷 입력 파일 읽기 실패: %w", err)
	}
	return string(buf), nil
}

func isSafeASCIIParamKey(key string) bool {
	if key == "" || len(key) > 32 {
		return false
	}
	for i := 0; i < len(key); i++ {
		b := key[i]
		ok := (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '.' || b == '_' || b == '-'
		if !ok {
			return false
		}
	}
	return true
}

func isNumberedMagnetKey(key, base string) bool {
	if key == base {
		return true
	}
	prefix := base + "."
	if !strings.HasPrefix(key, prefix) {
		return false
	}
	suffix := key[len(prefix):]
	if suffix == "" {
		return false
	}
	for i := 0; i < len(suffix); i++ {
		if suffix[i] < '0' || suffix[i] > '9' {
			return false
		}
	}
	return true
}

// decodeMagnetXTValue percent-decodes an xt value exactly once. An encoded value may only yield
// ASCII alphanumerics and ':', so delimiters, controls, whitespace, path separators and a second
// layer of encoding ('%') are all rejected. Values without '%' are returned unchanged.
func decodeMagnetXTValue(raw string) (string, bool) {
	if !strings.Contains(raw, "%") {
		return raw, true
	}
	// PathUnescape rejects malformed escapes and, unlike QueryUnescape, leaves '+' alone.
	decoded, err := url.PathUnescape(raw)
	if err != nil {
		return "", false
	}
	for i := 0; i < len(decoded); i++ {
		b := decoded[i]
		ok := (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == ':'
		if !ok {
			return "", false
		}
	}
	return decoded, true
}

func decodeBTIH(token string) ([20]byte, string, error) {
	var zero [20]byte
	if len(token) == 40 {
		raw, err := hex.DecodeString(token)
		if err != nil || len(raw) != 20 {
			return zero, "", fmt.Errorf("btih 16진수 해시가 올바르지 않습니다")
		}
		var out [20]byte
		copy(out[:], raw)
		return out, hex.EncodeToString(out[:]), nil
	}
	if len(token) == 32 {
		for i := 0; i < len(token); i++ {
			b := token[i]
			valid := (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '2' && b <= '7')
			if !valid {
				return zero, "", fmt.Errorf("btih Base32 해시 문자가 올바르지 않습니다")
			}
		}
		raw, err := base32.StdEncoding.WithPadding(base32.NoPadding).DecodeString(strings.ToUpper(token))
		if err != nil || len(raw) != 20 {
			return zero, "", fmt.Errorf("btih Base32 해시 길이가 올바르지 않습니다")
		}
		var out [20]byte
		copy(out[:], raw)
		return out, hex.EncodeToString(out[:]), nil
	}
	return zero, "", fmt.Errorf("btih 해시는 40자리 16진수 또는 32자리 Base32여야 합니다")
}

func decodeBTMH(token string) ([32]byte, string, error) {
	var zero [32]byte
	if len(token) != 68 {
		return zero, "", fmt.Errorf("btmh 해시는 1220 접두사와 64자리 16진수 SHA-256(총 68자)이어야 합니다")
	}
	if !strings.EqualFold(token[:4], "1220") {
		return zero, "", fmt.Errorf("지원하지 않는 btmh multihash 알고리즘 또는 길이입니다 (1220 필요)")
	}
	raw, err := hex.DecodeString(token[4:])
	if err != nil || len(raw) != 32 {
		return zero, "", fmt.Errorf("btmh 16진수 해시가 올바르지 않습니다")
	}
	var out [32]byte
	copy(out[:], raw)
	return out, hex.EncodeToString(out[:]), nil
}

func sanitizeMagnetDisplayName(raw string) string {
	var b strings.Builder
	for _, r := range raw {
		if r < 0x20 || r == 0x7F || r == '/' || r == '\\' || r == ':' {
			b.WriteByte(' ')
		} else {
			b.WriteRune(r)
		}
	}
	collapsed := strings.Join(strings.Fields(b.String()), " ")
	collapsed = strings.Trim(collapsed, ". ")
	if collapsed == "" || collapsed == "." || collapsed == ".." {
		return ""
	}
	runes := []rune(collapsed)
	if len(runes) > maxDisplayNameRunes {
		return string(runes[:maxDisplayNameRunes])
	}
	return collapsed
}

func validateTrackerURL(raw string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > maxTrackerURLLength {
		return "", false
	}
	for _, r := range trimmed {
		if r <= 0x20 || r == 0x7F {
			return "", false
		}
	}
	u, err := url.Parse(trimmed)
	if err != nil || u == nil {
		return "", false
	}
	scheme := strings.ToLower(u.Scheme)
	if (scheme != "http" && scheme != "https" && scheme != "udp") || u.Host == "" {
		return "", false
	}
	return trimmed, true
}

func parseAndNormalizeMagnet(raw string) (validatedMagnet, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return validatedMagnet{}, fmt.Errorf("마그넷 주소가 비어 있습니다")
	}
	if len(raw) > maxRawMagnetBytes {
		return validatedMagnet{}, fmt.Errorf("마그넷 주소가 허용 입력 크기(16KB)를 초과합니다")
	}
	for _, r := range trimmed {
		if r < 0x20 || r == 0x7F {
			return validatedMagnet{}, fmt.Errorf("마그넷 주소에 허용되지 않는 제어 문자가 포함되어 있습니다")
		}
	}
	if len(trimmed) < 8 || !strings.EqualFold(trimmed[:7], "magnet:") {
		return validatedMagnet{}, fmt.Errorf("지원하지 않는 스킴입니다 (magnet:?xt=urn:btih:... 또는 urn:btmh:1220... 필요)")
	}
	afterScheme := trimmed[7:]
	if !strings.HasPrefix(afterScheme, "?") {
		return validatedMagnet{}, fmt.Errorf("올바른 마그넷 형식이 아닙니다 (magnet:?xt=... 형식 필요)")
	}
	if strings.Contains(afterScheme, "#") {
		return validatedMagnet{}, fmt.Errorf("마그넷 주소에 '#' 조각을 포함할 수 없습니다")
	}
	query := afterScheme[1:]
	if query == "" {
		return validatedMagnet{}, fmt.Errorf("마그넷 주소에 xt=urn:btih:... 또는 xt=urn:btmh:1220... 정보 해시가 필요합니다")
	}
	for _, r := range query {
		if unicode.IsSpace(r) {
			return validatedMagnet{}, fmt.Errorf("마그넷 주소에 공백을 포함할 수 없습니다")
		}
	}

	segments := strings.Split(query, "&")
	if len(segments) > maxMagnetQueryParams {
		return validatedMagnet{}, fmt.Errorf("마그넷 주소의 매개변수가 너무 많습니다")
	}

	var out validatedMagnet
	seenTrackers := make(map[string]bool)

	for _, seg := range segments {
		eqIdx := strings.IndexByte(seg, '=')
		if seg == "" || eqIdx <= 0 {
			return validatedMagnet{}, fmt.Errorf("마그넷 매개변수 형식이 올바르지 않습니다")
		}
		rawKey := seg[:eqIdx]
		rawVal := seg[eqIdx+1:]
		if !isSafeASCIIParamKey(rawKey) {
			return validatedMagnet{}, fmt.Errorf("마그넷 매개변수 이름이 안전하지 않습니다")
		}
		key := strings.ToLower(rawKey)

		switch {
		case isNumberedMagnetKey(key, "xt"):
			xtValue, ok := decodeMagnetXTValue(rawVal)
			if !ok {
				return validatedMagnet{}, fmt.Errorf("마그넷 xt 값의 인코딩이 올바르지 않습니다")
			}
			lowerVal := strings.ToLower(xtValue)
			if strings.HasPrefix(lowerVal, "urn:btih:") {
				hashBytes, hashHex, err := decodeBTIH(xtValue[9:])
				if err != nil {
					return validatedMagnet{}, err
				}
				if out.HasV1 && out.V1InfoHashHex != hashHex {
					return validatedMagnet{}, fmt.Errorf("서로 다른 여러 btih(v1) infohash가 포함된 마그넷 주소는 지원하지 않습니다")
				}
				out.V1InfoHashBytes = hashBytes
				out.V1InfoHashHex = hashHex
				out.HasV1 = true
			} else if strings.HasPrefix(lowerVal, "urn:btmh:") {
				hashBytes, hashHex, err := decodeBTMH(xtValue[9:])
				if err != nil {
					return validatedMagnet{}, err
				}
				if out.HasV2 && out.V2InfoHashHex != hashHex {
					return validatedMagnet{}, fmt.Errorf("서로 다른 여러 btmh(v2) infohash가 포함된 마그넷 주소는 지원하지 않습니다")
				}
				out.V2InfoHashBytes = hashBytes
				out.V2InfoHashHex = hashHex
				out.HasV2 = true
			} else {
				return validatedMagnet{}, fmt.Errorf("지원하지 않는 마그넷 URN입니다 (urn:btih: 또는 urn:btmh:1220... 필요)")
			}

		case key == "dn":
			if out.DisplayName == "" {
				if decoded, err := url.QueryUnescape(rawVal); err == nil {
					out.DisplayName = sanitizeMagnetDisplayName(decoded)
				}
			}

		case isNumberedMagnetKey(key, "tr"):
			decoded, err := url.QueryUnescape(rawVal)
			if err != nil {
				continue
			}
			if validTR, ok := validateTrackerURL(decoded); ok {
				if len(out.Trackers) < maxMagnetTrackers && !seenTrackers[validTR] {
					seenTrackers[validTR] = true
					out.Trackers = append(out.Trackers, validTR)
				}
			}
		}
		// ws, as, xs, x.pe and any unknown parameters are intentionally ignored.
	}

	if !out.HasV1 && !out.HasV2 {
		return validatedMagnet{}, fmt.Errorf("마그넷 주소에 xt=urn:btih:... 또는 xt=urn:btmh:1220... 정보 해시가 필요합니다")
	}

	var xtParts []string
	if out.HasV1 {
		xtParts = append(xtParts, "xt=urn:btih:"+out.V1InfoHashHex)
	}
	if out.HasV2 {
		xtParts = append(xtParts, "xt=urn:btmh:1220"+out.V2InfoHashHex)
	}
	var canonical strings.Builder
	canonical.WriteString("magnet:?")
	canonical.WriteString(strings.Join(xtParts, "&"))
	if out.DisplayName != "" {
		canonical.WriteString("&dn=")
		canonical.WriteString(url.QueryEscape(out.DisplayName))
	}
	for _, tr := range out.Trackers {
		canonical.WriteString("&tr=")
		canonical.WriteString(url.QueryEscape(tr))
	}
	out.CanonicalURI = canonical.String()
	if len(out.CanonicalURI) > maxMagnetBytes {
		return validatedMagnet{}, fmt.Errorf("정규화된 마그넷 주소가 허용 크기(8KB)를 초과합니다")
	}
	return out, nil
}

func writeTorrentAtomic(outPath string, payload []byte) error {
	cleanOut := filepath.Clean(outPath)
	parentDir := filepath.Dir(cleanOut)
	parentLstat, err := os.Lstat(parentDir)
	if err != nil || parentLstat.Mode()&os.ModeSymlink != 0 || !parentLstat.IsDir() {
		return fmt.Errorf("메타데이터 출력 폴더가 안전하지 않습니다")
	}
	if linfo, err := os.Lstat(cleanOut); err == nil {
		if linfo.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("대상 메타데이터 경로가 심볼릭 링크입니다")
		}
	} else if !os.IsNotExist(err) {
		return fmt.Errorf("메타데이터 출력 경로 확인 실패: %w", err)
	}

	var rnd [6]byte
	_, _ = rand.Read(rnd[:])
	tmpPath := filepath.Join(parentDir, fmt.Sprintf(".ht-meta-%s.tmp", hex.EncodeToString(rnd[:])))
	fd, err := unix.Open(tmpPath, unix.O_CREAT|unix.O_EXCL|unix.O_WRONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return fmt.Errorf("임시 메타데이터 파일 생성 실패: %w", err)
	}
	f := os.NewFile(uintptr(fd), tmpPath)
	if f == nil {
		_ = unix.Close(fd)
		_ = os.Remove(tmpPath)
		return fmt.Errorf("임시 메타데이터 파일 핸들 생성 실패")
	}

	if _, err := f.Write(payload); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("메타데이터 기록 실패: %w", err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("메타데이터 동기화 실패: %w", err)
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("메타데이터 닫기 실패: %w", err)
	}
	if err := os.Rename(tmpPath, cleanOut); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("메타데이터 원자적 저장 실패: %w", err)
	}
	return nil
}

func resolveMagnet(magnetFile, magnetURI, expectedBTIH, expectedBTMH, outTorrentPath string, localTestMode bool, wireguardProfile, managedRelay, identityDir, taskID string) error {
	publicIPVisible := overlaySession == nil && wireguardProfile == "" && managedRelay == ""
	rawURI := magnetURI
	if magnetFile != "" {
		fromFile, err := readPrivateMagnetFile(magnetFile)
		if err != nil {
			emitJSON(ProgressMessage{Type: "error", Message: err.Error()})
			return err
		}
		rawURI = fromFile
	}

	parsed, err := parseAndNormalizeMagnet(rawURI)
	if err != nil {
		emitJSON(ProgressMessage{Type: "error", Message: err.Error()})
		return err
	}

	if expectedBTIH != "" && (!parsed.HasV1 || !strings.EqualFold(strings.TrimSpace(expectedBTIH), parsed.V1InfoHashHex)) {
		msg := "요청된 마그넷 v1 정보 해시(btih)가 작업 식별자와 일치하지 않습니다"
		emitJSON(ProgressMessage{Type: "error", Message: msg})
		return fmt.Errorf("%s", msg)
	}
	if expectedBTMH != "" && (!parsed.HasV2 || !strings.EqualFold(strings.TrimSpace(expectedBTMH), parsed.V2InfoHashHex)) {
		msg := "요청된 마그넷 v2 정보 해시(btmh)가 작업 식별자와 일치하지 않습니다"
		emitJSON(ProgressMessage{Type: "error", Message: msg})
		return fmt.Errorf("%s", msg)
	}

	spec, err := torrent.TorrentSpecFromMagnetUri(parsed.CanonicalURI)
	if err != nil {
		msg := "마그넷 사양 변환에 실패했습니다"
		emitJSON(ProgressMessage{Type: "error", Message: msg})
		return err
	}
	if parsed.HasV1 {
		if !bytes.Equal(spec.InfoHash[:], parsed.V1InfoHashBytes[:]) {
			msg := "변환된 마그넷 v1 infohash가 일치하지 않습니다"
			emitJSON(ProgressMessage{Type: "error", Message: msg})
			return fmt.Errorf("%s", msg)
		}
	} else if spec.InfoHash != (metainfo.Hash{}) {
		msg := "v2 전용 마그넷에 예기치 않은 v1 infohash가 포함되어 있습니다"
		emitJSON(ProgressMessage{Type: "error", Message: msg})
		return fmt.Errorf("%s", msg)
	}
	if parsed.HasV2 {
		if !spec.InfoHashV2.Ok || !bytes.Equal(spec.InfoHashV2.Value[:], parsed.V2InfoHashBytes[:]) {
			msg := "변환된 마그넷 v2 infohash(btmh)가 일치하지 않습니다"
			emitJSON(ProgressMessage{Type: "error", Message: msg})
			return fmt.Errorf("%s", msg)
		}
	} else if spec.InfoHashV2.Ok {
		msg := "v1 전용 마그넷에 예기치 않은 v2 infohash가 포함되어 있습니다"
		emitJSON(ProgressMessage{Type: "error", Message: msg})
		return fmt.Errorf("%s", msg)
	}
	// Guarantee no webseeds or external source URLs can ever be added via spec.
	spec.Sources = nil
	spec.Webseeds = nil

	tmpMetaDir, err := os.MkdirTemp("", "ht-magnet-meta-*")
	if err != nil {
		msg := fmt.Sprintf("임시 메타데이터 작업 공간 생성 실패: %v", err)
		emitJSON(ProgressMessage{Type: "error", Message: msg})
		return err
	}
	defer os.RemoveAll(tmpMetaDir)
	_ = os.Chmod(tmpMetaDir, 0700)

	// Use detached BoltDB storage inside tmpMetaDir so NewFile storage.OpenTorrent
	// is never invoked on unvalidated remote metadata names.
	metaStorage := storage.NewBoltDB(tmpMetaDir)
	defer metaStorage.Close()

	runCtx, cancelRun := context.WithCancel(context.Background())
	defer cancelRun()

	var stateMu sync.Mutex
	resolved := false
	stopRequested := stopNone

	requestStop := func(reason stopReason) {
		stateMu.Lock()
		if resolved {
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

	c, err := newConfiguredClient(tmpMetaDir, metaStorage, localTestMode, pn)
	if err != nil {
		msg := fmt.Sprintf("BitTorrent 클라이언트 초기화 실패: %v", err)
		emitJSON(ProgressMessage{Type: "error", Message: msg})
		return err
	}
	var closeOnce sync.Once
	closeClient := func() {
		closeOnce.Do(func() {
			processUpload.closeClient(c)
			processUpload.report()
		})
	}
	defer closeClient()

	if overlaySession != nil {
		cleanOverlaySpec(spec)
	} else if directConsent {
		cleanDirectSpec(spec)
	}
	t, _, err := c.AddTorrentSpec(spec)
	if err != nil {
		msg := fmt.Sprintf("마그넷 등록 실패: %v", err)
		emitJSON(ProgressMessage{Type: "error", Message: msg})
		return err
	}
	// Metadata-only phase: forbid both payload data download and upload throughout.
	t.DisallowDataDownload()
	t.DisallowDataUpload()

	emitJSON(ProgressMessage{
		Type:             "info",
		State:            "resolving_metadata",
		PeersCount:       len(t.PeerConns()),
		InfoHash:         parsed.V1InfoHashHex,
		InfoHashV2:       parsed.V2InfoHashHex,
		NoUploadEnforced: true,
		PublicIPVisible:  publicIPVisible,
		Message:          "파일 정보 받는 중",
	})

	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()

	resolveTimeout := maxMagnetResolveTimeout
	if overlaySession != nil {
		resolveTimeout = 100 * time.Second
	}
	resolveTimer := time.NewTimer(resolveTimeout)
	defer resolveTimer.Stop()

	gotInfoCh := t.GotInfo()
	var verifiedSummary *ValidatedTorrentInfo
	waitingLayers := false
	upgradedToHybrid := false
	privateClient := false

	finalizeAndWrite := func(mi metainfo.MetaInfo, summary *ValidatedTorrentInfo) error {
		stateMu.Lock()
		if stopRequested != stopNone {
			stateMu.Unlock()
			return nil
		}
		resolved = true
		stateMu.Unlock()

		closeClient()
		_ = metaStorage.Close()

		var cleanMeta metainfo.MetaInfo
		cleanMeta.InfoBytes = mi.InfoBytes
		if len(parsed.Trackers) > 0 {
			cleanMeta.Announce = parsed.Trackers[0]
			for _, tr := range parsed.Trackers {
				cleanMeta.AnnounceList = append(cleanMeta.AnnounceList, []string{tr})
			}
		}
		if summary.HasV2 && len(summary.ExpectedPieceLayers) > 0 {
			cleanMeta.PieceLayers = make(map[string]string, len(summary.ExpectedPieceLayers))
			for k := range summary.ExpectedPieceLayers {
				cleanMeta.PieceLayers[k] = mi.PieceLayers[k]
			}
		}

		if err := validatePieceLayersStrict(&cleanMeta, summary); err != nil {
			emitJSON(ProgressMessage{Type: "error", Message: err.Error()})
			return err
		}
		if parsed.HasV1 && !strings.EqualFold(cleanMeta.HashInfoBytes().HexString(), parsed.V1InfoHashHex) {
			msg := "재구성된 메타데이터의 v1 infohash 검증에 실패했습니다"
			emitJSON(ProgressMessage{Type: "error", Message: msg})
			return fmt.Errorf("%s", msg)
		}

		var outBuf bytes.Buffer
		if err := cleanMeta.Write(&outBuf); err != nil {
			msg := fmt.Sprintf("메타데이터 직렬화 실패: %v", err)
			emitJSON(ProgressMessage{Type: "error", Message: msg})
			return err
		}
		if int64(outBuf.Len()) > maxTorrentMetaBytes {
			msg := "재구성된 토렌트 메타데이터가 안전 한도(20MB)를 초과합니다"
			emitJSON(ProgressMessage{Type: "error", Message: msg})
			return fmt.Errorf("%s", msg)
		}

		if err := writeTorrentAtomic(outTorrentPath, outBuf.Bytes()); err != nil {
			emitJSON(ProgressMessage{Type: "error", Message: err.Error()})
			return err
		}

		_ = taskID
		emitJSON(ProgressMessage{
			Type:             "metadata_resolved",
			State:            "metadata_resolved",
			TotalBytes:       summary.TotalLength,
			TargetFile:       outTorrentPath,
			InfoHash:         summary.V1Hex,
			InfoHashV2:       summary.V2Hex,
			Title:            summary.BestName,
			NoUploadEnforced: true,
			PublicIPVisible:  publicIPVisible,
			Message:          "파일 정보 확인 완료",
		})
		return nil
	}

	for {
		select {
		case <-resolveTimer.C:
			closeClient()
			msg := "피어로부터 파일 정보(메타데이터)를 받지 못해 시간 초과되었습니다"
			if pn != nil && !pn.checkHandshakeEstablished() {
				msg = "WireGuard 터널 핸드셰이크 또는 피어 연결에 응답이 없어 시간 초과되었습니다 (프로필 엔드포인트·키·네트워크 상태를 확인하세요)"
			} else if waitingLayers {
				msg = "피어로부터 BitTorrent v2 해시 계층(piece layers)을 받지 못해 시간 초과되었습니다 (BEP 52 미지원 구형 피어이거나 응답 지연)"
			}
			emitJSON(ProgressMessage{
				Type:             "error",
				State:            "failed",
				InfoHash:         parsed.V1InfoHashHex,
				InfoHashV2:       parsed.V2InfoHashHex,
				NoUploadEnforced: true,
				PublicIPVisible:  publicIPVisible,
				Message:          msg,
			})
			return fmt.Errorf("%s", msg)

		case <-runCtx.Done():
			closeClient()
			stateMu.Lock()
			reason := stopRequested
			stateMu.Unlock()
			if reason == stopCancel {
				emitJSON(ProgressMessage{
					Type:             "info",
					State:            "cancelled",
					InfoHash:         parsed.V1InfoHashHex,
					InfoHashV2:       parsed.V2InfoHashHex,
					NoUploadEnforced: true,
					PublicIPVisible:  publicIPVisible,
					Message:          "사용자에 의해 취소됨",
				})
				return nil
			}
			emitJSON(ProgressMessage{
				Type:             "info",
				State:            "paused",
				InfoHash:         parsed.V1InfoHashHex,
				InfoHashV2:       parsed.V2InfoHashHex,
				NoUploadEnforced: true,
				PublicIPVisible:  publicIPVisible,
				Message:          "일시 정지됨 (파일 정보 대기 유지)",
			})
			return nil

		case <-ticker.C:
			if waitingLayers && verifiedSummary != nil {
				mi := t.Metainfo()
				if hasAllExpectedPieceLayers(&mi, verifiedSummary) {
					return finalizeAndWrite(mi, verifiedSummary)
				}
			}
			statusText := "파일 정보 받는 중"
			if waitingLayers {
				statusText = "v2 해시 계층 확인 중"
			}
			emitJSON(ProgressMessage{
				Type:             "info",
				State:            "resolving_metadata",
				PeersCount:       len(t.PeerConns()),
				InfoHash:         parsed.V1InfoHashHex,
				InfoHashV2:       parsed.V2InfoHashHex,
				NoUploadEnforced: true,
				PublicIPVisible:  publicIPVisible,
				Message:          statusText,
			})

		case <-gotInfoCh:
			gotInfoCh = nil
			stateMu.Lock()
			if stopRequested != stopNone {
				stateMu.Unlock()
				continue
			}
			stateMu.Unlock()

			mi := t.Metainfo()
			if len(mi.InfoBytes) == 0 || int64(len(mi.InfoBytes)) > maxTorrentMetaBytes {
				closeClient()
				msg := "수신한 토렌트 메타데이터 크기가 유효하지 않습니다"
				emitJSON(ProgressMessage{Type: "error", Message: msg})
				return fmt.Errorf("%s", msg)
			}

			summary, valErr := inspectAndValidateInfoBytes(&mi)
			if valErr != nil {
				closeClient()
				emitJSON(ProgressMessage{Type: "error", Message: valErr.Error()})
				return valErr
			}

			if parsed.HasV1 && (!summary.HasV1 || !bytes.Equal(summary.V1Bytes[:], parsed.V1InfoHashBytes[:])) {
				closeClient()
				msg := "수신한 메타데이터의 v1 SHA-1 해시 또는 기능 플래그가 요청한 btih와 일치하지 않습니다"
				emitJSON(ProgressMessage{Type: "error", Message: msg})
				return fmt.Errorf("%s", msg)
			}
			if parsed.HasV2 && (!summary.HasV2 || !bytes.Equal(summary.V2Bytes[:], parsed.V2InfoHashBytes[:])) {
				closeClient()
				msg := "수신한 메타데이터의 v2 SHA-256 해시 또는 기능 플래그가 요청한 btmh와 일치하지 않습니다"
				emitJSON(ProgressMessage{Type: "error", Message: msg})
				return fmt.Errorf("%s", msg)
			}

			if !summary.HasV2 || !summary.HasLargeV2Files || hasAllExpectedPieceLayers(&mi, summary) {
				return finalizeAndWrite(mi, summary)
			}

			// Controlled non-payload mechanism: info hashes and file tree paths are verified above,
			// storage is path-free BoltDB in tmpMetaDir, DownloadAll() is never called (PiecePriorityNone),
			// and DisallowDataUpload() remains enforced. AllowDataDownload lets PeerConn.requestMissingHashes()
			// acquire BEP 52 piece layers for files larger than piece length.
			// Once the verified info says private, further lookups must not use DHT or PEX. A re-added
			// torrent has no info yet, so the library cannot tell it is private: replace the client.
			// This also ends the DHT announce started before the flag was known.
			restartPrivate := !privateClient && summary.Info.Private != nil && *summary.Info.Private
			if restartPrivate || (!parsed.HasV2 && !upgradedToHybrid) {
				// btih-only magnet of a hybrid torrent: connections handshaken before the v2 hash
				// was known never send BEP 52 hash requests (PeerConn.v2 == false). Re-add with both
				// verified infohashes (without InfoBytes, so the torrent still wants peers) and let
				// the new handshakes carry the v2 upgrade bit.
				upgradedToHybrid = true
				respec := *spec
				if summary.HasV1 {
					respec.InfoHash = metainfo.Hash(summary.V1Bytes)
				}
				respec.InfoHashV2.Set(summary.V2Bytes)
				if restartPrivate {
					privateClient = true
					if len(slices.Concat(respec.Trackers...)) == 0 {
						closeClient()
						msg := "이 비공개 토렌트에는 현재 연결 경로가 지원하는 트래커가 없어 v2 해시 계층을 받을 수 없습니다."
						emitJSON(ProgressMessage{Type: "error", Message: msg})
						return fmt.Errorf("%s", msg)
					}
					processUpload.closeClient(c)
					nc, newErr := newConfiguredClient(tmpMetaDir, metaStorage, localTestMode, pn, disablePublicDiscovery)
					if newErr != nil {
						closeOnce.Do(func() {}) // the old client is already closed
						msg := fmt.Sprintf("BitTorrent 클라이언트 초기화 실패: %v", newErr)
						emitJSON(ProgressMessage{Type: "error", Message: msg})
						return newErr
					}
					c = nc
				} else {
					t.Drop()
				}
				nt, _, addErr := c.AddTorrentSpec(&respec)
				if addErr != nil {
					closeClient()
					msg := fmt.Sprintf("v2 해시 계층 조회 재등록 실패: %v", addErr)
					emitJSON(ProgressMessage{Type: "error", Message: msg})
					return addErr
				}
				t = nt
				t.DisallowDataDownload()
				t.DisallowDataUpload()
				gotInfoCh = t.GotInfo()
				continue
			}
			verifiedSummary = summary
			waitingLayers = true
			t.AllowDataDownload()
			emitJSON(ProgressMessage{
				Type:             "info",
				State:            "resolving_metadata",
				PeersCount:       len(t.PeerConns()),
				InfoHash:         parsed.V1InfoHashHex,
				InfoHashV2:       parsed.V2InfoHashHex,
				NoUploadEnforced: true,
				PublicIPVisible:  publicIPVisible,
				Message:          "v2 해시 계층 확인 중",
			})
		}
	}
}
