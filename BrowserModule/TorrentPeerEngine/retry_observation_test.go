package main

import (
	"crypto/sha256"
	"encoding/json"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
)

type retryFixture struct {
	o     *retryObserver
	lines []string
	base  time.Time
	sent  int64
}

func newRetryFixture() *retryFixture {
	route := &overlayRoute{country: "US"}
	route.exitDigest = sha256.Sum256(append(route.key[:], "198.51.100.1"...))
	route.sourceDigest = sha256.Sum256(append(route.key[:], "198.51.100.2"...))
	f := &retryFixture{o: newRetryObserver(route), base: time.Now()}
	f.o.epoch = f.base // buckets and injected times share one origin
	f.o.emit = func(b []byte) { f.lines = append(f.lines, string(b)) }
	return f
}

func (f *retryFixture) at(s float64) time.Time {
	return f.base.Add(time.Duration(s * float64(time.Second)))
}
func (f *retryFixture) ticks(from, to float64) {
	for s := from; s <= to+1e-9; s += 0.5 {
		f.o.tick(f.at(s), func() int64 { return f.sent })
	}
}
func (f *retryFixture) record(t *testing.T, i int) map[string]any {
	t.Helper()
	if len(f.lines) <= i {
		t.Fatalf("missing record %d: %v", i, f.lines)
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(f.lines[i]), &m); err != nil {
		t.Fatal(err)
	}
	return m
}

var retryAddr = netip.MustParseAddrPort("203.0.113.9:4000")

func retryPeers() []torrent.PeerInfo {
	return []torrent.PeerInfo{{Addr: net.UDPAddrFromAddrPort(retryAddr)}}
}
func expect(t *testing.T, m map[string]any, want map[string]any) {
	t.Helper()
	for k, v := range want {
		got, present := m[k]
		if !present || got != v {
			t.Errorf("%s = %v (present %v), want %v", k, got, present, v)
		}
	}
}

func TestRetryObservationWindowsAndAttribution(t *testing.T) {
	f := newRetryFixture()
	old, reopened, other := &torrent.Peer{}, &torrent.Peer{}, &torrent.Peer{}
	oldID, newID := torrent.PeerID{1}, torrent.PeerID{2}
	f.o.connected(old, retryConn{retryAddr, oldID}, "", f.at(0))
	f.o.useful(old, 100, f.at(0))
	f.o.closed(old, f.at(0))
	f.ticks(0, 40)
	f.o.connected(other, retryConn{netip.MustParseAddrPort("203.0.113.10:4000"), oldID}, "Hg", f.at(40))
	f.o.useful(other, 700, f.at(40))
	f.ticks(40.5, 50)
	f.o.arm("idle_connected", retryPeers(), f.at(50))
	f.o.armed(1, 5)
	f.ticks(50.5, 52)
	f.o.connected(reopened, retryConn{retryAddr, newID}, "", f.at(52))
	f.o.extended(reopened, net.IPv4(198, 51, 100, 1).To4())
	f.o.useful(reopened, 4000, f.at(53.25))
	f.sent = 5
	f.ticks(52.5, 83)
	m := f.record(t, 0)
	expect(t, m, map[string]any{"outcome": "reopened", "end": "window_complete", "anchor": "handshake", "comparison": "available",
		"queued": 1.0, "reopened": 1.0, "anchor_offset_ms": 0.0, "pre_ms": 30000.0, "post_ms": 30000.0, "pre_useful_bytes": 700.0, "post_useful_bytes": 4000.0,
		"queued_payload_before": 5.0, "queued_payload_after": 5.0, "queued_payload_delta": 0.0})
	expect(t, m["connections"].([]any)[0].(map[string]any), map[string]any{"handshake_ms": 2000.0, "source": "unspecified_discovery",
		"peer_id": "changed", "first_block": "received", "first_block_ms": 1250.0, "useful_bytes": 4000.0, "yourip": "selected_exit", "country": "US"})
	f.o.finishAt(f.at(90), nil)
	f.o.sessionEnd(uploadTally{Bytes: 5, Clients: 1, Complete: true})
	expect(t, f.record(t, 1), map[string]any{"record": "session_end", "final": "measured", "final_queued_payload_bytes": 5.0, "retries": 1.0, "reopened_retries": 1.0})
	for _, line := range f.lines {
		for _, secret := range []string{"203.0.113", "198.51.100", "4000\"", "addr", "peer_id\":\"\\"} {
			if strings.Contains(line, secret) {
				t.Fatalf("leaked %q: %s", secret, line)
			}
		}
	}
}

