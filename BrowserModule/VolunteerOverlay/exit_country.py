"""Look up a volunteer exit locally in the bundled DB-IP country table."""
import hashlib
import ipaddress
import struct
from bisect import bisect_right
from pathlib import Path

RECORD = struct.Struct("!II2s")
TABLE_SHA256 = "0b703eb0123ff8e8f1c4d9eb0ff43c78c4a9daaa890f868e25a31bcf535ace70"

class CountryTable:
    def __init__(self):
        self.data = Path(__file__).with_name("ipv4-country.bin").read_bytes()
        if hashlib.sha256(self.data).hexdigest() != TABLE_SHA256:
            raise ValueError("Invalid bundled country table")
        self.indices = range(len(self.data) // RECORD.size)

    def foreign(self, value):
        try:
            ip = ipaddress.IPv4Address(value)
        except ipaddress.AddressValueError:
            return None
        if not ip.is_global or ip.is_multicast or ip.is_reserved:
            return None
        number = int(ip)
        index = bisect_right(self.indices, number, key=self.first) - 1
        if index < 0:
            return None
        _, last, code = RECORD.unpack_from(self.data, index * RECORD.size)
        if number > last or code in (b"KR", b"ZZ", b"XX", b"EU", b"AP"):
            return None
        return code.decode("ascii")

    def first(self, index):
        return struct.unpack_from("!I", self.data, index * RECORD.size)[0]
