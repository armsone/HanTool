#!/usr/bin/env python3
"""선별 보존 도구. 사용: keep.py preserve|verify|dryrun|apply  /  keep.py restore <manifest.json.gz> <새 대상 경로>"""
import os, sys, stat, json, gzip, hashlib, base64, ctypes, subprocess, shutil, re, time, glob, collections
from concurrent.futures import ThreadPoolExecutor

HOME = os.path.expanduser('~')
HERE = os.path.dirname(os.path.abspath(__file__))
NAME = 'selected-preservation-20261224'
PROJECTS = ['HanTool', 'Hana', 'HanClip', 'HanClip-Android', 'NasFinder', 'NasFinder-Android']
umask_old = os.umask(0o077)

def main_dir(p): return f'{HOME}/git/{p}'
def store_of(p): return f'{main_dir(p)}/.git/{NAME}'

def project(root):
    low = root.lower()
    if 'nasfinder-android' in low or 'left-preview' in low or ('nasfinder-' in low and low.endswith('/android')): return 'NasFinder-Android'
    if 'hanclip-android' in low: return 'HanClip-Android'
    if 'nasfinder' in low: return 'NasFinder'
    if 'hanclip' in low: return 'HanClip'
    if 'hana-nearby' in low or low.endswith('/hana'): return 'Hana'
    if any(k in low for k in ('hantool', 'han-release-candidate', 'hanbra-hasa-quota')) or low.endswith('/.paused-work'): return 'HanTool'
    raise RuntimeError('프로젝트를 판단할 수 없음: ' + root)

TARGETS_SHA = '1653a611cdea001695b33c156f4e710d1a8e1a064ccb6e4c916b60e0d5a1292b'

def guard(root):
    mains = [main_dir(p) for p in PROJECTS]
    if any(root == m or m.startswith(root + '/') for m in mains) or '/' + NAME in root or '/.git/' in root + '/' or os.path.realpath(root) != root and os.path.exists(root):
        raise RuntimeError('보호 경로가 대상에 있음: ' + root)

def targets():
    if TARGETS_SHA and sha256(HERE + '/targets.tsv') != TARGETS_SHA: raise RuntimeError('targets.tsv 가 바뀜')
    out = []
    for i, l in enumerate(x for x in open(HERE + '/targets.tsv') if x.strip()):
        kind, root = l.rstrip('\n').split('\t')
        guard(root); project(root)
        out.append((i, kind, root))
    return out

def git(repo, *a, inp=None, check=True):
    r = subprocess.run(['git', '-c', 'core.hooksPath=/dev/null', '-C', repo, *a], input=inp, capture_output=True)
    if check and r.returncode: raise RuntimeError(f'git {a[0]} 실패 {repo}: {r.stderr.decode()[:300]}')
    return r

# ---------- 파일 시스템 ----------
libc = ctypes.CDLL(None, use_errno=True)
libc.listxattr.restype = libc.getxattr.restype = ctypes.c_ssize_t
libc.getxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
libc.setxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
libc.clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
NOFOLLOW = 1
IGNORED_XATTR = {'com.apple.provenance'}

def xattrs(path):
    p = os.fsencode(path)
    n = libc.listxattr(p, None, 0, NOFOLLOW)
    if n < 0: raise OSError(ctypes.get_errno(), 'listxattr', path)
    if n == 0: return {}
    buf = ctypes.create_string_buffer(n)
    n = libc.listxattr(p, buf, n, NOFOLLOW)
    out = {}
    for name in buf.raw[:n].split(b'\0'):
        if not name or name.decode() in IGNORED_XATTR: continue
        m = libc.getxattr(p, name, None, 0, 0, NOFOLLOW)
        if m < 0: raise OSError(ctypes.get_errno(), 'getxattr', path)
        v = ctypes.create_string_buffer(max(m, 1))
        m = libc.getxattr(p, name, v, m, 0, NOFOLLOW)
        out[name.decode()] = base64.b64encode(v.raw[:m]).decode()
    return out

