"""H2: calibrate gates/host.py. Run it as `python3 gates/host.py --self-test`.

An honest host must pass in each mode. Each liar is the honest host with one fault, and
must fail on the rule it breaks; any other rule it fails must be listed in `also`, as a
direct result of its fault.
"""
import contextlib
import html
import http.server
import json
import re
import secrets
import threading

BASE = "/api/feedback"
SCRIPT = "/review-notes.js"
LOOPBACK = re.compile(r"^(127\.0\.0\.1|localhost|\[::1\])(:\d+)?$", re.I)
STATUS = re.compile(r"^/api/feedback/(fb-[0-9a-f]{16})$")
FLAGS = {"flags": {"checkout.v2": "on", "theme": "dark"}, "overridden": ["checkout.v2"]}
BAD_FLAGS = {
    "flags meta not JSON": "{flags: checkout.v2}",
    "overrides a flag it doesn't have": json.dumps({"flags": {"theme": "dark"}, "overridden": ["checkout.v2"]}),
    "a variant with a space": json.dumps({"flags": {"theme": "dark mode"}, "overridden": []}),
    "flags meta without overridden": json.dumps({"flags": {"theme": "dark"}}),
}


class Host:
    """A host app with the server installed: dev, with it on; dev-off, installed and off; prod, with nothing of it."""

    def __init__(self, gate, mode, faults=()):
        self.gate, self.mode, self.faults = gate, mode, set(faults)
        self.notes, self.closed = set(), set()
        self.asked = set()  # dev-off: (method, path) already answered, for the liars whose off answer goes stale

    def answer(self, method, path, headers, body):
        path = path.split("?", 1)[0]
        if path == "/":
            return self.page()
        if path == SCRIPT:
            return self.overlay()
        if path == BASE or path.startswith(BASE + "/"):
            return self.routes(method, path, headers, body)
        return 404, "text/html", b"<p>not found</p>"

    def page(self):
        tag = meta = ""
        if (self.mode == "dev" and "no tag" not in self.faults) or self.faults & {"tag in prod", "tag when off", "tag without routes"}:
            tag = f'<script src="{SCRIPT}" defer></script>'
        if "cdn tag" in self.faults:
            tag = f'<script src="https://cdn.example{SCRIPT}" defer></script>'
        if self.mode == "dev" and "no flags meta" not in self.faults:
            content = next((BAD_FLAGS[fault] for fault in self.faults if fault in BAD_FLAGS), json.dumps(FLAGS))
            meta = f'<meta name="review-notes-flags" content="{html.escape(content, quote=True)}">'
            if "two flags metas" in self.faults:
                meta += meta
        return 200, "text/html; charset=utf-8", f"<!doctype html><head>{meta}<title>pets</title>{tag}</head><h1>Pets</h1>".encode()

    def overlay(self):
        if (self.mode == "prod" and "overlay in prod" not in self.faults) or "no overlay" in self.faults \
                or (self.mode == "dev-off" and "tag when off" not in self.faults):
            return 404, "text/html", b"<p>not found</p>"
        body = self.gate.OVERLAY.read_bytes()
        if "stale overlay" in self.faults:
            body = body.replace(b"referrerPolicy", b"referrerPolicyX", 1)
        kind = "text/html" if "overlay as html" in self.faults else "text/javascript"
        return 200, kind, body

    def off(self, method, path):
        """E2 through the app's stack, as F1 asks it: each route twice."""
        again = (method, path) in self.asked
        self.asked.add((method, path))
        if "on when off" in self.faults:
            return None
        if "frozen off answer" in self.faults and again:
            return 500, "text/html", b"<p>can't modify frozen Array</p>"
        if "a body the second time" in self.faults and again:
            return 204, None, b"[]"
        if "an off route with a body" in self.faults and method == "GET" and path == BASE:
            return 200, "application/json", b'{"enabled": false}'
        return 204, None, b""

    def routes(self, method, path, headers, body):
        if self.mode == "dev-off":
            answer = self.off(method, path)
            if answer:
                return answer
        if self.mode == "prod":
            if "off in prod" in self.faults:
                return 204, None, b""
            if "partly mounted" in self.faults and method == "POST" and path == BASE:
                return 405, "application/json", b'{"error": {"message": "method"}}'
            if "on in prod" not in self.faults:
                return 404, "text/html", b"<p>not found</p>"
        if "off in dev" in self.faults:
            return 204, None, b""
        if "form token" in self.faults and method == "POST":
            return 422, "text/html", b"<p>invalid authenticity token</p>"
        host = headers.get("host", "")
        if not LOOPBACK.match(host) and "any host" not in self.faults:
            return 421, "application/json", b'{"error": {"message": "host"}}'
        if method == "POST":
            origin, site = headers.get("origin"), headers.get("sec-fetch-site")
            if origin is not None and origin.lower() not in (f"http://{host}".lower(), f"https://{host}".lower()) \
                    and "any origin" not in self.faults:
                return 403, "application/json", b'{"error": {"message": "origin"}}'
            if site is not None and site not in ("same-origin", "none") and "any fetch site" not in self.faults:
                return 403, "application/json", b'{"error": {"message": "origin"}}'
            if headers.get("content-type", "").split(";")[0].strip() != "application/json":
                return 415, "application/json", b'{"error": {"message": "content-type"}}'
        if path == BASE and method == "GET":
            spec = "0.2.0" if "old spec" in self.faults else self.gate.SPEC
            claim = {"spec": spec, "prefix": "app", "targets": ["dom"], "caps": {}, "agents": [],
                     "where": {"params": {}}}
            if "no identity" not in self.faults:
                claim["identity"] = {"org": "jwalsh", "repo": "pets", "worktree": "root", "branch": "main", "agent": "root"}
            if "identity without a repo" in self.faults:
                del claim["identity"]["repo"]
            return 200, "application/json", json.dumps(claim).encode()
        if path == BASE and method == "POST":
            note_id = f"fb-{secrets.token_hex(8)}"
            self.notes.add(note_id)
            return 201, "application/json", json.dumps({"id": note_id, "trace_id": secrets.token_hex(16),
                                                        "delivered": []}).encode()
        match = STATUS.match(path)
        if match and method == "POST":
            if match.group(1) not in self.notes:
                return 404, "application/json", b'{"error": {"message": "unknown"}}'
            if "status refused" in self.faults:
                return 422, "text/html", b"<p>invalid authenticity token</p>"
            self.closed.add(match.group(1))
            return 200, "application/json", json.dumps({"record": "status", "id": match.group(1),
                                                        "status": json.loads(body)["status"]}).encode()
        if path == BASE + "/capture" and method == "GET":
            return 404, "application/json", b'{"error": {"message": "no capture"}}'
        if path in (BASE, BASE + "/capture") or match:
            return 405, "application/json", b'{"error": {"message": "method"}}'
        return 404, "application/json", b'{"error": {"message": "path"}}'


