---
name: hantool-mac-care
description: Use HanTool's bundled Mole CLI (--mole) for read-only Mac status, history, disk analysis, and user-approved cleanup/uninstall/optimization.
---

# HanTool Mac Care (`--mole`)

HanTool bundles Mole V1.76.0 inside `HanTool.app/Contents/Resources/Mole` and exposes an allowlisted CLI via `execv` with no shell quoting.

## Usage

```bash
/Applications/HanTool.app/Contents/MacOS/HanTool --mole <command> [args...]
/Applications/HanTool.app/Contents/MacOS/HanTool --help
```

## Allowlisted Commands

Read-only / inspection:
- `status` — system status
- `history` — Mole operation history
- `analyze` — disk usage analysis
- `uninstall --list` — list installed apps
- `version` / `--version` — Mole version

Mutating management (require deliberate user invocation; use `--dry-run` first where supported):
- `clean [--dry-run]` — deep clean & cache
- `uninstall [--dry-run] [--keep-data]` — app uninstall & leftover removal
- `optimize [--dry-run]` — system optimization
- `purge [--dry-run]` — purge rebuildable artifacts
- `installer [--dry-run]` — remove leftover `.dmg`/`.pkg` installers
- `slim [--dry-run]` — app slimming (removes Intel slices from eligible apps, keeps original in Trash)

## Blocked Commands

`update`, `self-update`, `remove`, `self-remove`, `install`, `touchid`, `sudo`, and any non-allowlisted command are blocked.
