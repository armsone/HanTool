package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"golang.org/x/sys/unix"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type deviceSession struct {
	key        ed25519.PrivateKey
	pin, epoch string
}

// Lock the directory descriptor so concurrent helpers atomically publish one complete identity.
func loadDeviceIdentity(dir string) (ed25519.PrivateKey, error) {
	if !filepath.IsAbs(dir) {
		return nil, errors.New("기기 등록 폴더 경로가 잘못되었습니다")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, errors.New("기기 등록 폴더를 열 수 없습니다")
	}
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, errors.New("기기 등록 폴더를 열 수 없습니다")
	}
	defer unix.Close(fd)
	var dst unix.Stat_t
	if unix.Fstat(fd, &dst) != nil || int(dst.Uid) != os.Geteuid() || dst.Mode&0777 != 0700 {
		return nil, errors.New("기기 등록 폴더 권한이 안전하지 않습니다")
	}
	if err := unix.Flock(fd, unix.LOCK_EX); err != nil {
		return nil, errors.New("기기 등록 폴더를 잠글 수 없습니다")
	}
	defer unix.Flock(fd, unix.LOCK_UN)
	const fileName = "device.ed25519"
	flags := unix.O_RDONLY | unix.O_CLOEXEC | unix.O_NOFOLLOW | unix.O_NONBLOCK
	seedFD, err := unix.Openat(fd, fileName, flags, 0)
	if err == unix.ENOENT {
		var seed [ed25519.SeedSize]byte
		defer clear(seed[:])
		if _, err := rand.Read(seed[:]); err != nil {
			return nil, errors.New("기기 등록 키 생성 실패")
		}
		var suffix [16]byte
		if _, err := rand.Read(suffix[:]); err != nil {
			return nil, errors.New("기기 등록 임시 파일명 생성 실패")
		}
		temp := ".new-" + hex.EncodeToString(suffix[:])
		var outFD int
		outFD, err = unix.Openat(fd, temp, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
		if err != nil {
			return nil, errors.New("기기 등록 키 저장 실패")
		}
		defer unix.Unlinkat(fd, temp, 0)
		f := os.NewFile(uintptr(outFD), "private")
		if _, err = f.Write(seed[:]); err == nil {
			err = f.Sync()
		}
		closeErr := f.Close()
		if err != nil || closeErr != nil || unix.Renameat(fd, temp, fd, fileName) != nil || unix.Fsync(fd) != nil {
			return nil, errors.New("기기 등록 키 저장 실패")
		}
		seedFD, err = unix.Openat(fd, fileName, flags, 0)
	}
	if err != nil {
		return nil, errors.New("기기 등록 키를 열 수 없습니다")
	}
	f := os.NewFile(uintptr(seedFD), "private")
	defer f.Close()
	var st unix.Stat_t
	if unix.Fstat(seedFD, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Mode&0777 != 0600 || st.Nlink != 1 || int(st.Uid) != os.Geteuid() || st.Size != ed25519.SeedSize {
		return nil, errors.New("기기 등록 키 상태가 안전하지 않습니다")
	}
	var seed [ed25519.SeedSize]byte
	defer clear(seed[:])
	if _, err := io.ReadFull(f, seed[:]); err != nil {
		return nil, errors.New("기기 등록 키를 읽을 수 없습니다")
	}
	return ed25519.NewKeyFromSeed(seed[:]), nil
}

func fetchDeviceSession(ctx context.Context, client *http.Client, origin, pin, dir string) (*deviceSession, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, origin+"/v2/epoch", nil)
	if err != nil {
		return nil, errors.New("중계 요청 생성 실패")
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, errors.New("보호 중계 인증 실패")
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1025))
	var payload struct {
		Epoch string `json:"epoch"`
	}
	if err != nil || resp.StatusCode != 200 || len(raw) > 1024 || decodeStrictJSON(raw, &payload) != nil || len(payload.Epoch) != 64 || strings.ToLower(payload.Epoch) != payload.Epoch {
		return nil, errors.New("보호 중계 등록 정보가 올바르지 않습니다")
	}
	if _, err := hex.DecodeString(payload.Epoch); err != nil {
		return nil, errors.New("보호 중계 등록 정보가 올바르지 않습니다")
	}
	key, err := loadDeviceIdentity(dir)
	if err != nil {
		return nil, err
	}
	return &deviceSession{key: key, pin: pin, epoch: payload.Epoch}, nil
}

