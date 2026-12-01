#!/usr/bin/env python3
"""
W417 — fetch live-log chunks uploaded by the iOS LiveLogStreamer.

The server (bcrypto-server) discards original filenames and stores files
under server-generated UUIDs. There's no list-files API endpoint yet, so
we SSH to the VPS and read directly from /opt/bcrypto/data/files/.

Usage:
  python scripts/fetch-ios-live.py [--minutes 60] [--user-prefix abc12345] [--limit 50]

  --minutes       Look back N minutes (default 60)
  --user-prefix   Filter to chunks whose UTF-8 contents include the
                  given user-id prefix (LiveLogStreamer embeds the
                  filename in chunk names like
                  "qaudion-live-<userPrefix8>-<bootSession>-<seq6>.log"
                  but the server discards those — we instead search
                  the chunk BODY for the userPrefix). Optional.
  --limit         Max number of chunks to download (default 50)

Output:
  - Concatenated chunk bodies to .cache/ios-logs/live-<timestamp>.log
  - Summary: file count, total bytes, time range, ERROR/WARN tags hit

Requires:
  - paramiko (`pip install paramiko`)
  - VPS credentials in VPS_ACCESS.md (bcrypto-server repo) or env vars:
      QAUDION_VPS_HOST, QAUDION_VPS_USER, QAUDION_VPS_PASS
  - the VPS host key must be KNOWN (no trust-on-first-use, fail-closed): the pinned
    prod ED25519 key in scripts/vps_known_hosts (deploy it NEXT TO the script), or a
    file named by env QAUDION_VPS_KNOWN_HOSTS, or ~/.ssh/known_hosts. An unknown or
    changed key aborts with exit 1 and an error that says how to verify/add it.
"""

import os
import re
import sys
import time
import argparse
import io
import subprocess
from pathlib import Path

try:
    import paramiko
except ImportError:
    print("ERROR: paramiko not installed. `pip install paramiko`", file=sys.stderr)
    sys.exit(1)


def _vps_key_path():
    """Private key for the prod VPS: env QAUDION_VPS_KEY / VPS_SSH_KEY, else
    the dev-box default the other prod tools (ship-ios-logs.py, phone-debug,
    deploy.py) use. Returns None when no readable key exists so callers can
    fall back. Identical to ship-ios-logs.py::_vps_key_path."""
    for cand in (os.environ.get("QAUDION_VPS_KEY"), os.environ.get("VPS_SSH_KEY"),
                 str(Path.home() / ".claude" / "bin" / "bcrypto_vps_ed25519")):
        if cand:
            p = Path(os.path.expanduser(cand))
            if p.is_file():
                return str(p)
    return None


def _load_vps_creds():
    """Load VPS credentials from environment variables or VPS_ACCESS.md.

    W-VPSKEYAUTH parity with ship-ios-logs.py: the prod VPS is publickey-only
    post-migration-hardening, so QAUDION_VPS_PASS is optional once a key is
    available (_vps_key_path()) -- requiring all three env vars used to force
    every caller down the stale VPS_ACCESS.md fallback whenever the password
    var was unset, even though key auth alone was already sufficient.
    """
    host = os.environ.get("QAUDION_VPS_HOST")
    user = os.environ.get("QAUDION_VPS_USER")
    password = os.environ.get("QAUDION_VPS_PASS")
    if host and user and (password or _vps_key_path()):
        return host, user, password or ""

    # Fall back to VPS_ACCESS.md in sibling bcrypto-server repo
    candidates = [
        Path(__file__).parent.parent.parent / "bcrypto-server" / "VPS_ACCESS.md",
        Path.home() / "DEV APP" / "BCRYPTO" / "apps" / "bcrypto-server" / "VPS_ACCESS.md",
    ]
    for p in candidates:
        if p.exists():
            text = p.read_text(encoding="utf-8")
            # Values may be wrapped in markdown backticks (`root@host`,
            # `Bcrypt2026`) — allow an optional leading backtick and stop the
            # capture at a backtick/whitespace so the token is clean.
            h = re.search(r"\*\*IP\*\*:\s*`?([^`\s]+)", text)
            u = re.search(r"\*\*SSH\*\*:\s*`?(\w+)@", text)
            pw = re.search(r"\*\*Password root\*\*:\s*`?([^`\s]+)", text)
            if h and u and (pw or _vps_key_path()):
                return h.group(1), u.group(1), (pw.group(1) if pw else "")

    print("ERROR: VPS credentials not found.", file=sys.stderr)
    print("Set env vars QAUDION_VPS_HOST / QAUDION_VPS_USER (+ QAUDION_VPS_PASS if no SSH key)",
          file=sys.stderr)
    print("or place VPS_ACCESS.md in the bcrypto-server sibling repo.", file=sys.stderr)
    sys.exit(1)


