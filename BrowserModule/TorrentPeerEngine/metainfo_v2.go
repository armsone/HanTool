package main

import (
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"unicode/utf8"

	"github.com/anacrolix/torrent/metainfo"
	"golang.org/x/sys/unix"
)

const (
	maxBencodeDepth     = 64
	maxMetadataFiles    = 100000
	maxPieceLengthBytes = int64(512 * 1024 * 1024)
	minV2PieceLength    = int64(16 * 1024)
)

type validatedTorrentFile struct {
	PathParts     []string
	TreeRel       string
	Length        int64
	TorrentOffset int64
	PiecesRoot    [32]byte
	HasPiecesRoot bool
}

type ValidatedTorrentInfo struct {
	Info                metainfo.Info
	HasV1               bool
	HasV2               bool
	V1Hex               string
	V2Hex               string
	V1Bytes             [20]byte
	V2Bytes             [32]byte
	BestName            string
	RawInfoBestName     string
	TotalLength         int64
	Files               []validatedTorrentFile
	HasLargeV2Files     bool
	ExpectedPieceLayers map[string]int64
}

type rawV1File struct {
	path      []string
	length    int64
	isPadding bool
}

type rawInfoInspection struct {
	hasV1           bool
	hasV2           bool
	pieceLength     int64
	piecesHashCount int
	singleLength    *int64
	v1Files         []rawV1File
	hasName         bool
}

type bencodeReader struct {
	data []byte
	pos  int
}

func (r *bencodeReader) readInt64() (int64, error) {
	if r.pos >= len(r.data) || r.data[r.pos] != 'i' {
		return 0, fmt.Errorf("expected bencode int")
	}
	r.pos++
	if r.pos >= len(r.data) {
		return 0, fmt.Errorf("truncated bencode int")
	}
	start := r.pos
	if r.data[r.pos] == '-' {
		r.pos++
		if r.pos >= len(r.data) || r.data[r.pos] == '0' {
			return 0, fmt.Errorf("invalid negative bencode int")
		}
	}
	numStart := r.pos
	for r.pos < len(r.data) && r.data[r.pos] >= '0' && r.data[r.pos] <= '9' {
		r.pos++
	}
	if r.pos == numStart || r.pos >= len(r.data) || r.data[r.pos] != 'e' {
		return 0, fmt.Errorf("malformed bencode int")
	}
	if r.pos-numStart > 1 && r.data[numStart] == '0' {
		return 0, fmt.Errorf("leading zero in bencode int")
	}
	v, err := strconv.ParseInt(string(r.data[start:r.pos]), 10, 64)
	if err != nil {
		return 0, fmt.Errorf("bencode int out of range: %w", err)
	}
	r.pos++
	return v, nil
}

func (r *bencodeReader) readBytes() ([]byte, error) {
	if r.pos >= len(r.data) {
		return nil, fmt.Errorf("truncated bencode string")
	}
	lenStart := r.pos
	for r.pos < len(r.data) && r.data[r.pos] >= '0' && r.data[r.pos] <= '9' {
		r.pos++
	}
	if r.pos == lenStart || r.pos >= len(r.data) || r.data[r.pos] != ':' {
		return nil, fmt.Errorf("malformed bencode string length")
	}
	lenBytes := r.data[lenStart:r.pos]
	if len(lenBytes) > 1 && lenBytes[0] == '0' {
		return nil, fmt.Errorf("leading zero in bencode string length")
	}
	n, err := strconv.Atoi(string(lenBytes))
	if err != nil || n < 0 {
		return nil, fmt.Errorf("invalid bencode string length")
	}
	r.pos++
	if len(r.data)-r.pos < n {
		return nil, fmt.Errorf("bencode string exceeds buffer")
	}
	out := r.data[r.pos : r.pos+n]
	r.pos += n
	return out, nil
}

func (r *bencodeReader) skipValue(depth int) error {
	if depth > maxBencodeDepth || r.pos >= len(r.data) {
		return fmt.Errorf("bencode depth or bounds exceeded")
	}
	switch r.data[r.pos] {
	case 'i':
		_, err := r.readInt64()
		return err
	case 'l':
		r.pos++
		for r.pos < len(r.data) {
			if r.data[r.pos] == 'e' {
				r.pos++
				return nil
			}
			if err := r.skipValue(depth + 1); err != nil {
				return err
			}
		}
		return fmt.Errorf("unterminated bencode list")
	case 'd':
		r.pos++
		for r.pos < len(r.data) {
			if r.data[r.pos] == 'e' {
				r.pos++
				return nil
			}
			if _, err := r.readBytes(); err != nil {
				return err
			}
			if err := r.skipValue(depth + 1); err != nil {
				return err
			}
		}
		return fmt.Errorf("unterminated bencode dict")
	default:
		if r.data[r.pos] >= '0' && r.data[r.pos] <= '9' {
			_, err := r.readBytes()
			return err
		}
		return fmt.Errorf("unexpected bencode token")
	}
}

func validateCanonicalComponent(raw []byte, rejectOuterSpace bool) (string, error) {
	if len(raw) == 0 || !utf8.Valid(raw) {
		return "", fmt.Errorf("빈 문자열이거나 유효하지 않은 UTF-8 경로 요소입니다")
	}
	s := string(raw)
	if s == "." || s == ".." {
		return "", fmt.Errorf("상대 경로 탐색 요소(%q)는 허용되지 않습니다", s)
	}
	for _, r := range s {
		if r < 0x20 || r == 0x7F || r == '/' || r == '\\' {
			return "", fmt.Errorf("경로 요소에 허용되지 않는 문자(%q)가 포함되어 있습니다", s)
		}
	}
	if rejectOuterSpace && strings.TrimSpace(s) != s {
		return "", fmt.Errorf("이름 앞뒤 공백은 허용되지 않습니다: %q", s)
	}
	return s, nil
}

