"""Convert the pinned DB-IP Lite IPv4 ranges into searchable 10-byte records."""
import csv
import gzip
import hashlib
import io
import ipaddress
import struct
import sys
from pathlib import Path

source, output = map(Path, sys.argv[1:])
raw = gzip.decompress(source.read_bytes())
if hashlib.sha1(raw).hexdigest() != "54e57bdfda449e0be2dc91c3331e1a6aa6f5d7ac":
    raise ValueError("Expected DB-IP Country Lite 2026-12")
table = bytearray()
previous = -1
for first, last, country in csv.reader(io.StringIO(raw.decode("ascii"))):
    if ":" in first:
        continue
    lo, hi = int(ipaddress.IPv4Address(first)), int(ipaddress.IPv4Address(last))
    if lo <= previous or hi < lo or not (len(country) == 2 and country.isalpha() and country.isupper()):
        raise ValueError("Invalid IPv4 country range")
    table.extend(struct.pack("!II2s", lo, hi, country.encode("ascii")))
    previous = hi
output.write_bytes(table)
print(hashlib.sha256(table).hexdigest())
