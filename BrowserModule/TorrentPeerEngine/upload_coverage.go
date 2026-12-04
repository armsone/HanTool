package main

import (
	"encoding/json"
	"fmt"
	"os"
	"sync"

	"github.com/anacrolix/torrent"
)

// The app sets this only after it has durably marked the attempt as open. Without it nothing is
// reported, so an older app sees exactly the previous output.
const uploadCoverageEnv = "HANTOOL_UPLOAD_COVERAGE"

// uploadTally is the only upload record that leaves the engine: piece payload bytes queued to peers
// (ConnStats.BytesWrittenData), read after Client.Close returned. It carries no peer or torrent identity.
type uploadTally struct {
	Type     string `json:"type"`
	Bytes    int64  `json:"bytes"`
	Clients  int    `json:"clients"`
	Complete bool   `json:"complete"`
}

const uploadTallyType = "upload_tally"

// uploadLedger counts the clients of one helper process. In the overlay supervisor the same
// counters sum the child processes instead.
type uploadLedger struct {
	mu                      sync.Mutex
	bytes                   int64
	clients, opened, closed int
	incomplete, reported    bool
}

var processUpload, overlayUpload uploadLedger

func (l *uploadLedger) open() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.opened++
}

// closeClient is the only way an engine client is closed: its counter is final once Close returned.
func (l *uploadLedger) closeClient(c *torrent.Client) {
	c.Close()
	stats := c.Stats()
	l.mu.Lock()
	defer l.mu.Unlock()
	l.bytes += stats.BytesWrittenData.Int64()
	l.clients++
	l.closed++
}

// childDone adds one started child. A child that ended without a usable report leaves the sum incomplete.
func (l *uploadLedger) childDone(t *uploadTally) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.closed++
	if t == nil || t.Bytes < 0 || t.Clients < 0 {
		l.incomplete = true
		return
	}
	l.bytes += t.Bytes
	l.clients += t.Clients
	if !t.Complete {
		l.incomplete = true
	}
}

func (l *uploadLedger) tally() uploadTally {
	l.mu.Lock()
	defer l.mu.Unlock()
	return uploadTally{Type: uploadTallyType, Bytes: l.bytes, Clients: l.clients, Complete: !l.incomplete && l.opened == l.closed}
}

// report writes the final sum once. Call it only when no further client or child can be created.
func (l *uploadLedger) report() {
	if os.Getenv(uploadCoverageEnv) != "1" {
		return
	}
	t := l.tally()
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.reported {
		return
	}
	l.reported = true
	if data, err := json.Marshal(t); err == nil {
		fmt.Println(string(data))
	}
}

// parseUploadTally accepts only a complete report; an absent field is never read as zero.
func parseUploadTally(line []byte) *uploadTally {
	var raw struct {
		Bytes    *int64 `json:"bytes"`
		Clients  *int   `json:"clients"`
		Complete *bool  `json:"complete"`
	}
	if json.Unmarshal(line, &raw) != nil || raw.Bytes == nil || raw.Clients == nil || raw.Complete == nil {
		return nil
	}
	return &uploadTally{Type: uploadTallyType, Bytes: *raw.Bytes, Clients: *raw.Clients, Complete: *raw.Complete}
}