def set_xattrs(path, d):
    for k, v in d.items():
        b = base64.b64decode(v)
        if libc.setxattr(os.fsencode(path), k.encode(), b, len(b), 0, NOFOLLOW): raise OSError(ctypes.get_errno(), 'setxattr ' + k, path)

def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb', buffering=0) as f:
        while b := f.read(1 << 20): h.update(b)
    return h.hexdigest()

def walk(root):
    yield '.', root, os.lstat(root)
    stack = ['']
    while stack:
        rel = stack.pop()
        for e in sorted(os.scandir(os.path.join(root, rel) if rel else root), key=lambda e: e.name):
            r = rel + '/' + e.name if rel else e.name
            st = e.stat(follow_symlinks=False)
            yield r, e.path, st
            if stat.S_ISDIR(st.st_mode): stack.append(r)

def scan(root):
    """해시 없이 현재 상태만. 변경 감지용."""
    return {r: (stat.S_IFMT(s.st_mode), stat.S_IMODE(s.st_mode), 0 if stat.S_ISDIR(s.st_mode) else s.st_size,
                0 if stat.S_ISDIR(s.st_mode) else s.st_mtime_ns) for r, p, s in walk(root)}

def regen(rel): return None   # 검토 반영: 빌드 중간물·의존성도 모두 보존
RAWEXT = {'.mp4', '.mov', '.apk', '.aab', '.dmg', '.zip', '.ipa', '.pkg', '.png', '.jpg', '.jpeg', '.gz', '.xz', '.pack', '.heic', '.mp3'}

# ---------- 보존 ----------
def obj_path(store, h): return f'{store}/objects/{h[:2]}/{h}'

def put_object(store, src, h, ext):
    dst = obj_path(store, h)
    if os.path.exists(dst) or os.path.exists(dst + '.zst'): return
    os.makedirs(os.path.dirname(dst), mode=0o700, exist_ok=True)
    tmp = dst + '.tmp'
    if os.path.lexists(tmp): os.unlink(tmp)
    size = os.path.getsize(src)
    if size > 4096 and ext not in RAWEXT:
        subprocess.run(['zstd', '-q', '-f', '-10', '-o', tmp, '--', src], check=True)
        if os.path.getsize(tmp) < size * 0.92:
            os.chmod(tmp, 0o600); os.rename(tmp, dst + '.zst'); return
        os.unlink(tmp)
    if libc.clonefile(os.fsencode(src), os.fsencode(tmp), NOFOLLOW): raise OSError(ctypes.get_errno(), 'clonefile', src)
    os.chflags(tmp, 0); os.chmod(tmp, 0o600)
    for k in xattrs(tmp): libc.removexattr(os.fsencode(tmp), k.encode(), NOFOLLOW)
    os.rename(tmp, dst)

def remote_blobs(p):
    repo = main_dir(p)
    lst = git(repo, 'rev-list', '--objects', 'refs/remotes/origin/main').stdout.split(b'\n')
    ids = b'\n'.join(l[:40] for l in lst if l)
    out = git(repo, 'cat-file', '--batch-check=%(objectname) %(objecttype)', inp=ids).stdout.decode().split('\n')
    return {l.split()[0] for l in out if l.endswith(' blob')}, {l[:40].decode() for l in lst if l}

