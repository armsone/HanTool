#!/usr/bin/env python3
"""build.sh의 swiftc 단계 재사용기.

입력 소스·컴파일러·SDK·옵션·의존 모듈·출력 파일의 지문이 직전 성공 기록과 모두 같을 때만 건너뛴다.
기록이 없거나 하나라도 다르면 다시 컴파일한다. 실패하면 단계명과 swift 오류 줄만 로컬 0600 파일에 남긴다.
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

ERROR_LINE = re.compile(r"^(?:(?:\S.*?:\d+:\d+|<unknown>:0): )?(?:fatal )?error: |^clang: (?:fatal )?error: |^ld: |^Undefined symbols")
# 결과물을 바꾸지 않는 병렬도 옵션은 지문에서 뺀다.
PARALLEL_FLAGS = {"-enable-batch-mode"}
ENV_KEYS = ("DEVELOPER_DIR", "TOOLCHAINS", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET", "SWIFT_EXEC")


def parse(argv):
    split = argv.index("--")
    parser = argparse.ArgumentParser()
    parser.add_argument("--name", required=True)
    parser.add_argument("--root", required=True)
    parser.add_argument("--cache-dir", required=True)
    parser.add_argument("--failure-log", required=True)
    parser.add_argument("--output", action="append", required=True)
    parser.add_argument("--dep", action="append", default=[])
    parser.add_argument("--install", help="첫 번째 출력을 이 경로로 복사")
    parser.add_argument("--object-map", help="파일별 객체 출력 폴더 접두사")
    options = parser.parse_args(argv[:split])
    options.command = argv[split + 1:]
    return options


def file_sha(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def tree_sha(path):
    if os.path.isfile(path):
        return file_sha(path)
    if not os.path.isdir(path):
        raise SystemExit(f"오류: 의존 파일이 없습니다: {path}")
    entries = []
    for current, dirs, files in os.walk(path):
        for name in dirs + files:
            full = os.path.join(current, name)
            relative = os.path.relpath(full, path)
            if os.path.islink(full):
                entries.append((relative, "link", os.readlink(full)))
            elif os.path.isfile(full):
                entries.append((relative, "file", file_sha(full)))
    return hashlib.sha256(json.dumps(sorted(entries)).encode()).hexdigest()


def fingerprint(options):
    command = options.command
    arguments = []
    skip = False
    for argument in command:
        if skip:
            skip = False
        elif argument == "-j":
            skip = True
        elif argument not in PARALLEL_FLAGS:
            arguments.append(argument)
    compiler = os.path.realpath(subprocess.check_output(["xcrun", "-f", "swiftc"], text=True).strip())
    stat = os.stat(compiler)
    sdk = command[command.index("-sdk") + 1]
    return {
        "compiler": [compiler, stat.st_size, stat.st_mtime_ns,
                     subprocess.check_output(["xcrun", "swiftc", "--version"], text=True,
                                             stderr=subprocess.STDOUT)],
        "sdk": [os.path.realpath(sdk), file_sha(os.path.join(sdk, "SDKSettings.json"))],
        "environment": {key: os.environ.get(key) for key in ENV_KEYS},
        "arguments": arguments,
        "sources": {item: file_sha(item) for item in command if item.endswith(".swift") and os.path.isfile(item)},
        "dependencies": {item: tree_sha(item) for item in options.dep},
    }


def stamp_path(options):
    return pathlib.Path(options.cache_dir) / f"{options.name}.json"


def reusable(options, inputs):
    try:
        stamp = json.loads(stamp_path(options).read_text())
        return (stamp["inputs"] == inputs
                and sorted(stamp["outputs"]) == sorted(options.output)
                and all(file_sha(path) == sha for path, sha in stamp["outputs"].items()))
    except (OSError, ValueError, KeyError):
        return False


def write_stamp(options, inputs):
    path = stamp_path(options)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    stamp = {"inputs": inputs, "outputs": {item: file_sha(item) for item in options.output}}
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(stamp))
    os.replace(temporary, path)


def record_failure(options, text, status):
    home = os.path.expanduser("~")
    lines = []
    for line in text.splitlines():
        if ERROR_LINE.match(line):
            line = line.replace(options.root + "/", "").replace(home, "~")[:500]
            if line not in lines:
                lines.append(line)
    body = "".join(f"{line}\n" for line in lines[:100])
    # 병렬 단계가 함께 실패해도 섞이지 않게 한 번에 덧붙인다.
    descriptor = os.open(options.failure_log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        os.fchmod(descriptor, 0o600)
        os.write(descriptor, f"실패한 컴파일: {options.name} (종료 {status})\n{body}".encode())
    finally:
        os.close(descriptor)


def install(options):
    if options.install:
        os.makedirs(os.path.dirname(options.install), exist_ok=True)
        shutil.copy(options.output[0], options.install)


def main(argv):
    options = parse(argv)
    inputs = fingerprint(options)
    if reusable(options, inputs):
        install(options)
        print(f"    재사용: {options.name} (입력·도구·옵션·의존·출력 일치)", flush=True)
        return 0

    stamp_path(options).unlink(missing_ok=True)
    for output in options.output:
        os.makedirs(os.path.dirname(output), exist_ok=True)
    command = list(options.command)
    if options.object_map:
        prefix = pathlib.Path(options.object_map)
        object_dir = pathlib.Path(tempfile.mkdtemp(prefix=prefix.name, dir=prefix.parent))
        output_map = object_dir / "output-map.json"
        output_map.write_text(json.dumps({
            source: {"object": str(object_dir / (pathlib.Path(source).stem + ".o"))}
            for source in inputs["sources"]
        }))
        command += ["-output-file-map", str(output_map)]

    print(f"    컴파일: {options.name}", flush=True)
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = result.stdout.decode("utf-8", "replace")
    sys.stderr.write(text)
    sys.stderr.flush()
    if result.returncode != 0:
        record_failure(options, text, result.returncode)
        return 1
    if fingerprint(options) == inputs:
        write_stamp(options, inputs)
    else:
        print(f"경고: 컴파일 중 입력이 바뀌어 {options.name} 결과를 재사용 대상으로 기록하지 않습니다.", file=sys.stderr)
    install(options)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
