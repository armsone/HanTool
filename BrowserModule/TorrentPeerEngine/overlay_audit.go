package main

import (
	"encoding/hex"
	"encoding/json"
	"flag"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/anacrolix/torrent/metainfo"
)

// Enabled only for a local GUI process launched with an owner-private audit directory and matching hash.
type overlayAudit struct {
	file         *os.File
	previousExit [4]byte
	generation   int
	retired      bool
	lastProgress time.Time
}

func openOverlayAudit() *overlayAudit {
	dir := os.Getenv("HANTOOL_TORRENT_AUDIT_DIR")
	if !filepath.IsAbs(dir) {
		return nil
	}
	st, e := os.Lstat(dir)
	if e != nil || !st.IsDir() || st.Mode().Perm() != 0700 {
		return nil
	}
	owner, ok := st.Sys().(*syscall.Stat_t)
	if !ok || int(owner.Uid) != os.Getuid() {
		return nil
	}
	raw, e := readPrivateWGProfileFile(filepath.Join(dir, "target"))
	if e != nil {
		return nil
	}
	hash := strings.TrimSpace(string(raw))
	bin, e := hex.DecodeString(hash)
	if e != nil || len(bin) != 20 {
		return nil
	}
	phase := "download"
	if flag.Lookup("resolve-magnet").Value.String() == "true" {
		phase = "magnet"
		if !strings.EqualFold(flag.Lookup("expected-btih").Value.String(), hash) {
			return nil
		}
	} else {
		torrentPath := flag.Lookup("torrent").Value.String()
		st, e := os.Stat(torrentPath)
		if e != nil || !st.Mode().IsRegular() || st.Size() > 20<<20 {
			return nil
		}
		mi, e := metainfo.LoadFromFile(torrentPath)
		if e != nil || !strings.EqualFold(mi.HashInfoBytes().HexString(), hash) {
			return nil
		}
	}
	f, e := os.CreateTemp(dir, phase+"-*.jsonl")
	if e != nil {
		return nil
	}
	return &overlayAudit{file: f, retired: flag.Lookup("resume").Value.String() == "true" || os.Getenv("HANTOOL_TORRENT_AUDIT_OBSERVE_ONLY") == "1"}
}
func (a *overlayAudit) write(m map[string]any) {
	m["epoch"] = a.generation
	m["unix_time"] = time.Now().Unix()
	json.NewEncoder(a.file).Encode(m)
}
func (a *overlayAudit) begin(addr []byte) {
	prev := a.previousExit
	a.generation++
	copy(a.previousExit[:], addr)
	a.write(map[string]any{"type": "circuit", "changed_exit": a.generation > 1 && a.previousExit != prev})
}
func (a *overlayAudit) record(line []byte, retire func() error) {
	var e struct {
		Type     string `json:"type"`
		State    string `json:"state"`
		Bytes    int64  `json:"bytes_completed"`
		Size     int64  `json:"total_bytes"`
		Rate     int64  `json:"download_rate"`
		Peers    int    `json:"peers_count"`
		Exit     int    `json:"exit_matches"`
		Source   int    `json:"source_matches"`
		Other    int    `json:"other"`
		Count    int    `json:"reporting_peers"`
		Distinct bool   `json:"public_source_distinct"`
		Pieces   int    `json:"pieces_complete"`
		Uploaded int64  `json:"uploaded_payload_bytes"`
		Queued   int    `json:"queued"`
	}
	if json.Unmarshal(line, &e) != nil {
		return
	}
	switch e.Type {
	case "peer_observations", "route_sample":
		a.write(map[string]any{"type": e.Type, "reporting_peers": e.Count, "exit_matches": e.Exit, "source_matches": e.Source, "other": e.Other, "public_source_distinct": e.Distinct, "pieces_complete": e.Pieces, "bytes_completed": e.Bytes})
		if e.Type == "route_sample" && !a.retired && a.generation == 1 && e.Exit > 0 && e.Source == 0 && e.Other == 0 && e.Distinct && e.Pieces > 0 && e.Bytes >= 8<<20 {
			if retire() == nil {
				a.retired = true
				a.write(map[string]any{"type": "requested_voluntary_retirement"})
			}
		}
	case "peer_reconnect":
		a.write(map[string]any{"type": e.Type, "queued": e.Queued})
	case "transfer_counters":
		a.write(map[string]any{"type": e.Type, "uploaded_payload_bytes": e.Uploaded})
	case "complete", "metadata_resolved":
		a.write(map[string]any{"type": e.Type, "size": e.Size, "bytes_completed": e.Bytes})
	case "progress", "info":
		if e.State == "verifying" || e.State == "paused" || e.State == "resumed" || time.Since(a.lastProgress) > 15*time.Second {
			a.lastProgress = time.Now()
			a.write(map[string]any{"type": e.Type, "state": e.State, "bytes_completed": e.Bytes, "size": e.Size, "bytes_per_second": e.Rate, "peers": e.Peers})
		}
	}
}
