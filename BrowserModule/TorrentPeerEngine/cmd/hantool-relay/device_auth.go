package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	v2MaxTTL          = 15 * time.Minute
	v2ClockSkew       = 60 * time.Second
	v2NonceTTL        = 3 * time.Minute
	v2MaxNonces       = 4096
	v2MaxPending      = 128
	v2PendingTTL      = 10 * time.Minute
	v2RateWindow      = 10 * time.Second
	v2RateMaxRequests = 20
)

type deviceAuth struct {
	authFile    string
	pendingFile string
	spkiSHA256  string
	epoch       string

	reloadMu      sync.Mutex
	mu            sync.Mutex
	authorized    map[[32]byte]bool
	pending       map[[32]byte]time.Time
	pendingNonces map[string]time.Time
	nonces        map[string]time.Time
	rate          map[[32]byte][]time.Time
}

func computeSPKISHA256(cert tls.Certificate) (string, error) {
	if len(cert.Certificate) == 0 {
		return "", errors.New("empty tls certificate")
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(leaf.RawSubjectPublicKeyInfo)
	return hex.EncodeToString(sum[:]), nil
}

func newDeviceAuth(authFile, pendingFile string, tlsCert tls.Certificate) (*deviceAuth, error) {
	pin, err := computeSPKISHA256(tlsCert)
	if err != nil {
		return nil, err
	}
	var epochBytes [32]byte
	if _, err := rand.Read(epochBytes[:]); err != nil {
		return nil, err
	}
	da := &deviceAuth{
		authFile:      authFile,
		pendingFile:   pendingFile,
		spkiSHA256:    pin,
		epoch:         hex.EncodeToString(epochBytes[:]),
		authorized:    make(map[[32]byte]bool),
		pending:       make(map[[32]byte]time.Time),
		nonces:        make(map[string]time.Time),
		pendingNonces: make(map[string]time.Time),
		rate:          make(map[[32]byte][]time.Time),
	}
	if err := da.reloadAuthorized(); err != nil {
		return nil, err
	}
	da.writePendingSnapshot(nil)
	return da, nil
}

func readPrivateRegularFile(path string, maxBytes int64) ([]byte, error) {
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, errors.New("cannot open private file")
	}
	f := os.NewFile(uintptr(fd), "private")
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() {
		return nil, errors.New("must be a regular file")
	}
	if fi.Mode().Perm() != 0600 {
		return nil, errors.New("must have mode 0600")
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return nil, errors.New("unable to verify file ownership")
	}
	if int(st.Uid) != os.Geteuid() || st.Nlink != 1 || fi.Size() > maxBytes {
		return nil, errors.New("invalid file ownership or size")
	}
	return io.ReadAll(io.LimitReader(f, maxBytes+1))
}

func (da *deviceAuth) reloadAuthorized() error {
	da.reloadMu.Lock()
	defer da.reloadMu.Unlock()
	raw, err := readPrivateRegularFile(da.authFile, 1<<20)
	if err != nil {
		da.mu.Lock()
		clear(da.authorized)
		da.mu.Unlock()
		return err
	}
	next := make(map[[32]byte]bool)
	for _, line := range strings.Split(string(raw), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		b, err := base64.StdEncoding.DecodeString(line)
		if err != nil || len(b) != ed25519.PublicKeySize {
			continue
		}
		var k [32]byte
		copy(k[:], b)
		next[k] = true
	}
	da.mu.Lock()
	da.authorized = next
	da.mu.Unlock()
	return nil
}

func (da *deviceAuth) isAuthorized(devKey [32]byte) bool {
	da.mu.Lock()
	defer da.mu.Unlock()
	return da.authorized[devKey]
}

func (da *deviceAuth) pruneLocked(now time.Time) (pendingChanged bool) {
	for k, exp := range da.pending {
		if !now.Before(exp) {
			delete(da.pending, k)
			pendingChanged = true
		}
	}
	for k, times := range da.rate {
		if len(times) == 0 || !times[len(times)-1].After(now.Add(-v2RateWindow)) {
			delete(da.rate, k)
		}
	}
	for n, exp := range da.pendingNonces {
		if !now.Before(exp) {
			delete(da.pendingNonces, n)
		}
	}
	for n, exp := range da.nonces {
		if !now.Before(exp) {
			delete(da.nonces, n)
		}
	}
	return pendingChanged
}

func (da *deviceAuth) writePendingSnapshot(keys [][32]byte) {
	if da.pendingFile == "" {
		return
	}
	var sb strings.Builder
	for _, k := range keys {
		sb.WriteString(base64.StdEncoding.EncodeToString(k[:]))
		sb.WriteByte('\n')
	}
	dir := filepath.Dir(da.pendingFile)
	tmp, err := os.CreateTemp(dir, ".pending-*")
	if err != nil {
		return
	}
	tmpName := tmp.Name()
	if err := tmp.Chmod(0600); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return
	}
	if _, err := tmp.WriteString(sb.String()); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return
	}
	_ = os.Rename(tmpName, da.pendingFile)
}

func (da *deviceAuth) pendingKeysLocked() [][32]byte {
	keys := make([][32]byte, 0, len(da.pending))
	for k := range da.pending {
		keys = append(keys, k)
	}
	return keys
}

