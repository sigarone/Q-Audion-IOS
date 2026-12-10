#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""
The native Opus self-report lines must survive the phone-log shipper (scripts/ship-ios-logs.py) VERBATIM, and only
these exact shapes (QAudionEngine NativeOpusLogLine.normalized makes them from the native lines):

    opusinfo enc v=<n.n.n> arch=<-?digit> k=<kernel word>
    opusinfo dec dp=<0|1> os=<0|1> pl=<0|1> cx=<1-2 digits> v=<n.n.n> arch=<-?digit> k=<kernel word>
    opusinfo plp sw3=<0|1> rep=.. hc=.. hp=<-?1-3 digits> mlp=<1-3 digits> silk=.. hyb=.. celt=.. ls=.. lh=.. lc=..

The generic structured gate cannot read them (bare line name, dotted version number), so they are accepted by a
narrow whole-line rule; this test pins that the rule is exactly that narrow: any extra word, a value outside its set,
a suffix, a prefix or another tag is still rejected or goes through the ordinary gates.

Run:  python scripts/test_ship_ios_opusinfo_vocab.py [path/to/ship-ios-logs.py]
Exit 0 = the real lines ship unchanged and every forged variant is refused; 1 otherwise.
"""
import importlib.util
import os
import sys
import types


def load(path):
    if "paramiko" not in sys.modules:
        try:
            import paramiko  # noqa: F401
        except ImportError:
            sys.modules["paramiko"] = types.ModuleType("paramiko")
    spec = importlib.util.spec_from_file_location("ship_ios_under_test", path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["ship_ios_under_test"] = mod
    spec.loader.exec_module(mod)
    return mod


HERE = os.path.dirname(os.path.abspath(__file__))
TARGET = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "ship-ios-logs.py")
m = load(TARGET)


def red(line, tag="call"):
    scope, safe = m.resolve_scope(tag)
    kept, body = m.redact_body(line, safe, m.extract_attributes(line), tag)
    return body if kept else ""


def shipped(line, tag="call"):
    rec = m.build_log_record({"ms": 1, "lvl": "W", "tag": tag, "msg": line})
    return rec["body"]["stringValue"] if rec else None


ENC = "opusinfo enc v=1.6.1 arch=4 k=dotprod"
DEC = "opusinfo dec dp=1 os=1 pl=1 cx=7 v=1.6.1 arch=4 k=dotprod"
PLP = "opusinfo plp sw3=1 rep=12 hc=3 hp=0 mlp=10 silk=190 hyb=10 celt=0 ls=40 lh=0 lc=0"
OKAY = [
    ENC,
    "opusinfo enc v=1.6.1 arch=3 k=neon",
    "opusinfo enc v=1.6.1 arch=0 k=c",
    "opusinfo enc v=1.6.1 arch=3 k=sse4.1",
    "opusinfo enc v=1.6.1 arch=4 k=avx2",
    "opusinfo enc v=1.6.1 arch=-1 k=unknown",
    DEC,
    "opusinfo dec dp=1 os=1 pl=0 cx=10 v=1.6.1 arch=3 k=neon",
    PLP,
    "opusinfo plp sw3=0 rep=0 hc=0 hp=-1 mlp=10 silk=0 hyb=0 celt=0 ls=0 lh=0 lc=0",
    "opusinfo plp sw3=1 rep=123456789 hc=987654321 hp=100 mlp=999 silk=999999999 hyb=1 celt=2 ls=3 lh=4 lc=5",
]

failures = []
checks = 0

for line in OKAY:
    for tag in ("call", "stdout"):
        checks += 1
        if red(line, tag) != line:
            failures.append("redact_body(%r, %r) -> %r" % (line, tag, red(line, tag)))
        checks += 1
        if shipped(line, tag) != line:
            failures.append("build_log_record(%r, %r) -> %r" % (line, tag, shipped(line, tag)))

# Scoped to the call / stdout tags: not a free pass under another tag.
for tag in ("chat", "net", "ice", "media", "crypto", "livelog"):
    for line in (ENC, DEC, PLP):
        checks += 1
        if red(line, tag) == line:
            failures.append("the opusinfo rule leaked under tag %r: %r" % (tag, line))

FORGED = []
for base in (ENC, DEC, PLP):
    FORGED += [
        base + " ",
        base + "\n",
        base + " extra=1",
        base + " hello world",
        base + " +39 333 1234567",
        base + " 192.168.1.20",
        base + " 192.168.1.20:5004",
        base + " dGhpcyBpcyBhIHNlY3JldCBibG9iIQ==",
        " " + base,
        "x " + base,
        "peer said: " + base,
        base + "\n" + base,
        base + "\r\nfoo",
        base.replace("opusinfo", "Opusinfo"),
        base.replace("opusinfo", "opusinfox"),
        base.replace("opusinfo ", "opusinfo  "),
        base.replace(" v=1.6.1", " v=1.6.100"),
        base.replace(" v=1.6.1", " v=1.6"),
        base.replace(" v=1.6.1", " v=libopus"),
        base.replace("arch=", "arch=4"),
        "Q-AUDION " + base,
        base + "​",
        base.replace("0", "０", 1),
    ]
FORGED += [
    ENC.replace("k=dotprod", "k=dotprods"),
    ENC.replace("k=dotprod", "k=someone@example.com"),
    ENC.replace("k=dotprod", "k=dGhpcyBpcyBhIHNlY3JldA"),
    ENC.replace("enc", "encx"),
    ENC.replace("arch=4", "arch=44"),
    ENC.replace("arch=4", "arch=--4"),
    ENC.replace(" k=", " arch=4 k="),
    ENC.replace(" arch=4", ""),
    DEC.replace("dp=1", "dp=2"),
    DEC.replace("cx=7", "cx=777"),
    DEC.replace("cx=7", "cx=x"),
    DEC.replace(" os=1", ""),
    PLP.replace("sw3=1", "sw3=2"),
    PLP.replace("rep=12", "rep=-1"),
    PLP.replace("rep=12", "rep=1234567890"),
    PLP.replace("hp=0", "hp=1000"),
    PLP.replace("mlp=10", "mlp=1000"),
    PLP.replace(" lc=0", ""),
    PLP + " lc=0",
    "opusinfo",
    "opusinfo enc",
    "opusinfo " + "a" * 200,
]
FORGED = [f for f in FORGED if f not in OKAY]  # a replace that did not apply gives back a real line
for line in FORGED:
    for tag in ("call", "stdout"):
        checks += 1
        got = red(line, tag)
        if got == line:
            failures.append("a forged variant shipped verbatim under %r: %r" % (tag, line))
        # Nothing hidden may ride along either: no digit run of a phone number, no IP, no blob in what did ship.
        for needle in ("+39", "1234567", "192.168", "dGhpcy", "hello world", "extra=1", "example.com"):
            checks += 1
            if needle in line and needle in got:
                failures.append("forged payload %r survived under %r: %r -> %r" % (needle, tag, line, got))

# The ordinary gates are unchanged: bare-word free text is still dropped whole.
checks += 1
if red("opusinfo hello there general") == "opusinfo hello there general":
    failures.append("free text shipped verbatim")

print("checks: %d, failures: %d" % (checks, len(failures)))
for f in failures:
    print("FAIL", f)
sys.exit(1 if failures else 0)
