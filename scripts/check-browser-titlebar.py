#!/usr/bin/env python3
"""Check the visible Hanbra browser title bar, or a saved agent-desktop snapshot."""
import json
from pathlib import Path
import subprocess
import sys


def nodes(node):
    if isinstance(node, list):
        for child in node:
            yield from nodes(child)
    elif isinstance(node, dict):
        if node.get("role"):
            yield node
        for child in node.get("children", []):
            yield from nodes(child)


def check(tree):
    window = next(n for n in nodes(tree) if n["role"] == "window")
    toolbar = next(n for n in nodes(window) if n["role"] == "toolbar")
    elements = list(nodes(toolbar))
    bar = toolbar["bounds"]
    center = bar["y"] + bar["height"] / 2
    for label in ("열린 탭 전체보기", "병기스타일 테마"):
        item = next(n for n in elements if (n.get("name") or "").startswith(label))
        box = item["bounds"]
        delta = box["y"] + box["height"] / 2 - center
        if abs(delta) > 2 or box["y"] < bar["y"] or box["y"] + box["height"] > bar["y"] + bar["height"]:
            raise ValueError(f"{label} 중심이 제목줄 중앙에서 {delta:+.1f}pt 벗어났습니다.")


if __name__ == "__main__":
    if len(sys.argv) > 1:
        snapshot = json.loads(Path(sys.argv[1]).read_text())
    else:
        snapshot = json.loads(subprocess.check_output([
            "agent-desktop", "snapshot", "--app", "HanTool", "--include-bounds",
            "--max-depth", "16", "--session", "hanbra-titlebar-check"
        ]))
    try:
        check(snapshot["data"]["tree"])
    except StopIteration:
        sys.exit("브라우저 창의 제목줄과 탭·테마 버튼을 모두 확인할 수 없습니다.")
    except ValueError as error:
        sys.exit(str(error))
    print("탭과 옵션 버튼이 제목줄 중앙에 있습니다.")
