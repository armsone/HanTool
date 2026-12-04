package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/netip"
	"sync"
	"time"

	"github.com/anacrolix/torrent"
	pp "github.com/anacrolix/torrent/peer_protocol"
)

// Passive observation of the natural overlayReconnect retries of one public overlay torrent.
// It never dials, requests, times or changes anything. Endpoints and peer IDs are compared in
// memory only; the emitted records carry counts, durations, byte totals and fixed enumerations.
//
// Lock order: callbacks run under the torrent client lock and take only o.mu. Nothing holding
// o.mu calls into the library or writes output.
const (
	retryWindow        = 30 * time.Second
	retryHandshakeWait = 60 * time.Second
	retryBucket        = time.Second
	retryWindowBuckets = int64(retryWindow / retryBucket)
	retryRingSlots     = 96              // holds the 60s comparison span plus the queued-only handshake wait
	retrySampleGap     = 2 * time.Second // a wider gap between ticks is a cadence mismatch
	retryMaxRecords    = 16              // per client session
	retryMaxIdentities = 64
	retryRecordType    = "retry_observation"
)

// retrySlot is one monotonic bucket [epoch+i*retryBucket, epoch+(i+1)*retryBucket).
type retrySlot struct {
	tag   int64 // i+1, so the zero value matches no bucket
	bytes int64 // torrent-wide useful (non-redundant) payload received in this bucket
	bad   bool  // touched by a tick gap wider than retrySampleGap
}

type retryConn struct {
	addr netip.AddrPort
	id   torrent.PeerID
}

type retryConnection struct {
	HandshakeMS int64  `json:"handshake_ms"` // queue to post-handshake PeerConnAdded
	Source      string `json:"source"`       // "unspecified_discovery" or "other_discovery"
	PeerID      string `json:"peer_id"`      // "same", "changed" or "previous_unknown"
	FirstBlock  string `json:"first_block"`
	FirstMS     *int64 `json:"first_block_ms"` // PeerConnAdded to the first useful block of this connection
	UsefulBytes int64  `json:"useful_bytes"`
	WatchedMS   int64  `json:"watched_ms"`
	YourIP      string `json:"yourip"`
	Country     string `json:"country,omitempty"` // only when yourip is the verified selected exit

	conn    *torrent.Peer
	at      time.Time
	endedAt time.Time
}

type retryRecord struct {
	ReferenceStatus string `json:"reference_status"`
	Type            string `json:"type"`
	Version         int    `json:"v"`
	Record          string `json:"record"`
	Path            string `json:"path"` // "idle_connected" or "empty_pool"
	Queued          int    `json:"queued"`
	Reopened        int    `json:"reopened"`
	Outcome         string `json:"outcome"` // "reopened" or "queued_only"
	End             string `json:"end"`
	Anchor          string `json:"anchor"` // "handshake" or "queued"
	Comparison      string `json:"comparison"`
	PreMS           *int64 `json:"pre_ms"`
	PostMS          *int64 `json:"post_ms"`
	PreBytes        *int64 `json:"pre_useful_bytes"`
	PostBytes       *int64 `json:"post_useful_bytes"`
	// Delay from the anchor to the comparison pivot (0..999). Optional: consumers that do not
	// persist it yet may ignore it.
	AnchorOffsetMS *int64             `json:"anchor_offset_ms,omitempty"`
	PayloadBefore  *int64             `json:"queued_payload_before"`
	PayloadAfter   *int64             `json:"queued_payload_after"`
	PayloadDelta   *int64             `json:"queued_payload_delta"`
	PayloadScope   string             `json:"queued_payload_scope"`
	ObservedMS     int64              `json:"observed_ms"`
	Connections    []*retryConnection `json:"connections"`
}

type retryEvent struct {
	rec      retryRecord
	queuedAt time.Time
	wanted   map[netip.AddrPort]bool

	anchorAt  time.Time
	pivot     int64 // first bucket boundary at or after anchorAt; pre is [pivot-30, pivot), post [pivot, pivot+30)
	preDone   bool
	preMS     *int64
	preBytes  int64
	preState  string // "", "pre_short" or "cadence_mismatch"
	postDone  bool
	postMS    *int64
	postBytes int64
	postState string
}

