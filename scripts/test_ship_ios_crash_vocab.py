#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""
The crash lines of the app and the bug report queue lines must survive the phone-log shipper (scripts/ship-ios-logs.py) VERBATIM,
and only that exact grammar.

Crash lines (tags stdout / call), written by QAudionEngine from numbers and closed words:

    [MetricKit] crash threads total= attributed= attributed_count= chosen= pick= shown=
    [MetricKit] bin <binary> uuid=<8.4.4.4.12>
    [MetricKit] thread <n> attr=<0|1> frames= shown= [empty=1]
    [MetricKit] t<thread> f<frame> <binary> + <decimal offset>
    [MetricKit] crash reason exc <name> cls <name>
    [MetricKit] crash vm kind=<region> prot=<rwx/rwx>
    [Crash] begin | end | unparsed bytes=<n>
    [Crash] rec app_ver= sig= name=<SIGxxx> main= tid= tname= ts= frames=
    [Crash] img <binary> uuid=<8.4.4.4.12>
    [Crash] fr <index> <binary> + <decimal offset>      (or: fr <index> ?)
    [Crash] fatal at=<File.swift:line or -> why=<kind>
    [Crash] ctx in_call= native= [role=] [call8=] phase=

Bug report queue lines (tag bugreport): why a report was held, dropped or kept, and what the queue on disk did.

No line has a hexadecimal address, a path, a message of the Swift runtime, a contact or a name. The generic structured gate cannot
read them, so they are accepted by a whole-line rule; this test pins that the rule is exactly that narrow.

Run:  python scripts/test_ship_ios_crash_vocab.py [path/to/ship-ios-logs.py]
Exit 0 = every real line ships unchanged and every forged variant is refused; 1 otherwise.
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


def red(line, tag="stdout"):
    scope, safe = m.resolve_scope(tag)
    kept, body = m.redact_body(line, safe, m.extract_attributes(line), tag)
    return body if kept else ""


def shipped(line, tag="stdout"):
    rec = m.build_log_record({"ms": 1, "lvl": "I", "tag": tag, "msg": line})
    return rec["body"]["stringValue"] if rec else None


UUID = "0123ABCD.4567.89AB.CDEF.0123456789AB"
UUID2 = "FEDCBA98.7654.3210.FEDC.BA9876543210"

MK = [
    "[MetricKit] crash threads total=12 attributed=1 attributed_count=1 chosen=1 pick=attributed shown=12",
    "[MetricKit] crash threads total=2 attributed=none attributed_count=0 chosen=0 pick=first shown=2",
    "[MetricKit] bin QAudionApp uuid=" + UUID,
    "[MetricKit] bin libsystem_kernel uuid=" + UUID2,
    "[MetricKit] bin ? uuid=?",
    "[MetricKit] thread 3 attr=0 frames=17 shown=4",
    "[MetricKit] thread 4 attr=0 frames=0 shown=0 empty=1",
    "[MetricKit] t0 f0 QAudionApp + 19",
    "[MetricKit] t11 f3 libsystem_kernel + 183204",
    "[MetricKit] t0 f1 ? + -1",
    "[MetricKit] crash reason exc NSInvalidArgument cls NSArray",
    "[MetricKit] crash reason exc ? cls NSArray",
    "[MetricKit] crash vm kind=unmapped prot=-",
    "[MetricKit] crash vm kind=MALLOC_TINY prot=rw-/rwx",
    "[MetricKit] crash vm kind=__TEXT prot=r-x/r-x",
]

CR = [
    "[Crash] begin",
    "[Crash] end",
    "[Crash] unparsed bytes=412",
    "[Crash] rec app_ver=1.0.1300 sig=10 name=SIGBUS main=0 tid=4915221 tname=com.apple.root.u frames=14".replace(
        " frames=14", " ts=1796000000 frames=14"),
    "[Crash] rec app_ver=1.0.1300 sig=11 name=SIGSEGV main=1 tid=1234 tname=main ts=1796000000 frames=64",
    "[Crash] rec app_ver=1.0.1300 sig=99 name=SIG? main=0 tid=1 tname=- ts=1 frames=0",
    "[Crash] img QAudionApp uuid=" + UUID,
    "[Crash] img libsystem_kernel uuid=" + UUID2,
    "[Crash] fr 0 QAudionApp + 550952",
    "[Crash] fr 1 libsystem_kernel + 183204",
    "[Crash] fr 63 ?",
    "[Crash] fatal at=ChatDetailScreen.swift:145 why=index",
    "[Crash] fatal at=- why=other",
    "[Crash] fatal at=A_b+c-1.swift:1 why=precond",
    "[Crash] ctx in_call=1 native=1 call8=abcd1234 phase=media",
    "[Crash] ctx in_call=1 native=0 role=caller call8=91fe5cf7 phase=pc",
    "[Crash] ctx in_call=0 native=0 phase=ended",
]

