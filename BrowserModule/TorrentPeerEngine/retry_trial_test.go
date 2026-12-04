package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/time/rate"
)

// Offline: three clients exchange datagrams through unix-socket relays only. Takes about 130 s
// because the retry is the unmodified natural one (90 s without useful data) plus a 30 s window.
func TestOfflineRetryObservation(t *testing.T) {
	out := os.Getenv("RETRY_TRIAL_LINES")
	if out == "" {
		t.Skip("set RETRY_TRIAL_LINES to run the offline trial")
	}
	root, e := os.MkdirTemp("/tmp", "ht-obs-")
	if e != nil {
		t.Fatal(e)
	}
	defer os.RemoveAll(root)
	var rs [3]*overlayRoute
	var rel [3]*net.UnixConn
	ips := [3]net.IP{net.IPv4(198, 51, 100, 41).To4(), net.IPv4(198, 51, 100, 42).To4(), net.IPv4(198, 51, 100, 43).To4()}
	for i := range rs {
		dir := filepath.Join(root, fmt.Sprint(i))
		os.Mkdir(dir, 0700)
		rs[i] = &overlayRoute{dir: dir, socketPrefix: "p", seen: map[string]bool{}}
		rand.Read(rs[i].key[:])
		rel[i], e = net.ListenUnixgram("unixgram", &net.UnixAddr{Name: filepath.Join(dir, "relay"), Net: "unixgram"})
		if e != nil {
			t.Fatal(e)
		}
		defer rel[i].Close()
	}
	rs[0].exitDigest = sha256.Sum256(append(rs[0].key[:], ips[0].String()...))
	rs[0].country = "US" // synthetic stand-in for the supervisor's READY field
	for i := range rs {
		go func(src int) {
			buf := make([]byte, 65535)
			for {
				n, _, e := rel[src].ReadFromUnix(buf)
				if e != nil {
					return
				}
				if n <= 38 || !bytes.Equal(buf[:32], rs[src].key[:]) || binary.BigEndian.Uint16(buf[36:38]) != 49000 {
					continue
				}
				for dst, ip := range ips {
					if bytes.Equal(buf[32:36], ip) {
						copy(buf[:32], rs[dst].key[:])
						copy(buf[32:36], ips[src])
						rel[dst].WriteToUnix(buf[:n], &net.UnixAddr{Name: filepath.Join(rs[dst].dir, "sp-1"), Net: "unixgram"})
					}
				}
			}
		}(i)
	}
	payload := make([]byte, 3<<20)
	for j := range payload {
		payload[j] = byte(j*71 + j/691)
	}
	name := "sample.bin"
	seedFile := filepath.Join(rs[1].dir, name)
	os.WriteFile(seedFile, payload, 0600)
	other := append([]byte(nil), payload...)
	for k := 3 * 32768; k < len(other); k += 32768 {
		other[k] ^= 1
	}
	os.WriteFile(filepath.Join(rs[2].dir, name), other, 0600)
	info := metainfo.Info{PieceLength: 32768}
	if e = info.BuildFromFilePath(seedFile); e != nil {
		t.Fatal(e)
	}
	raw, _ := bencode.Marshal(info)
	mi := metainfo.MetaInfo{InfoBytes: raw}

	var r overlayReconnect
	watch := newRetryObserver(rs[0])
	r.watch = watch
	var lines []string
	watch.emit = func(b []byte) { lines = append(lines, string(b)); t.Log(string(b)) }

	var cs [3]*torrent.Client
	var ts [3]*torrent.Torrent
	for i := range cs {
		c := torrent.NewDefaultClientConfig()
		rs[i].configure(c)
		c.DataDir = rs[i].dir
		c.DefaultStorage = storage.NewFileWithCompletion(rs[i].dir, storage.NewMapPieceCompletion())
		c.NoDHT, c.DisableTrackers, c.DisablePEX, c.NoDefaultPortForwarding, c.DisableUTP = true, true, true, true, false
		c.NoUpload, c.Seed, c.AcceptPeerConnections = i == 0, i != 0, i != 0
		if i == 1 {
			c.UploadRateLimiter = rate.NewLimiter(32<<10, 64<<10) // keeps data flowing past the post window
		}
		if i == 0 {
			r.trackNewBlocks(c)
			watch.install(c)
		}
		cs[i], e = torrent.NewClient(c)
		if e != nil {
			t.Fatal(e)
		}
		defer cs[i].Close()
		ts[i], e = cs[i].AddTorrent(&mi)
		if e != nil {
			t.Fatal(e)
		}
	}
	tr := ts[0]
	// The same per-ticker call and 400 ms cadence as run().
	ticker := time.NewTicker(400 * time.Millisecond)
	defer ticker.Stop()
	queued := 0
	wait := func(what string, limit time.Duration, ok func() bool) {
		end := time.Now().Add(limit)
		for !ok() {
			if time.Now().After(end) {
				t.Fatal(what)
			}
			<-ticker.C
			queued += watch.step(&r, tr)
		}
	}
	if err := ts[2].VerifyData(); err != nil {
		t.Fatal(err)
	}
	wait("seed verified", 30*time.Second, func() bool { return ts[1].BytesCompleted() == int64(len(payload)) })
	tr.DownloadPieces(0, 3)
	tr.AddPeers([]torrent.PeerInfo{{Addr: &net.UDPAddr{IP: ips[1], Port: 49000}}})
	wait("first pieces", 60*time.Second, func() bool { return tr.Stats().PiecesComplete >= 3 })
	ts[1].DisallowDataUpload()
	tr.DownloadAll()
	tr.AddPeers([]torrent.PeerInfo{{Addr: &net.UDPAddr{IP: ips[2], Port: 49000}}})
	wait("both connected", 30*time.Second, func() bool { return len(tr.PeerConns()) == 2 })
	for _, p := range ts[1].PeerConns() {
		p.Close()
	}
	wait("idle remains", 30*time.Second, func() bool { return len(tr.PeerConns()) == 1 })
	ts[1].AllowDataUpload()
	wait("natural retry observation", 170*time.Second, func() bool { return len(lines) > 0 })

	watch.finish(tr)
	processUpload.open()
	processUpload.closeClient(cs[0])
	watch.sessionEnd(processUpload.tally())

	if queued != 1 || len(lines) != 2 {
		t.Fatalf("queued=%d records=%d", queued, len(lines))
	}
	var got retryRecord
	if err := json.Unmarshal([]byte(lines[0]), &got); err != nil {
		t.Fatal(err)
	}
	if got.Outcome != "reopened" || got.End != "window_complete" || got.Comparison != "available" || got.Path != "idle_connected" || len(got.Connections) != 1 {
		t.Fatal(lines[0])
	}
	c := got.Connections[0]
	if c.Source != "unspecified_discovery" || c.PeerID != "same" || c.FirstBlock != "received" || c.YourIP != "selected_exit" || c.Country != "US" {
		t.Fatal(lines[0])
	}
	if *got.PostBytes <= *got.PreBytes || *got.PayloadDelta != 0 {
		t.Fatal(lines[0])
	}
	if err := os.WriteFile(out, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
}