func inspectRawInfoBencode(infoBytes []byte) (rawInfoInspection, error) {
	r := &bencodeReader{data: infoBytes}
	if len(infoBytes) == 0 || r.data[r.pos] != 'd' {
		return rawInfoInspection{}, fmt.Errorf("토렌트 info가 올바른 bencode 딕셔너리가 아닙니다")
	}
	r.pos++

	seenKeys := make(map[string]bool)
	var out rawInfoInspection
	var pieceLengthSet bool
	var metaVersion *int64
	var hasPieces bool
	var fileTreeStart, fileTreeEnd int
	hasFileTree := false
	closed := false

	for r.pos < len(r.data) {
		if r.data[r.pos] == 'e' {
			r.pos++
			closed = true
			break
		}
		keyRaw, err := r.readBytes()
		if err != nil {
			return rawInfoInspection{}, err
		}
		key := string(keyRaw)
		if seenKeys[key] {
			return rawInfoInspection{}, fmt.Errorf("info 딕셔너리에 중복 키가 있습니다: %q", key)
		}
		seenKeys[key] = true

		switch key {
		case "piece length":
			v, err := r.readInt64()
			if err != nil || v <= 0 || v > maxPieceLengthBytes {
				return rawInfoInspection{}, fmt.Errorf("유효하지 않은 piece length 값입니다")
			}
			out.pieceLength = v
			pieceLengthSet = true

		case "meta version":
			v, err := r.readInt64()
			if err != nil {
				return rawInfoInspection{}, fmt.Errorf("유효하지 않은 meta version 값입니다")
			}
			metaVersion = &v

		case "pieces":
			b, err := r.readBytes()
			if err != nil || len(b) == 0 || len(b)%20 != 0 {
				return rawInfoInspection{}, fmt.Errorf("유효하지 않은 v1 pieces 해시 목록입니다")
			}
			hasPieces = true
			out.piecesHashCount = len(b) / 20

		case "length":
			v, err := r.readInt64()
			if err != nil || v <= 0 {
				return rawInfoInspection{}, fmt.Errorf("유효하지 않은 단일 파일 length 값입니다")
			}
			out.singleLength = &v

		case "name", "name.utf-8":
			b, err := r.readBytes()
			if err != nil {
				return rawInfoInspection{}, fmt.Errorf("토렌트 name 읽기 실패: %w", err)
			}
			if _, err := validateCanonicalComponent(b, true); err != nil {
				return rawInfoInspection{}, fmt.Errorf("위험하거나 올바르지 않은 토렌트 이름: %w", err)
			}
			out.hasName = true

		case "files":
			files, err := readRawV1Files(r)
			if err != nil {
				return rawInfoInspection{}, err
			}
			out.v1Files = files

		case "file tree":
			if r.pos >= len(r.data) || r.data[r.pos] != 'd' {
				return rawInfoInspection{}, fmt.Errorf("file tree가 딕셔너리가 아닙니다")
			}
			fileTreeStart = r.pos
			if err := r.skipValue(1); err != nil {
				return rawInfoInspection{}, err
			}
			fileTreeEnd = r.pos
			hasFileTree = true

		default:
			if err := r.skipValue(1); err != nil {
				return rawInfoInspection{}, err
			}
		}
	}

	if !closed || r.pos != len(r.data) || !pieceLengthSet {
		return rawInfoInspection{}, fmt.Errorf("토렌트 info 딕셔너리 형식이 완전하지 않습니다")
	}

	if metaVersion != nil && *metaVersion != 2 {
		return rawInfoInspection{}, fmt.Errorf("지원하지 않는 토렌트 meta version입니다: %d", *metaVersion)
	}
	if (metaVersion != nil && *metaVersion == 2) != hasFileTree {
		return rawInfoInspection{}, fmt.Errorf("BEP 52 meta version과 file tree 구성이 일치하지 않습니다")
	}

	out.hasV2 = (metaVersion != nil && *metaVersion == 2 && hasFileTree)
	hasV1Single := (out.singleLength != nil && out.v1Files == nil)
	hasV1Multi := (out.singleLength == nil && len(out.v1Files) > 0)
	out.hasV1 = hasPieces && (hasV1Single || hasV1Multi)

	if hasPieces && !(hasV1Single || hasV1Multi) {
		return rawInfoInspection{}, fmt.Errorf("v1 pieces가 있으나 파일 크기/목록이 올바르지 않습니다")
	}
	if !hasPieces && (out.singleLength != nil || out.v1Files != nil) {
		return rawInfoInspection{}, fmt.Errorf("v1 파일 정보가 있으나 pieces 해시가 누락되었습니다")
	}
	if out.hasV1 && !out.hasName {
		return rawInfoInspection{}, fmt.Errorf("v1 토렌트에 필수 name 필드가 없습니다")
	}
	if !out.hasV1 && !out.hasV2 {
		return rawInfoInspection{}, fmt.Errorf("유효한 v1 또는 v2 토렌트 메타데이터가 아닙니다")
	}

	if out.hasV2 {
		if out.pieceLength < minV2PieceLength || (out.pieceLength&(out.pieceLength-1)) != 0 {
			return rawInfoInspection{}, fmt.Errorf("BEP 52 piece length는 16KiB 이상의 2의 거듭제곱이어야 합니다")
		}
		fileCount := 0
		seenFiles := make(map[string]bool)
		seenDirs := make(map[string]bool)
		ftReader := &bencodeReader{data: infoBytes[fileTreeStart:fileTreeEnd]}
		if err := validateRawV2FileTreeNode(ftReader, 0, nil, &fileCount, seenFiles, seenDirs); err != nil {
			return rawInfoInspection{}, err
		}
		if fileCount == 0 {
			return rawInfoInspection{}, fmt.Errorf("v2 file tree에 파일이 없습니다")
		}
	}

	return out, nil
}

