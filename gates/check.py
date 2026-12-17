#!/usr/bin/env python3
"""Conformance gate for the review-notes wire spec (spec.org). Standard library only.

  python3 gates/check.py --self-test
  python3 gates/check.py --url http://127.0.0.1:PORT/ --data-dir DIR [--base /api/feedback] [--off-url URL] [--slow]

Exit 0 pass, 1 a rule failed (one line each, rule first), 2 could not check (never a pass).
It checks E W R N A S V C T from outside: HTTP, and the files in the data dir. Not P or O (G1).
"""
import argparse
import base64
import contextlib
import datetime
import http.client
import json
import os
import pathlib
import re
import secrets
import socket
import struct
import sys
import tempfile
import threading
import time
import urllib.parse
import zlib

HERE = pathlib.Path(__file__).resolve().parent
MANIFEST = json.loads((HERE.parent / "oracle" / "manifest.json").read_text())
CAPS = MANIFEST["caps"]
PATTERNS = {name: re.compile(pattern) for name, pattern in MANIFEST["patterns"].items()}
SPAN = MANIFEST["span"]
WAIT_S = 3
T4_CAP, T4_WINDOW_S = 60, 60  # T4: spans per problem word per fixed window; the self-test shortens the window
T4_BURST, T4_OTHER = 150, 70  # refusals the T4 check sends: W2's, then bad JSON
T4_WORDS = ("host", "origin")  # T3's words for W1 and W2
NOTE_KEYS = {"record", "id", "time", "trace_id", "status", "untrusted", "kind", "target", "path", "text", "strokes",
             "for", "delivered", "build", "page_build", "selector", "rect", "snapshot", "pixmap", "about_trace",
             "flags", "flags_overridden", "flags_source", "capture", "driver", "run", "agent", "images",
             "ran", "where"}
NOTE_REQUIRED = {"record", "id", "time", "trace_id", "status", "untrusted", "kind", "target", "path", "text",
                 "strokes", "for", "delivered", "build", "driver", "ran"}
RUNNER_KEYS = ("driver", "run", "agent", "gen_ai.agent.name")  # N11: never allowed in where, nor <p>.*
STATUS_KEYS = {"record", "id", "time", "trace_id", "status", "untrusted", "driver", "sha", "reply", "run", "agent"}
STATUS_REQUIRED = {"record", "id", "time", "trace_id", "status", "untrusted", "driver"}
ROUTE_KEYS = {"record", "id", "time", "trace_id", "for", "delivered", "untrusted", "driver", "run", "agent"}
ROUTE_REQUIRED = {"record", "id", "time", "trace_id", "for", "untrusted", "driver"}
IDENTITY_REQUIRED, IDENTITY_OPTIONAL = ("org", "repo", "worktree"), ("branch", "agent", "operator")


class CannotCheck(Exception):
    """G5: exit 2."""


def png(width=2, height=2, padding=0):
    """A valid PNG, with `padding` extra bytes in an ignorable chunk."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = b"".join(b"\0" + b"\xff\xff\xff" * width for _ in range(height))
    parts = [b"\x89PNG\r\n\x1a\n", chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))]
    if padding:
        parts.append(chunk(b"teSt", b"\0" * (padding - 12)))
    return b"".join(parts + [chunk(b"IDAT", zlib.compress(rows)), chunk(b"IEND", b"")])


def b64(data):
    return base64.b64encode(data).decode()


class Reply:
    def __init__(self, status, headers, body):
        self.status, self.body = status, body
        self.headers = {key.lower(): value for key, value in headers}

    def json(self):
        try:
            return json.loads(self.body)
        except ValueError:
            return None


class Client:
    """One connection per request, so a refusal that closes the socket can't affect the next one."""

    def __init__(self, url, base):
        parsed = urllib.parse.urlsplit(url)
        if parsed.scheme != "http" or parsed.hostname not in ("127.0.0.1", "localhost"):
            raise CannotCheck(f"--url must be http on loopback, not {url}")
        self.host, self.port, self.base = parsed.hostname, parsed.port or 80, base

    def send(self, method, path="", body=None, headers=None, absolute=False):
        sent = {"Host": f"{self.host}:{self.port}"}
        data = body
        if body is not None and not isinstance(body, (bytes, str)):
            data = json.dumps(body)
        if isinstance(data, str):
            data = data.encode("utf-8", "surrogatepass")
        if method == "POST":
            sent["Content-Type"] = "application/json"
        sent.update(headers or {})
        sent = {key: value for key, value in sent.items() if value is not None}
        connection = http.client.HTTPConnection(self.host, self.port, timeout=20)
        try:
            connection.putrequest(method, path if absolute else self.base + path, skip_host=True, skip_accept_encoding=True)
            for key, value in sent.items():
                connection.putheader(key, value)
            if data is not None:
                connection.putheader("Content-Length", str(len(data)))
            try:
                connection.endheaders(data)
            except (BrokenPipeError, ConnectionResetError):
                pass  # refused before the body was read (W5, C2); the answer is still readable
            response = connection.getresponse()
            return Reply(response.status, response.getheaders(), response.read())
        except (OSError, http.client.HTTPException) as error:
            return Reply(0, [], f"{type(error).__name__}: {error}".encode())
        finally:
            connection.close()

    def unread_body(self, headers):
        """POST headers promising a body that is never sent. A guard that runs first answers anyway (W5)."""
        lines = [f"POST {self.base} HTTP/1.1"] + [f"{key}: {value}" for key, value in headers.items()]
        lines += ["Content-Length: 2000000", "Connection: close", "", ""]
        with socket.create_connection((self.host, self.port), timeout=3) as raw:
            raw.settimeout(3)
            raw.sendall("\r\n".join(lines).encode())
            try:
                head = raw.recv(4096).decode("latin-1")
            except OSError:
                return 0
        match = re.match(r"HTTP/1\.\d (\d{3})", head)
        return int(match.group(1)) if match else 0