type retryObserver struct {
	route *overlayRoute
	emit  func([]byte)

	mu         sync.Mutex
	epoch      time.Time // monotonic origin of the buckets
	buckets    [retryRingSlots]retrySlot
	ticked     bool
	firstFull  int64 // first bucket boundary at or after the first tick
	lastTick   time.Time
	open       map[*torrent.Peer]retryConn
	identities map[netip.AddrPort]torrent.PeerID // last ID that supplied data from an endpoint
	event      *retryEvent
	done       []retryRecord
	retries    int
	dropped    int
	reopened   int
	closing    bool
	ended      bool
}

func newRetryObserver(route *overlayRoute) *retryObserver {
	return &retryObserver{
		route:      route,
		epoch:      time.Now(),
		emit:       func(b []byte) { fmt.Println(string(b)) },
		open:       make(map[*torrent.Peer]retryConn),
		identities: make(map[netip.AddrPort]torrent.PeerID),
	}
}

func retryEndpoint(s string) (netip.AddrPort, bool) {
	a, err := netip.ParseAddrPort(s)
	if err != nil {
		return a, false
	}
	return netip.AddrPortFrom(a.Addr().Unmap(), a.Port()), true
}

// install must run after overlayRoute.configure so an existing handshake callback is kept.
func (o *retryObserver) install(cfg *torrent.ClientConfig) {
	cb := &cfg.Callbacks
	cb.PeerConnAdded = append(cb.PeerConnAdded, func(c *torrent.PeerConn) {
		if addr, ok := retryEndpoint(c.RemoteAddr.String()); ok {
			o.connected(&c.Peer, retryConn{addr, c.PeerID}, string(c.Discovery), time.Now())
		}
	})
	cb.PeerClosed = append(cb.PeerClosed, func(p *torrent.Peer) { o.closed(p, time.Now()) })
	cb.ReceivedUsefulData = append(cb.ReceivedUsefulData, func(e torrent.ReceivedUsefulDataEvent) {
		o.useful(e.Peer, int64(len(e.Message.Piece)), time.Time{})
	})
	previous := cb.ReadExtendedHandshake
	cb.ReadExtendedHandshake = func(c *torrent.PeerConn, m *pp.ExtendedHandshakeMessage) {
		if previous != nil {
			previous(c, m)
		}
		if c != nil && m != nil {
			o.extended(&c.Peer, []byte(m.YourIp))
		}
	}
}

// classify reduces the peer's claim to a fixed enumeration; the claimed bytes go nowhere else.
func (o *retryObserver) referenceStatus() string {
	var empty [32]byte
	switch {
	case o.route == nil || o.route.exitDigest == empty:
		return "exit_unavailable"
	case o.route.sourceDigest == empty:
		return "local_hint_unavailable"
	case o.route.exitDigest == o.route.sourceDigest:
		return "coincident"
	default:
		return "distinct"
	}
}

func (o *retryObserver) classify(yourIP []byte) string {
	if len(yourIP) == 0 {
		return "missing"
	}
	ip, ok := netip.AddrFromSlice(yourIP)
	if !ok {
		return "other"
	}
	ip = ip.Unmap()
	if ip.IsUnspecified() {
		return "unspecified"
	}
	if o.route != nil {
		switch sha256.Sum256(append(o.route.key[:], []byte(ip.String())...)) {
		case o.route.exitDigest:
			return "selected_exit"
		case o.route.sourceDigest:
			return "local_route_hint"
		}
	}
	return "other"
}

func (o *retryObserver) connected(p *torrent.Peer, c retryConn, source string, now time.Time) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.closing {
		return
	}
	if _, repeated := o.open[p]; repeated {
		return
	}
	o.open[p] = c
	e := o.event
	if e == nil || !e.wanted[c.addr] {
		return
	}
	delete(e.wanted, c.addr) // Only the first new connection to a queued endpoint is attributed.
	entry := &retryConnection{
		HandshakeMS: now.Sub(e.queuedAt).Milliseconds(),
		Source:      "other_discovery",
		PeerID:      "previous_unknown",
		YourIP:      "not_received",
		conn:        p,
		at:          now,
	}
	if source == "" { // An empty discovery source also occurs outside retry; it cannot prove causation.
		entry.Source = "unspecified_discovery"
	}
	if id, known := o.identities[c.addr]; known {
		entry.PeerID = "changed"
		if id == c.id {
			entry.PeerID = "same"
		}
	}
	if len(e.rec.Connections) == 0 {
		o.anchorLocked(e, "handshake", now)
	}
	e.rec.Connections = append(e.rec.Connections, entry)
}

