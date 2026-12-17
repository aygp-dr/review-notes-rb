#!/usr/bin/env python3
"""Host-app profile gate (host.org): an app on in development, installed and off, absent in production. Standard library only.

  python3 gates/host.py --self-test
  python3 gates/host.py --mode dev     --url http://127.0.0.1:PORT/ [--page /] [--script /review-notes.js] [--base B] [--own-overlay]
  python3 gates/host.py --mode dev-off --url http://127.0.0.1:PORT/ [--page /] [--script /review-notes.js] [--base B]
  python3 gates/host.py --mode prod    --url http://127.0.0.1:PORT/ [--page /] [--script /review-notes.js] [--base B]

Exit 0 pass, 1 a rule failed (one line each, rule first), 2 could not check (never a pass).
It knows no framework: it reads the app's URL over HTTP, and nothing else (H1).
"""
import argparse
import html.parser
import http.client
import json
import pathlib
import re
import secrets
import socket
import sys
import urllib.parse

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
VERSION = re.search(r"^#\+PROPERTY: version (\S+)", (ROOT / "host.org").read_text(), re.M).group(1)
SPEC = re.search(r"^#\+PROPERTY: spec (\S+)", (ROOT / "host.org").read_text(), re.M).group(1)
# R1: a claim's spec is the version without a draft suffix, so a draft profile
# expects its spec's base version.
SPEC = SPEC.split("-draft.")[0]
OVERLAY = ROOT / "overlay" / "review-notes.js"
BASE = json.loads((ROOT / "oracle" / "manifest.json").read_text())["base"]
LOOPBACK = {"127.0.0.1", "localhost", "::1"}
JAVASCRIPT = {"text/javascript", "application/javascript"}
METHODS = ("GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS")
MODES = ("dev", "dev-off", "prod")
TIMEOUT_S = 10
FLAG = re.compile(r"[A-Za-z0-9._-]{1,64}")  # spec N4
LINGER_S = 0.5  # F1: how long to wait for bytes after a 204's headers


class CannotCheck(Exception):
    """H3: exit 2."""


class Reply:
    def __init__(self, status, headers, body):
        self.status, self.headers, self.body = status, headers, body

    def media_type(self):
        return self.headers.get("content-type", "").split(";")[0].strip().lower()

    def json(self):
        try:
            return json.loads(self.body)
        except ValueError:
            return None


class Scripts(html.parser.HTMLParser):
    """A page's script sources, and the content of each review-notes-flags meta element (spec O11)."""

    def __init__(self):
        super().__init__()
        self.sources, self.flags = [], []

    def handle_starttag(self, tag, attrs):
        named = dict(attrs)
        if tag == "script":
            src = named.get("src")
            if src:
                self.sources.append(src)
        if tag == "meta" and (named.get("name") or "").strip().lower() == "review-notes-flags":
            self.flags.append(named.get("content"))


def flags_problem(content):
    """D8: what is wrong with a review-notes-flags meta element's content, or None."""
    if content is None:
        return "has no content"
    try:
        value = json.loads(content)
    except ValueError:
        return f"isn't JSON: {content[:60]!r}"
    if not isinstance(value, dict) or set(value) != {"flags", "overridden"}:
        return f"isn't {{\"flags\", \"overridden\"}}: {content[:60]!r}"
    flags, overridden = value["flags"], value["overridden"]
    if not isinstance(flags, dict):
        return f"has flags that aren't an object: {flags!r}"[:120]
    bad = [f"{key}={variant!r}" for key, variant in flags.items()
           if not (FLAG.fullmatch(key) and isinstance(variant, str) and FLAG.fullmatch(variant))]
    if bad:
        return f"has a key or variant that isn't [A-Za-z0-9._-]{{1,64}}: {bad[0][:80]}"
    if not isinstance(overridden, list) or not all(isinstance(key, str) for key in overridden):
        return f"has overridden that isn't a list of keys: {overridden!r}"[:120]
    if len(set(overridden)) != len(overridden):
        return "repeats a key in overridden"
    missing = [key for key in overridden if key not in flags]
    if missing:
        return f"overrides {missing[0][:64]!r}, which isn't in flags"
    return None