BR = [
    "report held why=no_token attempt=1",
    "report held why=no_url attempt=12",
    "report held why=no_config attempt=0",
    "report dropped why=bad_url trig=manual",
    "report dropped why=attempts trig=auto",
    "report dropped why=account trig=manual",
    "report dropped why=account trig=abuse",
    "report dropped why=overflow trig=abuse",
    "report kept why=session total=6",
    "queue saved n=2 kb=412",
    "queue restored n=1 dropped=0",
    "queue read deferred why=locked n=1",
    "queue read deferred why=locked n=99",
    "queue disk fail=write",
    "queue disk fail=read",
    "queue disk fail=remove",
]

failures = []
checks = 0

for line in MK + CR:
    for tag in ("call", "stdout"):
        checks += 2
        if red(line, tag) != line:
            failures.append("redact_body(%r, %r) -> %r" % (line, tag, red(line, tag)))
        if shipped(line, tag) != line:
            failures.append("build_log_record(%r, %r) -> %r" % (line, tag, shipped(line, tag)))
for line in BR:
    checks += 2
    if red(line, "bugreport") != line:
        failures.append("redact_body(%r, bugreport) -> %r" % (line, red(line, "bugreport")))
    if shipped(line, "bugreport") != line:
        failures.append("build_log_record(%r, bugreport) -> %r" % (line, shipped(line, "bugreport")))

# Scoped: a crash line under another tag, or a queue line under a crash tag, is not carried by the rule.
for tag in ("chat", "net", "ice", "media", "crypto", "livelog"):
    for line in (CR[3 + 1], MK[7]):
        checks += 1
        if red(line, tag) == line:
            failures.append("the crash rule leaked under tag %r" % tag)
for tag in ("call", "stdout", "chat"):
    for line in BR:
        checks += 1
        if m._RE_BUGREPORT_FULL.match(line) and m._is_closed_grammar_line(tag, line):
            failures.append("the queue rule leaked under tag %r" % tag)

FORGED = []
for base in MK + CR + BR:
    FORGED += [
        base + " ",
        base + "\n",
        base + " extra=1",
        base + " hello world",
        base + " +39 333 1234567",
        base + " 192.168.1.20",
        base + " dGhpcyBpcyBhIHNlY3JldCBibG9iIQ==",
        " " + base,
        "x " + base,
        "peer said: " + base,
        base + "\n" + base,
        base + "​",
    ]