VPS_HOST, VPS_USER, VPS_PASS = _load_vps_creds()
DATA_DIR = "/opt/bcrypto/data/files"
SERVICE_LOG_LINES = 50  # also fetch last N journalctl lines for context


# --- BEGIN vps-host-key-verification (identical in the four SSH scripts) ---
# W-HOSTKEY (2026-10-02): the prod VPS host key is VERIFIED, never trusted on
# first use. This block is the SAME in ship-ios-logs.py, ship-server-logs.py,
# fetch-ios-live.py and correlate-call.py (the tools stay self-contained and
# importlib-free); test_vps_host_key_pin.py fails when the copies drift.
#
# FAIL-CLOSED: a host with NO known key is refused before any connection is
# opened, and a host whose key differs from the known one is refused too
# (BadHostKeyException). Either way: one clear error naming the host, exit 1,
# never a fallback to another policy, key or password. The client policy is
# paramiko.RejectPolicy; save_host_keys is never called.
#
# Known keys, highest precedence first (the first entry per host + key type wins):
#   1. the file named by env QAUDION_VPS_KNOWN_HOSTS (set but missing = exit 1)
#   2. vps_known_hosts next to this script (the pinned ED25519 key of the prod VPS)
#   3. the user's ~/.ssh/known_hosts
# All three are loaded into the ONE store paramiko consults for a client
# (client.get_host_keys()). Do not mix in client.load_system_host_keys(): paramiko
# reads that second store first and ignores the other one for every host it
# knows, so a stale ~/.ssh/known_hosts entry would silently shadow the pin.
#
# paramiko's connect() moves the key type of a known host to the front of its
# host-key algorithm list, so an ED25519-only pin still verifies a server that
# also offers RSA/ECDSA. A server that cannot present the pinned type fails as a
# key mismatch, never as an accepted unknown key. No paramiko attribute is
# touched at import time (the unit tests stub the module when it is missing).

def _pinned_known_hosts():
    return Path(__file__).resolve().parent / "vps_known_hosts"


def _key_fingerprint(key):
    """'ssh-ed25519 SHA256:<b64>' exactly as `ssh-keygen -lf` prints it."""
    import base64
    import hashlib
    digest = hashlib.sha256(key.asbytes()).digest()
    return "%s SHA256:%s" % (key.get_name(),
                             base64.b64encode(digest).decode("ascii").rstrip("="))