def capture(store, root, blobs, extra_how=None):
    rows, inodes = [], {}
    items = list(walk(root))
    def one(it):
        rel, path, st = it
        m = st.st_mode
        row = {'p': rel, 'mode': stat.S_IMODE(m), 'mtime': st.st_mtime_ns, 'uid': st.st_uid, 'gid': st.st_gid, 'flags': st.st_flags, 'x': xattrs(path)}
        if stat.S_ISDIR(m): row['t'] = 'd'
        elif stat.S_ISLNK(m): row['t'] = 'l'; row['link'] = os.readlink(path)
        elif stat.S_ISREG(m):
            row['t'] = 'f'; row['size'] = st.st_size; row['ino'] = st.st_ino if st.st_nlink > 1 else None
        else: raise RuntimeError('지원하지 않는 파일 형식 ' + path)
        if row['t'] != 'd':
            how = (extra_how(rel) if extra_how else None) or regen(rel)
            if how: row['how'] = how
        if row['t'] == 'f': row['sha'] = h = sha256(path)
        if row['t'] == 'f' and 'how' not in row:
            if st.st_size < 50_000_000 and blobs:
                data = open(path, 'rb').read()
                oid = hashlib.sha1(b'blob %d\0' % len(data) + data).hexdigest()
                if oid in blobs: row['git'] = oid
            if 'git' not in row: put_object(store, path, h, os.path.splitext(rel)[1].lower())
        return row
    # 같은 내용의 동시 저장 충돌을 피하려고 파일은 순차 처리
    return [one(it) for it in items]

def write_manifest(path, data):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    with gzip.open(path + '.tmp', 'wt') as f: json.dump(data, f)
    os.rename(path + '.tmp', path)

def read_manifest(path):
    with gzip.open(path, 'rt') as f: return json.load(f)

def mpath(p, i, suffix=''): return f'{store_of(p)}/manifests/{i:02d}{suffix}.json.gz'

def admin_dir(wt):
    t = open(wt + '/.git').read().strip()
    assert t.startswith('gitdir: ')
    return t[8:]

def pack(repo, ids, prefix):
    os.makedirs(os.path.dirname(prefix), mode=0o700, exist_ok=True)
    for old in glob.glob(prefix + '-*'): os.unlink(old)
    if not ids: return None
    h = git(repo, 'pack-objects', '-q', prefix, inp=('\n'.join(sorted(ids)) + '\n').encode()).stdout.decode().strip()
    return f'{prefix}-{h}.pack'

def existing(repo, ids):
    out = git(repo, 'cat-file', '--batch-check=%(objectname)', inp=('\n'.join(ids) + '\n').encode()).stdout.decode().split('\n')
    return {l for l in out if l and not l.endswith('missing')}

def worktree_git(p, i, wt, remote_objs):
    repo, adm = main_dir(p), admin_dir(wt)
    assert os.path.dirname(adm) == f'{repo}/.git/worktrees', f'다른 저장소의 작업 트리: {wt}'
    head = git(wt, 'rev-parse', 'HEAD').stdout.decode().strip()
    branch = git(wt, 'symbolic-ref', '-q', 'HEAD', check=False).stdout.decode().strip()
    ids = {head}
    for f in ['ORIG_HEAD', 'FETCH_HEAD', 'MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REBASE_HEAD', 'logs/HEAD']:
        if os.path.isfile(f'{adm}/{f}'): ids |= set(re.findall(r'\b[0-9a-f]{40}\b', open(f'{adm}/{f}', errors='replace').read()))
    for r in git(wt, 'for-each-ref', '--format=%(objectname)', 'refs/worktree', 'refs/bisect', 'refs/rewritten').stdout.decode().split(): ids.add(r)
    ids.discard('0' * 40)
    index_ids = {l.split()[1] for l in git(wt, 'ls-files', '-s').stdout.decode(errors='surrogateescape').split('\n') if l and not l.startswith('160000')}
    ids = existing(repo, sorted(ids)); index_ids = existing(repo, sorted(index_ids)) if index_ids else set()
    listed = git(repo, 'rev-list', '--objects', '--stdin', inp=('\n'.join(sorted(ids)) + '\n^refs/remotes/origin/main\n').encode()).stdout.decode(errors='replace').split('\n')
    need = ({l[:40] for l in listed if l} | index_ids) - remote_objs
    pk = pack(repo, need, f'{store_of(p)}/gitmeta/{i:02d}')
    status = git(wt, '--no-optional-locks', 'status', '--porcelain', '-z', '-uall', '--no-renames').stdout.decode(errors='surrogateescape')
    return {'admin': adm, 'head': head, 'branch': branch, 'pack': pk and os.path.relpath(pk, store_of(p)), 'objects': sorted(need),
            'status': [x for x in status.split('\0') if x]}

