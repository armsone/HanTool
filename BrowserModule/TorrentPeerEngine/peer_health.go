package main

import (
	"sort"
	"sync"
	"time"

	"github.com/anacrolix/torrent"
	pp "github.com/anacrolix/torrent/peer_protocol"
)

const peerClosedLimit = 10

// The keys live only for the lifetime of an open protocol connection.
// We retain no peer address, identifier, message contents, or block numbers.
type peerHealth struct {
	mu    sync.Mutex
	peers map[*torrent.Peer]*peerActivity
	// nextID numbers connections within this helper process only.
	nextID uint64
	// closed holds value-only rows of the most recently closed connections.
	closed []peerRow
}

type peerActivity struct {
	id              uint64
	received        int64
	rate            int64
	sampledBytes    int64
	sampledAt       time.Time
	hasAnnouncement bool
	hasInventory    bool
	lastHolding     *peerHolding

	choking    bool
	requests   int
	lastUseful time.Time
}

// Inventory is a peer claim. A standalone HAVE only establishes a lower bound.
type peerHolding struct {
	Pieces  uint64 `json:"pieces"`
	Total   int    `json:"total"`
	Minimum bool   `json:"minimum,omitempty"`
}

type peerRow struct {
	Holding  *peerHolding `json:"holding,omitempty"`
	ID       uint64       `json:"id"`
	Received int64        `json:"received"`
	Rate     int64        `json:"rate"`
	State    string       `json:"state"` // "sending", "idle", "choked" or "closed"
}

type peerHealthSummary struct {
	Found     int `json:"found"`
	Receiving int `json:"receiving"`
	Connected int `json:"connected"`
	Choking   int `json:"choking"`
	Requests  int `json:"requests"`
	Useful    int `json:"useful"`
	// Open and recently closed connections by Rate desc, Received desc, ID asc.
	Rows []peerRow `json:"rows"`
}

func (h *peerHealth) configure(cb *torrent.Callbacks) {
	h.mu.Lock()
	h.peers = make(map[*torrent.Peer]*peerActivity)
	h.closed = nil
	h.mu.Unlock()
	cb.PeerConnAdded = append(cb.PeerConnAdded, func(c *torrent.PeerConn) {
		h.mu.Lock()
		// A repeated callback must not renumber the connection or reset its counters.
		if h.peers[&c.Peer] == nil {
			h.nextID++
			h.peers[&c.Peer] = &peerActivity{id: h.nextID, choking: true, sampledAt: time.Now()}
		}
		h.mu.Unlock()
	})
	cb.PeerClosed = append(cb.PeerClosed, func(p *torrent.Peer) {
		h.mu.Lock()
		defer h.mu.Unlock()
		// Duplicate closes, and closes of connections never added, leave no row.
		a := h.peers[p]
		if a == nil {
			return
		}
		delete(h.peers, p)
		h.closed = append(h.closed, peerRow{ID: a.id, Received: a.received, State: "closed", Holding: a.lastHolding})
		if n := len(h.closed) - peerClosedLimit; n > 0 {
			h.closed = append(h.closed[:0], h.closed[n:]...)
		}
	})
	previous := cb.ReadMessage
	cb.ReadMessage = func(c *torrent.PeerConn, m *pp.Message) {
		if previous != nil {
			previous(c, m)
		}
		if m.Keepalive {
			return
		}
		switch m.Type {
		case pp.Choke, pp.Unchoke, pp.Have, pp.Bitfield, pp.HaveAll, pp.HaveNone:
		default:
			return
		}
		h.mu.Lock()
		if p := h.peers[&c.Peer]; p != nil {
			switch m.Type {
			case pp.Choke, pp.Unchoke:
				p.choking = m.Type == pp.Choke
			case pp.Have:
				p.hasAnnouncement = true
			case pp.Bitfield, pp.HaveAll, pp.HaveNone:
				p.hasAnnouncement, p.hasInventory = true, true
			}
		}
		h.mu.Unlock()
	}
	cb.SentRequest = append(cb.SentRequest, func(e torrent.PeerRequestEvent) {
		h.mu.Lock()
		if p := h.peers[e.Peer]; p != nil {
			p.requests++
		}
		h.mu.Unlock()
	})
	cb.DeletedRequest = append(cb.DeletedRequest, func(e torrent.PeerRequestEvent) {
		h.mu.Lock()
		if p := h.peers[e.Peer]; p != nil && p.requests > 0 {
			p.requests--
		}
		h.mu.Unlock()
	})
	cb.ReceivedUsefulData = append(cb.ReceivedUsefulData, func(e torrent.ReceivedUsefulDataEvent) {
		h.mu.Lock()
		if p := h.peers[e.Peer]; p != nil {
			// The library has discarded duplicate blocks; full-piece hash verification runs later.
			p.received += int64(len(e.Message.Piece))
			p.lastUseful = time.Now()
		}
		h.mu.Unlock()
	})
}

func (h *peerHealth) snapshot(now time.Time) peerHealthSummary {
	h.mu.Lock()
	defer h.mu.Unlock()
	s := peerHealthSummary{Connected: len(h.peers)}
	s.Rows = make([]peerRow, 0, len(h.peers)+len(h.closed))
	for _, p := range h.peers {
		if elapsed := now.Sub(p.sampledAt); elapsed > 0 {
			p.rate = int64(float64(p.received-p.sampledBytes) / elapsed.Seconds())
			p.sampledBytes = p.received
			p.sampledAt = now
		}
		row := peerRow{ID: p.id, Received: p.received, Rate: p.rate, State: "idle", Holding: p.lastHolding}
		if p.rate > 0 {
			row.State = "sending"
			s.Receiving++
		} else if p.choking {
			row.State = "choked"
		}
		s.Rows = append(s.Rows, row)
		if p.choking {
			s.Choking++
		}
		if !p.lastUseful.IsZero() && now.Sub(p.lastUseful) <= 30*time.Second {
			s.Useful++
		}
		s.Requests += p.requests
	}
	s.Rows = append(s.Rows, h.closed...)
	sort.Slice(s.Rows, func(i, j int) bool {
		a, b := s.Rows[i], s.Rows[j]
		if a.Rate != b.Rate {
			return a.Rate > b.Rate
		}
		if a.Received != b.Received {
			return a.Received > b.Received
		}
		return a.ID < b.ID
	})
	return s
}

// The library acquires its client mutex in PeerPieces and Stats. Never hold the
// observer mutex across those calls, since protocol callbacks run under that client lock.
func (h *peerHealth) snapshotFor(t *torrent.Torrent, now time.Time) peerHealthSummary {
	total := t.NumPieces()
	for _, c := range t.PeerConns() {
		h.mu.Lock()
		p := h.peers[&c.Peer]
		announced := p != nil && p.hasAnnouncement
		full := announced && p.hasInventory
		h.mu.Unlock()
		if !announced || total <= 0 {
			continue
		}
		bits := c.PeerPieces()
		count := bits.Rank(uint32(total - 1))
		holding := &peerHolding{Pieces: count, Total: total, Minimum: !full && count < uint64(total)}
		h.mu.Lock()
		if h.peers[&c.Peer] == p {
			p.lastHolding = holding
		}
		h.mu.Unlock()
	}
	s := h.snapshot(now)
	// TotalPeers deduplicates active, half-open and queued endpoints under the client lock.
	s.Found = t.Stats().TotalPeers
	return s
}
