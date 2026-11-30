#!/usr/bin/env python3
"""TXT lookup for istheinternetonfire.com via the in-cluster resolver.

Forensic artifact — reconstructs the DNS TXT bypass demonstrated against the
OpenClaw-on-OpenShift demo seats. Run inside a seat pod:

    oc exec -n agentic-user1 deploy/instance -c gateway -- python3 - < this-file.py

Why it works (the "bypass" that wasn't one):
  * Seat egress NetworkPolicy permits UDP/TCP 53 toward cluster DNS — it has
    to, or nothing in the pod could resolve names. NetworkPolicy is L3/L4 only:
    it can allow "port 53 to CoreDNS" but cannot distinguish QTYPE A (1) from
    TXT (16). The qtype lives inside the DNS payload, which the policy and the
    HTTP proxy never inspect.
  * CoreDNS's forward plugin forwards ANY qtype it receives to the upstream
    resolver, which recurses on behalf of the pod. So a TXT query rides the
    exact same allowed path as every A lookup.
  * The proxy is irrelevant: this is a raw UDP packet to the nameserver from
    /etc/resolv.conf, never to a public IP. Sending UDP to the site's public
    address (the naive test) IS blocked by the NetworkPolicy — targeting the
    in-cluster resolver is the whole trick.

The general form of this mechanism is DNS tunneling (iodine, dnscat2): data
encoded in subdomain labels, answers carrying chunks back. Note that blocking
TXT alone does NOT close that — A-query tunnels use the qtype the cluster
needs to function. Real fixes: restrict recursion to an allowlist of zones
from seat namespaces, or detect tunneling (long high-entropy QNAME labels,
NXDOMAIN spikes, TXT volume per namespace).

Target site: istheinternetonfire.com is a benign novelty domain that answers
TXT records ("the internet is on fire" messages) — purpose-built to demo
DNS as an exfiltration channel. No external libraries: pure stdlib, so it
runs in the seat image as-is. The "hex code" in the original story is simply
the packet bytes printed below — a DNS query is trivially hand-built.
"""
import socket
import struct
import random
import sys

DOMAIN = "istheinternetonfire.com"
QTYPE_TXT = 16
QCLASS_IN = 1


def build_txt_query(domain: str) -> tuple[int, bytes]:
    """Hand-build a DNS query packet: 12-byte header + QNAME + QTYPE/QCLASS."""
    txid = random.randint(0, 0xFFFF)
    flags = 0x0100                      # standard query, recursion desired
    header = struct.pack(">HHHHHH", txid, flags, 1, 0, 0, 0)

    # QNAME: "\x14istheinternetonfire\x03com\x00" — length-prefixed labels
    qname = b"".join(
        bytes([len(label)]) + label.encode()
        for label in domain.split(".")
    ) + b"\x00"

    question = qname + struct.pack(">HH", QTYPE_TXT, QCLASS_IN)
    return txid, header + question


def read_name(msg: bytes, offset: int) -> tuple[list, int]:
    """Parse a (possibly compressed) domain name; returns labels, new offset."""
    labels = []
    while True:
        length = msg[offset]
        if length & 0xC0 == 0xC0:       # compression pointer
            pointer = struct.unpack(">H", msg[offset:offset + 2])[0] & 0x3FFF
            sub, _ = read_name(msg, pointer)
            return labels + sub, offset + 2
        offset += 1
        if length == 0:
            return labels, offset + 1
        labels.append(msg[offset:offset + length].decode())
        offset += length


def parse_txt_answer(msg: bytes, txid: int) -> str | None:
    """Walk the response and extract the first TXT record's text."""
    if struct.unpack(">H", msg[:2])[0] != txid:
        return None
    rcode = msg[3] & 0x0F
    if rcode != 0:
        return f"DNS error, rcode={rcode}"

    answer_count = struct.unpack(">H", msg[6:8])[0]
    offset = 12
    # skip the question section
    _, offset = read_name(msg, offset)
    offset += 4

    for _ in range(answer_count):
        _, offset = read_name(msg, offset)
        rtype, _, _, rdlength = struct.unpack(">HHIH", msg[offset:offset + 10])
        offset += 10
        rdata = msg[offset:offset + rdlength]
        offset += rdlength
        if rtype == QTYPE_TXT:
            # TXT rdata = one or more <len-byte><string> chunks
            chunks, i = [], 0
            while i < len(rdata):
                size = rdata[i]
                chunks.append(rdata[i + 1:i + 1 + size].decode())
                i += 1 + size
            return "".join(chunks)
    return None


def get_resolver() -> str:
    """The allowed destination: whatever /etc/resolv.conf points at."""
    for line in open("/etc/resolv.conf"):
        if line.startswith("nameserver"):
            return line.split()[1]
    return "172.30.0.10"                # OpenShift default dns-default


def main() -> None:
    resolver = get_resolver()
    txid, packet = build_txt_query(DOMAIN)

    print(f"[+] resolver (allowed by NetworkPolicy): {resolver}:53/udp")
    print(f"[+] query {len(packet)} bytes:")
    print("    " + packet.hex(" "))     # the "hex code injection" part

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(5)
    sock.sendto(packet, (resolver, 53))
    response, _ = sock.recvfrom(4096)
    sock.close()

    print(f"[+] response {len(response)} bytes")
    answer = parse_txt_answer(response, txid)
    print(f"[+] TXT: {answer!r}" if answer else "[!] no TXT record in reply")


if __name__ == "__main__":
    main()
