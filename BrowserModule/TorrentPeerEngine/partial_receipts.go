package main

import (
	"crypto/sha256"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"sort"

	"golang.org/x/sys/unix"
	"strings"
	"time"
)

const partialAttr = "com.hanstree.HanTool.partial-blocks.v1"
const maxPartialAttr = 64 << 10

type partialBlock = struct {
	Piece, Begin, Length int
	Digest               [32]byte
}
type partialEngine interface {
	SnapshotPartialReceipts() []partialBlock
	RestorePartialReceipts([]partialBlock) int
}

func savedBlocks(e partialEngine, ready bool) []partialBlock {
	if !ready || e == nil {
		return nil
	}
	return e.SnapshotPartialReceipts()
}

type partialInode struct {
	D int32
	I uint64
}
type partialRecord struct {
	Block partialBlock
	Files []partialInode
}
type partialNote struct {
	V          int
	Task, Hash string
	Stage      partialInode
	Records    []partialRecord
}

func supportsPartial(s *ValidatedTorrentInfo) bool {
	if !s.HasV1 || s.HasV2 {
		return false
	}
	for _, f := range s.Info.Files {
		for _, c := range f.Attr {
			if c == 'p' {
				return false
			}
		}
	}
	return true
}
func blockFiles(fd int, s *ValidatedTorrentInfo, b partialBlock, dst []byte) []partialInode {
	if b.Piece < 0 || b.Piece >= s.Info.NumPieces() || b.Begin < 0 || b.Begin%16384 != 0 || b.Length <= 0 || b.Length > 16384 || int64(b.Begin) >= s.Info.PieceLength {
		return nil
	}
	start := int64(b.Piece)*s.Info.PieceLength + int64(b.Begin)
	if start < 0 || start >= s.TotalLength || int64(b.Length) > s.TotalLength-start {
		return nil
	}
	end := start + int64(b.Length)
	idx := sort.Search(len(s.Files), func(i int) bool { f := s.Files[i]; return f.TorrentOffset+f.Length > start })
	var ids []partialInode
	for ; idx < len(s.Files) && start < end; idx++ {
		f := s.Files[idx]
		if f.Length == 0 {
			continue
		}
		if len(ids) >= 4 || f.TorrentOffset > start {
			return nil
		}
		rel := filepath.Join(append([]string{s.Info.BestName()}, f.PathParts...)...)
		if !filepath.IsLocal(rel) {
			return nil
		}
		st, ok := statStorageFile(fd, rel)
		till := min(end, f.TorrentOffset+f.Length)
		if !ok || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || int(st.Uid) != os.Getuid() || st.Size < till-f.TorrentOffset {
			return nil
		}
		if dst != nil {
			n := int(till - start)
			if len(dst) < n {
				return nil
			}
			if !readReceiptSegment(fd, rel, st, dst[:n], start-f.TorrentOffset) {
				return nil
			}
			dst = dst[n:]
		}
		ids = append(ids, partialInode{st.Dev, st.Ino})
		start = till
	}
	if start != end {
		return nil
	}
	return ids
}

// Read a segment by descriptor after the client has fully closed. Follow no symlinks.
func readReceiptSegment(root int, rel string, want unix.Stat_t, b []byte, offset int64) bool {
	parts := strings.Split(rel, string(filepath.Separator))
	fd := root
	defer func() {
		if fd != root {
			unix.Close(fd)
		}
	}()
	for _, part := range parts[:len(parts)-1] {
		next, e := unix.Openat(fd, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if e != nil {
			return false
		}
		if fd != root {
			unix.Close(fd)
		}
		fd = next
	}
	leaf := parts[len(parts)-1]
	flags := unix.O_RDONLY | unix.O_NOFOLLOW | unix.O_CLOEXEC | unix.O_NONBLOCK
	f, e := unix.Openat(fd, leaf+".part", flags, 0)
	if e == unix.ENOENT {
		f, e = unix.Openat(fd, leaf, flags, 0)
	}
	if e != nil {
		return false
	}
	defer unix.Close(f)
	var st unix.Stat_t
	if unix.Fstat(f, &st) != nil || st.Dev != want.Dev || st.Ino != want.Ino || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 {
		return false
	}
	n, e := unix.Pread(f, b, offset)
	return e == nil && n == len(b)
}

// The isolated candidate stores one optional xattr on the already held staging lock.
// Filesystems without xattrs simply resume with ordinary whole-piece verification.
func partialCheckpoint(h *StagingHandle, s *ValidatedTorrentInfo, task string, t partialEngine, snapshot []partialBlock, save bool) int {
	if h == nil || h.lockFile == nil || task == "" || !supportsPartial(s) {
		return 0
	}
	lock := int(h.lockFile.Fd())
	fd, e := unix.Open(h.stagingClean, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if e != nil {
		return 0
	}
	defer unix.Close(fd)
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || !isSameLockFile(h.lockFile, h.stagingClean) {
		return 0
	}
	stage := partialInode{st.Dev, st.Ino}
	deadline := time.Now().Add(100 * time.Millisecond)
	if save {
		note := partialNote{V: 1, Task: task, Hash: s.V1Hex, Stage: stage}
		buf := make([]byte, 16384)
		zeros := make([]byte, 16384)
		for _, b := range snapshot {
			if time.Now().After(deadline) {
				break
			}
			if b.Length <= 0 || b.Length > len(buf) {
				continue
			}
			data := buf[:b.Length]
			if ids := blockFiles(fd, s, b, data); len(ids) > 0 && !slices.Equal(data, zeros[:len(data)]) {
				b.Digest = sha256.Sum256(data)
				note.Records = append(note.Records, partialRecord{b, ids})
			}
		}
		if len(note.Records) == 0 {
			return 0
		}
		raw, e := json.Marshal(note)
		if e != nil || len(raw)+32 > maxPartialAttr {
			return 0
		}
		sum := sha256.Sum256(raw)
		if unix.Fsetxattr(lock, partialAttr, append(sum[:], raw...), 0) != nil {
			return 0
		}
		return len(note.Records)
	}
	size, e := unix.Fgetxattr(lock, partialAttr, nil)
	if e != nil || size <= 32 || size > maxPartialAttr {
		return 0
	}
	raw := make([]byte, size)
	n, e := unix.Fgetxattr(lock, partialAttr, raw)
	if e != nil || n != len(raw) {
		return 0
	}
	sum := sha256.Sum256(raw[32:])
	var note partialNote
	if !slices.Equal(sum[:], raw[:32]) || json.Unmarshal(raw[32:], &note) != nil || note.V != 1 || note.Stage != stage || note.Task != task || note.Hash != s.V1Hex || len(note.Records) > 256 {
		return 0
	}
	var blocks []partialBlock
	for _, r := range note.Records {
		if time.Now().After(deadline) {
			break
		}
		if len(r.Files) > 0 && slices.Equal(blockFiles(fd, s, r.Block, nil), r.Files) {
			blocks = append(blocks, r.Block)
		}
	}
	return t.RestorePartialReceipts(blocks)
}