def standalone_git(p, i, repo_dir, remote_objs):
    allobj = {l.split()[0] for l in git(repo_dir, 'cat-file', '--batch-all-objects', '--batch-check').stdout.decode().split('\n') if l}
    need = allobj - remote_objs
    pk = pack(repo_dir, need, f'{store_of(p)}/gitmeta/{i:02d}-repo')
    return {'pack': pk and os.path.relpath(pk, store_of(p)), 'all': len(allobj), 'need': len(need), 'objects': sorted(need), 'allobjects': sorted(allobj)}

def preserve():
    cache = {}
    for i, kind, root in targets():
        p = project(root); store = store_of(p)
        if os.path.exists(mpath(p, i)): continue
        if not os.path.isdir(root) or os.path.islink(root): raise RuntimeError('대상 없음/링크: ' + root)
        if p not in cache: cache[p] = remote_blobs(p)
        blobs, objs = cache[p]
        meta = {'index': i, 'kind': kind, 'root': root, 'project': p, 'base_commit': git(main_dir(p), 'rev-parse', 'refs/remotes/origin/main').stdout.decode().strip()}
        extra = None
        repo_full = root + '/HanTool-repo-full'
        if os.path.isdir(repo_full + '/.git'):
            meta['standalone'] = standalone_git(p, i, repo_full, objs)
            extra = lambda rel: 'git-object-in-pack' if rel.startswith('HanTool-repo-full/.git/objects/') and not rel.startswith('HanTool-repo-full/.git/objects/info/') else None
        if kind == 'wt':
            meta['wt'] = worktree_git(p, i, root, objs)
            write_manifest(mpath(p, i, '-admin'), {'root': meta['wt']['admin'], 'project': p, 'rows': capture(store, meta['wt']['admin'], None)})
        meta['rows'] = capture(store, root, blobs, extra)
        write_manifest(mpath(p, i), meta)
        print(i, p, len(meta['rows']), root, flush=True)
    for p in PROJECTS:
        if os.path.isdir(store_of(p)):
            shutil.copyfile(os.path.abspath(__file__), store_of(p) + '/keep.py')
            shutil.copyfile(HERE + '/targets.tsv', store_of(p) + '/targets.tsv')
            open(store_of(p) + '/README.md', 'w').write(README)
    print('preserve 완료')

README = """# 구버전 선별 보존 (2026-12-24)
Git에 올라가지 않는 .git 내부 보관소입니다. 삭제하지 마세요. 민감 자료가 있을 수 있어 0700을 유지합니다.

- objects/   : 내용(sha256)별 파일 1개. .zst 는 zstd 압축
- manifests/ : 대상 폴더별 경로·권한·시간·xattr·링크·하드링크 목록. NN-admin 은 git worktree 관리 자료
- gitmeta/   : origin/main 에 없는 git 객체 pack
- latest-artifacts/ : 구버전 폴더에만 있던 최신 산출물 원본

## 복원
    python3 keep.py restore manifests/NN.json.gz /새/빈/경로
`how` 가 붙은 항목(다시 만들 수 있는 빌드 중간물)은 복원되지 않고 목록만 남습니다.
`git` 이 붙은 항목은 이 저장소(또는 GitHub 새 복제본)의 origin/main 객체에서 꺼냅니다.

### git worktree 되살리기
1. manifest 의 wt.head / wt.branch 확인. 필요하면 `git index-pack --stdin < gitmeta/NN-*.pack`
2. `git worktree add --no-checkout <경로> <브랜치 또는 head>`
3. `python3 keep.py restore manifests/NN.json.gz <빈 임시 경로>` 후 .git 파일을 뺀 내용을 작업 트리로 옮김
4. manifests/NN-admin 을 복원해 index, logs/HEAD, ORIG_HEAD 를 .git/worktrees/<이름>/ 에 복사

### 독립 저장소(HanTool-repo-full)
복원 후 gitmeta/NN-repo-*.pack 을 `git -C <복원경로>/HanTool-repo-full index-pack --stdin` 으로 넣고
`git fetch <기본 HanTool 폴더 또는 GitHub> main` 을 실행합니다.
"""