func readRawV1Files(r *bencodeReader) ([]rawV1File, error) {
	if r.pos >= len(r.data) || r.data[r.pos] != 'l' {
		return nil, fmt.Errorf("v1 files가 리스트가 아닙니다")
	}
	r.pos++
	var out []rawV1File
	closed := false

	for r.pos < len(r.data) {
		if r.data[r.pos] == 'e' {
			r.pos++
			closed = true
			break
		}
		if len(out) >= maxMetadataFiles {
			return nil, fmt.Errorf("토렌트 파일 개수가 안전 한도(%d개)를 초과합니다", maxMetadataFiles)
		}
		if r.pos >= len(r.data) || r.data[r.pos] != 'd' {
			return nil, fmt.Errorf("v1 파일 항목이 딕셔너리가 아닙니다")
		}
		r.pos++

		seenKeys := make(map[string]bool)
		var length int64 = -1
		var pathParts, utf8Parts []string
		var attrStr string
		dictClosed := false

		for r.pos < len(r.data) {
			if r.data[r.pos] == 'e' {
				r.pos++
				dictClosed = true
				break
			}
			kRaw, err := r.readBytes()
			if err != nil {
				return nil, err
			}
			k := string(kRaw)
			if seenKeys[k] {
				return nil, fmt.Errorf("v1 파일 항목에 중복 키가 있습니다: %q", k)
			}
			seenKeys[k] = true

			switch k {
			case "length":
				v, err := r.readInt64()
				if err != nil || v < 0 {
					return nil, fmt.Errorf("잘못된 음수 파일 크기가 포함되어 있습니다")
				}
				length = v
			case "path":
				p, err := readRawPathList(r)
				if err != nil {
					return nil, err
				}
				pathParts = p
			case "path.utf-8":
				p, err := readRawPathList(r)
				if err != nil {
					return nil, err
				}
				utf8Parts = p
			case "attr":
				b, err := r.readBytes()
				if err != nil {
					return nil, err
				}
				attrStr = string(b)
				if strings.ContainsRune(attrStr, 'l') {
					return nil, fmt.Errorf("심볼릭 링크(attr=l)가 포함된 토렌트는 허용되지 않습니다")
				}
			case "symlink path":
				return nil, fmt.Errorf("심볼릭 링크(symlink path)가 포함된 토렌트는 허용되지 않습니다")
			default:
				if err := r.skipValue(2); err != nil {
					return nil, err
				}
			}
		}
		bestPath := utf8Parts
		if len(bestPath) == 0 {
			bestPath = pathParts
		}
		if !dictClosed || length < 0 || len(bestPath) == 0 {
			return nil, fmt.Errorf("v1 파일 항목이 불완전합니다")
		}
		out = append(out, rawV1File{
			path:      bestPath,
			length:    length,
			isPadding: strings.ContainsRune(attrStr, 'p'),
		})
	}
	if !closed || len(out) == 0 {
		return nil, fmt.Errorf("v1 files 목록이 비어 있거나 닫히지 않았습니다")
	}
	return out, nil
}

func readRawPathList(r *bencodeReader) ([]string, error) {
	if r.pos >= len(r.data) || r.data[r.pos] != 'l' {
		return nil, fmt.Errorf("파일 path가 리스트가 아닙니다")
	}
	r.pos++
	var parts []string
	closed := false
	for r.pos < len(r.data) {
		if r.data[r.pos] == 'e' {
			r.pos++
			closed = true
			break
		}
		if len(parts) >= maxBencodeDepth {
			return nil, fmt.Errorf("파일 경로 깊이가 안전 한도를 초과합니다")
		}
		b, err := r.readBytes()
		if err != nil {
			return nil, err
		}
		comp, err := validateCanonicalComponent(b, false)
		if err != nil {
			return nil, err
		}
		parts = append(parts, comp)
	}
	if !closed || len(parts) == 0 {
		return nil, fmt.Errorf("파일 path 목록이 비어 있거나 올바르지 않습니다")
	}
	return parts, nil
}

func validateRawV2FileTreeNode(
	r *bencodeReader,
	depth int,
	prefix []string,
	fileCount *int,
	seenFiles map[string]bool,
	seenDirs map[string]bool,
) error {
	if depth > maxBencodeDepth {
		return fmt.Errorf("v2 file tree 깊이가 안전 한도(%d)를 초과합니다", maxBencodeDepth)
	}
	if r.pos >= len(r.data) || r.data[r.pos] != 'd' {
		return fmt.Errorf("v2 file tree 노드가 딕셔너리가 아닙니다")
	}
	r.pos++

	type childSpan struct {
		key   string
		start int
		end   int
	}
	var children []childSpan
	seenKeys := make(map[string]bool)
	hasLeaf := false
	leafStart, leafEnd := 0, 0
	closed := false

	for r.pos < len(r.data) {
		if r.data[r.pos] == 'e' {
			r.pos++
			closed = true
			break
		}
		kRaw, err := r.readBytes()
		if err != nil {
			return err
		}
		k := string(kRaw)
		if seenKeys[k] {
			return fmt.Errorf("v2 file tree에 중복 키가 있습니다: %q", k)
		}
		seenKeys[k] = true

		valStart := r.pos
		if err := r.skipValue(depth + 1); err != nil {
			return err
		}
		valEnd := r.pos

		if k == metainfo.FileTreePropertiesKey {
			hasLeaf = true
			leafStart, leafEnd = valStart, valEnd
		} else {
			children = append(children, childSpan{key: k, start: valStart, end: valEnd})
		}
	}
	if !closed {
		return fmt.Errorf("닫히지 않은 v2 file tree 노드입니다")
	}
	if hasLeaf && len(children) > 0 {
		return fmt.Errorf("v2 file tree 디렉토리에 파일 속성이 혼재되어 있습니다")
	}
	if !hasLeaf && len(children) == 0 {
		return fmt.Errorf("v2 file tree에 빈 딕셔너리 노드가 있습니다")
	}

	if hasLeaf {
		if len(prefix) == 0 {
			return fmt.Errorf("v2 file tree 루트에 직접 파일 속성을 둘 수 없습니다")
		}
		if *fileCount >= maxMetadataFiles {
			return fmt.Errorf("토렌트 파일 개수가 안전 한도(%d개)를 초과합니다", maxMetadataFiles)
		}
		if err := validateRawV2LeafDict(r.data[leafStart:leafEnd]); err != nil {
			return err
		}
		lowerRel := strings.ToLower(strings.Join(prefix, "/"))
		if seenDirs[lowerRel] || seenFiles[lowerRel] {
			return fmt.Errorf("v2 file tree에 대소문자 충돌 또는 중복 경로가 있습니다: %s", lowerRel)
		}
		seenFiles[lowerRel] = true
		*fileCount++
		return nil
	}

	if len(prefix) > 0 {
		dirLower := strings.ToLower(strings.Join(prefix, "/"))
		if seenFiles[dirLower] {
			return fmt.Errorf("v2 file tree 디렉토리와 파일 경로가 충돌합니다: %s", dirLower)
		}
		seenDirs[dirLower] = true
	}

	sort.Slice(children, func(i, j int) bool { return children[i].key < children[j].key })
	for _, ch := range children {
		comp, err := validateCanonicalComponent([]byte(ch.key), false)
		if err != nil {
			return fmt.Errorf("v2 file tree에 유효하지 않은 경로 요소가 있습니다: %w", err)
		}
		subReader := &bencodeReader{data: r.data[ch.start:ch.end]}
		nextPrefix := append(append([]string(nil), prefix...), comp)
		if err := validateRawV2FileTreeNode(subReader, depth+1, nextPrefix, fileCount, seenFiles, seenDirs); err != nil {
			return err
		}
	}
	return nil
}

