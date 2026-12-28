#!/usr/bin/env -S python3 -I
"""go-with-partial-receipts.sh에 GO_BINARY로 끼우는 Go 빌드 재사용기.

`build`만 가로채고 나머지 go 명령은 그대로 넘긴다. 래퍼가 패치를 적용한 작업 폴더에서 불리므로,
실제로 컴파일될 소스·의존 파일·go.mod/go.sum·환경·도구의 지문이 직전 성공과 모두 같고
캐시 산출물의 SHA-256이 일치할 때만 재사용한다. 캐시 산출물은 서명하지 않고 복사본만 앱에 넣는다.
"""
import json
import os
import subprocess
import sys
import types

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import swift_cache  # noqa: E402  (재사용 기록·검증·실패 로그를 함께 쓴다)

NAME = "HTTTorrentHelper"
FILE_KEYS = ("GoFiles", "CgoFiles", "CFiles", "CXXFiles", "MFiles", "HFiles", "FFiles", "SFiles",
             "SwigFiles", "SwigCXXFiles", "SysoFiles", "EmbedFiles")
# 실행할 때마다 임시 폴더 경로가 달라지는 항목(CGO를 끄므로 GOGCCFLAGS는 결과와 무관하다).
VOLATILE_ENV = ("GOGCCFLAGS", "GOMOD")


def module_identity(module):
    if not module:
        return None
    identity = {key: module.get(key) for key in ("Path", "Version", "Main", "GoVersion")}
    identity["Replace"] = module_identity(module.get("Replace"))
    return identity


def fingerprint(go, arguments):
    """arguments는 -o와 출력 경로를 뺀 `build` 인자."""
    environment = json.loads(subprocess.check_output([go, "env", "-json"]))
    for key in VOLATILE_ENV:
        environment.pop(key, None)
    listing = subprocess.check_output([go, "list", "-deps", "-json"] + arguments[1:]).decode()
    decoder = json.JSONDecoder()
    packages, position = {}, 0
    while position < len(listing.rstrip()):
        package, position = decoder.raw_decode(listing, position)
        while position < len(listing) and listing[position].isspace():
            position += 1
        directory = package.get("Dir", "")
        files = [name for key in FILE_KEYS for name in package.get(key) or []]
        # -pgo=auto는 main 패키지의 default.pgo를 읽는다.
        if package.get("Name") == "main" and os.path.isfile(os.path.join(directory, "default.pgo")):
            files.append("default.pgo")
        packages[package["ImportPath"]] = {
            "module": module_identity(package.get("Module")),
            "files": {name: swift_cache.file_sha(os.path.join(directory, name)) for name in files},
        }
    engine = os.environ["HTT_GO_ENGINE_DIR"]
    tools = [go, os.path.join(environment["GOROOT"], "bin", "go"), os.path.abspath(__file__), swift_cache.__file__,
             os.path.join(engine, "go-with-partial-receipts.sh")]
    return {
        "arguments": arguments,
        "version": subprocess.check_output([go, "version"], text=True),
        "environment": environment,
        "godebug": os.environ.get("GODEBUG"),
        "tools": {os.path.realpath(path): swift_cache.file_sha(path) for path in tools},
        "trees": {path: swift_cache.tree_sha(path) for path in (
            environment["GOTOOLDIR"],
            os.path.join(environment["GOROOT"], "pkg", "include"),
            os.path.join(engine, "patches"),
        )},
        # 작업 폴더의 go.mod에는 래퍼가 넣은 replace까지 반영돼 있다.
        "modfiles": {name: swift_cache.file_sha(name) for name in ("go.mod", "go.sum")},
        "packages": packages,
    }


def main(argv):
    go = os.environ["HTT_REAL_GO"]
    if not argv or argv[0] != "build":
        os.execv(go, [go] + argv)
    split = argv.index("-o")
    cache_dir = os.environ["HTT_GO_CACHE_DIR"]
    cached = os.path.join(cache_dir, "bin", NAME)
    options = types.SimpleNamespace(
        name=NAME, cache_dir=cache_dir, output=[cached], install=argv[split + 1],
        root=os.environ["HTT_ROOT"], failure_log=os.environ["HTT_FAILURE_LOG"])
    arguments = argv[:split] + argv[split + 2:]

    try:
        inputs = fingerprint(go, arguments)
    except subprocess.CalledProcessError as error:
        swift_cache.record_failure(options, "", error.returncode)
        return 1
    # CGO를 켜면 C 컴파일러·헤더가 지문에 없으므로 재사용하지 않는다.
    cacheable = inputs["environment"].get("CGO_ENABLED") == "0"
    if cacheable and swift_cache.reusable(options, inputs):
        swift_cache.install(options)
        print(f"    재사용: {NAME} (소스·의존·환경·도구·출력 일치)", flush=True)
        return 0

    swift_cache.stamp_path(options).unlink(missing_ok=True)
    os.makedirs(os.path.dirname(cached), exist_ok=True)
    # go build는 build ID가 같은 기존 출력을 다시 쓰지 않을 수 있어, 변조된 캐시가 남지 않게 지운다.
    if os.path.lexists(cached):
        os.remove(cached)
    print(f"    컴파일: {NAME}", flush=True)
    result = subprocess.run([go] + arguments[:-1] + ["-o", cached, arguments[-1]])
    if result.returncode != 0:
        swift_cache.record_failure(options, "", result.returncode)
        return result.returncode
    if cacheable:
        if fingerprint(go, arguments) == inputs:
            swift_cache.write_stamp(options, inputs)
        else:
            print(f"경고: 컴파일 중 입력이 바뀌어 {NAME} 결과를 재사용 대상으로 기록하지 않습니다.", file=sys.stderr)
    swift_cache.install(options)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