func TestRetryObservationMissingValues(t *testing.T) {
	// Queued only, with a full pre window.
	f := newRetryFixture()
	f.ticks(0, 31)
	f.o.arm("empty_pool", retryPeers(), f.at(31))
	f.o.armed(1, 0)
	f.ticks(31.5, 90.5)
	if len(f.lines) != 0 {
		t.Fatal("resolved before the handshake wait ended")
	}
	f.ticks(91, 91)
	expect(t, f.record(t, 0), map[string]any{"outcome": "queued_only", "anchor": "queued", "comparison": "available", "reopened": 0.0})

	// Circuit exits early: both horizons short, nothing is zero-filled, final unknown stays null.
	f = newRetryFixture()
	f.ticks(0, 5)
	f.o.arm("empty_pool", retryPeers(), f.at(5))
	f.o.armed(1, 0)
	p := &torrent.Peer{}
	f.o.connected(p, retryConn{retryAddr, torrent.PeerID{3}}, "X", f.at(6))
	f.ticks(6.5, 8)
	f.o.finishAt(f.at(8), nil)
	f.o.sessionEnd(uploadTally{Complete: false})
	m := f.record(t, 0)
	expect(t, m, map[string]any{"comparison": "pre_short", "end": "session_ended", "pre_useful_bytes": nil, "post_useful_bytes": nil,
		"pre_ms": 6000.0, "post_ms": 2000.0, "queued_payload_after": nil, "queued_payload_delta": nil})
	expect(t, m["connections"].([]any)[0].(map[string]any), map[string]any{"source": "other_discovery", "peer_id": "previous_unknown",
		"first_block": "session_ended_before_block", "first_block_ms": nil, "yourip": "not_received"})
	expect(t, f.record(t, 1), map[string]any{"final": "unavailable", "final_queued_payload_bytes": nil})

	// Post window short, and a connection that closes before any block.
	f = newRetryFixture()
	f.ticks(0, 31)
	f.o.arm("empty_pool", retryPeers(), f.at(31))
	f.o.armed(1, 0)
	f.o.connected(p, retryConn{retryAddr, torrent.PeerID{3}}, "", f.at(31))
	f.o.closed(p, f.at(32))
	f.o.finishAt(f.at(35), nil)
	m = f.record(t, 0)
	expect(t, m, map[string]any{"comparison": "post_short"})
	expect(t, m["connections"].([]any)[0].(map[string]any), map[string]any{"first_block": "closed_before_block", "watched_ms": 1000.0})

	// A stalled ticker is a cadence mismatch, before or after the anchor.
	for _, stallBefore := range []bool{true, false} {
		f = newRetryFixture()
		if stallBefore {
			f.ticks(0, 10)
			f.ticks(15, 31)
		} else {
			f.ticks(0, 31)
		}
		f.o.arm("empty_pool", retryPeers(), f.at(31))
		f.o.armed(1, 0)
		if stallBefore {
			f.ticks(31.5, 91)
		} else {
			f.ticks(40, 91)
		}
		expect(t, f.record(t, 0), map[string]any{"comparison": "cadence_mismatch", "pre_useful_bytes": nil, "post_useful_bytes": nil})
	}

	// Nothing queued, or no retry at all: no output. A nil observer (private torrent) is inert.
	f = newRetryFixture()
	f.o.arm("empty_pool", retryPeers(), f.at(0))
	f.o.armed(0, 0)
	f.o.finishAt(f.at(1), nil)
	f.o.sessionEnd(uploadTally{Complete: true, Clients: 1})
	if len(f.lines) != 0 {
		t.Fatal(f.lines)
	}
	var none *retryObserver
	none.arm("empty_pool", retryPeers(), f.at(0))
	none.armed(1, 0)
	none.finish(nil)
	none.sessionEnd(uploadTally{})
}

