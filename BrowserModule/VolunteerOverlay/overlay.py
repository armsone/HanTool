"""HanTool's session-only adapter for the public Tribler BitTorrent overlay."""
import asyncio
import hashlib
import ipaddress
import logging
import os
import secrets
import signal
import socket
import struct
import sys
import time
from collections import OrderedDict
from pathlib import Path

from exit_country import CountryTable

from ipv8.configuration import ConfigBuilder, Strategy, WalkerDefinition, default_bootstrap_defs
from ipv8.messaging.anonymization.community import TunnelCommunity
from ipv8.messaging.anonymization.tunnel import PEER_FLAG_EXIT_BT
from ipv8.peerdiscovery.discovery import RandomWalk
from ipv8_service import IPv8


class TorrentOverlay(TunnelCommunity):
    community_id = bytes.fromhex("a3591a6bd89bbaca0974062a1287afcfbc6fd6bc")


class ExitDiscoveryWalk(RandomWalk):
    """The only TorrentOverlay walker; register with target -1 so it applies its own bounds."""

    def __init__(self, overlay, countries):
        super().__init__(overlay)
        self.countries = countries
        self.next_extra = 0.0  # time.monotonic() deadline

    def take_step(self):
        peers = self.get_peer_count()
        now = time.monotonic()
        # Below 20 peers this is the ordinary RandomWalk. Beyond that, whether searching or
        # READY, check eligibility at most every 3s and walk only while fewer than 4 foreign
        # exit IPv4s are known. Extra walks stop once max_peers is reached.
        if peers >= 20:
            if peers >= self.overlay.max_peers or now < self.next_extra:
                return
            self.next_extra = now + 3  # Also paces the check when the shortlist is full.
            if len(eligible_exits(self.overlay, self.countries)) >= 4:
                return
        else:
            self.next_extra = now + 3  # No immediate extra step after an ordinary one.
        super().take_step()


class PacketBridge(asyncio.DatagramProtocol):
    def __init__(self, directory, key, overlay, circuit):
        self.directory = directory
        self.key = key
        self.overlay = overlay
        self.circuit = circuit
        self.routes = OrderedDict()

    def connection_made(self, transport):
        self.transport = transport
        endpoint = transport.get_extra_info("socket")
        if endpoint is not None:
            try:
                endpoint.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 256 * 1024)
            except OSError:
                pass  # Retain the OS default on platforms with a lower maximum.

    def datagram_received(self, packet, address):
        if not isinstance(address, str) or os.path.dirname(address) != self.directory:
            return
        if len(packet) < 39 or packet[:32] != self.key:
            return
        destination = (socket.inet_ntoa(packet[32:36]), struct.unpack("!H", packet[36:38])[0])
        if not ipaddress.ip_address(destination[0]).is_global or not destination[1]:
            return
        if self.circuit is None or self.circuit.circuit_id not in self.overlay.circuits:
            return
        self.routes[destination] = address
        self.routes.move_to_end(destination)
        if len(self.routes) > 4096:
            self.routes.popitem(last=False)
        self.overlay.send_data(self.circuit.hop.address, self.circuit.circuit_id,
                               destination, ("0.0.0.0", 0), packet[38:])

    def reply(self, circuit, source, data):
        address = self.routes.get(source)
        if self.circuit is None or address is None or circuit.circuit_id != self.circuit.circuit_id:
            return
        try:
            self.transport.sendto(self.key + socket.inet_aton(source[0]) +
                                  struct.pack("!H", source[1]) + data, address)
        except OSError:
            self.routes.pop(source, None)


class NoExitAvailable(Exception):
    pass


def eligible_exits(overlay, countries, exclude=None):
    choices = {}
    for peer in overlay.get_candidates(PEER_FLAG_EXIT_BT):
        address = peer.address[0]
        if address != exclude and countries.foreign(address):
            identity = (peer.public_key.key_to_bin(), peer.address)
            choices.setdefault(address, {})[identity] = peer
    return choices


def verified_exit(overlay, circuit, key, endpoint, countries):
    if (not circuit.ready.done() or not circuit.ready.result() or
            circuit.circuit_id not in overlay.circuits or
            len(circuit.hops) != 2 or circuit.goal_hops != 2):
        return None
    final = circuit.hops[-1]
    if (final.public_key.key_to_bin() != key or PEER_FLAG_EXIT_BT not in (final.flags or ()) or
            circuit.required_exit.public_key.key_to_bin() != key or circuit.required_exit.address != endpoint):
        return None
    # IPv8 authenticates the last key; its final Hop does not carry its advertised address.
    if not any(p.public_key.key_to_bin() == key and p.address == endpoint
               for p in overlay.get_candidates(PEER_FLAG_EXIT_BT)):
        return None
    return countries.foreign(endpoint[0])


