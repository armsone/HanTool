package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/anacrolix/torrent/metainfo"
	"golang.org/x/sys/unix"
)

const (
	stagingOwnerFileName = ".ht_torrent_owner.json"
	stagingLockFileName  = ".ht_torrent_lock"
	stagingDirPrefix     = ".ht_torrent_staging_"
	v2PayloadDirName     = ".ht_v2_payload"
)

// StagingOwnerMarker records durable ownership inside an app-created staging directory.
type StagingOwnerMarker struct {
	TaskID       string `json:"task_id,omitempty"`
	InfoHash     string `json:"info_hash"`
	InfoHashV2   string `json:"info_hash_v2,omitempty"`
	BestName     string `json:"best_name"`
	DestRealPath string `json:"dest_real_path"`
	CreatedAt    string `json:"created_at"`
}

// PublishJournal records crash-recoverable rename intent and commit outcome.
type PublishJournal struct {
	TaskID          string `json:"task_id,omitempty"`
	State           string `json:"state"` // "publishing" | "committed"
	CandidateTarget string `json:"candidate_target,omitempty"`
	TargetFile      string `json:"target_file,omitempty"`
	StagingSource   string `json:"staging_source,omitempty"`
	TotalBytes      int64  `json:"total_bytes"`
	UpdatedAt       string `json:"updated_at"`
}

// StagingHandle holds an exclusive non-blocking advisory lock on an owned staging dir.
type StagingHandle struct {
	stagingClean string
	lockFile     *os.File
	createdFresh bool
}

func (h *StagingHandle) Unlock() {
	if h == nil || h.lockFile == nil {
		return
	}
	_ = unix.Flock(int(h.lockFile.Fd()), unix.LOCK_UN)
	_ = h.lockFile.Close()
	h.lockFile = nil
}

// Retire deletes the owned staging directory at most once. While the lock is still held it moves the
// directory to a private, uniquely created sibling; only that detached subtree is deleted after unlock,
// so a new owner of the original name is never touched. Close the torrent client first.
func (h *StagingHandle) Retire() error {
	if h == nil || h.lockFile == nil {
		return nil
	}
	holder, err := detachStaging(h.stagingClean, h.lockFile)
	h.Unlock()
	if err != nil {
		return err
	}
	if err := os.RemoveAll(holder); err != nil {
		return fmt.Errorf("분리한 임시 폴더를 삭제하지 못했습니다 (%s): %w", holder, err)
	}
	return nil
}

func detachStaging(stagingClean string, lockFile *os.File) (string, error) {
	if !isSameLockFile(lockFile, stagingClean) {
		return "", fmt.Errorf("스테이징 폴더가 교체되어 삭제하지 않았습니다")
	}
	holder, err := os.MkdirTemp(filepath.Dir(stagingClean), ".ht_torrent_retired_*")
	if err != nil {
		return "", fmt.Errorf("스테이징 분리 폴더 생성 실패: %w", err)
	}
	detached := filepath.Join(holder, "staging")
	if err := unix.RenamexNp(stagingClean, detached, unix.RENAME_EXCL); err != nil {
		_ = os.Remove(holder)
		return "", fmt.Errorf("스테이징 폴더 분리 실패: %w", err)
	}
	if !isSameLockFile(lockFile, detached) {
		_ = unix.RenamexNp(detached, stagingClean, unix.RENAME_EXCL)
		_ = os.Remove(holder) // empty only; a failed restore keeps the data
		return "", fmt.Errorf("스테이징 폴더가 교체되어 삭제하지 않았습니다 (%s)", holder)
	}
	return holder, nil
}

// isSameLockFile reports whether dir is a real directory whose lock file is the one this handle opened.
func isSameLockFile(lockFile *os.File, dir string) bool {
	dirInfo, err := os.Lstat(dir)
	if err != nil || !dirInfo.IsDir() {
		return false
	}
	held, herr := lockFile.Stat()
	onDisk, derr := os.Lstat(filepath.Join(dir, stagingLockFileName))
	return herr == nil && derr == nil && os.SameFile(held, onDisk)
}