class Gate:
    def __init__(self, url, data_dir, base, off_url=None, slow=False):
        self.client, self.data, self.base = Client(url, base), pathlib.Path(data_dir), base
        self.off = Client(off_url, base) if off_url else None
        self.slow, self.t4_mark = slow, 0
        self.failures, self.notes, self.prefix, self.claim = [], [], "app", {}
        self.where = {"params": {}, "hash": None}  # the claim's list (R1, N11), compiled
        self.tag = secrets.token_hex(3)
        self.run = f"rn-check-{self.tag}"
        self.filed, self.registered, self.secrets = [], [], []

    # --- helpers

    def fail(self, rule, message):
        self.failures.append(f"{rule} {message}")

    def expect(self, rule, condition, message):
        if not condition:
            self.fail(rule, message)
        return bool(condition)

    def context(self, trace=None, parent=None, driver="ops", agent="rn-check"):
        """The runner in baggage (T). agent=None names no agent: the reviewer, as S6 reads it."""
        baggage = f"{self.prefix}.driver={driver},{self.prefix}.run={self.run}" + (f",gen_ai.agent.name={agent}" if agent else "")
        return {"traceparent": f"00-{trace or secrets.token_hex(16)}-{parent or secrets.token_hex(8)}-01", "baggage": baggage}

    def lines(self, path):
        try:
            raw = pathlib.Path(path).read_bytes()
        except OSError:
            return []
        records = []
        for line in raw.split(b"\n"):
            if line.strip():
                try:
                    records.append(json.loads(line))
                except ValueError:
                    records.append({"record": "not JSON"})
        return [record if isinstance(record, dict) else {"record": "not an object"} for record in records]

    def records(self, note_id=None):
        return [r for r in self.lines(self.data / "feedback.jsonl") if note_id is None or r.get("id") == note_id]

    def note_record(self, note_id):
        return next((r for r in self.records(note_id) if r.get("record") == "note"), None)

    def span(self, trace, name=None):
        deadline = time.time() + WAIT_S
        while True:
            found = [s for s in self.lines(self.data / "traces.jsonl")
                     if s.get("trace_id") == trace and (name is None or s.get("name") == name)]
            if found or time.time() > deadline:
                return found
            time.sleep(0.05)

    def body(self, **changes):
        note = {"text": f"rn-check {self.tag}", "kind": "bug", "target": "dom", "path": "/settings",
                "selector": "#save", "rect": {"x": 1, "y": 2, "width": 3, "height": 4}}
        note.update(changes)
        return {key: value for key, value in note.items() if value is not ...}

    def post(self, body=None, headers=None, raw=None):
        reply = self.client.send("POST", body=raw if raw is not None else body, headers={**self.context(), **(headers or {})})
        answer = reply.json()
        if reply.status == 201 and isinstance(answer, dict) and isinstance(answer.get("id"), str):
            self.filed.append(answer["id"])
        return reply

    def status(self, note_id, body, headers=None):
        return self.client.send("POST", "/" + note_id, body, {**self.context(driver="agent"), **(headers or {})})

    def register(self, agent, features=(), inbox=None, raw=None, registered_at=None):
        folder = self.data / "agents"
        folder.mkdir(parents=True, exist_ok=True)
        target = folder / f"{agent}.json"
        entry = {"agent": agent, "features": list(features), "registered_at": registered_at or now()}
        if inbox:
            entry["inbox"] = str(inbox)
        temporary = folder / f".{agent}.{self.tag}.tmp"
        temporary.write_text(raw if raw is not None else json.dumps(entry))
        temporary.replace(target)
        self.registered.append(target)

    def unregister(self, agent):
        (self.data / "agents" / f"{agent}.json").unlink(missing_ok=True)

    def inbox(self, agent):
        return self.data / "inbox" / f"{agent}.jsonl"

    def in_inbox(self, path, note_id, record="note"):
        return [r for r in self.lines(path) if r.get("id") == note_id and r.get("record") == record]

    def refused(self, rule, body, status, why):
        """A bad note: the status it must get, and nothing stored."""
        before = len(self.records())
        reply = self.post(body)
        self.expect(rule, reply.status == status, f"{why}: {reply.status}, not {status}")
        if reply.status == status:
            answer = reply.json()
            shaped = isinstance(answer, dict) and isinstance(answer.get("error"), dict) and isinstance(answer["error"].get("message"), str)
            self.expect("R", shaped, f"{why}: the {status} isn't {{\"error\": {{\"message\"}}}}")
            self.expect(rule, len(self.records()) == before, f"{why}: refused, but a record was written")
        return reply

    def spans_since(self, mark, problem):
        """T4: the spans with this problem word among traces.jsonl's lines from line `mark` on."""
        return [s for s in self.lines(self.data / "traces.jsonl")[mark:]
                if (s.get("attributes") or {}).get(f"{self.prefix}.feedback.problem") == problem]

    def settled_spans(self, mark, problem):
        """Wait for a server that writes spans late (WAIT_S), until their number stops changing."""
        deadline, last = time.time() + WAIT_S, None
        while True:
            found = self.spans_since(mark, problem)
            if len(found) == last or time.time() > deadline:
                return found
            last = len(found)
            time.sleep(0.2)

    @staticmethod
    def started(span):
        value = span.get("start_time_unix_nano")
        return value if isinstance(value, int) else 0

    def settle_t4(self):
        """T4: a gate run just before this one may have filled a window, and check_guard needs its W1 and W2 spans.
        A window ends at most T4_WINDOW_S after the last span written in it, so wait for that once."""
        traces = self.lines(self.data / "traces.jsonl")
        last = max((self.started(s) for s in traces
                    if (s.get("attributes") or {}).get(f"{self.prefix}.feedback.problem") in T4_WORDS), default=0)
        wait = (last + T4_WINDOW_S * 10 ** 9 - time.time_ns()) / 1e9 + 0.5
        if last and wait > 0:
            self.notes.append(f"T4 waited {wait:.0f} s for a window that an earlier run filled")
            time.sleep(min(wait, T4_WINDOW_S + 0.5))
        self.t4_mark = len(self.lines(self.data / "traces.jsonl"))

    # --- checks

    def preflight(self):
        reply = self.client.send("GET", headers=self.context())
        if reply.status == 0:
            raise CannotCheck(f"no server: {reply.body.decode(errors='replace')}")
        if reply.status == 204:
            raise CannotCheck("review notes are off on this server (204); the gate needs them on")
        claim = reply.json()
        if reply.status != 200 or not isinstance(claim, dict):
            self.fail("R1", f"GET {self.base} is {reply.status}, not 200 with the claim")
            claim = {}
        self.claim = claim
        if isinstance(claim.get("prefix"), str) and claim["prefix"]:
            self.prefix = claim["prefix"]
        self.expect("R1", claim.get("spec") == MANIFEST["spec"], f"the claim says spec {claim.get('spec')!r}, not {MANIFEST['spec']!r}")
        self.expect("R1", isinstance(claim.get("prefix"), str) and claim.get("prefix"), "the claim has no prefix")
        targets = claim.get("targets")
        self.expect("R1", isinstance(targets, list) and "dom" in targets and set(targets) <= set(MANIFEST["targets"]),
                    f"the claim's targets are {targets!r}")
        self.expect("R1", claim.get("caps") == CAPS, "the claim's caps aren't C1's table")
        self.expect("R1", isinstance(claim.get("agents"), list), "the claim has no agents list")
        self.expect("R1", "owner" not in claim or PATTERNS["agent"].match(str(claim["owner"])),
                    f"the claim's owner is {claim.get('owner')!r}, not an agent name or absent")
        self.expect("R", reply.headers.get("cache-control") == "no-store", "the claim has no Cache-Control: no-store")
        self.read_where_list(claim.get("where"))
        if "identity" in claim:  # R1: optional, absent when the app doesn't know it; never null
            self.expect("R1", identity_shaped(claim["identity"]),
                        f"the claim's identity is {claim['identity']!r}, not {{\"org\", \"repo\", \"worktree\", \"branch\"?, \"agent\"?, \"operator\"?}} of strings")

        probe = self.post(self.body(text=f"rn-check {self.tag} preflight"))
        answer = probe.json() or {}
        if probe.status != 201 or not isinstance(answer.get("id"), str):
            raise CannotCheck(f"a plain note got {probe.status}, not 201 with an id: {probe.body[:200]!r}")
        deadline = time.time() + WAIT_S
        while not self.note_record(answer["id"]):
            if time.time() > deadline:
                raise CannotCheck(f"G3: note {answer['id']} isn't in {self.data}/feedback.jsonl: "
                                  "the server writes somewhere else")
            time.sleep(0.05)

    def read_where_list(self, where):
        """R1: the claim carries N11's list. Kept compiled, so a check can work out what the server must keep."""
        listed = (isinstance(where, dict) and set(where) <= {"params", "hash"} and isinstance(where.get("params"), dict)
                  and all(isinstance(name, str) and isinstance(pattern, str) for name, pattern in where["params"].items())
                  and isinstance(where.get("hash", ""), str))
        if not self.expect("R1", listed, f"the claim's where is {where!r}, not {{\"params\": {{name: pattern}}, \"hash\"?: pattern}}"):
            return
        runner = sorted(name for name in where["params"] if name in RUNNER_KEYS or name.startswith(f"{self.prefix}."))
        self.expect("N11", not runner, f"the claim allows the runner keys {runner}")
        try:
            self.where = {"params": {name: re.compile(pattern) for name, pattern in where["params"].items()},
                          "hash": re.compile(where["hash"]) if "hash" in where else None}
        except re.error as error:
            self.fail("R1", f"a pattern in the claim's where isn't a regular expression: {error}")

    def check_guard(self):
        own = f"{self.client.host}:{self.client.port}"
        start = len(self.records())

        def refuse(rule, headers, expected, problem, why, forget=False):
            trace = secrets.token_hex(16)
            reply = self.post(self.body(), {**self.context(trace=trace, driver="human"), **headers})
            if not self.expect(rule, reply.status == expected, f"{why}: {reply.status}, not {expected}"):
                return
            if not forget:
                spans = self.span(trace, SPAN["names"]["note"])
                self.expect("T3", spans and spans[0].get("status", {}).get("code") == "ERROR"
                            and spans[0].get("attributes", {}).get(f"{self.prefix}.feedback.problem") == problem,
                            f"{why}: no ERROR span with feedback.problem {problem!r}")
            else:
                echoed = (reply.headers.get("traceresponse") or "").split("-")
                new = echoed[1] if len(echoed) == 4 else None
                spans = self.span(new, SPAN["names"]["note"]) if new and new != trace else []
                self.expect("T3", spans and spans[0].get("attributes", {}).get(f"{self.prefix}.driver") == "unknown"
                            and spans[0].get("attributes", {}).get(f"{self.prefix}.feedback.problem") == problem,
                            f"{why}: the refused request chose its own trace or driver, or left no {problem!r} span")

        for host in ("evil.example", f"evil.example:{self.client.port}", "127.0.0.1.evil.example", "localhost.evil.example"):
            refuse("W1", {"Host": host, "Origin": f"http://{host}", "Sec-Fetch-Site": "same-origin"}, 421, "host",
                   f"a rebound page on Host {host}", forget=True)
        rebound_read = self.client.send("GET", headers={**self.context(), "Host": "evil.example"})
        self.expect("W1", rebound_read.status == 421, f"GET with Host evil.example is {rebound_read.status}, not 421")
        # HTTP/1.1 without Host: the HTTP library may refuse first, so either answer is fine, but never a note
        hostless = self.post(self.body(), {"Host": None})
        self.expect("W1", hostless.status in (400, 421, 0), f"a request with no Host is {hostless.status}, not 400 or 421")
        for host in (f"LOCALHOST:{self.client.port}", "localhost", f"[::1]:{self.client.port}", f"127.0.0.1:{self.client.port}"):
            reply = self.post(self.body(), {"Host": host})
            self.expect("W1", reply.status == 201, f"Host {host} is loopback but got {reply.status}")
        for origin in ("http://evil.example", "null", f"http://{self.client.host}:{self.client.port + 1}",
                       f"http://{own}.evil.example"):
            refuse("W2", {"Origin": origin}, 403, "origin", f"Origin {origin}", forget=True)
        for site in ("cross-site", "same-site", "something-new"):
            refuse("W2", {"Sec-Fetch-Site": site}, 403, "origin", f"Sec-Fetch-Site {site}", forget=True)
        for site in ("same-origin", "none"):
            reply = self.post(self.body(), {"Origin": f"http://{own}", "Sec-Fetch-Site": site})
            self.expect("W2", reply.status == 201, f"the app's own page (Sec-Fetch-Site {site}) got {reply.status}")
        for kind in ("text/plain", "application/x-www-form-urlencoded", "multipart/form-data; boundary=x",
                     "text/plain; application/json", None):
            refuse("W3", {"Content-Type": kind}, 415, "content-type", f"Content-Type {kind}")
        reply = self.post(self.body(), {"Content-Type": "Application/JSON; charset=utf-8"})
        self.expect("W3", reply.status == 201, f"application/json with a parameter got {reply.status}")

        preflight = self.client.send("OPTIONS", headers={"Origin": "http://evil.example",
                                                         "Access-Control-Request-Method": "POST",
                                                         "Access-Control-Request-Headers": "content-type"})
        own_post = self.post(self.body(), {"Origin": f"http://{own}"})
        for name, answer in (("OPTIONS", preflight), ("POST", own_post)):
            granted = [key for key in answer.headers if key.startswith("access-control-allow")]
            self.expect("W4", not granted, f"the {name} answer carries {granted}")

        for headers, expected, why in (
                ({"Host": "evil.example", "Content-Type": "application/json"}, 421, "Host"),
                ({"Host": own, "Origin": "http://evil.example", "Content-Type": "application/json"}, 403, "Origin"),
                ({"Host": own, "Content-Type": "text/plain"}, 415, "Content-Type")):
            got = self.client.unread_body(headers)
            self.expect("W5", got == expected, f"a refused {why} waited for the body ({got or 'no answer in 3 s'}, not {expected})")
        stored = [r for r in self.records()[start:] if r.get("record") == "note" and r.get("id") not in self.filed]
        self.expect("W5", not stored, f"{len(stored)} refused notes were stored")

        # the same guard on the status route
        target = self.filed[0]
        for headers, expected, rule in (({"Host": "evil.example"}, 421, "W1"), ({"Origin": "http://evil.example"}, 403, "W2"),
                                        ({"Content-Type": "text/plain"}, 415, "W3")):
            reply = self.status(target, {"status": "wontfix"}, headers)
            self.expect(rule, reply.status == expected, f"a status with {headers} got {reply.status}, not {expected}")
        self.expect("W5", len(self.records(target)) == 1, "a refused status was stored")

    def check_routes(self):
        for method, path, expected in (("PUT", "", 405), ("DELETE", "", 405), ("POST", "/capture", 405),
                                       ("GET", "/fb-" + "0" * 16, 405), ("GET", "/no/such/path", 404)):
            reply = self.client.send(method, path, headers=self.context())
            self.expect("R5", reply.status == expected, f"{method} {self.base}{path} is {reply.status}, not {expected}")
        for note_id in ("fb-" + "0" * 16, "fb-xyz", "..%2F..%2Fetc"):
            reply = self.status(note_id, {"status": "ack"})
            self.expect("R4", reply.status == 404, f"a status for {note_id} is {reply.status}, not 404")
        reply = self.client.send("GET", "/capture?trace=" + "0" * 32, headers=self.context())
        self.expect("R3", reply.status == 400, f"a capture of an all-zero trace is {reply.status}, not 400")
        trace = secrets.token_hex(16)
        reply = self.client.send("GET", "/capture?trace=" + trace, headers=self.context())
        if "pixmap" in (self.claim.get("targets") or []):
            self.expect("R3", reply.status in (200, 404), f"a capture is {reply.status}")
            if reply.status == 200:
                self.expect("R3", reply.headers.get("content-type") == "image/png" and reply.body.startswith(b"\x89PNG"),
                            "a capture isn't a PNG")
                source = reply.headers.get("x-capture-source")
                self.expect("R3", source in ("trace", "latest"), f"X-Capture-Source is {source!r}")
                shared, about = secrets.token_hex(16), secrets.token_hex(16)
                shot = self.client.send("GET", "/capture?trace=" + about, headers=self.context(trace=shared))
                for why, trace, wanted in (("pinned", shared, (shot.headers.get("x-capture-source"),)),
                                           ("not pinned", secrets.token_hex(16), ("trace", "now"))):
                    note = self.post(self.body(target="pixmap", selector=..., rect=..., about_trace=about), self.context(trace=trace))
                    record = self.note_record((note.json() or {}).get("id")) or {}
                    self.expect("N9", record.get("capture") in wanted, f"{why}: capture is {record.get('capture')!r}, not {wanted}")
                    if why == "pinned":
                        base = pathlib.Path((record.get("images") or {}).get("base", "/nonexistent"))
                        self.expect("N9", base.is_file() and base.read_bytes() == shot.body,
                                    "the note's base image isn't the capture that was served on its trace")
        else:
            self.expect("R3", reply.status == 404, f"with no pixmap provider, a capture is {reply.status}, not 404")
            self.refused("N1", self.body(target="pixmap", selector=..., rect=...), 400, "a pixmap note with no provider")

    def check_note(self):
        trace, parent, about = (secrets.token_hex(n) for n in (16, 8, 16))
        marks = {key: f"{key}-{secrets.token_hex(6)}" for key in ("text", "selector", "snapshot")}
        self.secrets += marks.values()
        sent = self.body(text=f"{marks['text']}\n\u2028line two \U0001f600", selector=f"#{marks['selector']}",
                         about_trace=about, kind="feature", snapshot=f"<p>{marks['snapshot']}</p>",
                         rect={"x": 1.23456789, "y": -2, "width": 0, "height": 5},
                         strokes=[{"tool": "pen", "points": [[0, 1]]}, {"tool": "box", "points": [[0.123456, 0.5], [1, 1]]}],
                         image="data:image/png;base64," + b64(png()), base_image=b64(png(3, 3)),
                         page_build={"sha": "not-the-served-sha"}, surprise="dropped")
        reply = self.post(sent, self.context(trace, parent))
        answer = reply.json() if isinstance(reply.json(), dict) else {}
        if not self.expect("R2", reply.status == 201 and set(answer) >= {"id", "trace_id", "delivered"},
                           f"a full note got {reply.status} {sorted(answer)}, not 201 with id, trace_id and delivered"):
            return
        self.expect("R", reply.headers.get("cache-control") == "no-store", "a note's answer has no Cache-Control: no-store")
        echoed = (reply.headers.get("traceresponse") or "").split("-")
        self.expect("R", len(echoed) == 4 and echoed[1] == trace, "a note's answer has no traceresponse for its trace")
        self.expect("T1", answer["trace_id"] == trace, "the note didn't continue the trace it was sent")
        self.expect("N8", PATTERNS["id"].match(str(answer["id"])), f"the id is {answer['id']!r}")
        record = self.note_record(answer["id"])
        if not self.expect("N8", record, "the note isn't in feedback.jsonl"):
            return
        self.expect("N8", NOTE_REQUIRED <= set(record), f"the record lacks {sorted(NOTE_REQUIRED - set(record))}")
        self.expect("N8", set(record) <= NOTE_KEYS, f"the record has extra keys {sorted(set(record) - NOTE_KEYS)}")
        self.expect("N8", not [k for k, v in record.items() if v is None], "the record has null values")
        self.expect("N8", record.get("status") == "open" and record.get("untrusted") is True,
                    f"status {record.get('status')!r}, untrusted {record.get('untrusted')!r}")
        self.expect("N8", utc(record.get("time")), f"time is {record.get('time')!r}, not RFC 3339 UTC ending in Z")
        self.expect("N8", record.get("text") == sent["text"], "the text was changed")
        for key in ("kind", "target", "path", "selector", "about_trace"):
            self.expect("N8", record.get(key) == sent[key], f"{key} is {record.get(key)!r}, not as sent")
        build = record.get("build")
        self.expect("N8", isinstance(build, dict) and "sha" in build and build["sha"] != "not-the-served-sha",
                    f"build is {build!r}, not the build the server is serving")
        self.expect("N8", record.get("page_build") == "not-the-served-sha",
                    "a page build that differs isn't kept as page_build")
        served = build.get("sha") if isinstance(build, dict) else None
        wanted = {"server": "unknown" if served is None else served, "page": "unknown"}
        self.expect("N10", record.get("ran") == wanted,
                    f"with no ran sent, ran is {record.get('ran')!r}, not {wanted!r}: build.sha and an unknown page")
        self.expect("N11", "where" not in record, "a note sent without where has a where")
        self.expect("N8", (record.get("driver"), record.get("run"), record.get("agent")) == ("ops", self.run, "rn-check"),
                    "the runner isn't the one in baggage")
        self.expect("N5", record.get("strokes") == [{"tool": "pen", "points": [[0, 1]]},
                                                    {"tool": "box", "points": [[0.1235, 0.5], [1, 1]]}],
                    f"strokes were stored as {record.get('strokes')!r}")
        self.expect("N6", record.get("rect") == {"x": 1.2346, "y": -2, "width": 0, "height": 5},
                    f"rect was stored as {record.get('rect')!r}")
        images = record.get("images") if isinstance(record.get("images"), dict) else {}
        for key, suffix, data in (("base", ".png", png(3, 3)), ("annotated", "-annotated.png", png())):
            wanted = self.data / "feedback" / (str(answer["id"]) + suffix)
            stored = wanted.read_bytes() if wanted.is_file() else None
            self.expect("N9", images.get(key) and pathlib.Path(images[key]).is_absolute()
                        and pathlib.Path(images[key]).resolve() == wanted.resolve() and stored == data,
                        f"images.{key} isn't {wanted} with the bytes sent")

        spans = self.span(trace, SPAN["names"]["note"])
        if self.expect("T2", len(spans) == 1, f"{len(spans)} {SPAN['names']['note']} spans for one note"):
            span = spans[0]
            allowed = set(SPAN["required"]) | set(SPAN["optional"])
            self.expect("T", set(SPAN["required"]) <= set(span) <= allowed, f"the span's keys are {sorted(span)}")
            self.expect("T", span.get("kind") == "server" and (span.get("status") or {}).get("code") in SPAN["status_codes"]
                        and isinstance((span.get("resource") or {}).get("service.name"), str), "the span's kind, status or resource")
            times = [span.get("start_time_unix_nano"), span.get("end_time_unix_nano")]
            self.expect("T", all(isinstance(t, int) and t > 10**18 for t in times) and times[0] <= times[1],
                        f"the span's times are {times}")
            self.expect("T1", span.get("parent_span_id") == parent, "the span's parent isn't the one sent")
            attributes = span.get("attributes") or {}
            wanted = {f"{self.prefix}.feedback.id": answer["id"], f"{self.prefix}.feedback.kind": "feature",
                      f"{self.prefix}.feedback.target": "dom", f"{self.prefix}.feedback.path": "/settings",
                      f"{self.prefix}.feedback.about_trace": about, "http.request.method": "POST",
                      "http.response.status_code": 201, "url.path": self.base, f"{self.prefix}.driver": "ops",
                      f"{self.prefix}.run": self.run}
            for key, value in wanted.items():
                self.expect("T2", attributes.get(key) == value, f"{key} is {attributes.get(key)!r}, not {value!r}")
            self.expect("T2", attributes.get(f"{self.prefix}.feedback.delivery") in ("delivered", "unrouted", "failed"),
                        "the span has no feedback.delivery")

        for bad in (f"00-{'0' * 32}-{secrets.token_hex(8)}-01", f"00-{secrets.token_hex(16)}-{'0' * 16}-01", "junk"):
            reply = self.post(self.body(), {"traceparent": bad})
            fresh = (reply.json() or {}).get("trace_id")
            self.expect("T1", reply.status == 201 and PATTERNS["trace_id"].match(str(fresh)) and str(fresh) not in bad,
                        f"traceparent {bad[:12]}... gave {reply.status} and trace {fresh!r}, not a new trace")
        anonymous = self.client.send("POST", body=self.body())
        note_id = (anonymous.json() or {}).get("id")
        if self.expect("N8", anonymous.status == 201 and note_id, f"a note with no baggage got {anonymous.status}"):
            self.filed.append(note_id)
            stored = self.note_record(note_id) or {}
            self.expect("N8", stored.get("driver") == "unknown" and "run" not in stored and "agent" not in stored,
                        f"with no baggage, the driver is {stored.get('driver')!r}, not 'unknown' alone")
            self.expect("N5", stored.get("strokes") == [], "absent strokes aren't []")
            self.expect("N9", "images" not in stored, "a note with no image has an images key")

    def check_fields(self):
        nan = float("nan")
        bad = [
            ("N1", self.body(text=...), "no text"), ("N1", self.body(text="  \n"), "blank text"),
            ("N1", self.body(kind="praise"), "an unknown kind"), ("N1", self.body(target="window"), "an unknown target"),
            ("N1", self.body(selector=...), "a dom note with no selector"), ("N1", self.body(rect=...), "a dom note with no rect"),
            ("N2", self.body(path=...), "no path"), ("N2", self.body(path="settings"), "a path with no leading /"),
            ("N2", self.body(path="/a?b=1"), "a path with a query"), ("N2", self.body(path="/a#b"), "a path with a fragment"),
            ("N2", self.body(path="/a\u001b[2J"), "a path with ESC"), ("N2", self.body(path="/a\u009b2J"), "a path with a C1 control"),
            ("N3", self.body(about_trace="0" * 32), "an all-zero about_trace"),
            ("N3", self.body(about_trace="A" * 32), "an upper-case about_trace"),
            ("N4", self.body(flags={"bad key": "on"}), "a flag key with a space"), ("N4", self.body(flags={"a": True}), "a boolean variant"),
            ("N4", self.body(flags={"a": "on"}, flags_overridden=["b"]), "an overridden flag that isn't in flags"),
            ("N4", self.body(flags={"a": "on"}, flags_overridden="a"), "flags_overridden that isn't a list"),
            ("N5", self.body(strokes=[{"tool": "pen", "points": []}]), "a pen with no points"),
            ("N5", self.body(strokes=[{"tool": "box", "points": [[0, 0]]}]), "a box with one point"),
            ("N5", self.body(strokes=[{"tool": "pen", "points": [[0, 1.01]]}]), "a point past 1"),
            ("N5", self.body(strokes=[{"tool": "pen", "points": [[0, nan]]}]), "a NaN point"),
            ("N5", self.body(strokes=[{"tool": "pen", "points": [[0, True]]}]), "a boolean point"),
            ("N5", self.body(strokes=[{"tool": "erase", "points": [[0, 0]]}]), "an unknown tool"),
            ("N6", self.body(rect={"x": 0, "y": 0, "width": -1, "height": 1}), "a negative width"),
            ("N6", self.body(rect={"x": float("inf"), "y": 0, "width": 1, "height": 1}), "an infinite x"),
            ("N6", self.body(rect={"x": 10**400, "y": 0, "width": 1, "height": 1}), "a 400-digit x"),
            ("N7", self.body(image="!!!"), "an image that isn't base64"), ("N7", self.body(image=b64(b"GIF89a....")), "an image that isn't a PNG"),
            ("N7", self.body(image=b64(b"\x89PNG\r\n\x1a\n")), "a PNG signature with no IHDR"),
            ("A1", self.body(**{"for": "someone"}), "for that isn't an object"),
            ("A1", self.body(**{"for": {"agent": "../x"}}), "a target agent that is a path"),
            ("A1", self.body(**{"for": {"feature": "Has Space"}}), "a target feature with a space"),
        ]
        for rule, body, why in bad:
            self.refused(rule, body, 400, why)
        for key in ("text", "kind", "target", "path", "selector", "rect", "snapshot", "about_trace", "strokes", "image", "for", "flags"):
            for value in (7, True, ["x"], {"x": [1]}):
                if key == "for" and isinstance(value, dict):
                    continue  # an object with unknown keys only: N1 ignores them
                reply = self.post(self.body(**{key: value}))
                self.expect("C2", reply.status == 400, f"{key} = {value!r} got {reply.status}, not 400")
        for raw, why in (("{", "malformed JSON"), ("[]", "an array body"), ("null", "a null body"), ("", "an empty body"),
                         ("[" * 100000, "JSON nested 100,000 deep"), (b"\xff\xfe{}", "bytes that aren't UTF-8")):
            reply = self.post(raw=raw)
            self.expect("C2", reply.status == 400, f"{why} got {reply.status}, not 400")
        for problem, raw in (("json", "{"), ("invalid", json.dumps(self.body(kind="praise"))),
                             ("too-large", json.dumps(self.body(text="a" * (CAPS["text"] + 1))))):
            trace = secrets.token_hex(16)
            self.post(raw=raw, headers=self.context(trace=trace))
            spans = self.span(trace, SPAN["names"]["note"])
            self.expect("T3", spans and spans[0].get("status", {}).get("code") == "ERROR"
                        and spans[0].get("attributes", {}).get(f"{self.prefix}.feedback.problem") == problem,
                        f"a refused note left no ERROR span with feedback.problem {problem!r}")
        # a lone surrogate is valid JSON but not valid UTF-8: stored or refused, never a 500 or a broken line
        reply = self.post(raw=json.dumps(self.body(text="lone \ud800 surrogate")))
        self.expect("C2", reply.status in (201, 400), f"a lone surrogate in text got {reply.status}, not 201 or 400")

    def check_ran(self):
        """N10: what was running. The server part is the server's, the others as sent, and nothing guessed."""
        mark = secrets.token_hex(4)
        sent = {"page": f"page-{mark}.js", "worker.js": "v1.2+b_c-d", "server": f"forged-{mark}"}
        reply = self.post(self.body(ran=sent))
        if self.expect("N10", reply.status == 201, f"a note with ran got {reply.status}, not 201"):
            record = self.note_record((reply.json() or {}).get("id")) or {}
            build = record.get("build") if isinstance(record.get("build"), dict) else {}
            wanted = {"server": "unknown" if build.get("sha") is None else build["sha"], "page": sent["page"], "worker.js": sent["worker.js"]}
            self.expect("N10", record.get("ran") == wanted,
                        f"ran was stored as {record.get('ran')!r}, not {wanted!r}: server from build.sha, the other parts as sent")
        for ran, why in (({f"part-{n}": "v1" for n in range(8)}, "8 parts"), ({"page": "a" * 128}, "an id of 128")):
            reply = self.post(self.body(ran=ran))
            self.expect("N10", reply.status == 201, f"ran with {why} got {reply.status}, not 201")
        for ran, why in (("v1", "ran that is a string"), (["v1"], "ran that is a list"),
                         ({f"part-{n}": "v1" for n in range(9)}, "ran with 9 parts"), ({"page": "a b"}, "an id with a space"),
                         ({"page": "a" * 129}, "an id of 129"), ({"a/b": "v1"}, "a part name with /"),
                         ({"page": 7}, "an id that is a number"), ({"page": None}, "an id that is null")):
            self.refused("N10", self.body(ran=ran), 400, why)

    def check_where(self):
        """N11: only what the claim's list allows is kept, and nothing left out is stored, not even its name."""
        mark, face = secrets.token_hex(6), "\U0001f600"
        name, value, fragment = f"where-name-{mark}", f"where-value-{mark}", f"where-hash-{mark}"
        self.secrets += [name, value, fragment]  # C5: never in a span (check_files)
        sent = {"params": {"tab": "x", name: value}, "hash": fragment, "dropped": 2}
        allowed, hash_pattern = self.where["params"], self.where["hash"]
        kept = {key: item for key, item in sent["params"].items() if key in allowed and allowed[key].fullmatch(item)}
        hash_kept = hash_pattern is not None and hash_pattern.fullmatch(fragment) is not None
        wanted = {"params": kept, **({"hash": fragment} if hash_kept else {}),
                  "dropped": sent["dropped"] + len(sent["params"]) - len(kept) + (0 if hash_kept else 1)}
        reply = self.post(self.body(where=sent))
        if self.expect("N11", reply.status == 201, f"a note with where got {reply.status}, not 201"):
            record = self.note_record((reply.json() or {}).get("id")) or {}
            self.expect("N11", record.get("where") == wanted, f"where was stored as {record.get('where')!r}, not {wanted!r}")
            left_out = (name, value) + (() if hash_kept else (fragment,))
            stored = b"".join(self.stored_bytes().values())
            found = [piece.split("-")[1] for piece in left_out if piece.encode() in stored]
            self.expect("N11", not found, f"a where {' and '.join(found)} that was left out is in feedback.jsonl or an inbox")
        for where, why in (({"params": {f"p{n}": "x" for n in range(32)}}, "32 params"), ({"params": {"tab": face * 512}}, "a value of 512"),
                           ({"params": {face * 512: "x"}}, "a name of 512"), ({"hash": face * 512}, "a hash of 512"),
                           ({"dropped": 0}, "dropped 0"), ({"dropped": 10000}, "dropped 10000"), ({}, "an empty where")):
            reply = self.post(self.body(where=where))
            self.expect("N11", reply.status == 201, f"where with {why} got {reply.status}, not 201")
        named = {name: value}
        for where, why in ((f"{name}={value}", "where that is a string"), ({"params": f"{name}={value}"}, "params that isn't an object"),
                           ({"params": {**named, **{f"p{n}": "x" for n in range(32)}}}, "33 params"),
                           ({"params": {name: face * 513}}, "a value of 513 code points"),
                           ({"params": {name: value, face * 513: "x"}}, "a name of 513 code points"),
                           ({"params": named, "hash": face * 513}, "a hash of 513 code points"),
                           ({"params": {name: 7}}, "a value that is a number"), ({"params": named, "hash": 7}, "a hash that is a number"),
                           ({"params": named, "dropped": -1}, "dropped -1"), ({"params": named, "dropped": 10001}, "dropped 10001"),
                           ({"params": named, "dropped": 1.5}, "dropped 1.5"), ({"params": named, "dropped": True}, "dropped true")):
            reply = self.refused("N11", self.body(where=where), 400, why)
            self.expect("C5", name.encode() not in reply.body and value.encode() not in reply.body, f"the error for {why} quotes the where")

    def check_limits(self):
        face = "\U0001f600"  # one code point, four UTF-8 bytes, two UTF-16 units
        pair = [[0, 0], [1, 1]]
        edges = [
            ("text", 413, lambda n: self.body(text=face * n)),
            ("selector", 400, lambda n: self.body(selector=face * n)),
            ("path", 400, lambda n: self.body(path="/" + face * (n - 1))),
            ("strokes", 400, lambda n: self.body(strokes=[{"tool": "box", "points": pair}] * n)),
            ("points", 400, lambda n: self.body(strokes=[{"tool": "pen", "points": [[0, 0]] * n}])),
            ("flags", 400, lambda n: self.body(flags={f"f{i}": "off" for i in range(n)})),
            ("image_bytes", 413, lambda n: self.body(image=b64(png(padding=n - len(png()))))),
        ]
        for name, over, build in edges:
            limit = CAPS[name]
            at = self.post(build(limit))
            self.expect("C1", at.status == 201, f"{name} at its limit ({limit}) got {at.status}, not 201")
            self.refused("C1", build(limit + 1), over, f"{name} one over {limit}")
        reply = self.post(raw=b'{"text": "' + b"a" * CAPS["body_bytes"] + b'"}')
        # a server may close the socket while the gate is still sending; 0 means the answer was lost, not that it was taken
        self.expect("C1", reply.status in (413, 0), f"a body over {CAPS['body_bytes']} bytes got {reply.status}, not 413")

        target = self.filed[0]
        at = self.status(target, {"status": "ack", "reply": face * CAPS["reply"]})
        self.expect("C1", at.status == 200, f"a reply at its limit got {at.status}, not 200")
        over = self.status(target, {"status": "ack", "reply": face * (CAPS["reply"] + 1)})
        self.expect("C1", over.status == 413, f"a reply one over its limit got {over.status}, not 413")
        big = self.status(target, {"status": "ack", "junk": "a" * CAPS["status_bytes"]})
        self.expect("C1", big.status == 413, f"a status over {CAPS['status_bytes']} bytes got {big.status}, not 413")

    def check_snapshot(self):
        hostile = ("<div onclick=\"steal()\" class=keep>one =5<script>alert(1)</script><!-- hidden -->"
                   "<style>p{}</style><a href=\"javascript:bad()\">link</a><iframe src=x></iframe>"
                   "<img src=x onerror=bad()><object data=x></object><embed src=x><i style=\"x:url(JavaScript:bad())\">i</i></div>")
        reply = self.post(self.body(snapshot=hostile))
        stored = (self.note_record((reply.json() or {}).get("id")) or {}).get("snapshot", "")
        self.expect("C3", "one =5" in stored and "keep" in stored, f"page text or attributes were lost: {stored[:120]!r}")
        left = [bad for bad in ("onclick", "onerror", "<script", "alert(1)", "hidden", "<style", "javascript:", "<iframe",
                                "<object", "<embed") if bad in stored.lower()]
        self.expect("C3", not left, f"the stored snapshot still has {left}")
        cut = self.post(self.body(snapshot="<p>" + "a" * (CAPS["snapshot"] - 20) + "<script>" + "evil " * 50))
        stored = (self.note_record((cut.json() or {}).get("id")) or {}).get("snapshot", "")
        self.expect("C3", cut.status == 201 and 0 < len(stored) <= CAPS["snapshot"], f"a long snapshot got {cut.status}, {len(stored)} stored")
        self.expect("C3", "<script" not in stored.lower() and "evil" not in stored.lower(), "an unclosed script survived the cut")
        for piece in ("<script>", "<!--", "<a b='", "<a " + "x" * 50):
            body = self.body(snapshot=piece * (2_000_000 // len(piece)))
            reply, took = self.timed_post(body)
            why = self.c3_retry_reason(reply, took)
            if why:
                first = f"{reply.status} in {took:.1f} s" + (f" ({reply.body.decode(errors='replace')[:80]})" if reply.status == 0 else "")
                time.sleep(0.5)
                reply, took = self.timed_post(body)
                self.notes.append(f"C3 retried a 2 MB snapshot of {piece[:8]!r} once, {why}: first {first}, "
                                  f"then {reply.status} in {took:.1f} s (1-minute load {os.getloadavg()[0]:.1f} on {os.cpu_count()} cores)")
            # the assertion is the same with or without the retry: 201, in under 1 s
            self.expect("C3", reply.status == 201 and took < 1.0,
                        f"a 2 MB snapshot of {piece[:8]!r} got {reply.status} in {took:.1f} s, not 201 in under 1 s"
                        + (f" (no answer: {reply.body.decode(errors='replace')[:80]})" if reply.status == 0 else ""))

    def timed_post(self, body):
        started = time.time()
        reply = self.post(body)
        return reply, time.time() - started

    @staticmethod
    def c3_retry_reason(reply, took):
        """Gate flake (.meta/handoff.org): under load a 2 MB post once got no answer at all. Retry once, and only when
        the first try says nothing about the server: no HTTP answer, or a slow 201 while the box is over its core count."""
        if reply.status == 0:
            return "no HTTP answer"
        if reply.status == 201 and took >= 1.0 and os.getloadavg()[0] > (os.cpu_count() or 1):
            return "slow while the load was over the core count"
        return None

    def check_routing(self):
        one, two, gone = (f"rn-check-{self.tag}-{n}" for n in ("one", "two", "gone"))
        shared, only = f"rn-shared-{self.tag}", f"rn-only-{self.tag}"
        unrouted = self.data / "inbox" / "_unrouted.jsonl"
        self.register(one, [shared, only])
        self.register(two, [shared])

        listed = {a.get("agent"): a.get("features") for a in (self.client.send("GET", headers=self.context()).json() or {}).get("agents", [])
                  if isinstance(a, dict)}
        self.expect("A2", listed.get(one) == [shared, only], "a new registration isn't in the claim without a restart")

        def routed(rule, why, body, expected, resolved=None, headers=None):
            reply = self.post(body, headers)
            answer = reply.json() if isinstance(reply.json(), dict) else {}
            if not self.expect(rule, reply.status == 201, f"{why}: {reply.status}, not 201"):
                return None
            note_id, record = answer.get("id"), self.note_record(answer.get("id")) or {}
            self.expect(rule, answer.get("delivered") == expected and record.get("delivered") == expected,
                        f"{why}: delivered {answer.get('delivered')!r}, stored {record.get('delivered')!r}, not {expected!r}")
            for agent in (one, two):
                copies = self.in_inbox(self.inbox(agent), note_id)
                self.expect(rule, len(copies) == (1 if agent in expected else 0), f"{why}: {len(copies)} copies in {agent}'s inbox")
                if copies:
                    stored = {key: value for key, value in record.items() if key != "delivered"}
                    self.expect("A6", copies[0] == stored, f"{why}: the inbox line isn't the record without delivered")
            lost = len(self.in_inbox(unrouted, note_id))
            self.expect("A5", lost == (0 if expected else 1), f"{why}: {lost} copies in _unrouted.jsonl")
            if resolved is not None:
                self.expect(rule, record.get("for") == resolved, f"{why}: for is {record.get('for')!r}, not {resolved!r}")
            spans = self.span(answer.get("trace_id"), SPAN["names"]["note"])
            delivery = (spans[0].get("attributes") or {}).get(f"{self.prefix}.feedback.delivery") if spans else None
            self.expect("T2", delivery == ("delivered" if expected else "unrouted"), f"{why}: the span's delivery is {delivery!r}")
            return note_id

        direct = routed("A3", "for.agent", self.body(**{"for": {"agent": one}}), [one], {"agent": one})
        routed("A3", "for.agent beats for.feature", self.body(**{"for": {"agent": two, "feature": only}}), [two],
               {"agent": two, "feature": only})
        routed("A3", "for.feature, two agents", self.body(**{"for": {"feature": shared}}), sorted([one, two]), {"feature": shared})
        missing = routed("A3", "an unregistered agent, no fall-through",
                         self.body(**{"for": {"agent": gone, "feature": shared}, "flags": {only: "on"},
                                             "flags_overridden": [only]}), [])
        routed("A3", "a feature nobody has", self.body(**{"for": {"feature": f"rn-none-{self.tag}"}, "flags": {only: "on"},
                                                                    "flags_overridden": [only]}), [])
        routed("A1", "the runner is not the target", self.body(**{"for": {"agent": one}}), [one],
               headers={"baggage": f"{self.prefix}.driver=agent,{self.prefix}.run={self.run},gen_ai.agent.name={two}"})

        # flags: a server that evaluates this request's flags replaces the page's (N4)
        reply = self.post(self.body(flags={only: "on", "other": "off"}, flags_overridden=[only]))
        record = self.note_record((reply.json() or {}).get("id")) or {}
        self.expect("N4", record.get("flags_source") in ("server", "page") and isinstance(record.get("flags"), dict),
                    f"flags_source is {record.get('flags_source')!r}")
        if record.get("flags_source") == "page":
            self.expect("N4", record.get("flags") == {only: "on", "other": "off"} and record.get("flags_overridden") == [only],
                        "the page's flags were changed")
            routed("A3", "one agent has the overridden flag", self.body(flags={only: "on"}, flags_overridden=[only]), [one], {"agent": one})
            routed("A3", "an override to off", self.body(flags={only: "off"}, flags_overridden=[only]), [one], {"agent": one})
            fallback = (self.post(self.body()).json() or {}).get("delivered")
            for why, flags, overridden in (("a flag at its default", {only: "on"}, ...), ("a flag two agents have", {shared: "on"}, [shared])):
                got = (self.post(self.body(flags=flags, flags_overridden=overridden)).json() or {}).get("delivered")
                self.expect("A3", got == fallback, f"{why} routed to {got!r}, not as with no flags ({fallback!r})")
        else:
            self.notes.append("A3 rule 3 not checked: the server evaluates its own flags")

        # registrations that must be skipped, never a 500
        bad_json, wrong_name = f"rn-check-{self.tag}-json", f"rn-check-{self.tag}-name"
        self.register(bad_json, raw="{")
        self.register(wrong_name, raw=json.dumps({"agent": one, "features": [], "registered_at": now()}))
        for agent in (bad_json, wrong_name):
            routed("A2", f"a registration that isn't valid ({agent[-4:]})", self.body(**{"for": {"agent": agent}}), [])
            self.unregister(agent)

        with tempfile.TemporaryDirectory(prefix="rn-check-") as folder:
            custom, three, four = pathlib.Path(folder) / "inbox.jsonl", f"rn-check-{self.tag}-three", f"rn-check-{self.tag}-four"
            self.register(three, [], custom, registered_at="2020-01-01T00:00:00Z")
            reply = self.post(self.body(**{"for": {"agent": three}}))
            note_id = (reply.json() or {}).get("id")
            self.expect("A4", (reply.json() or {}).get("delivered") == [three] and len(self.in_inbox(custom, note_id)) == 1,
                        "a registered inbox path didn't get its note")
            self.expect("A4", not self.in_inbox(self.inbox(three), note_id), "the note also went to the default inbox")
            self.register(four, [], custom)
            before = len(self.lines(custom))
            reply = self.post(self.body(**{"for": {"agent": four}}))
            self.expect("A8", reply.status == 201 and (reply.json() or {}).get("delivered") == [] and len(self.lines(custom)) == before,
                        "a second agent registered another agent's inbox and received notes there")
            self.unregister(four)
            nowhere = pathlib.Path(folder) / "missing" / "inbox.jsonl"
            self.register(three, [], nowhere)
            reply = self.post(self.body(**{"for": {"agent": three}}))
            answer = reply.json() if isinstance(reply.json(), dict) else {}
            self.expect("A6", reply.status == 201 and answer.get("delivered") == [] and self.note_record(answer.get("id")),
                        f"a failed inbox write got {reply.status}, delivered {answer.get('delivered')!r}")
            self.expect("A4", not nowhere.parent.exists(), "the server created a missing inbox directory")
            self.expect("A6", len(self.in_inbox(unrouted, answer.get("id"))) == 1, "a note no inbox took isn't in _unrouted.jsonl")
            spans = self.span(answer.get("trace_id"), SPAN["names"]["note"])
            self.expect("A6", spans and (spans[0].get("attributes") or {}).get(f"{self.prefix}.feedback.delivery") == "failed",
                        "the span doesn't say feedback.delivery failed")
            self.unregister(three)

        self.check_statuses(direct, one, missing, unrouted)
        self.unregister(one)
        reply = self.post(self.body(**{"for": {"agent": one}}))
        self.expect("A2", (reply.json() or {}).get("delivered") == [], "an agent still gets notes after its registration is removed")

    def check_owner(self):
        owner, other = self.claim.get("owner"), f"rn-check-{self.tag}-other"
        self.register(other)
        tries = [("a note that names nobody", {}, {}), ("a body that names an owner", {"owner": other}, {}),
                 ("a header that names an owner", {}, {"X-Review-Notes-Owner": other, "X-Owner": other, "Cookie": f"owner={other}"})]
        for why, changes, headers in tries:
            reply = self.post(self.body(**changes), headers)
            answer = reply.json() if isinstance(reply.json(), dict) else {}
            record = self.note_record(answer.get("id")) or {}
            wanted = ([owner], {"agent": owner}) if owner else ([], {})
            self.expect("A9", (answer.get("delivered"), record.get("for")) == wanted,
                        f"{why}: delivered {answer.get('delivered')!r} for {record.get('for')!r}, not {wanted[0]!r} for {wanted[1]!r}")
        self.unregister(other)
        if not owner:
            self.expect("A9", not (self.data / "owner.json").exists(), "the claim has no owner, but owner.json is there")
            self.notes.append("A9 partly checked: the server has no owner")
            return
        self.expect("A9", owner in {a.get("agent") for a in self.claim.get("agents", []) if isinstance(a, dict)},
                    f"the owner {owner} isn't registered")
        try:
            stored = json.loads((self.data / "owner.json").read_text())
        except (OSError, ValueError):
            stored = None
        self.expect("A9", isinstance(stored, dict) and stored.get("owner") == owner and utc(stored.get("time")),
                    f"owner.json holds {stored!r}")

    def route(self, note_id, body, headers=None):
        return self.client.send("POST", f"/{note_id}/route", body, {**self.context(), **(headers or {})})

    def check_route(self):
        """R6, S5: re-address a note it filed to a second agent (spec.org Changes, 0.4.0-draft.2)."""
        first, second, nobody = (f"rn-check-{self.tag}-{n}" for n in ("from", "to", "nobody"))
        self.register(first)
        self.register(second)
        page = f"/rn-check-{self.tag}/route"
        filed = self.post(self.body(path=page, **{"for": {"agent": first}}))
        note_id = (filed.json() or {}).get("id")
        if not self.expect("A3", filed.status == 201 and (filed.json() or {}).get("delivered") == [first],
                           f"a note for {first} got {filed.status} {filed.body[:80]!r}, not 201 delivered to it"):
            return
        original = {key: value for key, value in (self.note_record(note_id) or {}).items() if key != "delivered"}
        self.expect("S1", self.status(note_id, {"status": "ack"}).status == 200, "an ack before the route wasn't taken")

        trace, before = secrets.token_hex(16), len(self.records(note_id))
        reply = self.route(note_id, {"agent": second}, self.context(trace=trace))
        answer = reply.json() if isinstance(reply.json(), dict) else {}
        if not self.expect("R6", reply.status == 200 and answer.get("record") == "route" and answer.get("id") == note_id
                           and answer.get("for") == {"agent": second},
                           f"a route to {second} got {reply.status} {reply.body[:120]!r}, not 200 with the route record"):
            return
        self.expect("R", reply.headers.get("cache-control") == "no-store", "a route's answer has no Cache-Control: no-store")
        added = self.records(note_id)[before:]
        stored = added[-1] if added else {}
        self.expect("S5", [r.get("record") for r in added] == ["route"], f"a route added {[r.get('record') for r in added]} to feedback.jsonl, not one route")
        self.expect("R6", stored == answer, "the route's answer isn't the stored record")
        self.expect("S5", ROUTE_REQUIRED <= set(stored) <= ROUTE_KEYS, f"the route record's keys are {sorted(stored)}")
        self.expect("S5", stored.get("untrusted") is True and utc(stored.get("time")) and stored.get("trace_id") == trace
                    and (stored.get("driver"), stored.get("run")) == ("ops", self.run) and stored.get("delivered", [second]) == [second],
                    f"the route record isn't what was sent: {stored}")
        self.expect("S5", self.note_record(note_id) == {**original, "delivered": [first]}, "the route edited the note's record")
        moved = self.in_inbox(self.inbox(second), note_id)
        self.expect("S5", moved == [{**original, "for": {"agent": second}}],
                    f"{second}'s inbox has {len(moved)} lines for the note, not its record with the new for and no delivered")
        self.expect("S5", self.in_inbox(self.inbox(first), note_id) == [original], f"{first}'s inbox lost the note's original line")

        answer = self.read_notes(page)
        note = next((n for n in answer["notes"] if n.get("id") == note_id), None)
        if self.expect("V1", note, "the routed note isn't read back on its path"):
            history = note.get("history") if isinstance(note.get("history"), list) else []
            self.expect("V2" if "for" not in note else "S5", note.get("for") == {"agent": second},
                        f"read back, the routed note is for {note.get('for', 'nobody: no for')!r}, not {second}")
            self.expect("S2", note.get("status") == "open", f"read back, an ack'ed note routed since is {note.get('status')!r}, not open")
            self.expect("V2", history and history[-1] == shown_history([stored])[0] and history == shown_history(self.records(note_id)),
                        f"read back, the history is {history!r}, not its records with the route last")

        self.status(note_id, {"status": "reopened"}, self.context(driver="agent", agent=second))  # S6: the routed agent may
        reopened = {agent: [r for r in self.in_inbox(self.inbox(agent), note_id, "status") if r.get("status") == "reopened"]
                    for agent in (first, second)}
        self.expect("S5", (len(reopened[first]), len(reopened[second])) == (0, 1),
                    f"reopened after a route reached {first} {len(reopened[first])} times and {second} {len(reopened[second])}, not {second} once")

        before = len(self.records())
        for target, body, expected, why in (("fb-" + "0" * 16, {"agent": second}, 404, "an unknown id"),
                                            ("fb-xyz", {"agent": second}, 404, "an id that isn't valid"),
                                            (note_id, {"agent": nobody}, 400, "an agent that isn't registered"),
                                            (note_id, {"agent": "Bad Name"}, 400, "an agent name with a space"),
                                            (note_id, {"agent": "../x"}, 400, "an agent name that is a path"),
                                            (note_id, {"agent": ["x"]}, 400, "an agent that isn't a string"),
                                            (note_id, {}, 400, "no agent")):
            reply = self.route(target, body)
            if self.expect("R6", reply.status == expected, f"a route with {why} got {reply.status}, not {expected}"):
                error = reply.json().get("error") if isinstance(reply.json(), dict) else None
                self.expect("R", isinstance(error, dict) and isinstance(error.get("message"), str),
                            f"a route with {why}: the {expected} isn't {{\"error\": {{\"message\"}}}}")
        self.expect("R6", len(self.records()) == before, "a refused route was stored")
        before = len(self.records())
        for headers, expected, rule in (({"Host": "evil.example"}, 421, "W1"), ({"Origin": "http://evil.example"}, 403, "W2"),
                                        ({"Content-Type": "text/plain"}, 415, "W3")):
            reply = self.route(note_id, {"agent": second}, headers)
            self.expect(rule, reply.status == expected, f"a route with {headers} got {reply.status}, not {expected}")
        self.expect("W5", len(self.records()) == before, "a route refused by W was stored")
        self.unregister(first)
        self.unregister(second)

    def check_route_status(self):
        """S6, R4 409: after a route only the routed agent, or the reviewer (no agent named), writes a status (0.4.0-draft.4)."""
        first, second, third = (f"rn-check-{self.tag}-{n}" for n in ("was", "now", "next"))
        for agent in (first, second, third):
            self.register(agent)
        filed = self.post(self.body(path=f"/rn-check-{self.tag}/route-status", **{"for": {"agent": first}}))
        note_id = (filed.json() or {}).get("id") if isinstance(filed.json(), dict) else None
        if not self.expect("A3", filed.status == 201 and note_id, f"a note for {first} got {filed.status}, not 201"):
            return
        inboxes = (self.inbox(first), self.inbox(second), self.inbox(third))

        def written():
            return len(self.records()), [len(self.lines(place)) for place in inboxes]

        def refused(agent, why):
            before = written()
            reply = self.status(note_id, {"status": "reopened"}, self.context(driver="agent", agent=agent))
            if self.expect("S6", reply.status == 409, f"{why}: a status from {agent} got {reply.status}, not 409"):
                error = reply.json().get("error") if isinstance(reply.json(), dict) else None
                self.expect("R", isinstance(error, dict) and isinstance(error.get("message"), str),
                            f"{why}: the 409 isn't {{\"error\": {{\"message\"}}}}")
            self.expect("S6", written() == before, f"{why}: a status from {agent}, which S6 refuses, wrote a record or an inbox line")

        def taken(agent, status, why):
            reply = self.status(note_id, {"status": status}, self.context(driver="agent", agent=agent))
            last = self.records(note_id)[-1]
            self.expect("S6", reply.status == 200 and last.get("record") == "status" and last.get("status") == status
                        and last.get("agent") == agent and (agent is not None or "agent" not in last),
                        f"{why}: a status {status} from {agent or 'the reviewer (no agent named)'} got {reply.status}, not 200 and stored")

        for target, why in ((second, "after a route"), (third, "after a second route")):
            reply = self.route(note_id, {"agent": target})
            if not self.expect("R6", reply.status == 200, f"a route to {target} got {reply.status}, not 200"):
                return
            stale = first if target == second else second
            refused(stale, why)
            taken(target, "ack", why)
            taken(None, "reopened", why)
            refused(stale, f"{why}, once the routed agent and the reviewer wrote")
        for agent in (first, second, third):
            self.unregister(agent)

    def check_statuses(self, note_id, agent, missing, unrouted):
        if not note_id:
            return
        mark = f"reply-{secrets.token_hex(6)}"
        self.secrets.append(mark)
        for body, why in (({"status": "open"}, "open"), ({"status": "done"}, "an unknown status"), ({}, "no status"),
                          ({"status": "fixed"}, "fixed with no sha"), ({"status": "fixed", "sha": "XYZ1234"}, "a sha that isn't hex"),
                          ({"status": "fixed", "sha": "abc123"}, "a 6-digit sha"), ({"status": "ack", "sha": "abc1234"}, "ack with a sha"),
                          ({"status": "ack", "reply": 7}, "a reply that is a number"), ([], "an array")):
            before = len(self.records(note_id))
            reply = self.status(note_id, body)
            self.expect("S1", reply.status == 400 and len(self.records(note_id)) == before,
                        f"{why} got {reply.status}, not 400, or was stored")
        sequence = [{"status": "ack"}, {"status": "needs-info", "reply": mark}, {"status": "reopened", "reply": mark},
                    {"status": "fixed", "sha": "abc1234", "reply": mark}, {"status": "reopened"}, {"status": "wontfix"}]
        for body in sequence:
            trace = secrets.token_hex(16)
            reply = self.status(note_id, body, self.context(trace=trace, driver="agent"))
            answer = reply.json() if isinstance(reply.json(), dict) else {}
            if not self.expect("S1", reply.status == 200, f"{body['status']} got {reply.status}, not 200"):
                continue
            last = self.records(note_id)[-1]
            self.expect("S2", last == answer, f"{body['status']}: the answer isn't the stored record")
            self.expect("S2", STATUS_REQUIRED <= set(last) <= STATUS_KEYS and last.get("record") == "status",
                        f"{body['status']}: the record's keys are {sorted(last)}")
            self.expect("S2", last.get("untrusted") is True and utc(last.get("time")) and last.get("trace_id") == trace
                        and last.get("driver") == "agent" and all(last.get(k) == v for k, v in body.items()),
                        f"{body['status']}: the record isn't what was sent: {last}")
            spans = self.span(trace, SPAN["names"]["status"])
            attributes = (spans[0].get("attributes") or {}) if spans else {}
            self.expect("T2", attributes.get(f"{self.prefix}.feedback.id") == note_id
                        and attributes.get(f"{self.prefix}.feedback.status") == body["status"]
                        and attributes.get("url.path") == self.base + "/{id}",
                        f"{body['status']}: no {SPAN['names']['status']} span with its id and status and the route template")
        self.expect("S4", [r.get("status") for r in self.in_inbox(self.inbox(agent), note_id, "status")] == ["reopened", "reopened"],
                    "the inbox should hold the two reopened records and no other status")
        if missing:
            self.status(missing, {"status": "reopened"})
            self.expect("S4", len(self.in_inbox(unrouted, missing, "status")) == 1, "reopening an unrouted note didn't reach _unrouted.jsonl")

    def read(self, query, headers=None):
        """V1. The query is sent as given, so a check can send a bad one."""
        return self.client.send("GET", "?" + query, headers={**self.context(), **(headers or {})})

    def read_notes(self, path, more=""):
        reply = self.read("path=" + urllib.parse.quote(path, safe="") + more)
        answer = reply.json() if reply.status == 200 else None
        whole = isinstance(answer, dict) and isinstance(answer.get("notes"), list) and all(isinstance(n, dict) for n in answer["notes"])
        self.expect("V1", whole, f"a read is {reply.status}, not 200 with a list of notes")
        return answer if whole else {"notes": []}

    def check_read(self):
        page, mark = f"/rn-check-{self.tag}/page", secrets.token_hex(6)
        marks = {key: f"read-{key}-{mark}" for key in ("text", "selector", "snapshot", "reply")}
        self.secrets += marks.values()

        def file(path=page, driver="ops", **changes):
            return (self.post(self.body(path=path, **changes), self.context(driver=driver)).json() or {}).get("id")

        def ids(answer):
            return [note.get("id") for note in answer["notes"]]

        answered = file(text=marks["text"], selector="#" + marks["selector"], snapshot=marks["snapshot"])
        sequence = [{"status": "ack"}, {"status": "reopened", "reply": marks["reply"]}, {"status": "fixed", "sha": "abc1234", "reply": marks["reply"]}]
        for body in sequence:
            self.status(answered, body)
        file(page + "/below"), file(page + "/"), file(page[:-1])
        answer = self.read_notes(page)
        self.expect("V1", set(answer) == {"review", "now", "total", "skipped", "notes"} and answer.get("review") == MANIFEST["review"]
                    and utc(answer.get("now")), f"a read's answer has {sorted(answer)}, review {answer.get('review')!r}, now {answer.get('now')!r}")
        self.expect("V5", isinstance(answer.get("skipped"), int) and answer["skipped"] >= 0, f"skipped is {answer.get('skipped')!r}, not a count")
        self.expect("V1", ids(answer) == [answered] and answer.get("total") == 1, f"a read gave {len(ids(answer))} notes, not the one on exactly that path")
        note = next((n for n in answer["notes"] if n.get("id") == answered), {})
        stored = self.note_record(answered) or {}
        self.expect("V2", set(note) == {"id", "time", "kind", "text", "status", "for", "history"}, f"a note read back has the keys {sorted(note)}")
        self.expect("V2", all(note.get(key) == stored.get(key) for key in ("time", "kind", "text")) and note.get("status") == "fixed",
                    f"a note read back isn't the stored one with its current status ({note.get('status')!r})")
        self.expect("V2", note.get("for") == stored.get("for"), f"a note read back has for {note.get('for')!r}, not its target {stored.get('for')!r}")
        history = shown_history(self.records(answered))
        self.expect("V2", note.get("history") == history, "a note's history isn't its status records in order, with only their shown keys")

        unseen = f"/rn-check-{secrets.token_hex(8)}-unseen"
        before = self.stored_bytes()
        nothing = self.read_notes(unseen)
        self.expect("V1", nothing["notes"] == [] and nothing.get("total") == 0, "a path with no notes isn't an empty list with total 0")
        self.read_notes(page)
        self.expect("V7", self.stored_bytes() == before, "reading changed feedback.jsonl or an inbox")
        self.secrets.append(unseen[1:])  # no note has this path, so only a read can have put it in a span
        self.read_only = unseen[1:]

        for query, why in (("path=", "an empty path"), ("path", "a path with no value"), ("path=settings", "a path with no leading /"),
                           ("path=/a%3Fb%3D1", "a path with a query"), ("path=/a%23b", "a path with a fragment"),
                           ("path=/a%1B%5B2J", "a path with ESC"), ("path=/a&path=/a", "a repeated path"),
                           ("path=/" + "a" * CAPS["path"], "a path over its limit")):
            reply = self.read(query)
            self.expect("V1", reply.status == 400, f"a read of {why} is {reply.status}, not 400")
        for query in ("all=1", "since=1"):
            claim = self.read(query)
            self.expect("V1", claim.status == 200 and "spec" in (claim.json() or {}),
                        f"GET ?{query}, with no path, is {claim.status}, not the claim")

        shared = f"/rn-check-{self.tag}/drivers"
        unknown = file(shared, "unknown")
        hidden = [file(shared, driver) for driver in MANIFEST["automation"]]
        answer, everything = self.read_notes(shared), self.read_notes(shared, "&all=1")
        self.expect("V3", ids(answer) == [unknown] and answer.get("total") == 1, "only automation's notes should be left out, and not counted")
        self.expect("V3", set(ids(everything)) == {unknown, *hidden} and everything.get("total") == 4, "all=1 doesn't bring automation's notes back")

        crowded, limit = f"/rn-check-{self.tag}/crowded", MANIFEST["read_limit"]
        filed = [file(crowded) for _ in range(limit + 2)]
        states = {"ack": filed[0], "needs-info": filed[1], "reopened": filed[2], "wontfix": filed[-1]}
        for status, note_id in states.items():
            self.status(note_id, {"status": status})
        answer = self.read_notes(crowded)
        order = [note_id for note_id in reversed(filed) if note_id != states["wontfix"]] + [states["wontfix"]]
        self.expect("V4", len(ids(answer)) == limit and answer.get("total") == len(filed),
                    f"of {len(filed)} notes, a read gave {len(ids(answer))} with total {answer.get('total')!r}, not {limit} and {len(filed)}")
        self.expect("V4", ids(answer) == order[:len(ids(answer))], "the order isn't: not closed, then closed, the newest first")
        small = f"/rn-check-{self.tag}/small"
        filed = [file(small) for _ in range(6)]
        for note_id, status in zip(filed, ("ack", "needs-info", "reopened", "wontfix", "fixed")):
            self.status(note_id, {"status": status, **({"sha": "abc1234"} if status == "fixed" else {})})
        self.expect("V4", ids(self.read_notes(small)) == [filed[n] for n in (5, 2, 1, 0, 4, 3)], "waiting notes aren't before closed ones, each newest first")

        own = f"{self.client.host}:{self.client.port}"
        for path in (urllib.parse.quote(page, safe=""), "not-a-route"):
            for headers, expected in (({"Host": "evil.example"}, 421), ({"Origin": "http://evil.example"}, 403), ({"Origin": "null"}, 403),
                                      ({"Sec-Fetch-Site": "cross-site"}, 403), ({"Sec-Fetch-Site": "same-site"}, 403)):
                reply = self.read("path=" + path, headers)
                self.expect("V6", reply.status == expected and marks["text"].encode() not in reply.body,
                            f"a read with {headers} is {reply.status}, not a {expected} with no note in it")
        reply = self.read("path=" + urllib.parse.quote(page, safe=""), {"Origin": f"http://{own}", "Sec-Fetch-Site": "same-origin"})
        self.expect("V6", reply.status == 200, f"the app's own page got {reply.status} for a read")
        self.expect("R", reply.headers.get("cache-control") == "no-store", "a read has no Cache-Control: no-store")
        self.expect("W4", not [key for key in reply.headers if key.startswith("access-control-allow")], "a read grants another origin")

    def stored_bytes(self):
        files = [self.data / "feedback.jsonl", *sorted((self.data / "inbox").glob("*.jsonl"))]
        return {str(path): path.read_bytes() for path in files if path.is_file()}

    def check_concurrent(self):
        agent, total, results = f"rn-check-{self.tag}-many", 24, []
        self.register(agent)
        filler = "x" * 3000

        def one(number):
            results.append(self.post(self.body(text=f"{number} {filler}", **{"for": {"agent": agent}})))
        threads = [threading.Thread(target=one, args=(n,)) for n in range(total)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        ids = {(r.json() or {}).get("id") for r in results if r.status == 201}
        self.expect("A7", len(ids) == total, f"{len(ids)} of {total} parallel notes were taken with their own id")
        inbox_ids = {r.get("id") for r in self.lines(self.inbox(agent))}
        self.expect("A7", ids <= inbox_ids and ids <= {r.get("id") for r in self.records()},
                    "parallel notes were lost from the inbox or feedback.jsonl")
        self.unregister(agent)

    def check_refusal_cap(self):
        """T4: at most T4_CAP spans per W1/W2 problem word in a fixed window from the first; the rest counted, and the
        first span after the window carries <p>.feedback.dropped. Other refusals keep a span each (T3).
        The windows are read from the span times since settle_t4 (a fresh window then): greedily, each starts at the
        first span at or after the end of the last. The burst runs inside one window: if the current one ends within
        burst_s, it waits for it to end, so the burst starts a new one."""
        window, cap, problem = T4_WINDOW_S * 10 ** 9, T4_CAP, "origin"
        start, in_window = None, 0
        for span in sorted(self.spans_since(self.t4_mark, problem), key=self.started):
            if start is None or self.started(span) >= start + window:
                start, in_window = self.started(span), 0
            in_window += 1
        self.expect("T4", in_window <= cap, f"{in_window} {problem!r} spans in one window before the burst, over {cap}")
        burst_s = min(5.0, T4_WINDOW_S / 2)
        if start is not None and time.time_ns() + burst_s * 1e9 >= start + window:
            time.sleep(max(0.0, (start + window - time.time_ns()) / 1e9) + 0.25)
            start, in_window = None, 0

        mark = len(self.lines(self.data / "traces.jsonl"))
        foreign = {**self.context(driver="human"), "Origin": "http://evil.example"}
        for number in range(T4_BURST):
            reply = self.client.send("POST", body=self.body(), headers=foreign)
            if reply.status != 403:
                return  # W2's own check reports it
        burst = sorted(self.settled_spans(mark, problem), key=self.started)
        if not burst:
            return  # T3's check reports a refusal with no span
        start = self.started(burst[0]) if start is None else start
        if self.started(burst[-1]) >= start + window:
            self.notes.append(f"T4 not checked: {T4_BURST} refusals outlasted the {T4_WINDOW_S} s window")
            return
        written = in_window + len(burst)
        self.expect("T4", written <= cap, f"{T4_BURST} refusals with a foreign Origin, and the window holds {written} "
                                          f"{problem!r} spans, over {cap}")

        # per word: W1's word still has room
        mark_host = len(self.lines(self.data / "traces.jsonl"))
        reply = self.client.send("POST", body=self.body(), headers={**self.context(driver="human"), "Host": "evil.example",
                                                                     "Origin": "http://evil.example", "Sec-Fetch-Site": "same-origin"})
        self.expect("T4", reply.status != 421 or self.settled_spans(mark_host, "host"),
                    f"a foreign Host right after {T4_BURST} foreign Origins left no 'host' span: the cap is per problem word")

        # other refusals: a span each
        mark_json = len(self.lines(self.data / "traces.jsonl"))
        for number in range(T4_OTHER):
            self.post(raw="{")
        json_spans = self.settled_spans(mark_json, "json")
        self.expect("T4", not json_spans or len(json_spans) >= T4_OTHER,
                    f"{T4_OTHER} notes of malformed JSON left {len(json_spans)} 'json' spans: only W1 and W2 are capped")

        if not self.slow:
            self.notes.append("T4 dropped not checked: no --slow")
            return
        time.sleep(max(0.0, (start + window - time.time_ns()) / 1e9) + 0.25)
        mark_after = len(self.lines(self.data / "traces.jsonl"))
        self.client.send("POST", body=self.body(), headers=foreign)
        after = self.settled_spans(mark_after, problem)
        if not after:
            return  # T3
        # every refusal in the window before the burst was written (in_window <= cap), so only the burst lost any
        expected = T4_BURST - len(burst)
        got = (after[0].get("attributes") or {}).get(f"{self.prefix}.feedback.dropped")
        if expected:
            self.expect("T4", got == expected and type(got) is int,
                        f"the first {problem!r} span after the window has feedback.dropped {got!r}, not {expected}")

    def check_files(self):
        for name in ("feedback.jsonl", "traces.jsonl", "inbox/_unrouted.jsonl"):
            broken = [r for r in self.lines(self.data / name) if str(r.get("record", "")).startswith("not ")]
            self.expect("C4", not broken, f"{len(broken)} lines of {name} aren't JSON objects")
        traces = self.data / "traces.jsonl"
        text = traces.read_text(errors="replace") if traces.exists() else ""
        asked = getattr(self, "read_only", None)
        self.expect("V7", not (asked and asked in text), "the path a read asked for is in traces.jsonl")
        leaked = [mark for mark in self.secrets if mark in text and mark != asked]
        self.expect("C5", not leaked, f"reviewer text is in traces.jsonl: {sorted(m.split('-')[0] for m in leaked)}")

    def check_off(self):
        if not self.off:
            self.notes.append("E2 not checked: no --off-url")
            return
        before = len(self.records())
        enable = {"X-Review-Notes": "on", "Cookie": "review_notes=1; dev=1", **self.context()}
        for method, path, body in (("GET", "", None), ("POST", "", self.body()), ("GET", "/capture", None), ("PUT", "/x", None),
                                   ("POST", "/fb-" + "0" * 16, {"status": "ack"}), ("GET", "?dev=1&review=on&enabled=true", None),
                                   ("GET", "?path=/settings", None)):
            reply = self.off.send(method, path, body, enable)
            self.expect("E2", reply.status == 204 and not reply.body, f"off, {method} {self.base}{path} is {reply.status}, not an empty 204")
        reply = self.off.send("POST", "", self.body(), {"Host": "evil.example", "Origin": "http://evil.example"})
        self.expect("W5", reply.status == 204, f"off, a foreign Host is {reply.status}, not 204: E2 comes first")
        self.expect("E2", len(self.records()) == before, "a server with notes off wrote a record")

    def clean_up(self):
        for target in self.registered:
            with contextlib.suppress(OSError):
                target.unlink()
        for note_id in self.filed:
            self.client.send("POST", "/" + note_id, {"status": "wontfix", "reply": "conformance gate"}, self.context(agent=None))  # S6

    def run_all(self):
        self.preflight()
        try:
            self.settle_t4()
            for check in (self.check_guard, self.check_routes, self.check_note, self.check_fields, self.check_ran, self.check_where, self.check_limits,
                          self.check_snapshot, self.check_routing, self.check_owner, self.check_route, self.check_route_status, self.check_read, self.check_concurrent, self.check_refusal_cap, self.check_off, self.check_files):
                try:
                    check()
                except (KeyError, TypeError, AttributeError, IndexError, ValueError, OSError) as error:
                    self.fail(check.__name__.replace("check_", "").upper(),
                              f"the check stopped on an unexpected answer: {type(error).__name__}: {error}")
        finally:
            self.clean_up()
        return self.failures


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def identity_shaped(identity):
    """R1's identity (I1): org, repo and worktree are non-empty strings; branch, agent and operator, when there, are strings; operator is an agent name."""
    return (isinstance(identity, dict) and set(identity) <= {*IDENTITY_REQUIRED, *IDENTITY_OPTIONAL}
            and all(isinstance(identity.get(key), str) and identity[key] for key in IDENTITY_REQUIRED)
            and all(isinstance(identity[key], str) for key in IDENTITY_OPTIONAL if key in identity)
            and ("operator" not in identity or bool(PATTERNS["agent"].match(identity["operator"]))))


def shown_history(records):
    """V2: a note's status and route records in order, each with only the keys it shows."""
    shown = []
    for record in records:
        if record.get("record") == "status":
            shown.append({key: record[key] for key in ("status", "time", "sha", "reply", "agent") if key in record})
        elif record.get("record") == "route":
            shown.append({"route": (record.get("for") or {}).get("agent"), "time": record.get("time"),
                          **({"agent": record["agent"]} if "agent" in record else {})})
    return shown


def utc(value):
    if not isinstance(value, str) or not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z", value):
        return False
    try:
        datetime.datetime.strptime(value[:19], "%Y-%m-%dT%H:%M:%S")
    except ValueError:
        return False
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--url")
    parser.add_argument("--data-dir")
    parser.add_argument("--off-url")
    parser.add_argument("--base", default=MANIFEST["base"])
    parser.add_argument("--slow", action="store_true", help=f"also check T4's dropped count: waits up to {T4_WINDOW_S} s")
    options = parser.parse_args()
    if options.self_test:
        sys.path.insert(0, str(HERE))
        import selftest
        return selftest.run(sys.modules[__name__])
    if not (options.url and options.data_dir):
        parser.error("--url and --data-dir are required (or --self-test)")
    try:
        if not pathlib.Path(options.data_dir).is_dir():
            raise CannotCheck(f"G3: no data dir at {options.data_dir}")
        gate = Gate(options.url, options.data_dir, options.base, options.off_url, options.slow)
        failures = gate.run_all()
    except CannotCheck as problem:
        print(f"cannot check: {problem}", file=sys.stderr)
        return 2
    for line in failures:
        print(line)
    for line in gate.notes:
        print(f"note: {line}")
    print(f"fail: {len(failures)} problems" if failures else f"pass: review-notes {MANIFEST['spec']}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