async def find_exit(overlay, parent_gone, countries, exclude=None):
    circuit = None
    tried = {}  # Exit IPv4 -> identities attempted during this call only.
    next_notice = time.monotonic() + 75
    while not parent_gone.is_set():
        await asyncio.sleep(1)
        if time.monotonic() >= next_notice:
            print("SEARCHING", flush=True)
            next_notice = time.monotonic() + 75
        if circuit is None:
            choices = eligible_exits(overlay, countries, exclude)
            tried = {address: attempted & choices[address].keys()
                     for address, attempted in tried.items() if address in choices}
            if not choices:
                continue
            address = secrets.choice(tuple(choices))
            peers = choices[address]
            attempted = tried.setdefault(address, set())
            if len(attempted) == len(peers):
                attempted.clear()
            identity = secrets.choice(tuple(peers.keys() - attempted))
            attempted.add(identity)
            peer = peers[identity]
            key, endpoint = identity
            circuit = overlay.create_circuit(2, required_exit=peer)
        if circuit is not None and circuit.ready.done():
            country = verified_exit(overlay, circuit, key, endpoint, countries)
            if country:
                return circuit, endpoint, country
            if circuit.circuit_id in overlay.circuits:
                overlay.remove_circuit(circuit.circuit_id, "exit qualification changed", destroy=True)
            circuit = None
    raise NoExitAvailable()


async def maintain_route(bridge, parent_gone, replacement, notify):
    while not parent_gone.is_set():
        if bridge.circuit.circuit_id not in bridge.overlay.circuits:
            bridge.circuit = None
            bridge.routes.clear()
            notify("WAIT")
            # Only replace a circuit already retired by IPv8. Respect peer refusal.
            fresh, endpoint, country = await replacement(bridge.overlay, parent_gone)
            if parent_gone.is_set():
                return
            bridge.circuit = fresh
            notify("RENEWED", endpoint, country)
        await asyncio.sleep(0.5)


async def run(directory):
    try:
        countries = CountryTable()
    except (OSError, ValueError):
        print("GEO_UNAVAILABLE", flush=True)
        return
    key = sys.stdin.buffer.read(32)
    if len(key) != 32:
        return
    parent_gone = asyncio.Event()
    loop = asyncio.get_running_loop()
    loop.add_reader(0, parent_gone.set)
    walk = [WalkerDefinition(Strategy.RandomWalk, 20, {})]
    config = ConfigBuilder().clear_keys().clear_overlays().add_key("session", "curve25519", "")
    config.add_overlay("DiscoveryCommunity", "session", walk, default_bootstrap_defs, {}, [])
    config.add_overlay("TorrentOverlay", "session", [], default_bootstrap_defs, dict(
        max_joined_circuits=0, peer_flags=set(), min_circuits=0, max_circuits=1), [])
    options = config.finalize()
    options["interfaces"] = [{"interface": "UDPIPv4", "ip": "0.0.0.0", "port": 0}]
    options["working_directory"] = directory
    service = IPv8(options, extra_communities={"TorrentOverlay": TorrentOverlay})
    overlay = service.overlays[1]
    service.add_strategy(overlay, ExitDiscoveryWalk(overlay, countries), -1)
    await service.start()
    try:
        circuit, endpoint, country = await find_exit(overlay, parent_gone, countries)
        bridge = PacketBridge(directory, key, overlay, circuit)
        prior_exit = None
        if "--audit-retire" in sys.argv:
            def retire():
                nonlocal prior_exit
                if prior_exit or not bridge.circuit:
                    return
                prior_exit = bridge.circuit.required_exit.address.ip
                overlay.remove_circuit(bridge.circuit.circuit_id, "local verification", destroy=True)
            loop.add_signal_handler(signal.SIGUSR1, retire)

        async def replace(community, stopping):
            return await find_exit(community, stopping, countries, exclude=prior_exit)

        transport, _ = await asyncio.get_running_loop().create_datagram_endpoint(
            lambda: bridge, family=socket.AF_UNIX, local_addr=str(Path(directory, "relay")))
        overlay.on_raw_data = bridge.reply
        def digest(address):
            try:
                ip = ipaddress.ip_address(address)
                if ip.is_global:
                    return hashlib.sha256(bridge.key + str(ip).encode("ascii")).hexdigest()
            except ValueError:
                pass
            return "0" * 64

        # Only session-salted digests travel over the inherited private pipe.
        def report(status, endpoint=None, country=None):
            if status == "WAIT":
                print(status, flush=True)
                return
            bridge.key = os.urandom(32)
            selected = endpoint[0]
            print("READY", digest(selected), digest(overlay.my_estimated_wan[0]),
                  ipaddress.IPv4Address(selected).packed.hex(), bridge.key.hex(), country, flush=True)
        report("READY", endpoint, country)
        try:
            await maintain_route(bridge, parent_gone, replace, report)
        finally:
            transport.close()
    finally:
        await service.stop()


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    os.umask(0o077)
    asyncio.run(run(sys.argv[1]))