func validateRawV2LeafDict(leafBytes []byte) error {
	r := &bencodeReader{data: leafBytes}
	if len(leafBytes) == 0 || r.data[r.pos] != 'd' {
		return fmt.Errorf("v2 파일 속성 노드가 딕셔너리가 아닙니다")
	}
	r.pos++
	seenKeys := make(map[string]bool)
	var length int64 = -1
	var piecesRootLen = -1
	closed := false

	for r.pos < len(r.data) {
		if r.data[r.pos] == 'e' {
			r.pos++
			closed = true
			break
		}
		kRaw, err := r.readBytes()
		if err != nil {
			return err
		}
		k := string(kRaw)
		if seenKeys[k] {
			return fmt.Errorf("v2 파일 속성에 중복 키가 있습니다: %q", k)
		}
		seenKeys[k] = true

		switch k {
		case "length":
			v, err := r.readInt64()
			if err != nil || v < 0 {
				return fmt.Errorf("v2 파일 크기가 유효하지 않습니다")
			}
			length = v
		case "pieces root":
			b, err := r.readBytes()
			if err != nil {
				return err
			}
			piecesRootLen = len(b)
		case "attr":
			b, err := r.readBytes()
			if err != nil {
				return err
			}
			s := string(b)
			if strings.ContainsRune(s, 'l') || strings.ContainsRune(s, 'p') {
				return fmt.Errorf("v2 file tree에 허용되지 않는 파일 속성(attr=%q)이 포함되어 있습니다", s)
			}
		case "symlink path":
			return fmt.Errorf("v2 file tree에 심볼릭 링크가 포함되어 있습니다")
		default:
			if err := r.skipValue(1); err != nil {
				return err
			}
		}
	}
	if !closed || r.pos != len(r.data) || length < 0 {
		return fmt.Errorf("v2 파일 속성 노드가 불완전합니다")
	}
	if length > 0 && piecesRootLen != 32 {
		return fmt.Errorf("비어 있지 않은 v2 파일의 pieces root 길이가 32바이트가 아닙니다")
	}
	if length == 0 && piecesRootLen > 0 {
		return fmt.Errorf("빈 v2 파일에 pieces root가 존재합니다")
	}
	return nil
}