FORGED += [
    # a hexadecimal address, or a frame with one
    "[Crash] fr 0 QAudionApp + 550952 0x000000010467a828",
    "[Crash] fr 0 0x000000010467a828",
    "[Crash] fr 0 QAudionApp + 0x86a28",
    "[Crash] fr 0 QAudionApp + -5",
    "[Crash] fr 0 QAudionApp + 1234567890123",
    "[Crash] fr 1000 QAudionApp + 5",
    "[Crash] fr 0 a b + 5",
    "[Crash] fr 0 " + "a" * 19 + " + 5",
    "[MetricKit] t0 f0 " + "a" * 19 + " + 5",
    "[MetricKit] t0 f0 QAudionApp + 1.5",
    # the prefix that the redactors eat, and near misses of the prefixes
    "[CrashReporter] 4   QAudionApp   0x000000010467a828 QAudionApp + 550952",
    "[CrashReporter] begin",
    "[crash] begin", "[Crash]begin", "[Crash]  begin", "[Crash] Begin", "[MetricKit]  bin QAudionApp uuid=" + UUID,
    # values outside their sets
    "[Crash] rec app_ver=1.0.1300 sig=1000 name=SIGBUS main=0 tid=1 tname=main ts=1 frames=1",
    "[Crash] rec app_ver=1.0.1300 sig=10 name=SIGKILL main=0 tid=1 tname=main ts=1 frames=1",
    "[Crash] rec app_ver=1.0.1300 sig=10 name=SIGBUS main=2 tid=1 tname=main ts=1 frames=1",
    "[Crash] rec app_ver=1.0.1300 sig=10 name=SIGBUS main=0 tid=-1 tname=main ts=1 frames=1",
    "[Crash] rec app_ver=1.0.1300 sig=10 name=SIGBUS main=0 tid=1 tname=" + "a" * 20 + " ts=1 frames=1",
    "[Crash] rec app_ver=1.0.1300 sig=10 name=SIGBUS main=0 tid=1 tname=a b ts=1 frames=1",
    "[Crash] rec app_ver=1.0.1300 sig=10 name=SIGBUS main=0 tid=1 tname=main ts=1 frames=1000",
    "[Crash] rec sig=10 name=SIGBUS main=0 tid=1 tname=main ts=1 frames=1",
    "[Crash] img QAudionApp uuid=0123abcd.4567.89ab.cdef.0123456789ab",
    "[Crash] img QAudionApp uuid=0123ABCD-4567-89AB-CDEF-0123456789AB",
    "[Crash] img QAudionApp uuid=0123ABCD4567.89AB.CDEF.0123456789AB",
    "[Crash] fatal at=Chat.swift:1234567 why=index",
    "[Crash] fatal at=/Users/someone/Chat.swift:12 why=index",
    "[Crash] fatal at=Chat.swift:12 why=Index out of range",
    "[Crash] fatal at=Chat.swift:12 why=alice",
    "[Crash] fatal Fatal error: Index out of range",
    "[Crash] fatal at=" + "a" * 20 + ".swift:12 why=index",
    "[Crash] ctx in_call=1 native=1 call8=abcd1234 phase=media user=alice",
    "[Crash] ctx in_call=1 native=1 call8=ABCD1234 phase=media",
    "[Crash] ctx in_call=1 native=1 call8=abcd1234efgh phase=media",
    "[Crash] ctx in_call=2 native=1 phase=media",
    "[Crash] ctx hello",
    "[Crash] unparsed bytes=-1", "[Crash] unparsed bytes=1234567890",
    "[MetricKit] thread 3 attr=2 frames=17 shown=4",
    "[MetricKit] thread 3 attr=0 frames=17 shown=4 empty=0",
    "[MetricKit] thread 3 attr=0 frames=17 shown=1000",
    "[MetricKit] crash threads total=12 attributed=x attributed_count=1 chosen=1 pick=attributed shown=12",
    "[MetricKit] crash threads total=12 attributed=1 attributed_count=1 chosen=1 pick=random shown=12",
    "[MetricKit] crash reason exc NSInvalid Argument cls NSArray",
    "[MetricKit] crash reason exc a cls b message=hello world",
    "[MetricKit] crash vm kind=unmapped prot=rwx",
    "[MetricKit] crash vm kind=unmapped prot=rw-/rwx 0x100000000",
    "[MetricKit] crash vm kind=" + "a" * 19 + " prot=-",
    # queue lines with a value outside its set
    "report held why=alice attempt=1",
    "report held why=no_token attempt=1000",
    "report dropped why=bad_url trig=other",
    "report dropped why=bad_url",
    "report dropped why=accounts trig=manual",
    "report dropped why=Account trig=manual",
    "report kept why=other total=1",
    "queue saved n=100 kb=1",
    "queue saved n=1 kb=-1",
    "queue disk fail=everything",
    "queue read deferred why=other n=1",
    "queue read deferred why=locked n=100",
    "queue read deferred why=locked n=1 path=/var/mobile/x",
    "queue disk fail=write path=/var/mobile/x",
]

# The whole-line rule refuses every forged line, in every tag it could serve. (A forged line may still go through the ordinary
# gates of the shipper, as any line of the app does; what is pinned here is that the closed rule does not carry it.)
for line in FORGED:
    for tag in ("call", "stdout"):
        checks += 1
        if m._is_closed_grammar_line(tag, line) and not m._RE_VOICE_FULL.match(line):
            failures.append("the closed rule carries a forged line under %r: %r" % (tag, line))
    checks += 1
    if m._is_closed_grammar_line("bugreport", line):
        failures.append("the queue rule carries a forged line: %r" % (line,))
    # whatever the ordinary gates do with it, an address of 16 hex digits never ships
    if "0x0000" in line:
        for tag in ("call", "stdout"):
            checks += 1
            out = shipped(line, tag)
            if out is not None and "0x000000010467a828" in out:
                failures.append("an address shipped verbatim: %r" % (out,))

checks += 2
for name in ("_RE_CRASH_FULL", "_RE_BUGREPORT_FULL"):
    if not getattr(m, name, None):
        failures.append("%s is missing" % name)

print("%d checks, %d failures" % (checks, len(failures)))
for f in failures:
    print("FAIL:", f)
sys.exit(1 if failures else 0)
