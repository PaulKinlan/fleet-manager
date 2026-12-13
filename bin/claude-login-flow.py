#!/usr/bin/env python3
"""claude-login-flow.py — drive `claude auth login` for the dashboard, so renewing the hub's Claude
subscription lease does not need a shell.

WHY (Paul, 2026-10-09: "Just make sure the UI to renew the lease via Claude login is built"). The hub is
the ONLY machine allowed to hold and refresh Paul's subscription logins: it refreshes them, and
remote/auth-broker.sh pushes ACCESS tokens (refresh token stripped) to every VM, because two machines
refreshing the same login log each other out. When the login finally expires, the only way back was to
ssh in and run an interactive `claude auth login`. This makes that a button.

The flow is inherently two-step, so it is modelled honestly:
  1. `claude auth login` opens a browser, or prints an OAuth URL and waits on stdin for a code.
  2. Paul opens the URL, authorises, and pastes the code back.
So this process: prints the URL into a state file, waits for the code, feeds it in, and reports the
result. It is a pty, not a pipe, because the CLI behaves differently when stdin is not a terminal.

State file (JSON, 0600) is the only interface the UI reads; the code arrives in a separate file and is
deleted as soon as it is used. No token value is ever written to the state file or to stdout.
"""
import argparse, json, os, pty, re, select, sys, time

URL_RE = re.compile(r"https://\S*(?:/oauth/|/authorize)\S*")


def write_state(path, **kw):
    tmp = f"{path}.tmp"
    with open(tmp, "w") as f:
        json.dump(kw, f)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def redact(text, secret):
    """Remove a pasted code from text we are about to persist.

    A pty ECHOES what is written to it, so the code we send ends up in the diagnostic buffer - and that buffer
    becomes state.json's detail, which logins.status() returns and the dashboard renders. The fleet's rule for
    credentials is absolute: never printed, logged or transmitted. Redact the whole code and every prefix long
    enough to still be a usable secret (a partial write leaves a prefix behind), and mark that it happened
    rather than quietly trimming, so a reader knows the buffer was scrubbed. Call this BEFORE truncating: a
    slice can cut the code in half, and half a code is still a leak.
    """
    if not secret or not text:
        return text
    out = text
    floor = min(len(secret), 8)      # below this length a match is as likely to be prose as evidence
    for n in range(len(secret), floor - 1, -1):
        out = out.replace(secret[:n], "[code redacted]")
    return out


