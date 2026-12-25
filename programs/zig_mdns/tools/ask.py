#!/usr/bin/env python3
"""Queries in every form RFC 6762 knows, put to zmdns at 10.9.0.1 by dnspython (tools/avahi.py)."""
import socket
import struct
import time

import dns.flags
import dns.message
import dns.name
import dns.rdataclass
import dns.rdatatype
import dns.rrset

# dnspython refuses compressed names in NSEC data, as unicast DNS does not have them; multicast
# DNS does (RFC 6762 section 18.14).
strict = dns.name.from_wire_parser
dns.name.from_wire_parser = lambda parser, decompress=True: strict(parser, True)

GROUP = "224.0.0.251"
US, ZIG = "10.9.0.2", "10.9.0.1"
TYPE = "_http._tcp.local."
KNOWN = "Known._http._tcp.local."


def sock(port, join=False):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("", port))
    s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(US))
    s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_LOOP, 0)
    s.setsockopt(socket.IPPROTO_IP, 8, 1)  # IP_PKTINFO of Linux
    if join:
        s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton(GROUP) + socket.inet_aton(US))
    return s


def query(questions, known=(), tc=False, unicast=False, ident=0):
    m = dns.message.Message(id=ident)
    m.flags = dns.flags.TC if tc else 0
    for n, t in questions:
        c = 0x8001 if unicast else 1
        m.question.append(dns.rrset.RRset(dns.name.from_text(n), dns.rdataclass.from_text(f"CLASS{c}"), dns.rdatatype.from_text(t)))
    for n, ttl, t, d in known:
        m.answer.append(dns.rrset.from_text(n, ttl, "IN", t, d))
    return m.to_wire()


def answers(s, wait):
    """(message, sent to the group, milliseconds after the call) of what zmdns says."""
    start, got = time.monotonic(), []
    while (left := start + wait - time.monotonic()) > 0:
        s.settimeout(left)
        try:
            data, control, _, source = s.recvmsg(9000, 256)
        except TimeoutError:
            break
        if source[0] != ZIG or not data[2] & 0x80:
            continue
        to = socket.inet_ntoa(control[0][2][8:12])
        got.append((dns.message.from_wire(data, one_rr_per_rrset=True), to == GROUP, (time.monotonic() - start) * 1000))
    return got


def check(what, ok, detail=""):
    print(f"{'ok' if ok else 'FAIL'}  {what}{'' if ok else '  ' + str(detail)}", flush=True)


def has(m, section, rtype):
    return [r for r in getattr(m, section) if r.rdtype == dns.rdatatype.from_text(rtype)]


full = sock(5353, join=True)
to = (GROUP, 5353)

full.sendto(query([(TYPE, "PTR")]), to)
got = answers(full, 0.6)
check("a shared record: one multicast answer after 20 to 120 ms", len(got) == 1 and got[0][1] and 18 <= got[0][2] <= 160, got)
m = got[0][0]
check("the pointer is not marked unique", [r.rdclass for r in m.answer] == [1], m)
check("with SRV, TXT and addresses, marked unique", all(has(m, "additional", t) and all(r.rdclass == 0x8001 for r in has(m, "additional", t)) for t in ("SRV", "TXT", "A", "AAAA")), m)
check("id 0, authoritative, no question", m.id == 0 and m.flags == 0x8400 and not m.question, m)

time.sleep(1.1)
full.sendto(query([(TYPE, "PTR")], [(TYPE, 4500, "PTR", KNOWN)]), to)
got = answers(full, 0.6)
check("a known answer is not given", got == [], got)
full.sendto(query([(TYPE, "PTR")], [(TYPE, 2249, "PTR", KNOWN)]), to)
got = answers(full, 0.6)
check("a known answer with less than half of its life left is", len(got) == 1, got)

time.sleep(1.1)
full.sendto(query([(TYPE, "PTR")], tc=True), to)
time.sleep(0.05)
full.sendto(query([], [(TYPE, 4500, "PTR", KNOWN)]), to)
got = answers(full, 0.8)
check("known answers in a second packet count", got == [], got)
full.sendto(query([(TYPE, "PTR")], tc=True), to)
got = answers(full, 0.8)
check("without them the answer comes after 400 to 500 ms", len(got) == 1 and 395 <= got[0][2] <= 540, got)

time.sleep(1.1)
full.sendto(query([("zigbox.local.", "A")]), to)
got = answers(full, 0.5)
check("a unique record: at once", len(got) == 1 and got[0][1] and got[0][2] < 15 and has(got[0][0], "answer", "A"), got)
full.sendto(query([("ZIGBOX.local.", "A")]), to)
got = answers(full, 1.3)
check("again within a second: not before the second is over", len(got) == 1 and got[0][2] > 480, got)
full.sendto(query([("zigbox.local.", "A")], unicast=True), to)
got = answers(full, 0.5)
check("a question for a unicast answer gets one", len(got) == 1 and not got[0][1] and got[0][0].answer[0].rdclass == 0x8001, got)
full.sendto(query([("zigbox.local.", "A")]), (ZIG, 5353))
got = answers(full, 0.5)
check("so does a question sent by unicast", len(got) == 1 and not got[0][1], got)

full.sendto(query([("zigbox.local.", "MX")]), to)
got = answers(full, 0.5)
nsec = has(got[0][0], "answer", "NSEC") if got else []
check("a type that the host does not have: NSEC with A and AAAA", nsec and nsec[0][0].to_text().split(" ", 1)[1] == "A AAAA", got)
full.sendto(query([("nobody.local.", "A"), ("_none._tcp.local.", "PTR")]), to)
got = answers(full, 0.5)
check("names of others: silence", got == [], got)

old = sock(0)
old.sendto(query([(KNOWN, "SRV")], ident=0x1234), to)
got = answers(old, 0.5)
m = got[0][0] if got else None
check("a plain resolver gets its id and question back", m and m.id == 0x1234 and len(m.question) == 1 and m.question[0].name.to_text() == KNOWN, got)
check("with lifetimes of ten seconds and no cache-flush bit", m and all(r.ttl <= 10 and r.rdclass == 1 for r in m.answer + m.additional), got)
check("the same data as by multicast", m and m.answer[0][0].to_text() == "0 0 81 zigbox.local.", got)
print("done")
