package main

import (
	"net"
	"net/netip"
	"sort"
	"sync"
	"time"

	"github.com/anacrolix/torrent"
)

// This object belongs to one torrent client and one volunteer circuit. No addresses
// survive a circuit change, reach the logs, or enter another torrent's peer pool.
type overlayReconnect struct {
	recent     bool
	watch      *retryObserver // passive; nil for private or non-overlay torrents
	mu         sync.Mutex
	nextSample time.Time
	activeAt   time.Time
	queuedAt   time.Time
	lastUseful time.Time
	useful     map[netip.AddrPort]time.Time
}

// Installed only on a public torrent's exit-bound client. The callback runs after
// redundant blocks are discarded; a connected but idle supplier cannot refresh its place.
func (r *overlayReconnect) trackNewBlocks(cfg *torrent.ClientConfig) {
	r.recent = true
	cfg.Callbacks.ReceivedUsefulData = append(cfg.Callbacks.ReceivedUsefulData, func(e torrent.ReceivedUsefulDataEvent) {
		addr, err := netip.ParseAddrPort(e.Peer.RemoteAddr.String())
		if err != nil || !addr.Addr().Is4() || !addr.Addr().IsGlobalUnicast() || addr.Addr().IsPrivate() || addr.Port() == 0 {
			return
		}
		r.remember(addr, time.Now())
	})
}

func (r *overlayReconnect) remember(addr netip.AddrPort, at time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if at.After(r.lastUseful) {
		r.lastUseful = at
	}
	if r.useful == nil {
		r.useful = make(map[netip.AddrPort]time.Time)
	}
	if prev, ok := r.useful[addr]; ok {
		if at.After(prev) {
			r.useful[addr] = at
		}
		return
	}
	if len(r.useful) >= 12 {
		var oldest netip.AddrPort
		for k, ts := range r.useful {
			if !oldest.IsValid() || ts.Before(r.useful[oldest]) || (ts.Equal(r.useful[oldest]) && k.Compare(oldest) > 0) {
				oldest = k
			}
		}
		if at.Before(r.useful[oldest]) || (at.Equal(r.useful[oldest]) && addr.Compare(oldest) >= 0) {
			return
		}
		delete(r.useful, oldest)
	}
	r.useful[addr] = at
}

// Consume only eligible disconnected suppliers. A nil set is the existing empty-pool path.
func (r *overlayReconnect) takeRecent(now time.Time, connected map[string]bool, limit int) []torrent.PeerInfo {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lastUseful.IsZero() || now.Sub(r.lastUseful) < 90*time.Second {
		return nil
	}
	var candidates []netip.AddrPort
	for addr, at := range r.useful {
		if now.Sub(at) >= 15*time.Minute {
			delete(r.useful, addr)
			continue
		}
		if !connected[addr.String()] {
			candidates = append(candidates, addr)
		}
	}
	sort.Slice(candidates, func(i, j int) bool {
		a, b := candidates[i], candidates[j]
		if r.useful[a].Equal(r.useful[b]) {
			return a.Compare(b) < 0
		}
		return r.useful[a].After(r.useful[b])
	})
	var retry []torrent.PeerInfo
	for _, addr := range candidates[:min(limit, len(candidates))] {
		retry = append(retry, torrent.PeerInfo{Addr: net.UDPAddrFromAddrPort(addr)})
		delete(r.useful, addr)
	}
	return retry
}

func (r *overlayReconnect) sample(now time.Time, t *torrent.Torrent) int {
	if now.Before(r.nextSample) {
		return 0
	}
	r.nextSample = now.Add(10 * time.Second)
	// Forget expired addresses even while other peers stay connected.
	r.mu.Lock()
	for addr, seen := range r.useful {
		if now.Sub(seen) >= 15*time.Minute {
			delete(r.useful, addr)
		}
	}
	stalled := !r.lastUseful.IsZero() && now.Sub(r.lastUseful) >= 90*time.Second && len(r.useful) > 0
	r.mu.Unlock()
	peers := t.PeerConns()
	if len(peers) != 0 {
		r.activeAt = now
		if r.recent {
			if !stalled || now.Sub(r.queuedAt) < 3*time.Minute {
				return 0
			}
			// Ordinary unpatched development builds retain the established reconnect behaviour.
			gate, ok := any(t).(interface {
				RetryIdleSuppliers(func(map[string]bool, int) []torrent.PeerInfo) int
			})
			if !ok {
				return 0
			}
			return gate.RetryIdleSuppliers(func(connected map[string]bool, limit int) []torrent.PeerInfo {
				retry := r.takeRecent(now, connected, limit)
				if len(retry) > 0 {
					r.queuedAt = now
					// Still under the client lock: none of these can connect before this returns.
					r.watch.arm("idle_connected", retry, time.Now())
				}
				return retry
			})
		}
		for _, peer := range peers {
			stat := peer.Stats()
			if stat.BytesReadUsefulData.Int64() <= 0 {
				continue
			}
			addr, err := netip.ParseAddrPort(peer.RemoteAddr.String())
			if err != nil || !addr.Addr().Is4() || !addr.Addr().IsGlobalUnicast() || addr.Addr().IsPrivate() || addr.Port() == 0 {
				continue
			}
			if r.useful == nil {
				r.useful = make(map[netip.AddrPort]time.Time)
			}
			if _, known := r.useful[addr]; known || len(r.useful) < 12 {
				r.useful[addr] = now
			}
		}
		return 0
	}
	if (!r.recent && len(r.useful) == 0) || now.Sub(r.activeAt) < 90*time.Second || now.Sub(r.queuedAt) < 3*time.Minute {
		return 0
	}
	stats := t.Stats()
	if stats.HalfOpenPeers > 0 || stats.PendingPeers > 0 {
		return 0 // Let the library finish discovery/dialling already in progress.
	}
	var retry []torrent.PeerInfo
	if r.recent {
		retry = r.takeRecent(now, nil, 3)
	} else {
		for addr := range r.useful {
			retry = append(retry, torrent.PeerInfo{Addr: net.UDPAddrFromAddrPort(addr)})
			delete(r.useful, addr) // One retry unless a new connection supplies data again.
			if len(retry) == 3 {
				break
			}
		}
	}
	if len(retry) == 0 {
		return 0
	}
	r.queuedAt = now
	r.watch.arm("empty_pool", retry, time.Now())
	return t.AddPeers(retry) // Uses the existing sandboxed, uTP-only client and its blocklist.
}