def redact_all(text, secrets):
    """Redact EVERY code this flow has sent, not only the most recent one.

    fleet-dvkb: `detail` used to be scrubbed with the LAST paste alone. An earlier code that was rejected and
    replaced is also a credential that the pty echoed into the buffer, so if the stalled-exchange branch ever
    fires with a different code in hand, the previous one would be persisted in the clear. Redacting the set
    removes the dependency on which code is "current".
    """
    out = text
    for secret in secrets:
        out = redact(out, secret)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True, help="directory for state.json (and where code.txt appears)")
    ap.add_argument("--unused-code-timeout", type=int, default=900, help="seconds to wait for the code")
    ap.add_argument("--total-timeout", type=int, default=1800, help="give up after this long (no orphaned flows)")
    ap.add_argument("--exchange-timeout", type=int, default=120,
                    help="seconds to wait for the CLI to finish exchanging a sent code before reporting failure")
    args = ap.parse_args()

    os.makedirs(args.dir, exist_ok=True)
    state = os.path.join(args.dir, "state.json")
    code_file = os.path.join(args.dir, "code.txt")
    try:
        os.unlink(code_file)
    except FileNotFoundError:
        pass

    write_state(state, state="starting", at=time.time(), url=None)

    pid, fd = pty.fork()
    if pid == 0:  # child: the real CLI, on a pty so it thinks it has a terminal
        os.execvp("claude", ["claude", "auth", "login"])

    buf, url, url_deadline = "", None, time.time() + 120
    sent_at, prev_sent, rejections = None, False, 0
    code = ""                       # the pasted code, once one has been sent
    sent_codes = []                 # every code this flow has sent, so redaction covers all of them
    # fleet-dvkb: the rejection re-prompt must be detected in output that arrived AFTER the code was sent, not
    # in the whole buffer. The pty buffer is cumulative, so the ORIGINAL "Paste code here" prompt is still in
    # it; matching against the whole buffer means the first chunk to arrive after a send is read as a
    # rejection, the operator is told their code was refused when it was never judged, and the
    # stalled-exchange path below can never be reached. That is what this counter-window is for.
    since_send = ""                 # ANSI-stripped output that arrived since the current code was written
    flow_deadline = time.time() + args.total_timeout
    while True:
        if time.time() > flow_deadline:
            try: os.write(fd, b"\x03")
            except OSError: pass
            write_state(state, state="expired", at=time.time(), url=url,
                        detail="the login flow ran too long and was cancelled; start again")
            try: os.waitpid(pid, 0)
            except ChildProcessError: pass
            return 0
        r, _, _ = select.select([fd], [], [], 1.0)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:      # the child closed the pty
                chunk = b""
            if chunk:
                text = chunk.decode("utf-8", "replace")
                buf = (buf + text)[-8000:]
                # strip ANSI so the URL is clean and the log stays greppable
                clean = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", buf)
                if prev_sent:
                    since_send += re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text)
                if not url:
                    m = URL_RE.search(clean)
                    if m:
                        url = m.group(0).rstrip(".,)")
                        write_state(state, state="waiting_code", at=time.time(), url=url)
                        code_deadline = time.time() + args.unused_code_timeout
                elif prev_sent and "Paste code here" in since_send:
                    # A REJECTED CODE RE-PROMPTS (found by feeding a bogus code): the flow stays
                    # usable instead of hanging "exchanging" forever. Let Paul paste again. The prompt is only
                    # honoured in output that arrived after the send - see since_send above (fleet-dvkb).
                    prev_sent, sent_at, rejections = False, None, rejections + 1
                    since_send = ""
                    code_deadline = time.time() + args.unused_code_timeout
                    write_state(state, state="waiting_code", at=time.time(), url=url,
                                detail=f"that code was not accepted ({rejections} attempt(s)); the CLI asks again. "
                                       "Open the link again if it has expired, then paste the new code.")
            else:
                break

        if url and not prev_sent:
            if os.path.exists(code_file):
                try:
                    with open(code_file) as f:
                        code = f.read().strip()
                finally:
                    try:
                        os.unlink(code_file)
                    except FileNotFoundError:
                        pass
                if code:
                    os.write(fd, (code + "\n").encode())
                    prev_sent, sent_at = True, time.time()
                    since_send = ""
                    if code not in sent_codes:
                        sent_codes.append(code)
                    write_state(state, state="exchanging", at=time.time(), url=url,
                                detail=("the CLI is exchanging the code for a token" if not rejections else None))
            elif code_deadline and time.time() > code_deadline:
                try: os.write(fd, b"\x03")     # Ctrl-C: do not leave a half-open flow behind
                except OSError: pass
                write_state(state, state="expired", at=time.time(), url=url,
                            detail="no code was entered in time; start again")
                try: os.waitpid(pid, 0)
                except ChildProcessError: pass
                return 0
        elif prev_sent and sent_at and time.time() > sent_at + args.exchange_timeout:
            try: os.write(fd, b"\x03")
            except OSError: pass
            write_state(state, state="error", at=time.time(), url=url,
                        detail="the code was sent but the CLI never completed: "
                               + redact_all(re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", buf), sent_codes)[-300:].strip())
            try: os.waitpid(pid, 0)
            except ChildProcessError: pass
            return 1
        elif not url and time.time() > url_deadline:
            write_state(state, state="error", at=time.time(), url=None,
                        detail="the CLI did not print a login URL: "
                               + redact_all(re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", buf), sent_codes)[-300:])
            try: os.waitpid(pid, 0)
            except ChildProcessError: pass
            return 1

    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass

    # Success is judged by the credential the CLI writes, not by its chatter.
    cred = os.path.expanduser("~/.claude/.credentials.json")
    ok, detail = False, redact_all(re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", buf), sent_codes)[-400:].strip()
    try:
        with open(cred) as f:
            cc = json.load(f).get("claudeAiOauth", {})
        ok = bool(cc.get("accessToken")) and int(cc.get("expiresAt") or 0) > time.time() * 1000
        detail = "" if ok else "the CLI finished but wrote no live access token"
    except Exception as e:                                   # noqa: BLE001
        detail = f"could not read the credential file: {e}"
    write_state(state, state="ok" if ok else "error", at=time.time(), url=url, detail=detail)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