func isReservedInternalName(name string) bool {
	switch name {
	case stagingOwnerFileName,
		stagingLockFileName,
		v2PayloadDirName,
		".ht_publish_bundle",
		".torrent.db",
		".torrent.db-wal",
		".torrent.db-shm",
		".torrent.db-journal",
		".torrent.bolt.db",
		".torrent.bolt.db.lock":
		return true
	default:
		return false
	}
}

func validateDestinationDir(destDir string) (string, error) {
	destClean := filepath.Clean(destDir)
	linfo, err := os.Lstat(destClean)
	if err != nil {
		return "", fmt.Errorf("유효하지 않은 최종 대상 디렉토리: %w", err)
	}
	if linfo.Mode()&os.ModeSymlink != 0 || !linfo.IsDir() {
		return "", fmt.Errorf("최종 대상 경로가 안전하지 않거나 디렉토리가 아닙니다")
	}
	destReal, err := filepath.EvalSymlinks(destClean)
	if err != nil {
		return "", fmt.Errorf("최종 대상 경로 확인 실패: %w", err)
	}
	realStat, err := os.Stat(destReal)
	if err != nil || !realStat.IsDir() {
		return "", fmt.Errorf("최종 대상 디렉토리에 접근할 수 없습니다: %v", err)
	}
	if err := unix.Access(destReal, unix.R_OK|unix.W_OK|unix.X_OK); err != nil {
		return "", fmt.Errorf("최종 대상 디렉토리 쓰기 권한이 없습니다: %w", err)
	}
	return destReal, nil
}

func acquireStagingLock(stagingClean string) (*os.File, error) {
	lockPath := filepath.Join(stagingClean, stagingLockFileName)
	if linfo, err := os.Lstat(lockPath); err == nil {
		if linfo.Mode()&os.ModeSymlink != 0 || !linfo.Mode().IsRegular() {
			return nil, fmt.Errorf("스테이징 잠금 파일이 안전하지 않습니다")
		}
		if sysSt, ok := linfo.Sys().(*syscall.Stat_t); ok {
			if int(sysSt.Uid) != os.Getuid() || sysSt.Nlink != 1 {
				return nil, fmt.Errorf("스테이징 잠금 파일 소유권 또는 링크가 올바르지 않습니다")
			}
		}
	} else if !os.IsNotExist(err) {
		return nil, fmt.Errorf("스테이징 잠금 파일 확인 실패: %w", err)
	}

	fd, err := unix.Open(lockPath, unix.O_CREAT|unix.O_RDWR|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, fmt.Errorf("스테이징 잠금 파일 열기 실패: %w", err)
	}
	f := os.NewFile(uintptr(fd), lockPath)
	if f == nil {
		_ = unix.Close(fd)
		return nil, fmt.Errorf("스테이징 잠금 핸들 생성 실패")
	}
	if err := unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		_ = f.Close()
		if errors.Is(err, unix.EWOULDBLOCK) || errors.Is(err, unix.EAGAIN) {
			return nil, fmt.Errorf("다른 도우미 프로세스가 이미 이 임시 스테이징 폴더를 사용 중입니다")
		}
		return nil, fmt.Errorf("스테이징 배타 잠금 실패: %w", err)
	}
	// A file opened before its owner retired the directory can still be locked; reject that stale handle.
	if !isSameLockFile(f, stagingClean) {
		_ = f.Close()
		return nil, fmt.Errorf("스테이징 폴더가 잠금 중에 교체되었습니다")
	}
	return f, nil
}

func writeOwnerMarkerExclusive(stagingClean string, marker StagingOwnerMarker) error {
	markerPath := filepath.Join(stagingClean, stagingOwnerFileName)
	data, err := json.MarshalIndent(marker, "", "  ")
	if err != nil {
		return err
	}
	fd, err := unix.Open(markerPath, unix.O_CREAT|unix.O_EXCL|unix.O_WRONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return err
	}
	f := os.NewFile(uintptr(fd), markerPath)
	if f == nil {
		_ = unix.Close(fd)
		return fmt.Errorf("소유권 마커 핸들 생성 실패")
	}
	defer f.Close()
	if _, err := f.Write(data); err != nil {
		return err
	}
	return f.Sync()
}