func inspectAndValidateInfoBytes(meta *metainfo.MetaInfo) (*ValidatedTorrentInfo, error) {
	if len(meta.InfoBytes) == 0 || int64(len(meta.InfoBytes)) > maxTorrentMetaBytes {
		return nil, fmt.Errorf("토렌트 info 메타데이터 크기가 유효하지 않습니다")
	}
	rawInfo, err := inspectRawInfoBencode(meta.InfoBytes)
	if err != nil {
		return nil, err
	}
	info, err := meta.UnmarshalInfo()
	if err != nil {
		return nil, fmt.Errorf("토렌트 info 파싱 실패: %w", err)
	}
	if info.HasV1() != rawInfo.hasV1 || info.HasV2() != rawInfo.hasV2 {
		return nil, fmt.Errorf("토렌트 v1/v2 기능 플래그가 일치하지 않습니다")
	}

	res := &ValidatedTorrentInfo{
		Info:                info,
		HasV1:               rawInfo.hasV1,
		HasV2:               rawInfo.hasV2,
		ExpectedPieceLayers: make(map[string]int64),
	}

	rawBest := strings.TrimSpace(info.BestName())
	if rawBest != "" {
		sanitized, err := sanitizeSingleName(info.BestName())
		if err != nil {
			return nil, fmt.Errorf("위험하거나 올바르지 않은 토렌트 이름: %w", err)
		}
		if isReservedInternalName(sanitized) {
			return nil, fmt.Errorf("예약된 내부 파일 이름과 충돌하는 토렌트 이름입니다: %s", sanitized)
		}
		res.RawInfoBestName = sanitized
		res.BestName = sanitized
	}

	if res.HasV2 {
		if err := info.FileTree.Validate(); err != nil {
			return nil, fmt.Errorf("BEP 52 file tree 검증 실패: %w", err)
		}
		var totalLen int64
		for _, fi := range info.UpvertedFiles() {
			if len(fi.Path) == 0 || fi.Length < 0 {
				return nil, fmt.Errorf("v2 file tree 항목이 유효하지 않습니다")
			}
			cleanParts := make([]string, 0, len(fi.Path))
			for _, p := range fi.Path {
				comp, cerr := validateCanonicalComponent([]byte(p), false)
				if cerr != nil {
					return nil, cerr
				}
				cleanParts = append(cleanParts, comp)
			}
			treeRel, rerr := sanitizeRelativePath(filepath.Join(cleanParts...))
			if rerr != nil {
				return nil, rerr
			}
			if totalLen > math.MaxInt64-fi.Length {
				return nil, fmt.Errorf("토렌트 전체 크기 오버플로우")
			}
			totalLen += fi.Length

			vf := validatedTorrentFile{
				PathParts:     cleanParts,
				TreeRel:       treeRel,
				Length:        fi.Length,
				TorrentOffset: fi.TorrentOffset,
			}
			if fi.Length > 0 {
				if !fi.PiecesRoot.Ok {
					return nil, fmt.Errorf("비어 있지 않은 v2 파일에 pieces root가 없습니다: %s", treeRel)
				}
				vf.PiecesRoot = fi.PiecesRoot.Value
				vf.HasPiecesRoot = true
				if fi.Length > info.PieceLength {
					if fi.Length > math.MaxInt64-(info.PieceLength-1) {
						return nil, fmt.Errorf("v2 파일 조각 수 계산 오버플로우")
					}
					numPieces := (fi.Length + info.PieceLength - 1) / info.PieceLength
					if numPieces > maxTorrentMetaBytes/32 {
						return nil, fmt.Errorf("v2 piece layer 크기가 안전 한도를 초과합니다")
					}
					expectedBytes := numPieces * 32
					rootKey := string(vf.PiecesRoot[:])
					if prev, exists := res.ExpectedPieceLayers[rootKey]; exists && prev != expectedBytes {
						return nil, fmt.Errorf("동일 pieces root를 공유하는 파일 크기가 일치하지 않습니다")
					}
					res.ExpectedPieceLayers[rootKey] = expectedBytes
					res.HasLargeV2Files = true
				}
			}
			res.Files = append(res.Files, vf)
		}
		if len(res.Files) == 0 || totalLen <= 0 {
			return nil, fmt.Errorf("v2 토렌트의 유효 파일 크기가 0 이하입니다")
		}
		res.TotalLength = totalLen
	}

	if res.HasV1 && res.HasV2 {
		var v1Total int64
		if rawInfo.singleLength != nil {
			v1Total = *rawInfo.singleLength
			if len(res.Files) != 1 || len(res.Files[0].PathParts) != 1 || res.Files[0].Length != v1Total || res.Files[0].PathParts[0] != res.RawInfoBestName {
				return nil, fmt.Errorf("단일 파일 하이브리드 토렌트의 v1/v2 파일 정보가 일치하지 않습니다")
			}
		} else {
			var offset int64
			type v1Entry struct {
				path   []string
				length int64
				offset int64
			}
			var nonPad []v1Entry
			for _, f := range rawInfo.v1Files {
				if v1Total > math.MaxInt64-f.length {
					return nil, fmt.Errorf("하이브리드 v1 전체 크기 오버플로우")
				}
				v1Total += f.length
				if f.isPadding {
					if f.length <= 0 || f.length >= info.PieceLength || offset <= 0 || offset%info.PieceLength == 0 || (offset+f.length)%info.PieceLength != 0 {
						return nil, fmt.Errorf("하이브리드 토렌트의 BEP 52 패딩 파일 배치가 올바르지 않습니다")
					}
					offset += f.length
				} else {
					nonPad = append(nonPad, v1Entry{path: f.path, length: f.length, offset: offset})
					offset += f.length
				}
			}
			if len(nonPad) != len(res.Files) {
				return nil, fmt.Errorf("하이브리드 토렌트의 v1/v2 파일 개수가 일치하지 않습니다")
			}
			for i := range nonPad {
				if nonPad[i].length != res.Files[i].Length || nonPad[i].offset != res.Files[i].TorrentOffset || len(nonPad[i].path) != len(res.Files[i].PathParts) {
					return nil, fmt.Errorf("하이브리드 토렌트의 v1/v2 파일 매핑이 일치하지 않습니다")
				}
				for j := range nonPad[i].path {
					if nonPad[i].path[j] != res.Files[i].PathParts[j] {
						return nil, fmt.Errorf("하이브리드 토렌트의 v1/v2 파일 경로가 일치하지 않습니다")
					}
				}
			}
		}
		if v1Total <= 0 || v1Total > math.MaxInt64-(info.PieceLength-1) {
			return nil, fmt.Errorf("하이브리드 v1 크기가 유효하지 않습니다")
		}
		expectedV1Pieces := (v1Total + info.PieceLength - 1) / info.PieceLength
		if int64(rawInfo.piecesHashCount) != expectedV1Pieces {
			return nil, fmt.Errorf("하이브리드 v1 pieces 해시 개수가 파일 크기와 일치하지 않습니다")
		}
	} else if res.HasV1 {
		if res.RawInfoBestName == "" {
			return nil, fmt.Errorf("v1 토렌트 이름이 비어 있습니다")
		}
		seenPaths := make(map[string]bool)
		seenLower := make(map[string]bool)
		var totalLen int64
		if len(info.Files) == 0 {
			if info.Length <= 0 {
				return nil, fmt.Errorf("단일 파일 토렌트의 크기가 유효하지 않습니다")
			}
			totalLen = info.Length
			res.Files = []validatedTorrentFile{{
				PathParts: nil,
				TreeRel:   res.BestName,
				Length:    info.Length,
			}}
		} else {
			for fi := range info.UpvertedV1Files() {
				if fi.Length < 0 {
					return nil, fmt.Errorf("잘못된 음수 파일 크기가 포함되어 있습니다")
				}
				if totalLen > math.MaxInt64-fi.Length {
					return nil, fmt.Errorf("v1 토렌트 전체 크기 오버플로우")
				}
				totalLen += fi.Length
				if len(fi.Path) > 0 {
					if _, err := sanitizeRelativePath(filepath.Join(fi.Path...)); err != nil {
						return nil, fmt.Errorf("토렌트 내 유효하지 않거나 위험한 파일 경로: %w", err)
					}
				}
				cleanRel, err := sanitizeRelativePath(filepath.Join(fi.BestPath()...))
				if err != nil {
					return nil, fmt.Errorf("토렌트 내 유효하지 않거나 위험한 파일 경로: %w", err)
				}
				lower := strings.ToLower(cleanRel)
				if seenPaths[cleanRel] || seenLower[lower] {
					return nil, fmt.Errorf("대소문자 충돌 또는 중복 파일 경로가 존재합니다: %s", cleanRel)
				}
				seenPaths[cleanRel] = true
				seenLower[lower] = true
				res.Files = append(res.Files, validatedTorrentFile{
					PathParts:     append([]string(nil), fi.BestPath()...),
					TreeRel:       cleanRel,
					Length:        fi.Length,
					TorrentOffset: fi.TorrentOffset,
				})
			}
			if totalLen <= 0 {
				return nil, fmt.Errorf("토렌트 파일의 유효 크기가 0 이하입니다")
			}
		}
		res.TotalLength = totalLen
	}

	if res.HasV1 {
		v1Sum := sha1.Sum(meta.InfoBytes)
		res.V1Bytes = v1Sum
		res.V1Hex = hex.EncodeToString(v1Sum[:])
	}
	if res.HasV2 {
		v2Sum := sha256.Sum256(meta.InfoBytes)
		res.V2Bytes = v2Sum
		res.V2Hex = hex.EncodeToString(v2Sum[:])
	}

	if res.BestName == "" {
		if len(res.Files) == 1 && len(res.Files[0].PathParts) >= 1 {
			candidate, err := sanitizeSingleName(res.Files[0].PathParts[0])
			if err == nil && !isReservedInternalName(candidate) {
				res.BestName = candidate
			}
		}
		if res.BestName == "" && res.V2Hex != "" {
			res.BestName = "torrent_" + res.V2Hex[:12]
		}
		if res.BestName == "" || isReservedInternalName(res.BestName) {
			return nil, fmt.Errorf("유효한 출력 이름을 결정할 수 없습니다")
		}
	}

	return res, nil
}