// irregular ticks with uneven, in-cadence steps up to and including to.
func (f *retryFixture) irregular(from *time.Duration, to time.Duration) {
	steps := []time.Duration{300 * time.Millisecond, 1900 * time.Millisecond, 700 * time.Millisecond}
	for i := 0; *from < to; i++ {
		*from = min(to, *from+steps[i%len(steps)])
		f.o.tick(f.base.Add(*from), func() int64 { return f.sent })
	}
}

func TestRetryObservationExactBucketWindows(t *testing.T) {
	// Handshake at 40.4s: pivot 41s, pre [11s,41s), post [41s,71s).
	for _, blocks := range []bool{true, false} {
		f := newRetryFixture()
		p := &torrent.Peer{}
		var clock time.Duration
		f.o.tick(f.base, func() int64 { return 0 })
		block := func(at time.Duration, n int64) {
			f.irregular(&clock, at-time.Nanosecond)
			if blocks {
				f.o.useful(p, n, f.base.Add(at))
			}
		}
		block(11*time.Second-time.Nanosecond, 1)
		block(11*time.Second, 10)
		f.irregular(&clock, 40*time.Second)
		f.o.arm("empty_pool", retryPeers(), f.base.Add(clock))
		f.o.armed(1, 0)
		f.o.connected(p, retryConn{retryAddr, torrent.PeerID{4}}, "", f.at(40.4))
		block(41*time.Second-time.Nanosecond, 100)
		block(41*time.Second, 1000)
		block(71*time.Second-time.Nanosecond, 10000)
		block(71*time.Second, 100000)
		f.irregular(&clock, 73*time.Second)
		pre, post := 0.0, 0.0
		if blocks {
			pre, post = 110, 11000
		}
		expect(t, f.record(t, 0), map[string]any{"comparison": "available", "anchor_offset_ms": 600.0,
			"pre_ms": 30000.0, "post_ms": 30000.0, "pre_useful_bytes": pre, "post_useful_bytes": post})
	}
}

func TestRetryObservationOverwrittenBucketsUnavailable(t *testing.T) {
	f := newRetryFixture()
	f.ticks(0, 31)
	f.o.arm("empty_pool", retryPeers(), f.at(31))
	f.o.armed(1, 0)
	f.ticks(200, 200)
	expect(t, f.record(t, 0), map[string]any{"comparison": "cadence_mismatch", "pre_ms": nil, "post_ms": nil,
		"pre_useful_bytes": nil, "post_useful_bytes": nil})
}

func TestRetryObservationYourIPClasses(t *testing.T) {
	o := newRetryFixture().o
	for want, raw := range map[string][]byte{
		"missing": nil, "selected_exit": net.IPv4(198, 51, 100, 1).To16(), "local_route_hint": net.IPv4(198, 51, 100, 2).To4(),
		"unspecified": net.IPv4zero.To4(), "other": net.IPv4(192, 0, 2, 7).To4(),
	} {
		if got := o.classify(raw); got != want {
			t.Errorf("classify = %s, want %s", got, want)
		}
	}
	if got := o.classify([]byte{1, 2, 3}); got != "other" {
		t.Errorf("malformed = %s", got)
	}
}

func TestRetryReferenceAvailability(t *testing.T) {
	o := newRetryFixture().o
	if o.referenceStatus() != "distinct" {
		t.Fatal("distinct references")
	}
	o.route.sourceDigest = o.route.exitDigest
	if o.referenceStatus() != "coincident" {
		t.Fatal("coincident references")
	}
	o.route.sourceDigest = [32]byte{}
	if o.referenceStatus() != "local_hint_unavailable" {
		t.Fatal("missing hint")
	}
	o.route.exitDigest = [32]byte{}
	if o.referenceStatus() != "exit_unavailable" {
		t.Fatal("missing exit")
	}
}