func verifyOwnerMarker(stagingClean, taskID, infoHash, infoHashV2, bestName, destReal string) error {
	markerPath := filepath.Join(stagingClean, stagingOwnerFileName)
	fd, err := unix.Open(markerPath, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("소유권 마커를 열 수 없습니다: %w", err)
	}
	f := os.NewFile(uintptr(fd), markerPath)
	if f == nil {
		_ = unix.Close(fd)
		return fmt.Errorf("소유권 마커 핸들 오류")
	}
	defer f.Close()

	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() || fi.Size() <= 0 || fi.Size() > 64*1024 {
		return fmt.Errorf("소유권 마커가 올바른 일반 파일이 아닙니다")
	}
	if sysSt, ok := fi.Sys().(*syscall.Stat_t); ok {
		if int(sysSt.Uid) != os.Getuid() || sysSt.Nlink != 1 {
			return fmt.Errorf("소유권 마커의 소유자 또는 링크 수가 올바르지 않습니다")
		}
	}
	buf := make([]byte, fi.Size())
	if _, err := ioReadFull(f, buf); err != nil {
		return fmt.Errorf("소유권 마커 읽기 실패: %w", err)
	}
	var marker StagingOwnerMarker
	if err := json.Unmarshal(buf, &marker); err != nil {
		return fmt.Errorf("소유권 마커 파싱 실패: %w", err)
	}
	if !strings.EqualFold(marker.InfoHash, infoHash) || !strings.EqualFold(marker.InfoHashV2, infoHashV2) || marker.BestName != bestName || marker.DestRealPath != destReal {
		return fmt.Errorf("스테이징 폴더의 작업/메타데이터 식별자가 일치하지 않습니다")
	}
	if taskID != "" && marker.TaskID != taskID {
		return fmt.Errorf("스테이징 폴더의 작업 UUID가 일치하지 않습니다")
	}
	return nil
}

func ioReadFull(f *os.File, buf []byte) (int, error) {
	total := 0
	for total < len(buf) {
		n, err := f.Read(buf[total:])
		total += n
		if err != nil {
			return total, err
		}
		if n == 0 {
			return total, fmt.Errorf("unexpected EOF")
		}
	}
	return total, nil
}