def identity_shaped(identity):
    """D7, spec R1 and I1: org, repo and worktree are non-empty strings; branch and agent, when there, are strings."""
    return (isinstance(identity, dict) and set(identity) <= {"org", "repo", "worktree", "branch", "agent", "operator"}
            and all(isinstance(identity.get(key), str) and identity[key] for key in ("org", "repo", "worktree"))
            and all(isinstance(identity[key], str) for key in ("branch", "agent", "operator") if key in identity))


def loopback(url):
    parts = urllib.parse.urlsplit(url)
    return parts.scheme == "http" and parts.hostname in LOOPBACK


class HostGate:
    def __init__(self, url, mode, page="/", script="/review-notes.js", base=BASE, own_overlay=False):
        if not loopback(url):
            raise CannotCheck(f"H1: {url} isn't an http URL on loopback")
        self.url, self.mode, self.page, self.script, self.base = url, mode, page, script, base.rstrip("/")
        self.own_overlay = own_overlay
        parts = urllib.parse.urlsplit(url)
        self.host = parts.netloc
        self.connect = (parts.hostname, parts.port or 80)
        self.failures, self.notes, self.filed = [], [], []
        self.tag = secrets.token_hex(3)
        self.run = f"rn-host-{self.tag}"
        self.prefix = "app"

    # --- helpers

    def fail(self, rule, message):
        self.failures.append(f"{rule} {message}")

    def expect(self, rule, condition, message):
        if not condition:
            self.fail(rule, message)
        return bool(condition)

    def send(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection(*self.connect, timeout=TIMEOUT_S)
        sent = {"Host": self.host, **(headers or {})}
        data = None
        if body is not None:
            data = body if isinstance(body, bytes) else json.dumps(body).encode()
            sent.setdefault("Content-Type", "application/json")
        try:
            connection.request(method, path, body=data, headers=sent)
            answer = connection.getresponse()
            return Reply(answer.status, {k.lower(): v for k, v in answer.getheaders()}, answer.read())
        except OSError as problem:
            raise CannotCheck(f"{method} {path}: {problem}") from problem
        finally:
            connection.close()

    def send_raw(self, method, path, body=None, headers=None):
        """F1: the answer as bytes, read until the app closes or goes quiet, so a body after a 204's headers shows."""
        data = b"" if body is None else json.dumps(body).encode()
        sent = {"Host": self.host, **(headers or {}), "Connection": "close"}
        if body is not None:
            sent.update({"Content-Type": "application/json", "Content-Length": str(len(data))})
        head = "".join(f"{key}: {value}\r\n" for key, value in sent.items())
        chunks = []
        try:
            with socket.create_connection(self.connect, timeout=TIMEOUT_S) as raw:
                raw.sendall(f"{method} {path} HTTP/1.1\r\n{head}\r\n".encode() + data)
                while True:
                    if b"\r\n\r\n" in b"".join(chunks):
                        raw.settimeout(LINGER_S)  # the headers are in: what follows is the body, if any
                    try:
                        piece = raw.recv(65536)
                    except socket.timeout:
                        if b"\r\n\r\n" in b"".join(chunks):
                            break
                        raise
                    if not piece:
                        break
                    chunks.append(piece)
        except OSError as problem:
            raise CannotCheck(f"{method} {path}: {problem}") from problem
        answer, _, rest = b"".join(chunks).partition(b"\r\n\r\n")
        lines = answer.decode("latin-1").split("\r\n")
        found = re.match(r"HTTP/1\.\d (\d{3})", lines[0])
        fields = {key.strip().lower(): value.strip() for key, _, value in (line.partition(":") for line in lines[1:])}
        return Reply(int(found.group(1)) if found else 0, fields, rest)

    def context(self, driver="ops"):
        return {"traceparent": f"00-{secrets.token_hex(16)}-{secrets.token_hex(8)}-01",
                "baggage": f"{self.prefix}.driver={driver},{self.prefix}.run={self.run},gen_ai.agent.name=rn-host"}

    def note(self):
        return {"text": f"rn-host {self.tag}", "kind": "bug", "target": "dom", "path": self.page,
                "selector": "body", "rect": {"x": 1, "y": 2, "width": 3, "height": 4}}

    def post_note(self, headers):
        reply = self.send("POST", self.base, self.note(), {**self.context(), **headers})
        answer = reply.json()
        if reply.status == 201 and isinstance(answer, dict) and isinstance(answer.get("id"), str):
            self.filed.append(answer["id"])
        return reply

    def close_filed(self):
        """G4 as host.org D6 names it: close what the gate filed, also after a failure."""
        closed = []
        for note_id in self.filed:
            reply = self.send("POST", f"{self.base}/{note_id}", {"status": "wontfix", "reply": "rn-host check"},
                              {**self.context(driver="agent"), "Origin": f"http://{self.host}",
                               "Sec-Fetch-Site": "same-origin"})
            closed.append((note_id, reply.status))
        self.filed = []
        return closed

    def page_sources(self, reply):
        parser = Scripts()
        parser.feed(reply.body.decode("utf-8", "replace"))
        page_url = urllib.parse.urljoin(self.url, self.page)
        return [urllib.parse.urlsplit(urllib.parse.urljoin(page_url, src)) for src in parser.sources]

    # --- dev

    def run_dev(self):
        page = self.send("GET", self.page)
        claim = self.send("GET", self.base, headers=self.context())
        if self.expect("D1", claim.status == 200 and claim.media_type() == "application/json",
                       f"GET {self.base} is {claim.status} {claim.media_type() or '-'}, not 200 application/json"):
            answer = claim.json()
            spec = answer.get("spec") if isinstance(answer, dict) else None
            self.expect("D1", spec == SPEC, f"the claim's spec is {spec!r}, not {SPEC!r}")
            if isinstance(answer, dict) and isinstance(answer.get("prefix"), str):
                self.prefix = answer["prefix"]
            if isinstance(answer, dict):
                identity = answer.get("identity")
                self.expect("D7", identity_shaped(identity),
                            f"the claim's identity is {identity!r}, not {{\"org\", \"repo\", \"worktree\", \"branch\"?, \"agent\"?, \"operator\"?}} of strings")

        script = self.send("GET", self.script)
        if self.expect("D2", script.status == 200 and script.media_type() in JAVASCRIPT,
                       f"GET {self.script} is {script.status} {script.media_type() or '-'}, not 200 JavaScript"):
            if self.own_overlay:
                self.expect("D2", script.body.strip(), "the app's own overlay is empty")
                self.notes.append("D2 own overlay: not compared with overlay/review-notes.js")
            else:
                self.expect("D2", script.body == OVERLAY.read_bytes(),
                            f"{self.script} isn't overlay/review-notes.js ({len(script.body)} bytes, "
                            f"not {OVERLAY.stat().st_size})")

        if self.expect("D3", page.status == 200 and page.media_type() == "text/html",
                       f"GET {self.page} is {page.status} {page.media_type() or '-'}, not 200 text/html"):
            origin = urllib.parse.urlsplit(self.url)
            tagged = [s for s in self.page_sources(page)
                      if (s.scheme, s.netloc) == (origin.scheme, origin.netloc) and s.path == self.script]
            self.expect("D3", tagged, f"{self.page} has no <script> for {self.script} on its own origin")
            self.check_flags_meta(page)

        try:
            foreign = self.post_note({"Origin": "http://rn-host.example"})
            self.expect("D4", foreign.status == 403, f"a note with a cross-site Origin is {foreign.status}, not 403")
            fetched = self.post_note({"Sec-Fetch-Site": "cross-site"})
            self.expect("D4", fetched.status == 403,
                        f"a note with Sec-Fetch-Site: cross-site is {fetched.status}, not 403")

            elsewhere = self.send("GET", self.base, headers={**self.context(), "Host": "rn-host.example"})
            self.expect("D5", elsewhere.status in (400, 403, 421),
                        f"GET {self.base} with Host rn-host.example is {elsewhere.status}, not 400, 403 or 421")

            own = self.post_note({"Origin": f"http://{self.host}", "Sec-Fetch-Site": "same-origin"})
            answer = own.json()
            if self.expect("D6", own.status == 201, f"a same-origin note with no form token is {own.status}, not 201"):
                note_id = answer["id"] if isinstance(answer, dict) else None
                for closed_id, status in self.close_filed():
                    if closed_id == note_id:
                        self.expect("D6", status == 200, f"a status wontfix for {note_id} is {status}, not 200")
        finally:
            self.close_filed()

    def check_flags_meta(self, page):
        """D8: the page's flags meta element (spec O11), when it has one, is well formed. Absent passes."""
        parser = Scripts()
        parser.feed(page.body.decode("utf-8", "replace"))
        if not parser.flags:
            return
        if self.expect("D8", len(parser.flags) == 1, f"{self.page} has {len(parser.flags)} review-notes-flags meta elements, not one"):
            problem = flags_problem(parser.flags[0])
            self.expect("D8", problem is None, f"{self.page}'s review-notes-flags meta {problem}")

    # --- dev, installed and off

    def run_dev_off(self):
        page = self.send("GET", self.page)
        found = []
        for path in (self.base, f"{self.base}/capture", f"{self.base}/fb-0000000000000000",
                     f"{self.base}/fb-0000000000000000/route", f"{self.base}/rn-host"):
            for method in METHODS:
                body = {} if method in ("POST", "PUT", "PATCH") else None
                for attempt in ("first", "second"):  # F1: a reused (frozen, shared) response shows the second time
                    reply = self.send_raw(method, path, body, self.context())
                    length = reply.headers.get("content-length")
                    if reply.status != 204 or reply.body or length not in (None, "0"):
                        found.append(f"{method} {path} ({attempt} time) is {reply.status}"
                                     + (f" with a body of {len(reply.body)} bytes" if reply.body else "")
                                     + (f" with Content-Length {length}" if length not in (None, "0") else ""))
        self.expect("F1", not found, "not 204 with no body: " + "; ".join(found[:4])
                    + (f"; {len(found) - 4} more" if len(found) > 4 else ""))

        if self.expect("F2", page.status == 200 and page.media_type() == "text/html",
                       f"GET {self.page} is {page.status} {page.media_type() or '-'}, not 200 text/html"):
            name = self.script.rsplit("/", 1)[-1]
            tagged = [s.geturl() for s in self.page_sources(page) if s.path.endswith("/" + name)]
            self.expect("F2", not tagged, f"{self.page} has a <script> for {tagged[0] if tagged else ''} while the server is off")
            if tagged:
                script = self.send("GET", self.script)
                self.expect("F3", script.status != 404, f"{self.page} names {tagged[0]}, and GET {self.script} is a 404")

    # --- prod

    def run_prod(self):
        page = self.send("GET", self.page)
        found = []
        for path in (self.base, f"{self.base}/capture", f"{self.base}/fb-0000000000000000", f"{self.base}/rn-host"):
            for method in METHODS:
                body = {} if method in ("POST", "PUT", "PATCH") else None
                reply = self.send(method, path, body, self.context())
                if reply.status != 404:
                    found.append(f"{method} {path} is {reply.status}")
        self.expect("X1", not found, "not 404: " + "; ".join(found[:4]) + (f"; {len(found) - 4} more" if len(found) > 4 else ""))

        script = self.send("GET", self.script)
        self.expect("X2", script.status == 404, f"GET {self.script} is {script.status}, not 404")

        if self.expect("X3", page.status == 200 and page.media_type() == "text/html",
                       f"GET {self.page} is {page.status} {page.media_type() or '-'}, not 200 text/html"):
            name = self.script.rsplit("/", 1)[-1]
            tagged = [s.geturl() for s in self.page_sources(page) if s.path.endswith("/" + name)]
            self.expect("X3", not tagged, f"{self.page} has a <script> for {tagged[0] if tagged else ''}")

    def run_all(self):
        {"dev": self.run_dev, "dev-off": self.run_dev_off, "prod": self.run_prod}[self.mode]()
        return self.failures


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--mode", choices=MODES)
    parser.add_argument("--url")
    parser.add_argument("--page", default="/")
    parser.add_argument("--script", default="/review-notes.js")
    parser.add_argument("--base", default=BASE)
    parser.add_argument("--own-overlay", action="store_true")
    options = parser.parse_args()
    if options.self_test:
        sys.path.insert(0, str(HERE))
        import host_selftest
        return host_selftest.run(sys.modules[__name__])
    if not (options.url and options.mode):
        parser.error("--mode and --url are required (or --self-test)")
    try:
        gate = HostGate(options.url, options.mode, options.page, options.script, options.base, options.own_overlay)
        failures = gate.run_all()
    except CannotCheck as problem:
        print(f"cannot check: {problem}", file=sys.stderr)
        return 2
    for line in failures:
        print(line)
    for line in gate.notes:
        print(f"note: {line}")
    print(f"fail: {len(failures)} problems" if failures
          else f"pass: host profile {VERSION} ({options.mode}), spec {SPEC}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