func (h *managedRelayHandle) sessionRequest(ctx context.Context, method string) (*http.Response, error) {
	raw, _ := json.Marshal(managedRelaySessionReq{PublicKey: h.pubKeyB64})
	req, err := http.NewRequestWithContext(ctx, method, h.sessionURL, bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	if h.device == nil {
		req.Header.Set("Authorization", "Bearer "+h.accessToken)
	} else {
		d := h.device
		var n [32]byte
		if _, err := rand.Read(n[:]); err != nil {
			return nil, err
		}
		nonce := hex.EncodeToString(n[:])
		ts := strconv.FormatInt(time.Now().Unix(), 10)
		pub := base64.StdEncoding.EncodeToString(d.key.Public().(ed25519.PublicKey))
		data := strings.Join([]string{"HanToolRelay/2", d.pin, d.epoch, method, "/v2/session", ts, nonce, pub, h.pubKeyB64}, "\n")
		req.Header.Set("X-Han-Device", pub)
		req.Header.Set("X-Han-Time", ts)
		req.Header.Set("X-Han-Nonce", nonce)
		req.Header.Set("X-Han-Epoch", d.epoch)
		req.Header.Set("X-Han-Signature", base64.StdEncoding.EncodeToString(ed25519.Sign(d.key, []byte(data))))
	}
	return h.httpClient.Do(req)
}

func (h *managedRelayHandle) reserve(ctx context.Context) (*http.Response, error) {
	reported := false
	for {
		resp, err := h.sessionRequest(ctx, http.MethodPost)
		if err != nil {
			return nil, errors.New("보호 중계 등록을 마치지 못했습니다")
		}
		if h.device == nil || resp.StatusCode != http.StatusAccepted {
			return resp, nil
		}
		resp.Body.Close()
		if !reported {
			emitJSON(ProgressMessage{Type: "info", State: "relay_pending", Message: "중계 운영자의 기기 승인을 기다리는 중입니다.", NoUploadEnforced: true})
			reported = true
		}
		select {
		case <-ctx.Done():
			return nil, errors.New("중계 운영자의 기기 승인을 기다리고 있습니다. 승인 후 다시 시도해 주세요.")
		case <-time.After(3 * time.Second):
		}
	}
}

// Refresh only the current signed reservation; replacing its peer or route requires a new download.
func (h *managedRelayHandle) monitorLease(ctx context.Context, expired func()) func() {
	leaseCtx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() {
		defer close(done)
		until := h.expiresAt
		for {
			delay := time.Until(until)
			if h.device != nil {
				delay = delay * 2 / 3
			}
			timer := time.NewTimer(delay)
			select {
			case <-leaseCtx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
			if h.device == nil {
				expired()
				return
			}
			requestCtx, stop := context.WithDeadline(leaseCtx, until)
			resp, err := h.sessionRequest(requestCtx, http.MethodPost)
			var next managedRelaySessionResp
			valid := false
			if err == nil {
				raw, readErr := io.ReadAll(io.LimitReader(resp.Body, maxManagedRelayRespBytes+1))
				resp.Body.Close()
				valid = resp.StatusCode == http.StatusOK && readErr == nil && len(raw) <= maxManagedRelayRespBytes && decodeStrictJSON(raw, &next) == nil
			}
			stop()
			if leaseCtx.Err() != nil {
				return
			}
			nextExpiry := time.Unix(next.ExpiresUnix, 0)
			next.ExpiresUnix = h.reservation.ExpiresUnix
			if !valid || next != h.reservation || !nextExpiry.After(until) || time.Until(nextExpiry) > maxManagedRelayTTL {
				expired()
				return
			}
			until = nextExpiry
		}
	}()
	return func() { cancel(); <-done }
}