func validatePieceLayersStrict(meta *metainfo.MetaInfo, summary *ValidatedTorrentInfo) error {
	if !summary.HasV2 {
		if len(meta.PieceLayers) > 0 {
			return fmt.Errorf("v1 전용 토렌트에 piece layers가 포함되어 있습니다")
		}
		return nil
	}
	if len(meta.PieceLayers) != len(summary.ExpectedPieceLayers) {
		return fmt.Errorf("v2 piece layers 개수가 예상(%d)과 다릅니다(%d)", len(summary.ExpectedPieceLayers), len(meta.PieceLayers))
	}
	var totalLayerBytes int64
	for rootKey, expectedBytes := range summary.ExpectedPieceLayers {
		layer, ok := meta.PieceLayers[rootKey]
		if !ok {
			return fmt.Errorf("필수 v2 piece layer가 누락되었습니다")
		}
		if int64(len(layer)) != expectedBytes || len(layer) == 0 || len(layer)%32 != 0 {
			return fmt.Errorf("v2 piece layer 크기가 예상과 일치하지 않습니다")
		}
		totalLayerBytes += int64(len(layer))
		if totalLayerBytes > maxTorrentMetaBytes {
			return fmt.Errorf("v2 piece layers 전체 크기가 안전 한도를 초과합니다")
		}
	}
	for k := range meta.PieceLayers {
		if len(k) != 32 {
			return fmt.Errorf("v2 piece layer 키 길이가 32바이트가 아닙니다")
		}
		if _, ok := summary.ExpectedPieceLayers[k]; !ok {
			return fmt.Errorf("예상치 못한 v2 piece layer 키가 포함되어 있습니다")
		}
	}
	if err := metainfo.ValidatePieceLayers(meta.PieceLayers, &summary.Info.FileTree, summary.Info.PieceLength); err != nil {
		return fmt.Errorf("v2 piece layers Merkle 검증 실패: %w", err)
	}
	return nil
}

func hasAllExpectedPieceLayers(mi *metainfo.MetaInfo, summary *ValidatedTorrentInfo) bool {
	if !summary.HasV2 {
		return true
	}
	if len(mi.PieceLayers) != len(summary.ExpectedPieceLayers) {
		return false
	}
	for rootKey, expectedBytes := range summary.ExpectedPieceLayers {
		layer, ok := mi.PieceLayers[rootKey]
		if !ok || int64(len(layer)) != expectedBytes {
			return false
		}
	}
	return validatePieceLayersStrict(mi, summary) == nil
}

func validateTorrentMetadataAndLayers(meta *metainfo.MetaInfo) (*ValidatedTorrentInfo, error) {
	summary, err := inspectAndValidateInfoBytes(meta)
	if err != nil {
		return nil, err
	}
	if err := validatePieceLayersStrict(meta, summary); err != nil {
		return nil, err
	}
	return summary, nil
}

func buildAllowedStagingSets(summary *ValidatedTorrentInfo, includePrefix bool, payloadSubdir string) (map[string]bool, map[string]bool) {
	allowedDirs := map[string]bool{".": true}
	allowedFiles := map[string]bool{
		stagingOwnerFileName:    true,
		stagingLockFileName:     true,
		".torrent.db":           true,
		".torrent.db-wal":       true,
		".torrent.db-shm":       true,
		".torrent.db-journal":   true,
		".torrent.bolt.db":      true,
		".torrent.bolt.db.lock": true,
	}
	if payloadSubdir != "" {
		allowedDirs[payloadSubdir] = true
		for _, dbName := range []string{
			".torrent.db",
			".torrent.db-wal",
			".torrent.db-shm",
			".torrent.db-journal",
			".torrent.bolt.db",
			".torrent.bolt.db.lock",
		} {
			allowedFiles[filepath.Join(payloadSubdir, dbName)] = true
		}
	}

	if !summary.HasV2 && len(summary.Info.Files) == 0 {
		allowedFiles[summary.BestName] = true
		allowedFiles[summary.BestName+".part"] = true
		return allowedDirs, allowedFiles
	}

	prefix := payloadSubdir
	if includePrefix && summary.RawInfoBestName != "" {
		if prefix != "" {
			prefix = filepath.Join(prefix, summary.RawInfoBestName)
		} else {
			prefix = summary.RawInfoBestName
		}
		allowedDirs[prefix] = true
	}

	for _, f := range summary.Files {
		fullRel := f.TreeRel
		if prefix != "" {
			fullRel = filepath.Join(prefix, f.TreeRel)
		}
		allowedFiles[fullRel] = true
		allowedFiles[fullRel+".part"] = true
		dir := filepath.Dir(fullRel)
		for dir != "." && dir != "" && dir != string(filepath.Separator) {
			allowedDirs[dir] = true
			next := filepath.Dir(dir)
			if next == dir {
				break
			}
			dir = next
		}
	}
	return allowedDirs, allowedFiles
}

