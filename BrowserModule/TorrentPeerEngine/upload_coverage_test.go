package main

import (
	"bytes"
	"math/rand"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
)

func uploadTestClient(t *testing.T, dir string, seed bool) *torrent.Client {
	c := torrent.NewDefaultClientConfig()
	c.DataDir = dir
	c.ListenHost = func(string) string { return "127.0.0.1" }
	c.ListenPort = 0
	c.NoDHT, c.DisableTrackers, c.DisablePEX, c.DisableUTP, c.DisableIPv6 = true, true, true, true, true
	c.DisableWebtorrent, c.DisableWebseeds, c.NoDefaultPortForwarding = true, true, true
	c.LocalServiceDiscovery = nil
	c.Seed = seed
	client, err := torrent.NewClient(c)
	if err != nil {
		t.Fatal(err)
	}
	return client
}

// The shipped settings forbid upload, so a nonzero value needs an uploading loopback pair.
func TestUploadLedgerReadsQueuedPieceBytesAfterClose(t *testing.T) {
	seedDir, wantDir := t.TempDir(), t.TempDir()
	payload := make([]byte, 1<<20)
	rand.New(rand.NewSource(1)).Read(payload)
	path := filepath.Join(seedDir, "synthetic.bin")
	if err := os.WriteFile(path, payload, 0600); err != nil {
		t.Fatal(err)
	}
	info := metainfo.Info{PieceLength: 64 << 10}
	if err := info.BuildFromFilePath(path); err != nil {
		t.Fatal(err)
	}
	mi := &metainfo.MetaInfo{InfoBytes: bencode.MustMarshal(info)}

	seeder, wanter := uploadTestClient(t, seedDir, true), uploadTestClient(t, wantDir, false)
	var ledger uploadLedger
	ledger.open()
	ledger.open()
	st, err := seeder.AddTorrent(mi)
	if err != nil {
		t.Fatal(err)
	}
	if err = st.VerifyDataContext(t.Context()); err != nil {
		t.Fatal(err)
	}
	wt, err := wanter.AddTorrent(mi)
	if err != nil {
		t.Fatal(err)
	}
	wt.DownloadAll()
	wt.AddClientPeer(seeder)
	select {
	case <-wt.Complete().On():
	case <-time.After(30 * time.Second):
		t.Fatal("loopback transfer did not finish")
	}
	got, err := os.ReadFile(filepath.Join(wantDir, "synthetic.bin"))
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatal("payload mismatch", err)
	}

	ledger.closeClient(seeder)
	if tally := ledger.tally(); tally.Complete || tally.Clients != 1 {
		t.Fatalf("one of two clients still open must be incomplete: %+v", tally)
	}
	ledger.closeClient(wanter) // received everything, queued nothing
	tally := ledger.tally()
	t.Logf("payload=%d tally=%+v", len(payload), tally)
	if !tally.Complete || tally.Clients != 2 || tally.Bytes < int64(len(payload)) {
		t.Fatalf("unexpected tally: %+v", tally)
	}
}

func TestUploadLedgerSumsChildrenAndKeepsMissingUnknown(t *testing.T) {
	var sum uploadLedger
	if got := sum.tally(); !got.Complete || got.Bytes != 0 || got.Clients != 0 {
		t.Fatalf("no child ever started: %+v", got)
	}
	for _, child := range []*uploadTally{{Bytes: 7, Clients: 1, Complete: true}, {Bytes: 0, Clients: 2, Complete: true}} {
		sum.open()
		sum.childDone(child)
	}
	if got := sum.tally(); !got.Complete || got.Bytes != 7 || got.Clients != 3 {
		t.Fatalf("rotation and magnet clients: %+v", got)
	}
	sum.open() // started, still running
	if sum.tally().Complete {
		t.Fatal("a running child cannot be complete")
	}
	sum.childDone(nil) // killed before its report
	if got := sum.tally(); got.Complete || got.Bytes != 7 {
		t.Fatalf("lost report must keep the confirmed sum and be incomplete: %+v", got)
	}
}

func TestUploadTallyAbsentFieldIsNotZero(t *testing.T) {
	for _, line := range []string{`{"type":"upload_tally"}`, `{"type":"upload_tally","bytes":0,"clients":1}`, `{"type":"upload_tally","clients":1,"complete":true}`, `{`} {
		if parseUploadTally([]byte(line)) != nil {
			t.Fatalf("accepted %s", line)
		}
	}
	if got := parseUploadTally([]byte(`{"type":"upload_tally","bytes":0,"clients":1,"complete":true}`)); got == nil || !got.Complete {
		t.Fatal("valid report rejected")
	}
}