func (o *retryObserver) closed(p *torrent.Peer, now time.Time) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.closing {
		return // Our own shutdown closing connections is not an observation.
	}
	delete(o.open, p)
	if e := o.event; e != nil {
		for _, c := range e.rec.Connections {
			if c.conn == p && c.endedAt.IsZero() {
				c.endedAt = now
			}
		}
	}
}

func (o *retryObserver) useful(p *torrent.Peer, n int64, now time.Time) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.closing {
		return
	}
	// The live callback passes zero: reading the clock under the lock means no block can land
	// in a bucket that a tick has already summed.
	if now.IsZero() {
		now = time.Now()
	}
	if !now.Before(o.epoch) {
		o.slotLocked(o.bucketAt(now)).bytes += n
	}
	c, known := o.open[p]
	if !known {
		return
	}
	if _, ok := o.identities[c.addr]; !ok && len(o.identities) >= retryMaxIdentities {
		for k := range o.identities {
			delete(o.identities, k)
			break
		}
	}
	o.identities[c.addr] = c.id
	if e := o.event; e != nil && now.Sub(e.anchorAt) <= retryWindow {
		for _, entry := range e.rec.Connections {
			if entry.conn == p {
				entry.UsefulBytes += n
				if entry.FirstMS == nil {
					ms := now.Sub(entry.at).Milliseconds()
					entry.FirstMS = &ms
				}
			}
		}
	}
}

func (o *retryObserver) extended(p *torrent.Peer, yourIP []byte) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.closing || o.event == nil {
		return
	}
	for _, c := range o.event.rec.Connections {
		if c.conn == p && c.YourIP == "not_received" {
			c.YourIP = o.classify(yourIP)
			if c.YourIP == "selected_exit" && o.route != nil {
				c.Country = o.route.country
			}
		}
	}
}

func (o *retryObserver) bucketAt(t time.Time) int64 { return int64(t.Sub(o.epoch) / retryBucket) }

func (o *retryObserver) bucketStart(i int64) time.Time {
	return o.epoch.Add(time.Duration(i) * retryBucket)
}

// boundaryAt is the first bucket boundary at or after t.
func (o *retryObserver) boundaryAt(t time.Time) int64 {
	i := o.bucketAt(t)
	if o.bucketStart(i).Before(t) {
		i++
	}
	return i
}

func (o *retryObserver) slotLocked(i int64) *retrySlot {
	s := &o.buckets[i%retryRingSlots]
	if s.tag != i+1 {
		*s = retrySlot{tag: i + 1}
	}
	return s
}

// coverLocked proves the session live up to now: buckets between two timely ticks that saw no
// block are real zeros. After a wider gap the touched buckets are unusable.
func (o *retryObserver) coverLocked(now time.Time) {
	if now.Before(o.epoch) || (o.ticked && now.Before(o.lastTick)) {
		return
	}
	if !o.ticked {
		o.ticked, o.firstFull, o.lastTick = true, o.boundaryAt(now), now
	}
	bad := now.Sub(o.lastTick) > retrySampleGap
	end := o.bucketAt(now)
	for i := max(o.bucketAt(o.lastTick), end-retryRingSlots+1); i <= end; i++ {
		s := o.slotLocked(i)
		s.bad = s.bad || bad
	}
	o.lastTick = now
}

// windowLocked sums one whole window. It fails if any bucket is missing, overwritten or bad.
func (o *retryObserver) windowLocked(from int64) (int64, bool) {
	var sum int64
	for i := from; i < from+retryWindowBuckets; i++ {
		s := o.buckets[i%retryRingSlots]
		if s.tag != i+1 || s.bad {
			return 0, false
		}
		sum += s.bytes
	}
	return sum, true
}