func recoverInterruptedPublishBundle(stagingClean string, summary *ValidatedTorrentInfo) error {
	bundleDir := filepath.Join(stagingClean, ".ht_publish_bundle")
	binfo, err := os.Lstat(bundleDir)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("중단된 게시 묶음 폴더 확인 실패: %w", err)
	}
	if binfo.Mode()&os.ModeSymlink != 0 || !binfo.IsDir() {
		return fmt.Errorf("중단된 게시 묶음 경로가 심볼릭 링크이거나 디렉토리가 아닙니다")
	}
	uid := os.Getuid()
	if sysSt, ok := binfo.Sys().(*syscall.Stat_t); ok && int(sysSt.Uid) != uid {
		return fmt.Errorf("중단된 게시 묶음 폴더 소유자가 현재 사용자와 다릅니다")
	}
	if pInfo, pErr := os.Lstat(filepath.Join(stagingClean, v2PayloadDirName)); pErr == nil && pInfo != nil {
		return fmt.Errorf("전용 v2 데이터 폴더와 구형 게시 묶음 폴더가 동시에 존재합니다")
	}
	stagingReal, err := filepath.EvalSymlinks(stagingClean)
	if err != nil {
		return fmt.Errorf("스테이징 정규 경로 확인 실패: %w", err)
	}
	bundleReal, err := filepath.EvalSymlinks(bundleDir)
	if err != nil || bundleReal != filepath.Join(stagingReal, ".ht_publish_bundle") {
		return fmt.Errorf("중단된 게시 묶음 정규 경로가 일치하지 않습니다")
	}

	allowedPayloadDirs := map[string]bool{}
	allowedPayloadFiles := map[string]bool{}
	for _, f := range summary.Files {
		allowedPayloadFiles[f.TreeRel] = true
		dir := filepath.Dir(f.TreeRel)
		for dir != "." && dir != "" && dir != string(filepath.Separator) {
			allowedPayloadDirs[dir] = true
			next := filepath.Dir(dir)
			if next == dir {
				break
			}
			dir = next
		}
	}

	if err := filepath.WalkDir(bundleDir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(bundleDir, path)
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		linfo, err := d.Info()
		if err != nil {
			return err
		}
		if linfo.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("중단된 게시 묶음 내부에 허용되지 않은 심볼릭 링크가 있습니다: %s", rel)
		}
		if sysSt, ok := linfo.Sys().(*syscall.Stat_t); ok {
			if int(sysSt.Uid) != uid {
				return fmt.Errorf("중단된 게시 묶음 내부 항목 소유자가 일치하지 않습니다: %s", rel)
			}
			if linfo.Mode().IsRegular() && sysSt.Nlink != 1 {
				return fmt.Errorf("중단된 게시 묶음 내부에 하드링크된 파일이 있습니다: %s", rel)
			}
		}
		if linfo.IsDir() {
			if !allowedPayloadDirs[rel] {
				return fmt.Errorf("중단된 게시 묶음 내부에 알 수 없는 디렉토리가 있습니다: %s", rel)
			}
			return nil
		}
		if linfo.Mode().IsRegular() {
			if !allowedPayloadFiles[rel] {
				return fmt.Errorf("중단된 게시 묶음 내부에 알 수 없는 파일이 있습니다: %s", rel)
			}
			return nil
		}
		return fmt.Errorf("중단된 게시 묶음 내부에 허용되지 않은 파일 형식이 있습니다: %s", rel)
	}); err != nil {
		return err
	}

	entries, err := os.ReadDir(bundleDir)
	if err != nil {
		return fmt.Errorf("중단된 게시 묶음 목록 읽기 실패: %w", err)
	}
	for _, entry := range entries {
		name := entry.Name()
		if isReservedInternalName(name) {
			return fmt.Errorf("중단된 게시 묶음에 예약된 내부 이름이 있습니다: %s", name)
		}
		src := filepath.Join(bundleDir, name)
		dst := filepath.Join(stagingClean, name)
		if _, err := os.Lstat(dst); err == nil {
			return fmt.Errorf("복구 대상 경로가 이미 스테이징에 존재합니다: %s", name)
		} else if !os.IsNotExist(err) {
			return fmt.Errorf("복구 대상 경로 확인 실패: %w", err)
		}
		if err := unix.RenamexNp(src, dst, unix.RENAME_EXCL); err != nil {
			return fmt.Errorf("중단된 게시 묶음 복구 이동 실패 (%s): %w", name, err)
		}
	}
	if err := os.Remove(bundleDir); err != nil {
		return fmt.Errorf("빈 게시 묶음 폴더 정리 실패: %w", err)
	}
	return nil
}

func cleanupInternalDBFilesInPayloadDir(payloadDir string) error {
	uid := os.Getuid()
	for _, dbName := range []string{
		".torrent.db",
		".torrent.db-wal",
		".torrent.db-shm",
		".torrent.db-journal",
		".torrent.bolt.db",
		".torrent.bolt.db.lock",
	} {
		p := filepath.Join(payloadDir, dbName)
		linfo, err := os.Lstat(p)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return fmt.Errorf("내부 DB 파일 확인 실패 (%s): %w", dbName, err)
		}
		if linfo.Mode()&os.ModeSymlink != 0 || !linfo.Mode().IsRegular() {
			return fmt.Errorf("v2 페이로드 폴더에 안전하지 않은 내부 DB 항목이 있습니다: %s", dbName)
		}
		if sysSt, ok := linfo.Sys().(*syscall.Stat_t); ok {
			if int(sysSt.Uid) != uid || sysSt.Nlink != 1 {
				return fmt.Errorf("v2 페이로드 폴더 내부 DB 소유권 또는 링크 수가 올바르지 않습니다: %s", dbName)
			}
		}
		if err := os.Remove(p); err != nil {
			return fmt.Errorf("v2 페이로드 폴더 내부 DB 정리 실패 (%s): %w", dbName, err)
		}
	}
	return nil
}

func verifyStagingLayoutEntries(stagingClean string, summary *ValidatedTorrentInfo) error {
	payloadSubdir := ""
	if summary.HasV2 && !summary.HasV1 {
		if pInfo, err := os.Lstat(filepath.Join(stagingClean, v2PayloadDirName)); err == nil && pInfo.IsDir() && pInfo.Mode()&os.ModeSymlink == 0 {
			payloadSubdir = v2PayloadDirName
		}
	}
	prefixedDirs, prefixedFiles := buildAllowedStagingSets(summary, true, payloadSubdir)
	unprefixedDirs, unprefixedFiles := buildAllowedStagingSets(summary, false, payloadSubdir)

	uid := os.Getuid()
	type scannedItem struct {
		rel   string
		isDir bool
	}
	var items []scannedItem

	err := filepath.WalkDir(stagingClean, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(stagingClean, path)
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		linfo, err := d.Info()
		if err != nil {
			return err
		}
		if linfo.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("스테이징 내부에 허용되지 않은 심볼릭 링크가 있습니다: %s", rel)
		}
		if sysSt, ok := linfo.Sys().(*syscall.Stat_t); ok {
			if int(sysSt.Uid) != uid {
				return fmt.Errorf("스테이징 내부 항목 소유자가 일치하지 않습니다: %s", rel)
			}
			if linfo.Mode().IsRegular() && sysSt.Nlink != 1 {
				return fmt.Errorf("스테이징 내부에 하드링크된 파일이 있습니다: %s", rel)
			}
		}
		if linfo.IsDir() {
			items = append(items, scannedItem{rel: rel, isDir: true})
			return nil
		}
		if linfo.Mode().IsRegular() {
			items = append(items, scannedItem{rel: rel, isDir: false})
			return nil
		}
		return fmt.Errorf("스테이징 내부에 허용되지 않은 파일 형식이 있습니다: %s", rel)
	})
	if err != nil {
		return err
	}

	checkLayout := func(dirs, files map[string]bool) error {
		for _, it := range items {
			if it.isDir {
				if !dirs[it.rel] {
					return fmt.Errorf("스테이징 내부에 알 수 없는 외부 디렉토리가 있습니다: %s", it.rel)
				}
			} else {
				if !files[it.rel] {
					return fmt.Errorf("스테이징 내부에 알 수 없는 외부 파일이 있습니다: %s", it.rel)
				}
			}
		}
		return nil
	}

	if err := checkLayout(prefixedDirs, prefixedFiles); err == nil {
		return nil
	}
	if summary.HasV2 {
		if err2 := checkLayout(unprefixedDirs, unprefixedFiles); err2 == nil {
			return nil
		}
	}
	return checkLayout(prefixedDirs, prefixedFiles)
}