# ---------- 복원 ----------
def chgrp(path, gid):
    try: os.chown(path, -1, gid, follow_symlinks=False)
    except PermissionError: pass   # 소속하지 않은 그룹(wheel)은 일반 계정으로 지정 불가

def restore(manifest, dest, store=None, repo=None):
    m = read_manifest(manifest) if isinstance(manifest, str) else manifest
    store = store or store_of(m['project']); repo = repo or main_dir(m['project'])
    links, dirs = {}, []
    cat = subprocess.Popen(['git', '-C', repo, 'cat-file', '--batch'], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    for r in sorted(m['rows'], key=lambda r: (r['p'] != '.', r['p'])):
        path = dest if r['p'] == '.' else os.path.join(dest, r['p'])
        if r['t'] == 'd':
            if not os.path.isdir(path): os.makedirs(path, 0o700)
            else: os.chmod(path, 0o700)
            dirs.append((path, r)); continue
        if r.get('how'): continue
        if os.path.lexists(path): os.unlink(path)
        if r['t'] == 'l':
            os.symlink(r['link'], path); os.chmod(path, r['mode'], follow_symlinks=False)
        elif r.get('ino') and r['ino'] in links:
            os.link(links[r['ino']], path); continue
        else:
            if 'git' in r:
                cat.stdin.write((r['git'] + '\n').encode()); cat.stdin.flush()
                head = cat.stdout.readline().split()
                data = cat.stdout.read(int(head[2])); cat.stdout.read(1)
                with open(path, 'wb') as f: f.write(data)
            else:
                o = obj_path(store, r['sha'])
                if os.path.exists(o):
                    if libc.clonefile(os.fsencode(o), os.fsencode(path), 0): raise OSError(ctypes.get_errno(), 'clonefile', path)
                else: subprocess.run(['zstd', '-q', '-d', '-o', path, '--', o + '.zst'], check=True)
            os.chmod(path, 0o600)
            if r.get('ino'): links[r['ino']] = path
        set_xattrs(path, r['x'])
        chgrp(path, r['gid'])
        os.chmod(path, r['mode'], follow_symlinks=False)
        os.utime(path, ns=(r['mtime'], r['mtime']), follow_symlinks=False)
        if r['flags'] & stat.UF_HIDDEN: os.chflags(path, stat.UF_HIDDEN, follow_symlinks=False)
    cat.stdin.close(); cat.wait()
    for path, r in sorted(dirs, key=lambda d: -len(d[0])):
        set_xattrs(path, r['x']); chgrp(path, r['gid']); os.chmod(path, r['mode'])
        os.utime(path, ns=(r['mtime'], r['mtime']))
        if r['flags'] & stat.UF_HIDDEN: os.chflags(path, stat.UF_HIDDEN)

def compare(m, a, b):
    """원본 a 와 복원본 b 를 직접 대조. 문제 목록 반환."""
    bad, ga, gb = [], collections.defaultdict(set), collections.defaultdict(set)
    want = {r['p']: r for r in m['rows']}
    now = {r: (p, s) for r, p, s in walk(a)}
    if set(now) != set(want): bad.append(('목록 다름', len(set(now) ^ set(want))))
    for rel, r in want.items():
        if r.get('how'): continue
        if rel not in now: continue
        pa, sa = now[rel]; pb = b if rel == '.' else os.path.join(b, rel)
        try: sb = os.lstat(pb)
        except OSError: bad.append(('없음', rel)); continue
        if sa.st_mode != sb.st_mode: bad.append(('mode', rel))
        if xattrs(pa) != xattrs(pb): bad.append(('xattr', rel))
        if sa.st_mtime_ns != sb.st_mtime_ns: bad.append(('mtime', rel))
        if r['t'] == 'l' and os.readlink(pa) != os.readlink(pb): bad.append(('link', rel))
        if r['t'] == 'f':
            if sa.st_size != sb.st_size or sha256(pa) != sha256(pb): bad.append(('내용', rel))
            if sa.st_nlink > 1: ga[sa.st_ino].add(rel)
            if sb.st_nlink > 1: gb[sb.st_ino].add(rel)
    norm = lambda g: sorted(sorted(s) for s in g.values() if len(s) > 1)
    if norm(ga) != norm(gb): bad.append(('hardlink', ''))
    return bad

def rm_tree(path):
    root = os.path.abspath(path)
    def fix(fn, p, exc):
        # 대상 안쪽의 링크가 아닌 폴더 권한만 조정한다
        d = os.path.dirname(p)
        if not (d == root or d.startswith(root + '/')) or os.path.islink(d): raise exc
        os.chmod(d, 0o700)
        if os.path.isdir(p) and not os.path.islink(p): os.chmod(p, 0o700); shutil.rmtree(p, onexc=fix)
        else: fn(p)
    shutil.rmtree(path, onexc=fix)

def codesign_ok(app):
    return subprocess.run(['codesign', '--verify', '--deep', '--strict', app], capture_output=True).returncode == 0

def verify(only=None):
    res_path = HERE + '/verify.json'
    res = json.load(open(res_path)) if os.path.exists(res_path) else {}
    for i, kind, root in targets():
        p = project(root); store = store_of(p)
        if str(i) in res and res[str(i)]['ok']: continue
        m = read_manifest(mpath(p, i))
        tmpbase = f'{store}/verify-tmp'
        if os.path.exists(tmpbase): rm_tree(tmpbase)
        os.makedirs(tmpbase, mode=0o700)
        bad = []; signed = [0, 0]
        dest = tmpbase + '/t'
        restore(m, dest); bad += compare(m, root, dest)
        for r in m['rows']:
            if r['t'] == 'd' and r['p'].endswith('.app') or (r['p'] == '.' and root.endswith('.app')):
                a = root if r['p'] == '.' else f'{root}/{r["p"]}'; b = dest if r['p'] == '.' else f'{dest}/{r["p"]}'
                if codesign_ok(a):
                    signed[0] += 1
                    if codesign_ok(b): signed[1] += 1
                    else: bad.append(('codesign', r['p']))
        if 'wt' in m:
            am = read_manifest(mpath(p, i, '-admin')); ad = tmpbase + '/a'
            restore(am, ad); bad += compare(am, am['root'], ad)
            if m['wt']['pack']: git(main_dir(p), 'verify-pack', f'{store}/{m["wt"]["pack"]}')
        if 'standalone' in m:
            sa = m['standalone']; src = root + '/HanTool-repo-full'; dst = dest + '/HanTool-repo-full'
            os.makedirs(dst + '/.git/objects/info', exist_ok=True); os.makedirs(dst + '/.git/objects/pack', exist_ok=True)
            if sa['pack']:
                shutil.copyfile(f'{store}/{sa["pack"]}', dst + '/.git/objects/pack/pack-restore.pack')
                git(dst, 'index-pack', '.git/objects/pack/pack-restore.pack')
            open(dst + '/.git/objects/info/alternates', 'w').write(main_dir(p) + '/.git/objects\n')
            have = existing(dst, sa['allobjects'])
            if len(have) != sa['all']: bad.append(('standalone 객체 누락', sa['all'] - len(have)))
            q = ['rev-list', '--all', '--reflog', '--objects']
            a = git(src, *q, check=False); b = git(dst, *q, check=False)
            ids = lambda r: sorted(l[:40] for l in r.stdout.split(b'\n') if l)
            if a.returncode != b.returncode or ids(a) != ids(b): bad.append(('standalone rev-list', ''))
        rm_tree(tmpbase)
        cnt = collections.Counter(('how:' + r['how']) if r.get('how') else ('git' if 'git' in r else r['t']) for r in m['rows'])
        res[str(i)] = {'ok': not bad, 'root': root, 'rows': len(m['rows']), 'count': cnt, 'codesign': signed, 'bad': bad[:20], 'nbad': len(bad)}
        json.dump(res, open(res_path, 'w'), indent=0, ensure_ascii=False)
        print(i, 'OK' if not bad else f'문제 {len(bad)} {collections.Counter(b[0] for b in bad)}', signed, root, flush=True)
    print('verify 완료', sum(v['ok'] for v in res.values()), '/', len(targets()))

# ---------- 삭제 ----------
def open_paths():
    r = subprocess.run(['lsof', '-w', '-F', 'pn', '-u', str(os.getuid())], capture_output=True)
    out, pid = [], None
    if f'p{os.getpid()}\n'.encode() not in r.stdout: raise RuntimeError('lsof 실패: 삭제하지 않음')
    for l in r.stdout.decode(errors='replace').split('\n'):
        if l.startswith('p'): pid = int(l[1:])
        elif l.startswith('n/') and pid != os.getpid(): out.append(l[1:])
    ps = subprocess.run(['ps', '-axo', 'command'], capture_output=True).stdout.decode(errors='replace')
    return out, ps

def manifest_state(m):
    return {r['p']: ({'d': stat.S_IFDIR, 'f': stat.S_IFREG, 'l': stat.S_IFLNK}[r['t']], r['mode'],
                     0 if r['t'] == 'd' else (r['size'] if r['t'] == 'f' else len(os.fsencode(r['link']))),
                     0 if r['t'] == 'd' else r['mtime']) for r in m['rows']}

def changed(m, root):
    """보존 당시와 다른 항목 수. 내용 해시·링크·xattr·권한·새 파일까지 확인."""
    cur, old = scan(root), manifest_state(m)
    n = len({k for k in set(cur) | set(old) if cur.get(k) != old.get(k)})
    if n: return n
    def diff(r):
        path = root if r['p'] == '.' else os.path.join(root, r['p'])
        if xattrs(path) != r['x']: return 1
        if r['t'] == 'l': return int(os.readlink(path) != r['link'])
        if r['t'] == 'f': return int(sha256(path) != r['sha'])
        return 0
    with ThreadPoolExecutor(8) as ex: return sum(ex.map(diff, m['rows']))

def check(i, root, opened):
    p = project(root)
    if not os.path.isdir(root) or os.path.islink(root) or os.path.realpath(root) != root: return '대상 없음/링크 경로'
    v = json.load(open(HERE + '/verify.json')).get(str(i))
    if not v or not v['ok'] or v['root'] != root: return '복원 검증 미통과'
    m = read_manifest(mpath(p, i))
    if any(o == root or o.startswith(root + '/') for o in opened[0]): return '사용 중(열린 파일/실행 중)'
    if re.search(re.escape(root) + r'''(/|\s|$|["'])''', opened[1], re.M): return '사용 중(프로세스 인자)'
    n = changed(m, root)
    if n: return f'보존 후 변경됨 {n}건'
    if 'wt' in m:
        adm = m['wt']['admin']
        if os.path.exists(adm + '/locked'): return '잠긴 작업 트리'
        if git(root, 'rev-parse', 'HEAD').stdout.decode().strip() != m['wt']['head']: return 'HEAD 변경'
        if changed(read_manifest(mpath(p, i, '-admin')), adm): return 'git 관리 자료(index/reflog 등) 변경'
    return None

def recover(i, root):
    p = project(root); m = read_manifest(mpath(p, i))
    known = {r['p'] for r in m['rows']}
    if os.path.isdir(root):   # 정리 중에 생긴(HEAD 에서 되살아난) 항목을 먼저 없애 삭제 상태까지 되돌림
        for rel, path, st in sorted(walk(root), key=lambda x: -len(x[0])):
            if rel != '.' and rel not in known:
                if stat.S_ISDIR(st.st_mode): os.rmdir(path)
                else: os.unlink(path)
    restore(m, root)
    am = read_manifest(mpath(p, i, '-admin'))
    restore(am, am['root'])

def remove_worktree(i, root):
    p = project(root); repo = main_dir(p); m = read_manifest(mpath(p, i))
    known = {r['p'] for r in m['rows']}
    for _ in range(3):
        st = [x for x in git(root, 'status', '--porcelain', '-z', '-uall', '--no-renames').stdout.decode(errors='surrogateescape').split('\0') if x]
        if not st: break
        tracked = []
        for e in st:
            code, rel = e[:2], e[3:]
            if code == '??':
                path = os.path.join(root, rel.rstrip('/'))
                if rel.rstrip('/') not in known: raise RuntimeError('보존 목록에 없는 미추적 항목')
                if os.path.isdir(path) and not os.path.islink(path): rm_tree(path)
                else: os.unlink(path)
            else: tracked.append(rel)
        if tracked:
            git(root, '--literal-pathspecs', 'restore', '--source=HEAD', '--staged', '--worktree', '--pathspec-from-file=-', '--pathspec-file-nul',
                inp='\0'.join(tracked).encode(errors='surrogateescape'))
    git(repo, 'worktree', 'remove', root)   # 강제 옵션 없음

def check_open(root):
    out, ps = open_paths()
    if any(o == root or o.startswith(root + '/') for o in out) or re.search(re.escape(root) + r'''(/|\s|$|["'])''', ps, re.M): return '사용 중(삭제 직전)'

def apply(dry):
    log = []; stop = False
    for i, kind, root in targets():
        if stop: why = '앞선 오류로 중단'
        else:
            why = check(i, root, open_paths())
            if why is None: why = check_open(root)   # 긴 해시 확인 뒤 삭제 직전에 한 번 더
        if why is None and not dry:
            try:
                if kind == 'wt': remove_worktree(i, root)
                else: rm_tree(root)
            except Exception as e:
                why = '제거 실패: ' + str(e)[:300]; stop = True
                try:
                    if kind == 'wt': recover(i, root); why += ' / 원상 복구함'
                    else: restore(mpath(project(root), i), root); why += ' / 원상 복구함'
                except Exception as e2: why += ' / 복구 실패: ' + str(e2)[:300]
            else:
                parent = os.path.dirname(root)   # 빈 컨테이너 폴더만
                if re.search(r'/(\.codex/worktrees/[^/]+|git/\.worktrees/nasfinder-[^/]+)$', parent):
                    if not os.listdir(parent): os.rmdir(parent)
        act = ('삭제 예정' if dry else '삭제') if why is None else '보존: ' + why
        log.append((i, kind, root, act))
        print(i, act, root, flush=True)
    with open(HERE + ('/dryrun.tsv' if dry else '/applied.tsv'), 'w') as f:
        for row in log: f.write('\t'.join(map(str, row)) + '\n')

if __name__ == '__main__':
    cmd = sys.argv[1]
    if cmd == 'preserve': preserve()
    elif cmd == 'verify': verify()
    elif cmd == 'dryrun': apply(True)
    elif cmd == 'apply':
        if not os.path.exists(HERE + '/approved'): sys.exit('approved 파일 없음')
        apply(False)
    elif cmd == 'restore':
        man = os.path.abspath(sys.argv[2]); dest = os.path.abspath(sys.argv[3])
        if os.path.exists(dest) and os.listdir(dest): sys.exit('대상이 비어 있지 않음')
        restore(man, dest)
        print('복원 완료', dest)