def _new_ssh_client():
    """SSHClient that only talks to hosts whose key is already known."""
    client = paramiko.SSHClient()
    known = client.get_host_keys()
    files = []
    env = os.environ.get("QAUDION_VPS_KNOWN_HOSTS", "").strip()
    if env:
        envp = Path(os.path.expanduser(env))
        if not envp.is_file():
            print("ERROR: QAUDION_VPS_KNOWN_HOSTS names a missing file: %s" % env,
                  file=sys.stderr)
            sys.exit(1)
        files.append(envp)
    pinned = _pinned_known_hosts()
    if pinned.is_file():
        files.append(pinned)
    # paramiko.hostkeys.InvalidHostKey (a line whose key does not decode) derives
    # from Exception only, so it is named explicitly; looked up lazily because the
    # unit tests may stub paramiko without a hostkeys submodule.
    bad_line = getattr(getattr(paramiko, "hostkeys", None), "InvalidHostKey", ValueError)
    for p in files:
        try:
            known.load(str(p))
        except (OSError, ValueError, bad_line) as e:
            print("ERROR: cannot read known_hosts file %s: %s" % (p, e),
                  file=sys.stderr)
            sys.exit(1)
    try:
        known.load(os.path.expanduser("~/.ssh/known_hosts"))
    except (OSError, ValueError, bad_line):
        # The user's own file is optional, and one bad line in it must not stop
        # the tools: paramiko stops reading at that line, so fewer keys are known,
        # which is still fail-closed (the pin above is already loaded).
        pass
    client.set_missing_host_key_policy(paramiko.RejectPolicy())
    return client


def _hostkey_exit(client, host, why, offered, expected):
    """Print one actionable ASCII error and exit 1 (no traceback, no fallback)."""
    try:
        client.close()
    except Exception:  # noqa: BLE001
        pass
    msg = ["ERROR: SSH host key verification FAILED for %s: %s." % (host, why)]
    if offered is not None:
        msg.append("  presented: %s" % _key_fingerprint(offered))
    if expected is not None:
        msg.append("  known    : %s" % _key_fingerprint(expected))
    msg += [
        "  Refusing to connect: an unknown or changed host key is never trusted and",
        "  there is no fallback. Verify the key on the server itself",
        "  (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`) and, if it is the",
        "  legitimate one (e.g. the server was reinstalled), put the line",
        "  `%s ssh-ed25519 <key>` into" % host,
        "  %s" % _pinned_known_hosts(),
        "  (or into the file named by QAUDION_VPS_KNOWN_HOSTS, or ~/.ssh/known_hosts).",
        "  Delete the stale line first: the first entry per host and key type wins.",
        "  Never copy the key from the connection under test.",
    ]
    print(("\n".join(msg)).encode("ascii", "replace").decode("ascii"), file=sys.stderr)
    sys.exit(1)


def _connect_verified(client, host, **kw):
    """client.connect(host, **kw) for a host whose key is already known. An
    unknown host is refused before anything is sent, a changed key right after
    the key exchange; every other failure (network, auth) propagates unchanged."""
    port = kw.get("port", 22)
    name = host if port == 22 else "[%s]:%d" % (host, port)
    if client.get_host_keys().lookup(name) is None:
        _hostkey_exit(client, host,
                      "no known key for this host (nothing was sent)", None, None)
    try:
        client.connect(host, **kw)
    except paramiko.BadHostKeyException as e:
        _hostkey_exit(client, host, "the presented key does NOT match the known key",
                      e.key, e.expected_key)
# --- END vps-host-key-verification ---

def ssh_connect():
    client = _new_ssh_client()
    # Prefer SSH KEY auth (bcrypto_vps_ed25519). A successful key auth sends NO
    # password, so it can NEVER trip fail2ban's sshd jail — which is exactly what
    # locked the operator IP out (a failed password attempt got us banned, and
    # "we are the operators, we must never be banned"). Password stays only as a
    # last-resort fallback. Use the env override QAUDION_VPS_KEY if set.
    key_path = _vps_key_path()
    if key_path:
        try:
            _connect_verified(client, VPS_HOST, username=VPS_USER,
                              key_filename=key_path, timeout=15,
                              look_for_keys=False, allow_agent=False)
            return client
        except Exception as e:  # noqa: BLE001 — fall back to password on any key error
            print(f"[ssh] key auth failed ({e}); falling back to password",
                  file=sys.stderr)
            client = _new_ssh_client()
    _connect_verified(client, VPS_HOST, username=VPS_USER, password=VPS_PASS,
                      timeout=15, look_for_keys=False, allow_agent=False)
    return client


