# -*- mode: python ; coding: utf-8 -*-


import os
from pathlib import Path

xlibs = Path(os.environ["HANTOOL_OVERLAY_XLIBS"])

a = Analysis(
    ['overlay.py'],
    pathex=[],
    binaries=[(str(xlibs / "libX11.6.dylib"), '.'), (str(xlibs / "libxcb.1.dylib"), '.'), (str(xlibs / "libXau.6.dylib"), '.'), (str(xlibs / "libXdmcp.6.dylib"), '.')],
    datas=[('ipv4-country.bin', '.')],
    hiddenimports=[],
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=['PIL', 'tkinter', 'setuptools', 'cryptography', 'aiohttp', 'numpy', 'libtorrent', 'Cocoa', 'Quartz', 'objc'],
    noarchive=False,
    optimize=0,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name='HanToolOverlay',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    console=True,
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
)
coll = COLLECT(
    exe,
    a.binaries,
    a.datas,
    strip=False,
    upx=True,
    upx_exclude=[],
    name='HanToolOverlay',
)