func resolveStagingPayloadSource(stagingClean string, summary *ValidatedTorrentInfo) (string, string, error) {
	if !summary.HasV2 {
		stagingSource := filepath.Join(stagingClean, summary.BestName)
		return stagingSource, summary.BestName, nil
	}

	verifyFilesUnderRoot := func(root string) bool {
		rootInfo, rerr := os.Lstat(root)
		if rerr != nil || rootInfo.Mode()&os.ModeSymlink != 0 || !rootInfo.IsDir() {
			return false
		}
		seenNonEmpty := false
		for _, f := range summary.Files {
			p := filepath.Join(root, f.TreeRel)
			linfo, err := os.Lstat(p)
			if f.Length == 0 {
				if err == nil {
					if linfo.Mode()&os.ModeSymlink != 0 || !linfo.Mode().IsRegular() || linfo.Size() != 0 {
						return false
					}
				} else if !os.IsNotExist(err) {
					return false
				}
				continue
			}
			if err != nil || linfo.Mode()&os.ModeSymlink != 0 || !linfo.Mode().IsRegular() || linfo.Size() != f.Length {
				return false
			}
			seenNonEmpty = true
		}
		return seenNonEmpty
	}

	searchBase := stagingClean
	if !summary.HasV1 {
		payloadDir := filepath.Join(stagingClean, v2PayloadDirName)
		if pInfo, err := os.Lstat(payloadDir); err == nil {
			if pInfo.Mode()&os.ModeSymlink != 0 || !pInfo.IsDir() {
				return "", "", fmt.Errorf("v2 스테이징 데이터 경로가 안전하지 않습니다")
			}
			searchBase = payloadDir
		} else if !os.IsNotExist(err) {
			return "", "", fmt.Errorf("v2 스테이징 데이터 경로 확인 실패: %w", err)
		}
	}

	var layoutRoot string
	if summary.RawInfoBestName != "" {
		candidatePrefixed := filepath.Join(searchBase, summary.RawInfoBestName)
		if verifyFilesUnderRoot(candidatePrefixed) {
			layoutRoot = candidatePrefixed
		}
	}
	if layoutRoot == "" && verifyFilesUnderRoot(searchBase) {
		layoutRoot = searchBase
	}
	if layoutRoot == "" {
		return "", "", fmt.Errorf("다운로드된 v2 파일 트리를 스테이징에서 검증할 수 없습니다")
	}

	// Single file at tree root (handles single tree file even when info.name differs or is empty)
	if len(summary.Files) == 1 && len(summary.Files[0].PathParts) == 1 {
		publishName, err := sanitizeSingleName(summary.Files[0].PathParts[0])
		if err != nil || isReservedInternalName(publishName) {
			return "", "", fmt.Errorf("안전하지 않은 단일 출력 파일 이름입니다: %q", summary.Files[0].PathParts[0])
		}
		return filepath.Join(layoutRoot, summary.Files[0].TreeRel), publishName, nil
	}

	// Check if all files share a single top-level directory in file tree
	firstTop := summary.Files[0].PathParts[0]
	sharedTopDir := len(summary.Files[0].PathParts) >= 2
	if sharedTopDir {
		for _, f := range summary.Files[1:] {
			if len(f.PathParts) < 2 || f.PathParts[0] != firstTop {
				sharedTopDir = false
				break
			}
		}
	}

	if sharedTopDir {
		topName, err := sanitizeSingleName(firstTop)
		if err != nil || isReservedInternalName(topName) {
			return "", "", fmt.Errorf("안전하지 않은 최상위 디렉토리 이름입니다: %q", firstTop)
		}
		if layoutRoot == searchBase || topName == summary.RawInfoBestName {
			return filepath.Join(layoutRoot, topName), topName, nil
		}
		return layoutRoot, summary.BestName, nil
	}

	// Rootless multi-file BEP 52
	if layoutRoot != searchBase {
		return layoutRoot, summary.BestName, nil
	}
	if searchBase != stagingClean {
		if err := cleanupInternalDBFilesInPayloadDir(searchBase); err != nil {
			return "", "", err
		}
		return searchBase, summary.BestName, nil
	}

	bundleDir := filepath.Join(stagingClean, ".ht_publish_bundle")
	if err := os.Mkdir(bundleDir, 0755); err != nil {
		return "", "", fmt.Errorf("루트 없는 v2 출력 묶음 폴더 생성 실패: %w", err)
	}
	var movedOrder []string
	movedTops := make(map[string]bool)
	rollbackMoves := func() {
		for i := len(movedOrder) - 1; i >= 0; i-- {
			top := movedOrder[i]
			_ = unix.RenamexNp(filepath.Join(bundleDir, top), filepath.Join(stagingClean, top), unix.RENAME_EXCL)
		}
		_ = os.Remove(bundleDir)
	}
	for _, f := range summary.Files {
		top := f.PathParts[0]
		if movedTops[top] {
			continue
		}
		if isReservedInternalName(top) {
			rollbackMoves()
			return "", "", fmt.Errorf("예약된 내부 파일 이름과 충돌합니다: %s", top)
		}
		src := filepath.Join(stagingClean, top)
		dst := filepath.Join(bundleDir, top)
		if err := unix.RenamexNp(src, dst, unix.RENAME_EXCL); err != nil {
			rollbackMoves()
			return "", "", fmt.Errorf("루트 없는 v2 출력 항목 이동 실패: %w", err)
		}
		movedTops[top] = true
		movedOrder = append(movedOrder, top)
	}
	return bundleDir, summary.BestName, nil
}