def run(client, cmd):
    stdin, stdout, stderr = client.exec_command(cmd)
    return stdout.read().decode("utf-8", errors="replace"), stderr.read().decode("utf-8", errors="replace")


def _maybe_symbolicate(dump_path, skip):
    """If the pulled telemetry contains a [CrashReporter] (W472) crash dump, auto-run
    scripts/symbolicate.py on it so the stripped 'QAudionApp + <offset>' frames come back
    as file:line -- no Mac required (symbolicate.py downloads the build's dSYM artifact
    dsyms-<ver>, uploaded by ios-testflight.yml from v1.0.663+, encrypted since the repo is
    public: it is decrypted on the key host). Best-effort: never fails the telemetry pull."""
    if skip:
        return
    try:
        text = dump_path.read_text(encoding="utf-8", errors="replace")
    except Exception:
        return
    # [CrashReporter] = W472 in-process signal backtrace.
    # [Crash]         = the same record in the redactor-proof shape (`[Crash] fr <n> <image> + <offset>`).
    # [MetricKit]     = W-MK watchdog/SIGKILL crash frames (0x8BADF00D etc.),
    #   the ONLY stack source for a RunningBoard kill (no signal handler runs).
    #   Both emit stripped 'QAudionApp + <offset>' frames symbolicate.py resolves.
    has_crash = (("[CrashReporter]" in text or "[Crash] fr " in text or "[MetricKit] crash stack" in text)
                 and "QAudionApp + " in text) \
        or bool(re.search(r"signal\s*5|SIGTRAP|SIGSEGV|SIGABRT|0x8BADF00D", text))
    if not has_crash:
        return
    sym = Path(__file__).resolve().parent / "symbolicate.py"
    if not sym.exists():
        return
    print("\n=== crash detected -> auto-symbolicating (scripts/symbolicate.py) ===")
    try:
        r = subprocess.run([sys.executable, str(sym), "--crash", str(dump_path)],
                           capture_output=True, text=True, timeout=180)
        out = (r.stdout or "").strip()
        err = (r.stderr or "").strip()
        if out:
            print(out)
        if r.returncode != 0:
            print(f"(symbolicate.py exit {r.returncode})")
            if err:
                print(err[:500])
            print("Note: needs the crashing build's dSYM (artifact dsyms-<ver>, from "
                  "v1.0.663+; age-encrypted since the repo is public, symbolicate.py decrypts it "
                  "on the key host through ssh, see its docstring). Pre-1.0.663 builds "
                  "have no staged dSYM to symbolicate against.")
    except Exception as e:
        print(f"(auto-symbolication skipped: {e})")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--minutes", type=int, default=60, help="lookback window in minutes")
    ap.add_argument("--user-prefix", type=str, default="", help="filter chunks containing this user-id prefix in body")
    ap.add_argument("--limit", type=int, default=50, help="max chunks to download")
    ap.add_argument("--service-log", action="store_true", help="also pull bcrypto-server journalctl tail")
    ap.add_argument("--no-symbolicate", action="store_true",
                    help="skip auto-symbolication of any crash dump found in the pulled telemetry")
    args = ap.parse_args()

    print(f"=== bcrypto-server SSH @ {VPS_HOST} ===")
    client = ssh_connect()
    print("Connected.")

    # 1) List files modified in last N minutes across all shards.
    print(f"\n=== Listing files modified in last {args.minutes} minutes ===")
    cmd = (
        f"find {DATA_DIR} -type f -mmin -{args.minutes} "
        f"-printf '%T@ %s %p\\n' | sort -nr | head -{args.limit}"
    )
    out, err = run(client, cmd)
    if err:
        print("STDERR:", err)
    files = []
    for line in out.strip().split("\n"):
        if not line:
            continue
        parts = line.split(None, 2)
        if len(parts) != 3:
            continue
        mtime_s, size_s, path = parts
        files.append((float(mtime_s), int(size_s), path))

    if not files:
        print(f"No files modified in last {args.minutes} minutes.")
        print("LiveLogStreamer may not have started, or no auth/upload yet.")
        client.close()
        return

    print(f"Found {len(files)} candidate files:")
    for mtime_s, size_s, path in files[:20]:
        ts = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(mtime_s))
        print(f"  {ts}  {size_s:>8} bytes  {path}")
    if len(files) > 20:
        print(f"  ... +{len(files)-20} more")

    # 2) Download each, look for W417 chunks (UTF-8 .log content).
    out_dir = Path(__file__).parent.parent / ".cache" / "ios-logs"
    out_dir.mkdir(parents=True, exist_ok=True)
    out_path = out_dir / f"live-{int(time.time())}.log"

    sftp = client.open_sftp()
    matched = 0
    total_bytes = 0
    err_count = 0
    warn_count = 0
    tag_hits = {}

    print(f"\n=== Downloading + filtering chunks ===")
    with open(out_path, "wb") as out_f:
        for mtime_s, size_s, path in files:
            if size_s == 0:
                continue
            if size_s > 256 * 1024:  # skip large blobs (probably user attachments)
                continue
            try:
                with sftp.open(path, "rb") as rf:
                    blob = rf.read()
            except Exception as e:
                print(f"  skip {path}: {e}")
                continue
            # Heuristic: a W417 chunk is UTF-8 plain text starting with
            # an ISO8601 timestamp.
            try:
                txt = blob.decode("utf-8")
            except UnicodeDecodeError:
                continue
            first_line = txt.split("\n", 1)[0] if txt else ""
            iso_re = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}")
            if not (iso_re.match(first_line) or first_line.startswith('{"type":"header"') or first_line.startswith('{"ts"')):
                continue  # not a W417 chunk
            if args.user_prefix and args.user_prefix not in txt:
                continue
            # Match!
            ts = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(mtime_s))
            header = f"\n\n========== chunk {os.path.basename(path)} (mtime {ts}, {size_s}B) ==========\n"
            out_f.write(header.encode("utf-8"))
            out_f.write(blob)
            matched += 1
            total_bytes += size_s
            for line in txt.split("\n"):
                if " ERROR " in line:
                    err_count += 1
                if " WARN " in line:
                    warn_count += 1
                m = re.search(r"\[([a-z][a-zA-Z0-9._-]+)\]", line)
                if m:
                    tag = m.group(1)
                    tag_hits[tag] = tag_hits.get(tag, 0) + 1

    sftp.close()

    # 3) Optional: bcrypto-server journalctl tail.
    if args.service_log:
        print("\n=== bcrypto-server journalctl tail ===")
        out, _ = run(client, f"journalctl -u bcrypto-server -n {SERVICE_LOG_LINES} --no-pager")
        print(out)

    client.close()

    # 4) Summary.
    print(f"\n=== W417 chunk match summary ===")
    print(f"Matched W417 chunks: {matched}")
    print(f"Total bytes:         {total_bytes:,}")
    if matched:
        print(f"ERROR lines:         {err_count}")
        print(f"WARN lines:          {warn_count}")
        if tag_hits:
            top = sorted(tag_hits.items(), key=lambda kv: kv[1], reverse=True)[:15]
            print(f"Top tags:")
            for tag, cnt in top:
                print(f"  {tag:20} {cnt}")
        print(f"\nFull dump: {out_path}")
        _maybe_symbolicate(out_path, args.no_symbolicate)
    else:
        print("\nNo W417 chunks found in window. Possible reasons:")
        print("  1. v1.0.398+ not yet installed on iPhone")
        print("  2. App not launched / not authenticated since install")
        print("  3. iPhone has no network (chunks dropped silently)")
        print("  4. Apple TestFlight processing not yet complete (~5-15 min)")


if __name__ == "__main__":
    main()