func prepareStaging(
	stagingDir, destReal, taskID string,
	summary *ValidatedTorrentInfo,
	resumeMode bool,
) (*StagingHandle, string, error) {
	bestName := summary.BestName
	infoHash := summary.V1Hex
	infoHashV2 := summary.V2Hex
	if isReservedInternalName(bestName) {
		return nil, "", fmt.Errorf("예약된 내부 파일 이름과 충돌하는 토렌트 이름입니다: %s", bestName)
	}

	stagingClean := filepath.Clean(stagingDir)
	stagingParent := filepath.Dir(stagingClean)
	stagingBase := filepath.Base(stagingClean)

	parentLstat, err := os.Lstat(stagingParent)
	if err != nil {
		return nil, "", fmt.Errorf("스테이징 상위 폴더 확인 실패: %w", err)
	}
	if parentLstat.Mode()&os.ModeSymlink != 0 || !parentLstat.IsDir() {
		return nil, "", fmt.Errorf("스테이징 상위 경로가 안전하지 않습니다")
	}
	parentReal, err := filepath.EvalSymlinks(stagingParent)
	if err != nil {
		return nil, "", fmt.Errorf("스테이징 상위 정규 경로 확인 실패: %w", err)
	}

	if resumeMode {
		if parentReal != destReal {
			return nil, "", fmt.Errorf("스테이징 경로가 승인된 대상 폴더 밖에 있습니다")
		}
		if !strings.HasPrefix(stagingBase, stagingDirPrefix) {
			return nil, "", fmt.Errorf("스테이징 디렉토리 이름 규격이 올바르지 않습니다")
		}
		if taskID != "" && stagingBase != stagingDirPrefix+taskID {
			return nil, "", fmt.Errorf("스테이징 디렉토리가 작업 UUID와 일치하지 않습니다")
		}
	}

	st, lerr := os.Lstat(stagingClean)
	if os.IsNotExist(lerr) {
		if err := os.Mkdir(stagingClean, 0700); err != nil {
			return nil, "", fmt.Errorf("임시 스테이징 디렉토리 배타적 생성 실패: %w", err)
		}
		lockFile, err := acquireStagingLock(stagingClean)
		if err != nil {
			_ = os.Remove(stagingClean) // without the lock, remove only if still empty
			return nil, "", err
		}
		handle := &StagingHandle{stagingClean: stagingClean, lockFile: lockFile, createdFresh: true}
		marker := StagingOwnerMarker{
			TaskID:       taskID,
			InfoHash:     infoHash,
			InfoHashV2:   infoHashV2,
			BestName:     bestName,
			DestRealPath: destReal,
			CreatedAt:    time.Now().UTC().Format(time.RFC3339),
		}
		if err := writeOwnerMarkerExclusive(stagingClean, marker); err != nil {
			return nil, "", errors.Join(fmt.Errorf("스테이징 소유권 마커 기록 실패: %w", err), handle.Retire())
		}
		return handle, stagingClean, nil
	}
	if lerr != nil {
		return nil, "", fmt.Errorf("스테이징 디렉토리 상태 확인 실패: %w", lerr)
	}

	// Preexisting path at stagingClean: only adopt in resumeMode after strict ownership checks.
	if !resumeMode {
		return nil, "", fmt.Errorf("임시 스테이징 디렉토리가 이미 존재합니다")
	}
	if st.Mode()&os.ModeSymlink != 0 || !st.IsDir() {
		return nil, "", fmt.Errorf("기존 스테이징 경로가 심볼릭 링크이거나 디렉토리가 아닙니다")
	}
	if sysSt, ok := st.Sys().(*syscall.Stat_t); ok {
		if int(sysSt.Uid) != os.Getuid() {
			return nil, "", fmt.Errorf("기존 스테이징 폴더 소유자가 현재 사용자와 다릅니다")
		}
	}
	if st.Mode().Perm()&0o077 != 0 {
		return nil, "", fmt.Errorf("기존 스테이징 폴더 권한이 안전하지 않습니다")
	}
	stagingReal, err := filepath.EvalSymlinks(stagingClean)
	if err != nil || stagingReal != filepath.Join(destReal, stagingBase) {
		return nil, "", fmt.Errorf("기존 스테이징 정규 경로가 일치하지 않습니다")
	}

	lockFile, err := acquireStagingLock(stagingClean)
	if err != nil {
		return nil, "", err
	}

	if err := verifyOwnerMarker(stagingClean, taskID, infoHash, infoHashV2, bestName, destReal); err != nil {
		_ = unix.Flock(int(lockFile.Fd()), unix.LOCK_UN)
		_ = lockFile.Close()
		return nil, "", err
	}
	if summary.HasV2 && !summary.HasV1 {
		if err := recoverInterruptedPublishBundle(stagingClean, summary); err != nil {
			_ = unix.Flock(int(lockFile.Fd()), unix.LOCK_UN)
			_ = lockFile.Close()
			return nil, "", err
		}
	}
	if err := verifyStagingLayoutEntries(stagingClean, summary); err != nil {
		_ = unix.Flock(int(lockFile.Fd()), unix.LOCK_UN)
		_ = lockFile.Close()
		return nil, "", err
	}

	return &StagingHandle{stagingClean: stagingClean, lockFile: lockFile, createdFresh: false}, stagingClean, nil
}