func (da *deviceAuth) allowRateLocked(devKey [32]byte, now time.Time) bool {
	cutoff := now.Add(-v2RateWindow)
	times := da.rate[devKey]
	if len(times) == 0 && len(da.rate) >= v2MaxNonces {
		return false
	}
	kept := times[:0]
	for _, t := range times {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	if len(kept) >= v2RateMaxRequests {
		da.rate[devKey] = kept
		return false
	}
	da.rate[devKey] = append(kept, now)
	return true
}

func isLowerHex(s string, wantLen int) bool {
	if len(s) != wantLen {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func (da *deviceAuth) verifyRequest(r *http.Request, wgPubB64 string) (devKey [32]byte, status int, msg string) {
	devB64 := r.Header.Get("X-Han-Device")
	timeStr := r.Header.Get("X-Han-Time")
	nonce := r.Header.Get("X-Han-Nonce")
	epoch := r.Header.Get("X-Han-Epoch")
	sigB64 := r.Header.Get("X-Han-Signature")

	rawDev, err := base64.StdEncoding.DecodeString(devB64)
	if err != nil || len(rawDev) != ed25519.PublicKeySize {
		return devKey, http.StatusUnauthorized, "unauthorized"
	}
	copy(devKey[:], rawDev)

	ts, err := strconv.ParseInt(timeStr, 10, 64)
	if err != nil {
		return devKey, http.StatusUnauthorized, "unauthorized"
	}
	now := time.Now()
	diff := now.Unix() - ts
	if diff < -int64(v2ClockSkew.Seconds()) || diff > int64(v2ClockSkew.Seconds()) {
		return devKey, http.StatusUnauthorized, "unauthorized"
	}

	if !isLowerHex(nonce, 64) {
		return devKey, http.StatusUnauthorized, "unauthorized"
	}
	if subtle.ConstantTimeCompare([]byte(epoch), []byte(da.epoch)) != 1 {
		return devKey, http.StatusUnauthorized, "unauthorized"
	}

	rawSig, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil || len(rawSig) != ed25519.SignatureSize {
		return devKey, http.StatusUnauthorized, "unauthorized"
	}

	payload := strings.Join([]string{
		"HanToolRelay/2",
		da.spkiSHA256,
		epoch,
		r.Method,
		"/v2/session",
		timeStr,
		nonce,
		devB64,
		wgPubB64,
	}, "\n")

	if !ed25519.Verify(ed25519.PublicKey(devKey[:]), []byte(payload), rawSig) {
		return devKey, http.StatusUnauthorized, "unauthorized"
	}

	da.mu.Lock()
	defer da.mu.Unlock()
	da.pruneLocked(now)

	nonceKey := devB64 + ":" + nonce
	_, admittedReplay := da.nonces[nonceKey]
	_, pendingReplay := da.pendingNonces[nonceKey]
	if admittedReplay || pendingReplay {
		return devKey, http.StatusUnauthorized, "replay"
	}
	target := da.pendingNonces
	if da.authorized[devKey] {
		if !da.allowRateLocked(devKey, now) {
			return devKey, http.StatusTooManyRequests, "rate limited"
		}
		target = da.nonces
	}
	if len(target) >= v2MaxNonces {
		return devKey, http.StatusTooManyRequests, "rate limited"
	}
	target[nonceKey] = now.Add(v2NonceTTL)

	return devKey, http.StatusOK, ""
}

func (da *deviceAuth) recordPending(devKey [32]byte, now time.Time) bool {
	da.mu.Lock()
	da.pruneLocked(now)
	if _, exists := da.pending[devKey]; exists {
		da.mu.Unlock()
		return true
	}
	if len(da.pending) >= v2MaxPending {
		da.mu.Unlock()
		return false
	}
	da.pending[devKey] = now.Add(v2PendingTTL)
	da.writePendingSnapshot(da.pendingKeysLocked())
	da.mu.Unlock()
	return true
}

func (s *relayServer) handleEpoch(w http.ResponseWriter, r *http.Request) {
	if s.devAuth == nil || r.URL.Path != "/v2/epoch" {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(struct {
		Epoch string `json:"epoch"`
	}{Epoch: s.devAuth.epoch})
}

func (s *relayServer) handleSessionV2(w http.ResponseWriter, r *http.Request) {
	if s.devAuth == nil || r.URL.Path != "/v2/session" {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodPost && r.Method != http.MethodDelete {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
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

	if err := s.devAuth.reloadAuthorized(); err != nil {
		http.Error(w, "authorization unavailable", http.StatusServiceUnavailable)
		return
	}
	devKey, status, msg := s.devAuth.verifyRequest(r, req.PublicKey)
	if status != http.StatusOK {
		http.Error(w, msg, status)
		return
	}
	if !s.devAuth.isAuthorized(devKey) {
		if r.Method == http.MethodPost {
			if !s.devAuth.recordPending(devKey, time.Now()) {
				http.Error(w, "pending queue full", http.StatusServiceUnavailable)
				return
			}
			w.WriteHeader(http.StatusAccepted)
			return
		}
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	if r.Method == http.MethodDelete {
		s.handleDeleteOwned(w, pubKey, true, devKey)
		return
	}

	ttl := s.cfg.deviceTTL
	if req.TTLSeconds != 0 {
		http.Error(w, "invalid ttl_seconds", http.StatusBadRequest)
		return
	}

	s.handleCreateOwned(w, pubKey, ttl, true, devKey)
}