// anchorLocked fixes the comparison pivot. Both windows are summed by later ticks.
func (o *retryObserver) anchorLocked(e *retryEvent, anchor string, now time.Time) {
	e.rec.Anchor = anchor
	e.anchorAt, e.pivot = now, o.boundaryAt(now)
	offset := o.bucketStart(e.pivot).Sub(now).Milliseconds()
	e.rec.AnchorOffsetMS = &offset
	e.preDone, e.preMS, e.preBytes, e.preState = false, nil, 0, ""
	e.postDone, e.postMS, e.postBytes, e.postState = false, nil, 0, ""
	switch {
	case !o.ticked:
		e.preDone, e.preState = true, "pre_short"
	case e.pivot-retryWindowBuckets < o.firstFull:
		ms := (time.Duration(max(0, e.pivot-o.firstFull)) * retryBucket).Milliseconds()
		e.preDone, e.preMS, e.preState = true, &ms, "pre_short"
	}
}

// arm is called with the endpoints about to be queued, before any of them can connect.
// It may run under the client lock, so it only records.
func (o *retryObserver) arm(path string, peers []torrent.PeerInfo, now time.Time) {
	if o == nil {
		return
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.closing {
		return
	}
	if o.event != nil {
		o.coverLocked(now)
		o.advanceLocked(now)
		o.resolveLocked(now, "superseded", nil)
	}
	if o.retries >= retryMaxRecords {
		o.dropped++
		return
	}
	e := &retryEvent{queuedAt: now, wanted: make(map[netip.AddrPort]bool)}
	e.rec = retryRecord{ReferenceStatus: o.referenceStatus(), Type: retryRecordType, Version: 1, Record: "retry", Path: path, PayloadScope: "torrent_session_queue_to_report"}
	for _, p := range peers {
		if p.Addr != nil {
			if addr, ok := retryEndpoint(p.Addr.String()); ok {
				e.wanted[addr] = true
			}
		}
	}
	o.anchorLocked(e, "queued", now)
	o.event = e
}

// armed reports what the library accepted, and the upload counter read right after the queue call.
func (o *retryObserver) armed(queued int, payload int64) {
	if o == nil {
		return
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.event == nil || o.event.rec.Queued != 0 {
		return
	}
	if queued <= 0 {
		o.event = nil
		return
	}
	o.retries++
	o.event.rec.Queued = queued
	o.event.rec.PayloadBefore = &payload
}

// advanceLocked sums each window once, as soon as coverLocked has passed its end.
func (o *retryObserver) advanceLocked(now time.Time) {
	e := o.event
	if e == nil {
		return
	}
	full := retryWindow.Milliseconds()
	if !e.preDone && !now.Before(o.bucketStart(e.pivot)) {
		e.preDone = true
		if sum, ok := o.windowLocked(e.pivot - retryWindowBuckets); ok {
			ms := full
			e.preMS, e.preBytes = &ms, sum
		} else {
			e.preState = "cadence_mismatch"
		}
	}
	if !e.postDone && !now.Before(o.bucketStart(e.pivot+retryWindowBuckets)) {
		e.postDone = true
		if sum, ok := o.windowLocked(e.pivot); ok {
			ms := full
			e.postMS, e.postBytes = &ms, sum
		} else {
			e.postState = "cadence_mismatch"
		}
	}
}

func (o *retryObserver) resolveLocked(now time.Time, end string, payload *int64) {
	e := o.event
	o.event = nil
	r := e.rec
	if r.Queued <= 0 {
		return
	}
	r.End, r.Reopened, r.Outcome = end, len(r.Connections), "queued_only"
	if r.Reopened > 0 {
		o.reopened++
		r.Outcome = "reopened"
	}
	r.ObservedMS = now.Sub(e.queuedAt).Milliseconds()
	r.PreMS, r.PostMS = e.preMS, e.postMS
	if !e.postDone {
		ms := max(0, now.Sub(o.bucketStart(e.pivot)).Milliseconds())
		r.PostMS, e.postState = &ms, "post_short"
	}
	switch {
	case e.preState == "cadence_mismatch" || e.postState == "cadence_mismatch":
		r.Comparison = "cadence_mismatch"
	case e.preState != "":
		r.Comparison = e.preState
	case e.postState != "":
		r.Comparison = e.postState
	default:
		r.Comparison = "available"
		pre, post := e.preBytes, e.postBytes
		r.PreBytes, r.PostBytes = &pre, &post
	}
	if payload != nil && r.PayloadBefore != nil {
		after, delta := *payload, *payload-*r.PayloadBefore
		r.PayloadAfter, r.PayloadDelta = &after, &delta
	}
	r.Connections = make([]*retryConnection, 0, len(e.rec.Connections))
	for _, c := range e.rec.Connections {
		entry := *c
		until := now
		if limit := e.anchorAt.Add(retryWindow); until.After(limit) {
			until = limit
		}
		closedFirst := !c.endedAt.IsZero() && !c.endedAt.After(until)
		if closedFirst {
			until = c.endedAt
		}
		entry.WatchedMS = max(0, until.Sub(c.at).Milliseconds())
		switch {
		case c.FirstMS != nil:
			entry.FirstBlock = "received"
		case closedFirst:
			entry.FirstBlock = "closed_before_block"
		case end != "window_complete" && now.Sub(e.anchorAt) < retryWindow:
			entry.FirstBlock = "session_ended_before_block"
			if end == "superseded" {
				entry.FirstBlock = "superseded_before_block"
			}
		default:
			entry.FirstBlock = "not_within_window"
		}
		r.Connections = append(r.Connections, &entry)
	}
	o.done = append(o.done, r)
}

// tick runs on the existing progress ticker. payload is nil unless a record can be resolved now.
func (o *retryObserver) tick(now time.Time, payload func() int64) {
	o.mu.Lock()
	o.coverLocked(now)
	o.advanceLocked(now)
	e := o.event
	due := e != nil && e.rec.Queued > 0 &&
		((len(e.rec.Connections) > 0 && e.postDone) ||
			(len(e.rec.Connections) == 0 && now.Sub(e.queuedAt) >= retryHandshakeWait))
	o.mu.Unlock()
	if due {
		sent := payload() // Takes the client lock, so o.mu is not held.
		o.mu.Lock()
		if o.event == e {
			o.resolveLocked(now, "window_complete", &sent)
		}
		o.mu.Unlock()
	}
	o.flush()
}

func (o *retryObserver) flush() {
	o.mu.Lock()
	records := o.done
	o.done = nil
	o.mu.Unlock()
	for _, r := range records {
		if data, err := json.Marshal(r); err == nil {
			o.emit(data)
		}
	}
}

// step is the whole per-ticker work: sample, run the unchanged retry decision, then read counters.
func (o *retryObserver) step(r *overlayReconnect, t *torrent.Torrent) int {
	if o == nil {
		return r.sample(time.Now(), t)
	}
	payload := func() int64 {
		stats := t.Stats()
		return stats.BytesWrittenData.Int64()
	}
	o.tick(time.Now(), payload)
	queued := r.sample(time.Now(), t)
	if queued > 0 {
		o.armed(queued, payload())
	} else {
		o.armed(0, 0)
	}
	return queued
}

// finish closes a pending observation while the client is still open.
func (o *retryObserver) finish(t *torrent.Torrent) {
	if o == nil {
		return
	}
	var sent *int64
	if t != nil {
		stats := t.Stats()
		v := stats.BytesWrittenData.Int64()
		sent = &v
	}
	o.finishAt(time.Now(), sent)
}

func (o *retryObserver) finishAt(now time.Time, payload *int64) {
	o.mu.Lock()
	if o.event != nil {
		o.coverLocked(now)
		o.advanceLocked(now)
		o.resolveLocked(now, "session_ended", payload)
	}
	o.closing = true
	o.mu.Unlock()
	o.flush()
}

// sessionEnd follows Client.Close with the existing authoritative upload tally. A session
// without a natural retry writes nothing; a process that dies writes nothing at all.
func (o *retryObserver) sessionEnd(final uploadTally) {
	if o == nil {
		return
	}
	o.mu.Lock()
	skip := o.ended || o.retries == 0
	o.ended = true
	summary := map[string]any{"type": retryRecordType, "v": 1, "record": "session_end",
		"retries": o.retries, "retries_unrecorded": o.dropped, "reopened_retries": o.reopened,
		"final": "unavailable", "final_queued_payload_bytes": nil}
	o.mu.Unlock()
	if skip {
		return
	}
	if final.Complete && final.Clients > 0 {
		summary["final"], summary["final_queued_payload_bytes"] = "measured", final.Bytes
	}
	if data, err := json.Marshal(summary); err == nil {
		o.emit(data)
	}
}