// reusableStagingBytes returns the physically allocated bytes (at most TotalLength) in the files that
// the file storage will reuse for this torrent. It is read-only; anything doubtful counts as zero.
func reusableStagingBytes(stagingClean string, summary *ValidatedTorrentInfo) int64 {
	rootFd, err := unix.Open(stagingClean, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return 0
	}
	defer unix.Close(rootFd)
	var root unix.Stat_t
	if unix.Fstat(rootFd, &root) != nil {
		return 0
	}

	// Same base directory choice as the storage setup in run().
	base := ""
	if summary.HasV2 && !summary.HasV1 {
		if info, err := os.Lstat(filepath.Join(stagingClean, v2PayloadDirName)); err == nil && info.IsDir() {
			base = v2PayloadDirName
		}
	}
	name := summary.Info.BestName()
	if name == metainfo.NoName {
		name = ""
	}

	type inode struct {
		dev int32
		ino uint64
	}
	seen := map[inode]bool{}
	var total int64
	// UpvertedFiles is what the storage maps: the v2 file tree for v2 and hybrid, the v1 list otherwise.
	for _, f := range summary.Info.UpvertedFiles() {
		if f.Length <= 0 || strings.ContainsRune(f.Attr, 'p') { // empty or BEP 47 padding
			continue
		}
		rel := filepath.Join(append([]string{name}, f.BestPath()...)...)
		if !filepath.IsLocal(rel) {
			continue
		}
		st, ok := statStorageFile(rootFd, filepath.Join(base, rel))
		if !ok || st.Dev != root.Dev || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 ||
			int(st.Uid) != os.Getuid() || st.Size <= 0 || st.Blocks <= 0 {
			continue
		}
		key := inode{st.Dev, st.Ino}
		if seen[key] { // e.g. names differing only in case on a case-insensitive volume
			continue
		}
		seen[key] = true
		limit := min(f.Length, st.Size)
		allocated := limit
		if st.Blocks <= limit/512 {
			allocated = st.Blocks * 512
		}
		total += min(allocated, summary.TotalLength-total)
	}
	return total
}

// statStorageFile stats rel+".part", or rel only when there is no part file: the storage reads and
// writes the part file first, so at most one of the two is ever counted. No symlink is followed.
func statStorageFile(rootFd int, rel string) (unix.Stat_t, bool) {
	var st unix.Stat_t
	parts := strings.Split(rel, string(filepath.Separator))
	dirFd := rootFd
	defer func() {
		if dirFd != rootFd {
			_ = unix.Close(dirFd)
		}
	}()
	for _, dir := range parts[:len(parts)-1] {
		next, err := unix.Openat(dirFd, dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err != nil {
			return st, false
		}
		if dirFd != rootFd {
			_ = unix.Close(dirFd)
		}
		dirFd = next
	}
	leaf := parts[len(parts)-1]
	err := unix.Fstatat(dirFd, leaf+".part", &st, unix.AT_SYMLINK_NOFOLLOW)
	if errors.Is(err, unix.ENOENT) {
		err = unix.Fstatat(dirFd, leaf, &st, unix.AT_SYMLINK_NOFOLLOW)
	}
	return st, err == nil
}

func makeWritablePayloadTreeSafe(root string) error {
	uid := os.Getuid()
	return filepath.WalkDir(root, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		linfo, err := d.Info()
		if err != nil {
			return err
		}
		if linfo.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("배포 대상에 허용되지 않은 심볼릭 링크가 있습니다: %s", path)
		}
		if sysSt, ok := linfo.Sys().(*syscall.Stat_t); ok {
			if int(sysSt.Uid) != uid {
				return fmt.Errorf("배포 대상 소유자가 일치하지 않습니다: %s", path)
			}
			if linfo.Mode().IsRegular() && sysSt.Nlink != 1 {
				return fmt.Errorf("배포 대상에 하드링크된 파일이 있습니다: %s", path)
			}
		}
		if linfo.IsDir() {
			return os.Chmod(path, 0755)
		}
		if linfo.Mode().IsRegular() {
			return os.Chmod(path, 0644)
		}
		return fmt.Errorf("배포 대상에 허용되지 않은 파일 형식이 있습니다: %s", path)
	})
}

func writePublishJournalAtomic(journalPath string, pj PublishJournal) error {
	if journalPath == "" {
		return nil
	}
	dir := filepath.Dir(journalPath)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	pj.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
	data, err := json.MarshalIndent(pj, "", "  ")
	if err != nil {
		return err
	}
	var rnd [6]byte
	_, _ = rand.Read(rnd[:])
	tmpPath := filepath.Join(dir, fmt.Sprintf(".pj-%s.tmp", hex.EncodeToString(rnd[:])))
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, journalPath); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}