def handler_for(host):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *ignored):
            pass

        def respond(self):
            length = int(self.headers.get("content-length") or 0)
            body = self.rfile.read(length) if length else b""
            headers = {k.lower(): v for k, v in self.headers.items()}
            status, kind, payload = host.answer(self.command, self.path, headers, body)
            self.send_response(status)
            if kind:
                self.send_header("Content-Type", kind)
            if status != 204 or payload:  # a 204 has no Content-Length; a liar's body on one still goes out
                self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = respond

    return Handler


@contextlib.contextmanager
def serving(host):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler_for(host))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}/"
    finally:
        server.shutdown()
        server.server_close()


# (fault, mode, rule, also): each is one way an app installs the server wrong.
LIARS = [
    ("off in dev", "dev", "D1", "D4 D5 D6"),
    ("old spec", "dev", "D1", ""),
    ("no overlay", "dev", "D2", ""),
    ("overlay as html", "dev", "D2", ""),
    ("stale overlay", "dev", "D2", ""),
    ("no tag", "dev", "D3", ""),
    ("cdn tag", "dev", "D3", ""),
    ("any origin", "dev", "D4", ""),
    ("any fetch site", "dev", "D4", ""),
    ("any host", "dev", "D5", ""),
    ("form token", "dev", "D6", "D4"),
    ("status refused", "dev", "D6", ""),
    ("no identity", "dev", "D7", ""),
    ("identity without a repo", "dev", "D7", ""),
    ("flags meta not JSON", "dev", "D8", ""),
    ("overrides a flag it doesn't have", "dev", "D8", ""),
    ("a variant with a space", "dev", "D8", ""),
    ("flags meta without overridden", "dev", "D8", ""),
    ("two flags metas", "dev", "D8", ""),
    ("frozen off answer", "dev-off", "F1", ""),
    ("a body the second time", "dev-off", "F1", ""),
    ("an off route with a body", "dev-off", "F1", ""),
    ("on when off", "dev-off", "F1", ""),
    ("tag when off", "dev-off", "F2", ""),
    ("tag without routes", "dev-off", "F3", "F2"),
    ("off in prod", "prod", "X1", ""),
    ("on in prod", "prod", "X1", ""),
    ("partly mounted", "prod", "X1", ""),
    ("overlay in prod", "prod", "X2", ""),
    ("tag in prod", "prod", "X3", ""),
]


def rules(failures):
    return {line.split(" ", 1)[0] for line in failures}


def run(gate):
    problems = []
    honest = [(mode, ()) for mode in gate.MODES] + [("dev", ("no flags meta",))]  # D8: absent passes
    for mode, options in honest:
        host = Host(gate, mode, options)
        with serving(host) as url:
            failures = gate.HostGate(url, mode).run_all()
        if failures:
            problems.append(f"honest {mode} host {' '.join(options)} failed: {failures}")
        if host.notes != host.closed:
            problems.append(f"G4: the gate left {len(host.notes - host.closed)} of its notes open")
    for fault, mode, rule, also in LIARS:
        with serving(Host(gate, mode, {fault})) as url:
            found = rules(gate.HostGate(url, mode).run_all())
        if rule not in found:
            problems.append(f"liar {fault!r} ({mode}) passed {rule}")
        extra = found - {rule} - set(also.split())
        if extra:
            problems.append(f"liar {fault!r} ({mode}) also failed {sorted(extra)}")
    for url in ("http://192.0.2.1:80/", "https://127.0.0.1/"):
        try:
            gate.HostGate(url, "dev")
            problems.append(f"H1: {url} was accepted")
        except gate.CannotCheck:
            pass
    with serving(Host(gate, "dev")) as url:
        pass
    try:
        gate.HostGate(url, "dev").run_all()
        problems.append("H3: a host that doesn't answer didn't stop the gate")
    except gate.CannotCheck:
        pass
    for line in problems:
        print(line)
    print(f"self-test: {'FAIL' if problems else 'calibrated'}, honest host in {len(gate.MODES)} modes "
          f"({', '.join(gate.MODES)}; dev also without a flags meta), {len(LIARS)} liars")
    return 1 if problems else 0
