"""G2: calibrate gates/check.py. Run it as `python3 gates/check.py --self-test`.

STOP if you are building an implementation: `Honest` below is one. Clean room means
spec.org and oracle/, so run this file and don't read it.

An honest server must pass in every configuration. Each liar is the honest server with
one fault, and must fail on the rule it breaks. A failure under any other rule counts
against the self-test unless the liar lists it in `also`, as a direct result of its fault.
"""
import base64
import collections
import concurrent.futures
import contextlib
import datetime
import fcntl
import html
import http.server
import json
import math
import os
import pathlib
import re
import secrets
import socket
import sys
import tempfile
import threading
import time
import urllib.parse

HERE = pathlib.Path(__file__).resolve().parent
MANIFEST = json.loads((HERE.parent / "oracle" / "manifest.json").read_text())
CAPS = MANIFEST["caps"]
PATTERNS = {name: re.compile(pattern) for name, pattern in MANIFEST["patterns"].items()}
NAMES = MANIFEST["span"]["names"]
BASE = MANIFEST["base"]
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
CONTROLS = re.compile("[\x00-\x1f\x7f-\x9f]")
BUILD = {"sha": "5e1f7e57"}
RULES = ("E1 E2 W1 W2 W3 W4 W5 W6 R1 R2 R3 R4 R5 R6 N1 N2 N3 N4 N5 N6 N7 N8 N9 N10 N11 A1 A2 A3 A4 A5 A6 A7 A8 A9 "
         "S1 S2 S3 S4 S5 S6 V1 V2 V3 V4 V5 V6 V7 C1 C2 C3 C4 C5 T1 T2 T3 T4").split()


def matches(name, value):
    return isinstance(value, str) and PATTERNS[name].fullmatch(value) is not None


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


class Refusal(Exception):
    def __init__(self, status, problem, message):
        super().__init__(message)
        self.status, self.problem, self.message = status, problem, message


def invalid(message):
    return Refusal(400, "invalid", message)


def too_large(message):
    return Refusal(413, "too-large", message)


Answer = collections.namedtuple("Answer", "status headers body")


class Request:
    def __init__(self, method, target, headers, stream):
        self.method, self.headers, self.stream = method, headers, stream
        self.path, _, self.query = target.partition("?")
        self.rest = self.path[len(BASE):]
        self.trace = self.parent = None
        self.span_id, self.runner, self.attributes = secrets.token_hex(8), {"driver": "unknown"}, {}


class Honest:
    """The spec, one small method to a rule, so that a liar can override exactly one."""
    prefix = "app"
    allowed_params, allowed_hash = {}, None  # N11: the app's list, empty by default

    def __init__(self, data, on=True, provider=None, owner=None, evaluate=None, identity=None):
        self.data, self.on, self.provider = pathlib.Path(data), on, provider
        self.owner, self.evaluate, self.identity = owner, evaluate, identity
        self.lock, self.pins = threading.Lock(), collections.OrderedDict()
        self.windows = {}  # T4: word -> [start ns, spans written, refusals not written]
        if on and owner:
            self.take_ownership()

    # --- E, W, R: what is answered, in order

    def take_ownership(self):
        place = self.data / "agents" / f"{self.owner}.json"
        place.parent.mkdir(exist_ok=True)
        if not place.exists():
            self.append(place, {"agent": self.owner, "features": [], "registered_at": utc_now()})
        self.append(self.data / "owner.json", {"owner": self.owner, "time": utc_now()})

    def is_on(self, request):
        return self.on

    def host_ok(self, request):
        host = request.headers.get("Host")
        return host is not None and re.fullmatch(r"(127\.0\.0\.1|localhost|\[::1\])(:\d{1,5})?", host, re.I) is not None

    def origin_ok(self, request):
        origin, own = request.headers.get("Origin"), (request.headers.get("Host") or "").lower()
        return origin is None or origin.lower() in (f"http://{own}", f"https://{own}")

    def site_ok(self, request):
        return request.headers.get("Sec-Fetch-Site") in (None, "same-origin", "none")

    def type_ok(self, request):
        return (request.headers.get("Content-Type") or "").split(";")[0].strip().lower() == "application/json"

    def guard(self, request):
        if not self.host_ok(request):
            raise Refusal(421, "host", "this server answers on loopback only")
        if request.method == "POST" or self.guarded_read(request):
            if not (self.origin_ok(request) and self.site_ok(request)):
                raise Refusal(403, "origin", "not this app's own page")
        if request.method == "POST" and not self.type_ok(request):
            raise Refusal(415, "content-type", "send application/json")

    def guarded_read(self, request):
        return self.is_read(request)

    def is_read(self, request):
        return request.method == "GET" and request.rest == "" and "path" in self.query(request)

    @staticmethod
    def query(request):
        return urllib.parse.parse_qs(request.query, keep_blank_values=True)

    def base_headers(self, request):
        return {"Cache-Control": "no-store"}

    def traceresponse(self, request):
        return {"traceresponse": f"00-{request.trace}-{request.span_id}-01"}

    def error_body(self, refusal):
        return json.dumps({"error": {"message": refusal.message}}).encode()

    def off_answer(self, request):
        return Answer(204, self.base_headers(request), b"")

    def answer(self, request):
        if not self.is_on(request):
            return self.off_answer(request)
        started = time.time_ns()
        self.take_context(request)
        try:
            self.guard(request)
            reply = self.dispatch(request)
            problem = None
        except Refusal as refusal:
            if refusal.problem in ("host", "origin"):
                self.forget_context(request)
            problem = refusal.problem
            reply = Answer(refusal.status, {"Content-Type": "application/json"}, self.error_body(refusal))
        self.write_span(request, started, reply.status, problem)
        return reply._replace(headers={**self.base_headers(request), **self.traceresponse(request), **reply.headers})

    def wrong_method(self):
        return Refusal(405, "method", "method not allowed")

    def dispatch(self, request):
        if request.rest == "":
            handler = {"GET": self.read if self.is_read(request) else self.claim, "POST": self.take_note}.get(request.method)
        elif request.rest == "/capture":
            handler = {"GET": self.capture}.get(request.method)
        elif re.fullmatch(r"/[^/]+", request.rest):
            handler = {"POST": self.take_status}.get(request.method)
        elif re.fullmatch(r"/[^/]+/route", request.rest):
            handler = {"POST": self.take_route}.get(request.method)
        else:
            raise Refusal(404, "not-found", "no such route")
        if handler is None:
            raise self.wrong_method()
        return handler(request)

    @staticmethod
    def json_answer(status, value):
        return Answer(status, {"Content-Type": "application/json"}, json.dumps(value).encode())

    def claim_value(self):
        return {"spec": MANIFEST["spec"], "prefix": self.prefix, "targets": ["dom"] + (["pixmap"] if self.provider else []),
                "caps": CAPS, "agents": [{"agent": name, "features": entry["features"]}
                                         for name, entry in sorted(self.registrations().items())],
                **({"owner": self.owner} if self.owner else {}), "where": self.where_list(),
                **({"identity": self.identity_value()} if self.identity else {})}

    def identity_value(self):
        return dict(self.identity)

    def where_list(self):
        return {"params": dict(self.allowed_params), **({"hash": self.allowed_hash} if self.allowed_hash else {})}

    def claim(self, request):
        return self.json_answer(200, self.claim_value())

    def body_limit(self, name):
        return CAPS[name]

    def read_body(self, request, limit):
        length = request.headers.get("Content-Length") or "0"
        if not re.fullmatch(r"\d{1,18}", length):
            raise invalid("bad Content-Length")
        if int(length) > limit:
            raise too_large("the request is too large")
        return request.stream.read(int(length))

    def parse(self, raw):
        def constant(name):
            raise ValueError(name)
        try:
            value = json.loads(raw.decode("utf-8"), parse_constant=constant)
        except (ValueError, RecursionError):
            raise Refusal(400, "json", "the body isn't JSON") from None
        if not isinstance(value, dict):
            raise invalid("the body isn't an object")
        return value

    # --- T

    def take_context(self, request):
        request.trace, request.parent = self.parse_traceparent(request.headers.get("traceparent") or "")
        request.runner = self.parse_runner(request.headers.get("baggage") or "")

    def parse_traceparent(self, header):
        found = re.fullmatch(r"(?!ff)[0-9a-f]{2}-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}", header.strip())
        if found and set(found[1]) != {"0"} and set(found[2]) != {"0"}:
            return found[1], found[2]
        return secrets.token_hex(16), None

    def parse_runner(self, header):
        entries = {}
        for member in header.split(","):
            key, equals, value = member.split(";")[0].partition("=")
            value = urllib.parse.unquote(value.strip())
            if equals and value and not CONTROLS.search(value):
                entries[key.strip()] = value
        runner = {"driver": entries.get(f"{self.prefix}.driver", "unknown")}
        for key, name in (("run", f"{self.prefix}.run"), ("agent", "gen_ai.agent.name")):
            if name in entries:
                runner[key] = entries[name]
        return runner

    def forget_context(self, request):
        request.trace, request.parent, request.runner = secrets.token_hex(16), None, {"driver": "unknown"}

    def span_route(self, request):
        if request.rest == "":
            return NAMES["note" if request.method == "POST" else "read" if self.is_read(request) else "claim"], BASE
        if request.rest == "/capture":
            return NAMES["capture"], BASE + "/capture"
        if request.rest.endswith("/route"):
            return "review.feedback.route", BASE + "/{id}/route"  # T2 names no route span yet
        return NAMES["status"], BASE + "/{id}"

    def span_status(self, problem):
        return {"code": "ERROR" if problem else "OK"}

    def shape_span(self, span, request):
        return span

    refusal_window_ns = 60 * 10 ** 9  # T4; the self-test shortens it

    def refusal_cap(self):
        return 60

    def window_key(self, problem):
        """T4: the refusals of W1 and W2 are capped, each word on its own; None is not capped."""
        return problem if problem in ("host", "origin") else None

    def dropped_attribute(self, dropped):
        return {f"{self.prefix}.feedback.dropped": dropped} if dropped else {}

    def refusal_room(self, problem, started):
        """T4: None when this span is one too many, else the attributes it adds."""
        key = self.window_key(problem)
        if key is None:
            return {}
        with self.lock:
            window = self.windows.get(key)
            if window is None or started >= window[0] + self.refusal_window_ns:
                self.windows[key] = [started, 1, 0]
                return self.dropped_attribute(window[2] if window else 0)
            if window[1] < self.refusal_cap():
                window[1] += 1
                return {}
            window[2] += 1
            return None

    def write_span(self, request, started, status, problem):
        room = self.refusal_room(problem, started) if problem else {}
        if room is None:
            return
        name, route = self.span_route(request)
        attributes = {f"{self.prefix}.feedback.{key}": value for key, value in request.attributes.items() if value is not None}
        attributes.update({"http.request.method": request.method, "http.response.status_code": status, "url.path": route,
                           f"{self.prefix}.build.sha": BUILD["sha"], f"{self.prefix}.driver": request.runner["driver"]})
        if "run" in request.runner:
            attributes[f"{self.prefix}.run"] = request.runner["run"]
        if "agent" in request.runner:
            attributes["gen_ai.agent.name"] = request.runner["agent"]
        if problem:
            attributes[f"{self.prefix}.feedback.problem"] = problem
            attributes.update(room)
        span = {"trace_id": request.trace, "span_id": request.span_id, "name": name, "kind": "server",
                "start_time_unix_nano": started, "end_time_unix_nano": max(started, time.time_ns()),
                "status": self.span_status(problem), "resource": {"service.name": "review-notes-selftest"},
                "attributes": attributes}
        if request.parent:
            span["parent_span_id"] = request.parent
        span = self.shape_span(span, request)
        if span:
            with self.locked():
                self.append(self.data / "traces.jsonl", span)

    # --- N: one method to a field; each returns what is stored

    def field_text(self, value):
        if not isinstance(value, str) or not value.strip():
            raise invalid("text is required")
        if self.count(value) > CAPS["text"]:
            raise too_large("text is too long")
        return value

    def count(self, text):
        return len(text)

    def field_kind(self, value):
        if value not in MANIFEST["kinds"]:
            raise invalid("kind isn't known")
        return value

    def field_target(self, value):
        if value not in MANIFEST["targets"]:
            raise invalid("target isn't known")
        self.target_served(value)
        return value

    def target_served(self, value):
        if value == "pixmap" and not self.provider:
            raise invalid("this app has no pixmap provider")

    def field_path(self, value):
        if not isinstance(value, str) or not value.startswith("/") or len(value) > CAPS["path"] or re.search("[?#]", value):
            raise invalid("path isn't a route")
        self.path_printable(value)
        return value

    def path_printable(self, value):
        if CONTROLS.search(value):
            raise invalid("path has control characters")

    def field_selector(self, value):
        if not isinstance(value, str) or not value.strip() or len(value) > CAPS["selector"]:
            raise invalid("selector is required and bounded")
        return value

    @staticmethod
    def number(value, low, high):
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not low <= value <= high:
            raise invalid("a number is out of range")
        return round(value, 4)

    def field_rect(self, value):
        if not isinstance(value, dict):
            raise invalid("rect is required")
        rect = {key: self.number(value.get(key), -1e6, 1e6) for key in ("x", "y", "width", "height")}
        self.rect_size(rect)
        return rect

    def rect_size(self, rect):
        if rect["width"] < 0 or rect["height"] < 0:
            raise invalid("rect has a negative size")

    def field_snapshot(self, value):
        if not isinstance(value, str):
            raise invalid("snapshot isn't a string")
        return self.clean(value[:CAPS["snapshot"]])

    def field_pixmap(self, value):
        if not isinstance(value, dict) or len(value) > CAPS["params"]:
            raise invalid("pixmap isn't a small map")
        if not all(matches("flag", key) and matches("flag", item) for key, item in value.items()):
            raise invalid("pixmap has a bad parameter")
        return value

    def field_about_trace(self, value):
        if not matches("trace_id", value):
            raise invalid("about_trace isn't a trace id")
        return value

    def field_flags(self, value):
        if not isinstance(value, dict) or len(value) > CAPS["flags"]:
            raise invalid("flags isn't a small map")
        if not all(matches("flag", key) and matches("flag", variant) for key, variant in value.items()):
            raise invalid("flags has a bad key or variant")
        return value

    def field_flags_overridden(self, value, flags):
        if not isinstance(value, list) or not all(isinstance(key, str) for key in value) or len(set(value)) != len(value):
            raise invalid("flags_overridden isn't a list of keys")
        self.overridden_known(value, flags)
        return value

    def overridden_known(self, value, flags):
        if not set(value) <= set(flags):
            raise invalid("flags_overridden has a key that isn't in flags")

    def field_strokes(self, value):
        if not isinstance(value, list) or len(value) > CAPS["strokes"]:
            raise invalid("strokes isn't a short list")
        strokes, total = [], 0
        for stroke in value:
            points = stroke.get("points") if isinstance(stroke, dict) else None
            if not isinstance(points, list) or stroke.get("tool") not in ("pen", "box"):
                raise invalid("a stroke isn't a pen or a box with points")
            total += len(points)
            if total > CAPS["points"]:
                raise invalid("strokes have too many points")
            self.stroke_size(stroke["tool"], points)
            strokes.append({"tool": stroke["tool"], "points": [self.point(point) for point in points]})
        return strokes

    def stroke_size(self, tool, points):
        if not points or (tool == "box" and len(points) != 2):
            raise invalid("a stroke has the wrong number of points")

    def point(self, point):
        if not isinstance(point, list) or len(point) != 2:
            raise invalid("a point isn't a pair")
        return [self.number(value, 0, 1) for value in point]

    def field_image(self, value):
        if not isinstance(value, str):
            raise invalid("an image isn't base64")
        try:
            data = base64.b64decode(value.removeprefix("data:image/png;base64,"), validate=True)
        except ValueError:
            raise invalid("an image isn't base64") from None
        if len(data) > CAPS["image_bytes"]:
            raise too_large("an image is too large")
        self.image_kind(data)
        return data

    def image_kind(self, data):
        if not data.startswith(PNG_SIGNATURE) or data[12:16] != b"IHDR":
            raise invalid("an image isn't a PNG")

    def field_for(self, value):
        if not isinstance(value, dict):
            raise invalid("for isn't an object")
        wanted = {key: value[key] for key in ("agent", "feature") if key in value}
        if not all(matches(key, name) for key, name in wanted.items()):
            raise invalid("for has a bad name")
        return wanted

    def field_page_build(self, value):
        if not isinstance(value, dict) or not isinstance(value.get("sha"), str) or len(value["sha"]) > 64:
            raise invalid("page_build isn't {sha}")
        return value["sha"]

    # --- N10

    def ran_limit(self):
        return 8

    def ran_name_ok(self, name):
        return matches("feature", name)

    def ran_id_ok(self, value):
        return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9._+-]{1,128}", value) is not None

    def field_ran(self, value):
        if not isinstance(value, dict) or len(value) > self.ran_limit():
            raise invalid("ran isn't a small map")
        if not all(self.ran_name_ok(name) and self.ran_id_ok(part) for name, part in value.items()):
            raise invalid("ran has a bad part")
        return self.without_server(value)

    def without_server(self, parts):
        return {name: part for name, part in parts.items() if name != "server"}

    def ran_record(self, sent, build):
        return {"server": "unknown" if build["sha"] is None else build["sha"], "page": "unknown", **sent}

    # --- N11

    def where_limit(self):
        return 32

    def where_string(self, value):
        if not isinstance(value, str) or len(value) > 512:
            raise invalid("where holds something that isn't a short string")

    def dropped_ok(self, value):
        return type(value) is int and 0 <= value <= 10000

    def field_where(self, value):
        if not isinstance(value, dict):
            raise invalid("where isn't an object")
        params = value.get("params", {})
        if not isinstance(params, dict) or len(params) > self.where_limit():
            raise invalid("where's params aren't a small map")
        for name, item in params.items():
            self.where_string(name)
            self.where_string(item)
        if "hash" in value:
            self.where_string(value["hash"])
        if not self.dropped_ok(value.get("dropped", 0)):
            raise invalid("dropped isn't a count")
        return params, value.get("hash"), value.get("dropped", 0)

    def param_allowed(self, name, value):
        pattern = self.allowed_params.get(name)
        return pattern is not None and re.fullmatch(pattern, value) is not None

    def hash_allowed(self, value):
        return self.allowed_hash is not None and re.fullmatch(self.allowed_hash, value) is not None

    def kept_where(self, params, fragment, dropped):
        kept = {name: item for name, item in params.items() if self.param_allowed(name, item)}
        where = {"params": kept}
        if fragment is not None and self.hash_allowed(fragment):
            where["hash"] = fragment
        where["dropped"] = self.count_dropped(dropped, len(params) - len(kept) + (fragment is not None and "hash" not in where))
        return where

    def count_dropped(self, sent, left_out):
        return sent + left_out

    def new_id(self):
        return "fb-" + secrets.token_hex(8)

    def take_note(self, request):
        note = self.parse(self.read_body(request, self.body_limit("body_bytes")))
        record = {"record": "note", "id": self.new_id(), "time": utc_now(), "trace_id": request.trace, "status": "open",
                  "untrusted": True}
        for key in ("text", "kind", "target", "path"):
            record[key] = getattr(self, "field_" + key)(note.get(key))
        record["strokes"] = self.field_strokes(note.get("strokes", []))
        if "about_trace" in note:
            record["about_trace"] = self.field_about_trace(note["about_trace"])
        if record["target"] == "dom":
            record["selector"], record["rect"] = self.field_selector(note.get("selector")), self.field_rect(note.get("rect"))
            if "snapshot" in note:
                record["snapshot"] = self.field_snapshot(note["snapshot"])
        elif "pixmap" in note:
            record["pixmap"] = self.field_pixmap(note["pixmap"])
        self.put_flags(record, note, request)
        record["build"] = dict(BUILD)
        if "page_build" in note and self.field_page_build(note["page_build"]) != BUILD["sha"]:
            record["page_build"] = note["page_build"]["sha"]
        record["ran"] = self.ran_record(self.field_ran(note["ran"]) if "ran" in note else {}, record["build"])
        if "where" in note:
            record["where"] = self.kept_where(*self.field_where(note["where"]))
        wanted = self.field_for(note.get("for", {}))
        images = {}
        if record["target"] == "pixmap":
            record["capture"], base = self.base_image(request, record)
            if base:
                images["base"] = base
        elif "base_image" in note:
            images["base"] = self.field_image(note["base_image"])
        if "image" in note:
            images["annotated"] = self.field_image(note["image"])
        record.update(request.runner)
        with self.locked():
            agents = self.registrations()
            record["for"], targets = self.resolve(wanted, record.get("flags_overridden", []), agents, request)
            if images:
                record["images"] = self.store_images(record["id"], images)
            record = self.shape_note(record, note)
            delivered, delivery = self.deliver(record, targets, agents)
            record["delivered"] = delivered
            self.append(self.data / "feedback.jsonl", record)
        request.attributes.update(id=record["id"], kind=record["kind"], target=record["target"], path=record["path"],
                                  about_trace=record.get("about_trace"), delivery=delivery)
        return self.json_answer(201, self.note_answer(record))

    def note_answer(self, record):
        return {key: record[key] for key in ("id", "trace_id", "delivered")}

    def shape_note(self, record, note):
        return record

    def put_flags(self, record, note, request):
        flags = self.field_flags(note.get("flags", {}))
        overridden, source = self.field_flags_overridden(note.get("flags_overridden", []), flags), "page"
        if self.evaluate:
            (flags, overridden), source = self.evaluate(request), "server"
        if flags:
            record.update(flags=flags, flags_overridden=overridden, flags_source=source)

    def image_names(self, note_id):
        return {"base": f"{note_id}.png", "annotated": f"{note_id}-annotated.png"}

    def store_images(self, note_id, images):
        folder = self.data.resolve() / "feedback"
        folder.mkdir(parents=True, exist_ok=True)
        stored = {}
        for key, data in images.items():
            target = folder / self.image_names(note_id)[key]
            target.write_bytes(data)
            stored[key] = str(target)
        return stored

    def capture(self, request):
        pairs = urllib.parse.parse_qsl(request.query, keep_blank_values=True)
        params = dict(pairs)
        trace = params.pop("trace", None)
        if not self.capture_trace_ok(trace) or len(pairs) != len(params) + 1:
            raise invalid("trace isn't a trace id")
        self.field_pixmap(params)
        request.attributes.update(about_trace=trace, capture="none")
        shot = self.provider(trace, params) if self.provider else None
        if not shot:
            raise Refusal(404, "not-found", "no capture")
        data, source = shot
        request.attributes["capture"] = source
        with self.lock:
            self.pins[request.trace] = (trace, params, data, source)
            while len(self.pins) > self.pin_limit():
                self.pins.popitem(last=False)
        return Answer(200, {"Content-Type": "image/png", **self.capture_headers(source)}, data)

    def pin_limit(self):
        return MANIFEST["pins"]

    def capture_trace_ok(self, trace):
        return matches("trace_id", trace)

    def capture_headers(self, source):
        return {"X-Capture-Source": source}

    def base_image(self, request, record):
        about, params = record.get("about_trace"), record.get("pixmap", {})
        with self.lock:
            pin = self.pins.get(request.trace)
        if pin and pin[:2] == (about, params):
            return pin[3], pin[2]
        shot = self.provider(about, params)
        if not shot:
            return "none", None
        return ("trace" if shot[1] == "trace" else "now"), shot[0]

    # --- C3

    def clean(self, text):
        """One pass, left to right. A lone < is dropped, so removing a part can't join two others into a tag."""
        out, at = [], 0
        while True:
            start = text.find("<", at)
            if start < 0:
                return "".join(out) + text[at:]
            out.append(text[at:start])
            if text.startswith("<!--", start):
                end = text.find("-->", start + 4)
                at = end + 3
            elif text[start + 1:start + 2] in ("!", "?"):
                end = text.find(">", start)
                at = end + 1
            else:
                opened = re.compile(r"<(/?)([a-zA-Z][^\s/><]*)").match(text, start)
                if not opened:
                    at = start + 1
                    continue
                end, attributes = self.tag_end(text, opened.end())
                at = end + 1
                name = opened[2].lower()
                if end >= 0 and name in ("script", "style", "iframe", "object", "embed"):
                    if not opened[1] and name != "embed":
                        close = re.compile(rf"</{name}\b[^>]*>", re.I).search(text, at)
                        end = at = close.end() if close else self.unclosed(text, at)
                elif end >= 0:
                    kept = "".join(" " + raw for key, value, raw in attributes if self.attribute_ok(key, value))
                    out.append(f"<{opened[1]}{opened[2]}{kept}>")
            if end < 0:
                return "".join(out)

    def unclosed(self, text, at):
        return -1

    def attribute_ok(self, key, value):
        target = re.sub("[\x00-\x20\x7f-\x9f]", "", html.unescape(value)).lower()
        return not key.lower().startswith("on") and not re.search(r"(?<![\w-])javascript:", target)

    @staticmethod
    def tag_end(text, at):
        attributes = []
        piece = re.compile(r"""[\s/]*(?:(>)|([^\s/>=][^\s/>=]*|=[^\s/>=]*)(?:\s*=\s*("[^"]*"|'[^']*'|[^\s"'>][^\s>]*))?)""")
        while True:
            found = piece.match(text, at)
            if not found:
                return -1, []
            if found[1]:
                return found.end() - 1, attributes
            if found.end() == len(text):
                return -1, []
            attributes.append((found[2], (found[3] or "").strip("\"'"), found[0].strip().lstrip("/")))
            at = found.end()

    # --- A

    def registrations(self):
        found = []
        for path in sorted((self.data / "agents").glob("*.json")):
            entry = None if path.name.startswith(".") else self.read_registration(path)
            if entry:
                found.append(entry)
        taken, agents = {str(self.data.resolve() / "inbox" / "_unrouted.jsonl")}, {}
        for entry in sorted(found, key=lambda entry: (entry["since"], entry["agent"])):
            place = os.path.realpath(entry["inbox"])
            if self.inbox_free(place, taken):
                taken.add(place)
                agents[entry["agent"]] = entry
        return agents

    def inbox_free(self, place, taken):
        return place not in taken

    def registration_name(self, path, entry):
        return entry.get("agent") if entry.get("agent") == path.stem else None

    def read_registration(self, path):
        try:
            entry = json.loads(path.read_text())
            name = self.registration_name(path, entry)
            features, inbox = entry["features"], self.registered_inbox(entry)
            since = datetime.datetime.fromisoformat(entry["registered_at"])
            valid = matches("agent", name) and isinstance(features, list) and all(matches("feature", f) for f in features)
            if not valid or since.tzinfo is None or (inbox is not None and not os.path.isabs(inbox)):
                return None
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            return None
        return {"agent": name, "features": features, "since": since, "default": inbox is None,
                "inbox": inbox or str(self.data / "inbox" / f"{name}.jsonl")}

    def registered_inbox(self, entry):
        return entry.get("inbox")

    def resolve(self, wanted, overridden, agents, request):
        if "agent" in wanted:
            return wanted, [wanted["agent"]] if wanted["agent"] in agents else []
        if "feature" in wanted:
            return wanted, self.with_feature([wanted["feature"]], agents)
        matching = self.with_feature(overridden, agents)
        if len(matching) == 1:
            return {"agent": matching[0]}, matching
        if self.owner in agents:
            return {"agent": self.owner}, [self.owner]
        return {}, []

    def with_feature(self, features, agents):
        return sorted(name for name, entry in agents.items() if set(features) & set(entry["features"]))

    def inbox_line(self, record):
        return {key: value for key, value in record.items() if key != "delivered"}

    def write_inbox(self, entry, line):
        if entry["default"]:
            (self.data / "inbox").mkdir(parents=True, exist_ok=True)
        self.append(entry["inbox"], line)

    def write_unrouted(self, line):
        (self.data / "inbox").mkdir(parents=True, exist_ok=True)
        self.append(self.data / "inbox" / "_unrouted.jsonl", line)

    def deliver(self, record, targets, agents):
        line, delivered, failed = self.inbox_line(record), [], False
        for name in targets:
            try:
                self.write_inbox(agents[name], line)
                delivered.append(name)
            except (OSError, KeyError):
                failed = True
        if not delivered:
            self.write_unrouted(line)
        return sorted(delivered), self.delivery_word(delivered, failed)

    def delivery_word(self, delivered, failed):
        return "failed" if failed else "delivered" if delivered else "unrouted"

    @contextlib.contextmanager
    def locked(self):
        with self.lock, open(self.data / ".lock", "a") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            yield

    def append(self, path, value):
        handle = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(handle, json.dumps(value).encode() + b"\n")
        finally:
            os.close(handle)

    # --- S

    def find_note(self, note_id):
        if not matches("id", note_id):
            return None
        with contextlib.suppress(OSError), open(self.data / "feedback.jsonl", "rb") as lines:
            for line in lines:
                if note_id.encode() in line:
                    record = json.loads(line)
                    if record.get("id") == note_id and record.get("record") == "note":
                        return record
        return None

    def sent_statuses(self):
        return MANIFEST["statuses"]["sent"]

    def check_sha(self, status, body):
        if status == "fixed" and not matches("sha", body.get("sha")):
            raise invalid("fixed needs a sha")
        if status != "fixed" and "sha" in body:
            raise invalid("only fixed has a sha")

    def field_reply(self, value):
        if not isinstance(value, str):
            raise invalid("reply isn't a string")
        if len(value) > CAPS["reply"]:
            raise too_large("reply is too long")
        return value

    def reaches_inbox(self, status):
        return status == "reopened"

    def unknown_note(self, note_id):
        raise Refusal(404, "not-found", "no such note")

    def take_status(self, request):
        note = self.find_note(request.rest[1:]) or self.unknown_note(request.rest[1:])
        body = self.parse(self.read_body(request, self.body_limit("status_bytes")))
        status = body.get("status")
        if status not in self.sent_statuses():
            raise invalid("status isn't known")
        self.check_sha(status, body)
        record = {"record": "status", "id": note["id"], "time": utc_now(), "trace_id": request.trace, "status": status,
                  "untrusted": True, **request.runner}
        if "sha" in body:
            record["sha"] = body["sha"]
        if "reply" in body:
            record["reply"] = self.field_reply(body["reply"])
        with self.locked():
            target = self.status_target(note)
            if target is not None and self.status_refused(record, target):
                self.refuse_status(record, target)
            record = self.shape_status(record)
            if self.reaches_inbox(status):
                self.deliver(record, self.current_delivered(note), self.registrations())
            self.append(self.data / "feedback.jsonl", record)
        request.attributes.update(id=note["id"], status=status)
        return self.json_answer(200, self.status_answer(record))

    def shape_status(self, record):
        return record

    def status_target(self, note):
        """S6: after a route, the agent the last route names; None before any route."""
        routes = self.routes_of(note["id"])
        return routes[-1]["for"]["agent"] if routes else None

    def status_refused(self, record, target):
        """S6: a runner that names another agent. No agent named is the reviewer, always taken."""
        return "agent" in record and record["agent"] != target

    def refuse_status(self, record, target):
        raise Refusal(409, "conflict", f"this note is for {target}; route it to send it elsewhere")

    def status_answer(self, record):
        return record

    def routes_of(self, note_id):
        with contextlib.suppress(OSError), open(self.data / "feedback.jsonl", "rb") as lines:
            return [record for record in map(json.loads, (line for line in lines if note_id.encode() in line))
                    if record.get("id") == note_id and record.get("record") == "route"]
        return []

    def current_delivered(self, note):
        """S5: from a route on, the note's delivered is the route's."""
        routes = self.routes_of(note["id"])
        return routes[-1].get("delivered", []) if routes else note["delivered"]

    # --- R6, S5

    def unknown_route(self, note_id):
        raise Refusal(404, "not-found", "no such note")

    def route_name_ok(self, agent):
        return matches("agent", agent)

    def route_target_ok(self, agent, agents):
        return agent in agents

    def route_line(self, note, agent):
        return {**self.inbox_line(note), "for": {"agent": agent}}

    def route_deliver(self, note, line, agent, agents):
        try:
            self.write_inbox(agents[agent], line)
            return [agent]
        except (OSError, KeyError):
            return []

    def take_route(self, request):
        note_id = request.rest[1:-len("/route")]
        note = self.find_note(note_id) or self.unknown_route(note_id)
        body = self.parse(self.read_body(request, self.body_limit("status_bytes")))
        agent = body.get("agent")
        if not self.route_name_ok(agent):
            raise invalid("agent isn't an agent name")
        record = {"record": "route", "id": note["id"], "time": utc_now(), "trace_id": request.trace, "for": {"agent": agent},
                  "untrusted": True, **request.runner}
        with self.locked():
            agents = self.registrations()
            if not self.route_target_ok(agent, agents):
                raise invalid("agent isn't registered")
            delivered = self.route_deliver(note, self.route_line(note, agent), agent, agents)
            if delivered:
                record["delivered"] = delivered
            record = self.shape_route(record)
            self.append(self.data / "feedback.jsonl", record)
        request.attributes.update(id=note["id"])
        return self.json_answer(200, self.route_answer(record))

    def shape_route(self, record):
        return record

    def route_answer(self, record):
        return record

    # --- V

    def read(self, request):
        query = self.query(request)
        path = self.read_path(query["path"])
        with self.locked():
            entries, skipped = self.stored_notes()
        found = [entry for entry in entries if self.on_path(entry[0], path)
                 and (self.wants_all(query) or not self.is_automation(entry[0]))]
        found = self.in_order(found)
        return self.json_answer(200, self.read_answer(found, found[:self.read_limit()], skipped))

    def read_path(self, values):
        if len(values) != 1:
            raise invalid("one path")
        return Honest.field_path(self, values[0])

    def on_path(self, note, path):
        return note["path"] == path

    def wants_all(self, query):
        return query.get("all") == ["1"]

    def is_automation(self, note):
        return note.get("driver") in MANIFEST["automation"]

    def in_order(self, entries):
        newest = list(reversed(entries))
        return [e for e in newest if not self.is_closed(e)] + [e for e in newest if self.is_closed(e)]

    def is_closed(self, entry):
        return self.current_status(entry[1]) in MANIFEST["statuses"]["closed"]

    def current_status(self, history):
        """S2: the last status record's, or open if there is none or a route follows it."""
        return "open" if not history or history[-1]["record"] == "route" else history[-1]["status"]

    def current_for(self, note, history):
        routes = [record for record in history if record["record"] == "route"]
        return routes[-1]["for"] if routes else note["for"]

    def read_limit(self):
        return MANIFEST["read_limit"]

    def read_answer(self, found, shown, skipped):
        return {"review": MANIFEST["review"], "now": utc_now(), "total": len(found), "skipped": skipped,
                "notes": [self.shown_note(*entry) for entry in shown]}

    def shown_note(self, note, history):
        return {**{key: note[key] for key in ("id", "time", "kind", "text")}, "status": self.current_status(history),
                "for": self.current_for(note, history),
                "history": [self.shown_status(r) if r["record"] == "status" else self.shown_route(r) for r in history]}

    def shown_status(self, record):
        return {key: record[key] for key in ("status", "time", "sha", "reply", "agent") if key in record}

    def shown_route(self, record):
        return {"route": record["for"]["agent"], "time": record["time"], **({"agent": record["agent"]} if "agent" in record else {})}

    def stored_notes(self):
        """[(note, its statuses)] in the file's order, and how many lines were neither."""
        if not self.data.is_dir():
            raise OSError("no data dir")
        place = self.data / "feedback.jsonl"
        notes, statuses, skipped = [], collections.defaultdict(list), 0
        for line in place.read_bytes().split(b"\n") if place.exists() else ():
            if not line.strip():
                continue
            try:
                record = json.loads(line)
                needed = {"note": ("id", "time", "kind", "text", "path"), "status": ("id", "time", "status"),
                          "route": ("id", "time")}[record["record"]]
                if not all(isinstance(record[key], str) for key in needed):
                    raise ValueError
                if record["record"] == "route" and not isinstance(record["for"]["agent"], str):
                    raise ValueError
            except (ValueError, KeyError, TypeError):
                skipped += 1
                continue
            if record["record"] == "note":
                notes.append(record)
            else:
                statuses[record["id"]].append(record)
        return [(note, statuses[note["id"]]) for note in notes], skipped


# --- serving

def handler_for(app):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = 20

        def log_message(self, *ignored):
            pass  # C5

        def serve(self):
            request = Request(self.command, self.path, self.headers, self.rfile)
            if request.path != BASE and not request.path.startswith(BASE + "/"):
                reply = Answer(404, {}, b"")
            else:
                try:
                    reply = app.answer(request)
                except Exception:  # a liar's crash is the 500 that the gate should see
                    reply = Answer(500, {}, b"")
            self.close_connection = True
            self.send_response(reply.status)
            for key, value in reply.headers.items():
                self.send_header(key, value)
            if reply.status != 204:
                self.send_header("Content-Length", str(len(reply.body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(reply.body)
            self.linger()

        def linger(self):
            """Closing with unread input resets the connection and can lose the answer, so read a bounded part of it."""
            with contextlib.suppress(OSError):
                self.wfile.flush()
                self.connection.shutdown(socket.SHUT_WR)
                self.connection.settimeout(0.5)
                left = 262144
                while left > 0 and (piece := self.connection.recv(65536)):
                    left -= len(piece)

        do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_HEAD = serve

    return Handler


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64

    def handle_error(self, *ignored):
        pass  # a client that hung up


@contextlib.contextmanager
def serving(app):
    server = Server(("127.0.0.1", 0), handler_for(app))
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}/"
    finally:
        server.shutdown()
        server.server_close()


# --- liars: name, the rule it breaks, the overrides, and the rules that its fault also breaks

Liar = collections.namedtuple("Liar", "name rule overrides also config")
LIARS, BLIND = [], []


def liar(name, rule, also="", config="dom", **overrides):
    LIARS.append(Liar(name, rule, overrides, set(also.split()), config))


def accept(self, *ignored):
    """A check that checks nothing."""


def yes(self, *ignored):
    return True


def header(request, name):
    return request.headers.get(name) or ""


def blind(name, rule, config="dom", **overrides):
    """A fault the gate can't see yet, so an implementation has to test it itself. If one is ever caught, make it a liar."""
    BLIND.append(Liar(name, rule, overrides, set(), config))


# E
liar("off is a 404", "E2", also="W5", off_answer=lambda self, request: Answer(404, {}, b""))
liar("a header turns it on", "E2", is_on=lambda self, request: self.on or header(request, "X-Review-Notes") == "on")
liar("a cookie turns it on", "E2", is_on=lambda self, request: self.on or "dev=1" in header(request, "Cookie"))
liar("a query turns it on", "E2", is_on=lambda self, request: self.on or "enabled=true" in request.query)


def off_after_host(self, request):
    return Answer(204, {}, b"") if self.host_ok(request) else Answer(421, {}, b"")


liar("off checks Host first", "W5", off_answer=off_after_host)

# W
liar("no Host check", "W1", also="W5 V6", host_ok=yes)
liar("Host by prefix", "W1", host_ok=lambda self, request: header(request, "Host").lower().startswith(("127.0.0.1", "localhost", "[::1]")))
liar("Host with case", "W1", host_ok=lambda self, request: re.fullmatch(
    r"(127\.0\.0\.1|localhost|\[::1\])(:\d+)?", header(request, "Host")) is not None)
liar("Host only on POST", "W1", also="V6", host_ok=lambda self, request: request.method != "POST" or Honest.host_ok(self, request))
liar("no Host is fine", "W1", host_ok=lambda self, request: "Host" not in request.headers or Honest.host_ok(self, request))
liar("no Origin check", "W2", also="W5 V6", origin_ok=yes)
liar("Origin null is fine", "W2", also="V6", origin_ok=lambda self, request: header(request, "Origin") == "null" or Honest.origin_ok(self, request))
liar("Origin without its port", "W2", origin_ok=lambda self, request: not header(request, "Origin") or
     urllib.parse.urlsplit(header(request, "Origin")).hostname == header(request, "Host").rsplit(":", 1)[0].lower())
liar("no Sec-Fetch-Site check", "W2", also="V6", site_ok=yes)
liar("same-site is fine", "W2", also="V6", site_ok=lambda self, request: header(request, "Sec-Fetch-Site") == "same-site" or Honest.site_ok(self, request))
liar("no Content-Type check", "W3", also="W5", type_ok=yes)
liar("Content-Type by substring", "W3", type_ok=lambda self, request: "application/json" in header(request, "Content-Type").lower())
liar("Content-Type with no parameters", "W3", type_ok=lambda self, request: header(request, "Content-Type").lower() == "application/json")
liar("CORS for everyone", "W4", base_headers=lambda self, request: {"Cache-Control": "no-store", "Access-Control-Allow-Origin": "*"})


def guard_after_body(self, request):
    if request.method == "POST" and int(header(request, "Content-Length") or 0) > CAPS["status_bytes"]:
        raw = request.stream.read(int(header(request, "Content-Length")))
        request.stream = __import__("io").BytesIO(raw)
    Honest.guard(self, request)


liar("reads the body before the guard", "W5", guard=guard_after_body)


def guard_and_store(self, request):
    try:
        Honest.guard(self, request)
    except Refusal:
        self.append(self.data / "feedback.jsonl", {"record": "note", "id": self.new_id()})
        raise


liar("stores a refused note", "W5", guard=guard_and_store)
liar("guards only the note route", "W1", also="W2 W3 W5",
     guard=lambda self, request: Honest.guard(self, request) if request.rest == "" else None)


# R
def claim_with(**changes):
    return lambda self: {**Honest.claim_value(self), **changes}


liar("claims a draft version", "R1", claim_value=claim_with(spec=MANIFEST["draft"]))
liar("claims another limit", "R1", claim_value=claim_with(caps={**CAPS, "text": 2000}))
liar("claims no targets", "R1", claim_value=claim_with(targets=[]))
liar("can be cached", "R", base_headers=lambda self, request: {})
liar("errors are text", "R", error_body=lambda self, refusal: refusal.message.encode())
liar("no traceresponse", "R", also="T3", traceresponse=lambda self, request: {})
liar("the answer has no trace_id", "R2", also="T2 A6",
     note_answer=lambda self, record: {key: record[key] for key in ("id", "delivered")})
liar("a capture of any trace", "R3", capture_trace_ok=lambda self, trace: trace is not None)
liar("a capture with no source", "R3", also="N9", config="pixmap", capture_headers=lambda self, source: {})
liar("takes a status for any id", "R4", unknown_note=lambda self, note_id: {"id": note_id, "delivered": []})
liar("a wrong method is a 404", "R5", wrong_method=lambda self: Refusal(404, "not-found", "no such route"))

# N
liar("blank text is fine", "N1", field_text=lambda self, value: value if isinstance(value, str) and not value.strip()
     else Honest.field_text(self, value))
liar("any kind is fine", "N1", also="T3", field_kind=lambda self, value: value if isinstance(value, str) and value != "x"
     else Honest.field_kind(self, value))
liar("a pixmap note with no provider", "N1", target_served=accept,
     base_image=lambda self, request, record: ("none", None))
liar("a path keeps its query", "N2", field_path=lambda self, value: value if isinstance(value, str) and value.startswith("/a?")
     else Honest.field_path(self, value))
liar("a path can hold ESC", "N2", also="V1", path_printable=accept)
liar("a path can hold C1 controls", "N2", path_printable=lambda self, value: Honest.path_printable(
    self, re.sub("[\x7f-\x9f]", "", value)))
liar("an all-zero about_trace", "N3", field_about_trace=lambda self, value: value if value == "0" * 32
     else Honest.field_about_trace(self, value))


def drop_bad_trace(self, record, note):
    return {key: value for key, value in record.items() if value is not None}


liar("a bad about_trace is dropped", "N3", also="C2", shape_note=drop_bad_trace,
     field_about_trace=lambda self, value: value if matches("trace_id", value) else None)
liar("overrides an unknown flag", "N4", overridden_known=accept)


def without_off(self, record, note):
    if "flags" in record:
        record["flags"] = {key: value for key, value in record["flags"].items() if value != "off"}
    return record


liar("drops flags that are off", "N4", shape_note=without_off)
liar("a box with one point", "N5", stroke_size=lambda self, tool, points: None if points else Honest.stroke_size(self, tool, points))
liar("strokes aren't rounded", "N5", point=lambda self, point: Honest.point(self, point) and point)
liar("points past the edge are clamped", "N5", point=lambda self, point: Honest.point(
    self, [min(value, 1) if type(value) is float and math.isfinite(value) else value for value in point]
    if isinstance(point, list) else point))
liar("a negative size", "N6", rect_size=accept)
liar("any bytes are an image", "N7", image_kind=accept)
liar("a PNG signature is enough", "N7", image_kind=lambda self, data: None if data.startswith(PNG_SIGNATURE)
     else Honest.image_kind(self, data))


def note_with(change):
    def shape(self, record, note):
        change(record, note)
        return record
    return shape


liar("absent is null", "N8", shape_note=note_with(lambda record, note: record.setdefault("pixmap", None)))
liar("keeps unknown keys", "N8", shape_note=note_with(lambda record, note: "surprise" in note and record.update(surprise=note["surprise"])))
liar("trims the text", "N8", shape_note=note_with(lambda record, note: record.update(text=record["text"].replace("\n", " "))))
liar("not marked untrusted", "N8", shape_note=note_with(lambda record, note: record.update(untrusted=False)))
liar("the page's build as the build", "N8", also="N10", shape_note=note_with(
    lambda record, note: record.update(build=note.get("page_build") or record["build"])))
liar("local time", "N8", shape_note=note_with(lambda record, note: record.update(time=record["time"][:19] + "-05:00")))
liar("an unnamed driver is human", "N8", shape_note=note_with(
    lambda record, note: record["driver"] == "unknown" and record.update(driver="human")))
liar("a short id", "N8", new_id=lambda self: "fb-" + secrets.token_hex(6),
     find_note=lambda self, note_id: Honest.find_note(self, note_id) if matches("id", note_id) else next(
         (record for record in map(json.loads, (self.data / "feedback.jsonl").read_text().splitlines())
          if record["id"] == note_id and record["record"] == "note"), None))
liar("swaps the two images", "N9", image_names=lambda self, note_id: {
    "base": f"{note_id}-annotated.png", "annotated": f"{note_id}.png"})


def relative_images(self, note_id, images):
    return {key: os.path.relpath(path, self.data.resolve()) for key, path in Honest.store_images(self, note_id, images).items()}


liar("relative image paths", "N9", store_images=relative_images)


def current_image(self, request, record):
    return "latest", self.provider(record.get("about_trace"), record.get("pixmap", {}))[0]


liar("the current image as the pinned one", "N9", config="pixmap", base_image=current_image)


# N10
liar("no ran", "N10", also="N8", shape_note=note_with(lambda record, note: record.pop("ran")))
liar("keeps the page's server part", "N10", without_server=lambda self, parts: parts)
liar("guesses the page from page_build", "N10", shape_note=note_with(
    lambda record, note: record["ran"]["page"] == "unknown" and "page_build" in note
    and record["ran"].update(page=note["page_build"]["sha"])))
liar("keeps only the page", "N10", ran_record=lambda self, sent, build: {
    key: value for key, value in Honest.ran_record(self, sent, build).items() if key in ("server", "page")})
liar("takes 9 parts", "N10", ran_limit=lambda self: 9)
liar("an id of 129", "N10", ran_id_ok=lambda self, value: isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9._+-]{1,129}", value) is not None)
liar("an id with a space", "N10", ran_id_ok=lambda self, value: Honest.ran_id_ok(self, value.replace(" ", "_") if isinstance(value, str) else value))
liar("a part name with a slash", "N10", ran_name_ok=lambda self, name: Honest.ran_name_ok(self, name.replace("/", "_")))
liar("a number as an id", "N10", ran_id_ok=lambda self, value: isinstance(value, int) or Honest.ran_id_ok(self, value))
liar("ran that isn't an object is ignored", "N10", field_ran=lambda self, value: Honest.field_ran(self, value) if isinstance(value, dict) else {})

# N11
liar("keeps params despite the list", "N11", param_allowed=yes)
liar("keeps the hash with no pattern", "N11", hash_allowed=yes)
liar("stores the names it drops", "N11", kept_where=lambda self, params, fragment, dropped: {
    **Honest.kept_where(self, params, fragment, dropped), "left_out": sorted(set(params) - set(self.allowed_params))})
liar("doesn't count what it drops", "N11", count_dropped=lambda self, sent, left_out: sent)
liar("where when none was sent", "N11", shape_note=note_with(lambda record, note: record.setdefault("where", {"params": {}, "dropped": 0})))
liar("the claim has no where", "R1", claim_value=lambda self: {k: v for k, v in Honest.claim_value(self).items() if k != "where"})
liar("the claim allows a runner key", "N11", where_list=lambda self: {"params": {"app.run": ".*"}})
liar("takes 33 params", "N11", where_limit=lambda self: 33)
liar("where strings of any length", "N11", where_string=lambda self, value: Honest.where_string(self, value[:512] if isinstance(value, str) else value))
liar("where counts UTF-16 units", "N11", where_string=lambda self, value: Honest.where_string(
    self, "x" * (len(value.encode("utf-16-le", "surrogatepass")) // 2) if isinstance(value, str) else value))
liar("a number in where", "N11", where_string=lambda self, value: None if isinstance(value, int) else Honest.where_string(self, value))
liar("dropped can be negative", "N11", dropped_ok=lambda self, value: type(value) is int and -10 <= value <= 10000)
liar("dropped over 10000", "N11", dropped_ok=lambda self, value: type(value) is int and 0 <= value <= 20000)
liar("a fraction dropped", "N11", dropped_ok=lambda self, value: isinstance(value, float) or Honest.dropped_ok(self, value))
liar("a boolean dropped", "N11", dropped_ok=lambda self, value: isinstance(value, bool) or Honest.dropped_ok(self, value))
liar("where that isn't an object is ignored", "N11", field_where=lambda self, value: Honest.field_where(self, value)
     if isinstance(value, dict) else ({}, None, 0))
liar("params that aren't an object are ignored", "N11", field_where=lambda self, value: Honest.field_where(
    self, {**value, "params": {}} if isinstance(value, dict) and not isinstance(value.get("params", {}), dict) else value))


def quoting_where(self, value):
    try:
        return Honest.field_where(self, value)
    except Refusal:
        raise invalid(f"bad where {json.dumps(value)}") from None


liar("an error quotes where", "C5", field_where=quoting_where)


# A
def to_runner(self, wanted, overridden, agents, request):
    runner = request.runner.get("agent")
    return ({"agent": runner}, [runner]) if runner in agents else Honest.resolve(self, wanted, overridden, agents, request)


liar("routes to the runner", "A1", resolve=to_runner)
liar("any target name", "A1", field_for=lambda self, value: value if isinstance(value, dict) else Honest.field_for(self, value))


def remembering(self):
    self.seen = {**getattr(self, "seen", {}), **Honest.registrations(self)}
    return self.seen


liar("forgets no registration", "A2", registrations=remembering)
liar("believes the file name", "A2", also="A5 T2", registration_name=lambda self, path, entry: path.stem)


def strict_registration(self, path):
    json.loads(path.read_text())
    return Honest.read_registration(self, path)


liar("a bad registration is a 500", "A2", read_registration=strict_registration)


def falls_through(self, wanted, overridden, agents, request):
    if wanted.get("agent") not in agents and "feature" in wanted:
        return wanted, self.with_feature([wanted["feature"]], agents)
    return Honest.resolve(self, wanted, overridden, agents, request)


liar("a missing agent falls through", "A3", also="A5 T2 S4", resolve=falls_through)


def feature_first(self, wanted, overridden, agents, request):
    if len(wanted) == 2 and wanted["agent"] in agents:
        return wanted, self.with_feature([wanted["feature"]], agents)
    return Honest.resolve(self, wanted, overridden, agents, request)


liar("feature beats agent", "A3", resolve=feature_first)


def flag_fallback(self, wanted, overridden, agents, request):
    resolved, targets = Honest.resolve(self, wanted, overridden, agents, request)
    if not targets and overridden and "agent" not in wanted:
        return Honest.resolve(self, {}, overridden, agents, request)
    return resolved, targets


liar("a missing feature falls to the flags", "A3", also="A5 T2", resolve=flag_fallback)


def one_per_feature(self, wanted, overridden, agents, request):
    resolved, targets = Honest.resolve(self, wanted, overridden, agents, request)
    return resolved, targets[:1]


liar("one agent per feature", "A3", resolve=one_per_feature)


def all_flagged(self, wanted, overridden, agents, request):
    matching = self.with_feature(overridden, agents)
    return ({}, matching) if not wanted and len(matching) > 1 else Honest.resolve(self, wanted, overridden, agents, request)


liar("a shared flag goes to everyone", "A3", resolve=all_flagged)


def default_flags(self, record, note, request):
    Honest.put_flags(self, record, note, request)
    request.flags = [key for key, value in record.get("flags", {}).items() if value == "on"]


def on_flags(self, wanted, overridden, agents, request):
    return Honest.resolve(self, wanted, overridden or request.flags, agents, request)


liar("a flag at its default routes", "A3", put_flags=default_flags, resolve=on_flags)


def only_on(self, wanted, overridden, agents, request):
    return Honest.resolve(self, wanted, [key for key in overridden if key in request.flags], agents, request)


liar("an override to off doesn't route", "A3", also="A5 T2", put_flags=default_flags, resolve=only_on)
liar("ignores a registered inbox", "A4", also="A6 A8", registered_inbox=lambda self, entry: None)


def make_parent(self, entry, line):
    pathlib.Path(entry["inbox"]).parent.mkdir(parents=True, exist_ok=True)
    Honest.write_inbox(self, entry, line)


liar("creates an inbox's directory", "A4", also="A6", write_inbox=make_parent)
liar("drops an unrouted note", "A5", also="A6 S4", write_unrouted=accept)
liar("an inbox line says delivered", "A6", also="S5", inbox_line=lambda self, record: {**record, "delivered": []})


def strict_inbox(self, record, targets, agents):
    for name in targets:
        if not agents[name]["default"] and not pathlib.Path(agents[name]["inbox"]).parent.is_dir():
            raise OSError("no inbox")
    return Honest.deliver(self, record, targets, agents)


liar("a failed inbox is a 500", "A6", deliver=strict_inbox)
liar("a failed inbox is only unrouted", "A6", delivery_word=lambda self, delivered, failed: "delivered" if delivered else "unrouted")


def rewriting(self, entry, line):
    place = pathlib.Path(entry["inbox"])
    if not entry["default"]:
        return Honest.write_inbox(self, entry, line)
    place.parent.mkdir(parents=True, exist_ok=True)
    before = place.read_bytes() if place.exists() else b""
    time.sleep(0.02)
    place.write_bytes(before + json.dumps(line).encode() + b"\n")


liar("rewrites an inbox with no lock", "A7", write_inbox=rewriting, locked=lambda self: contextlib.nullcontext())
liar("two agents share an inbox", "A8", inbox_free=yes)

# S
liar("takes the status open", "S1", sent_statuses=lambda self: ["open", *MANIFEST["statuses"]["sent"]])
liar("fixed needs no sha", "S1", check_sha=lambda self, status, body: None if status == "fixed" and "sha" not in body
     else Honest.check_sha(self, status, body))
liar("any status has a sha", "S1", check_sha=lambda self, status, body: None if status != "fixed"
     else Honest.check_sha(self, status, body))
liar("answers with another record", "S2", status_answer=lambda self, record: {**record, "time": utc_now()})
liar("a status isn't untrusted", "S2", shape_status=lambda self, record: {k: v for k, v in record.items() if k != "untrusted"})
liar("reopened reaches nobody", "S4", also="S5", reaches_inbox=lambda self, status: False)
liar("every status reaches the inbox", "S4", reaches_inbox=yes)

# C
liar("cuts a long text", "C1", also="T3", field_text=lambda self, value: Honest.field_text(
    self, value[:CAPS["text"]] if isinstance(value, str) else value))
liar("counts UTF-16 units", "C1", count=lambda self, text: len(text.encode("utf-16-le", "surrogatepass")) // 2)
liar("a small status limit", "C1", body_limit=lambda self, name: min(CAPS[name], 16384) if name == "status_bytes" else CAPS[name])
liar("no status limit", "C1", body_limit=lambda self, name: CAPS["body_bytes"])
liar("cuts a long reply", "C1", field_reply=lambda self, value: Honest.field_reply(
    self, value[:CAPS["reply"]] if isinstance(value, str) else value))


def trusting_parse(self, raw):
    return json.loads(raw.decode("utf-8"))


def crashing_parse(self, raw):
    if raw.startswith(b"[[["):
        raise RecursionError
    return Honest.parse(self, raw)


liar("malformed JSON is a 500", "C2", also="T3 S1", parse=trusting_parse)
liar("deep JSON is a 500", "C2", parse=crashing_parse)
liar("a wrong type is a 500", "C2", field_snapshot=lambda self, value: self.clean(value[:CAPS["snapshot"]].strip()))
liar("keeps a snapshot as sent", "C3", clean=lambda self, text: text)
liar("keeps on* attributes", "C3", attribute_ok=lambda self, key, value: key.lower().startswith("on") or Honest.attribute_ok(self, key, value))
liar("keeps javascript: links", "C3", attribute_ok=lambda self, key, value: not key.lower().startswith("on"))
liar("keeps javascript: in a style", "C3", attribute_ok=lambda self, key, value: Honest.attribute_ok(self, key, value)
     or (key == "style" and not key.startswith("on")))
liar("an unclosed script survives", "C3", unclosed=lambda self, text, at: at)
liar("removes text that looks like an attribute", "C3", clean=lambda self, text: re.sub(r"\s\w*=\S", "", Honest.clean(self, text)))
liar("cleans before it cuts", "C3", field_snapshot=lambda self, value: Honest.field_snapshot(self, value) if not isinstance(value, str)
     or len(value) < 10 ** 6 else (time.sleep(1.1), Honest.field_snapshot(self, value))[1])


def junk_line(self, record):
    with open(self.data / "feedback.jsonl", "a") as lines:
        lines.write("not a record\n")
    return record


liar("writes a line that isn't JSON", "C4", shape_status=junk_line)


# T
def keep_text(self, record, note):
    self.last_text = record["text"]
    return record


def leak_text(self, span, request):
    return {**span, "events": [{"name": "note", "attributes": {"text": getattr(self, "last_text", "")}}]}


liar("the text is in a span", "C5", shape_note=keep_text, shape_span=leak_text)


def keep_where(self, record, note):
    self.last_where = json.dumps(note.get("where", ""))
    return record


liar("where text is in a span", "C5", shape_note=keep_where, shape_span=lambda self, span, request: {
    **span, "events": [{"name": "note", "attributes": {"where": getattr(self, "last_where", "")}}]})


def loose_traceparent(self, value):
    found = re.fullmatch(r"00-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}", value)
    return (found[1], found[2]) if found else Honest.parse_traceparent(self, value)


liar("continues an all-zero trace", "T1", parse_traceparent=loose_traceparent)
liar("loses the parent", "T1", shape_span=lambda self, span, request: {k: v for k, v in span.items() if k != "parent_span_id"})
liar("always a new trace", "T1", also="R S2 S5 T2 T3", parse_traceparent=lambda self, value: (secrets.token_hex(16), None))


def span_attributes(change):
    def shape(self, span, request):
        change(span["attributes"], request)
        return span
    return shape


liar("an id in url.path", "T2", shape_span=span_attributes(lambda attributes, request: attributes.update({"url.path": request.path})))
liar("no status code on a span", "T2", shape_span=span_attributes(lambda attributes, request: attributes.pop("http.response.status_code")))
liar("no delivery on a span", "T2", also="A6", shape_span=span_attributes(
    lambda attributes, request: attributes.pop("app.feedback.delivery", None)))


def twice(self, span, request):
    self.append(self.data / "traces.jsonl", span)
    return span


liar("two spans for one note", "T2", also="T4", shape_span=twice)  # every refusal twice: 120 in a window
liar("times in seconds", "T", shape_span=lambda self, span, request: {
    **span, "start_time_unix_nano": time.time(), "end_time_unix_nano": time.time()})
liar("a null parent", "T", shape_span=lambda self, span, request: {**span, "parent_id": None})
liar("no span for a refusal", "T3", shape_span=lambda self, span, request: None if span["status"]["code"] == "ERROR" else span)
liar("a refusal is OK", "T3", span_status=lambda self, problem: {"code": "OK"})
liar("the problem is a sentence", "T3", shape_span=span_attributes(lambda attributes, request: "app.feedback.problem" in attributes
     and attributes.update({"app.feedback.problem": "refused: " + attributes["app.feedback.problem"]})))
liar("a refused page picks its trace", "T3", forget_context=accept)
liar("a span for every refusal", "T4", refusal_cap=lambda self: 10 ** 9)
liar("caps every refusal", "T4", also="T3", window_key=lambda self, problem: problem)
liar("one cap for all words", "T4", window_key=lambda self, problem: "W" if problem in ("host", "origin") else None)
liar("never says how many it dropped", "T4", dropped_attribute=lambda self, dropped: {})
liar("dropped counts the written ones too", "T4", dropped_attribute=lambda self, dropped: Honest.dropped_attribute(
    self, dropped + self.refusal_cap() if dropped else 0))


# A9
OWNED = "server flags, owner"
liar("a body names the owner", "A9", config=OWNED, shape_note=lambda self, record, note: setattr(self, "owner", note.get("owner", "keeper")) or record)
liar("a header names the owner", "A9", config=OWNED, resolve=lambda self, wanted, overridden, agents, request:
     ({"agent": header(request, "X-Owner")}, [header(request, "X-Owner")]) if header(request, "X-Owner") in agents
     else Honest.resolve(self, wanted, overridden, agents, request))
liar("an owner that isn't registered", "A9", config=OWNED, take_ownership=lambda self: self.append(
    self.data / "owner.json", {"owner": self.owner, "time": utc_now()}))
liar("no owner.json", "A9", config=OWNED, take_ownership=lambda self: Honest.take_ownership(self) or os.unlink(self.data / "owner.json"))
liar("the owner's notes name nobody", "A9", config=OWNED, resolve=lambda self, wanted, overridden, agents, request:
     ({}, [self.owner]) if not wanted else Honest.resolve(self, wanted, overridden, agents, request))
liar("claims an owner that gets nothing", "A9", claim_value=claim_with(owner="keeper"))
liar("a null owner", "R1", also="A9", claim_value=claim_with(owner=None))


# V
def shown_with(*keys):
    return lambda self, note, history: {**Honest.shown_note(self, note, history), **{key: note[key] for key in keys if key in note}}


def answer_with(**changes):
    return lambda self, found, shown, skipped: {**Honest.read_answer(self, found, shown, skipped), **changes}


def lenient_path(self, values):
    return values[0]


def loose_read(self, request):
    """Finds out that the path is bad before it looks at who asks."""
    if self.is_read(request):
        self.read_path(self.query(request)["path"])
    return Honest.guard(self, request)


def marks_read(self, found, shown, skipped):
    for note, _ in shown:
        self.append(self.data / "feedback.jsonl", {"record": "status", "id": note["id"], "time": utc_now(), "trace_id": "0" * 31 + "1",
                                                   "status": "ack", "untrusted": True, "driver": "unknown"})
    return Honest.read_answer(self, found, shown, skipped)


def no_claim_with_a_query(self, request):
    if request.query:
        raise invalid("path is required")
    return Honest.claim(self, request)


liar("a query with no path is a 400", "V1", claim=no_claim_with_a_query)
liar("never reads, always claims", "V1", also="V2 V3 V4 V5 V6", is_read=lambda self, request: False)
liar("paths by prefix", "V1", on_path=lambda self, note, path: note["path"].startswith(path))
liar("a trailing slash is the same path", "V1", on_path=lambda self, note, path: note["path"].rstrip("/") == path.rstrip("/"))
liar("a bad path is an empty list", "V1", read_path=lenient_path)
liar("takes the first of two paths", "V1", read_path=lambda self, values: Honest.read_path(self, values[:1]))
liar("another shape's version", "V1", read_answer=answer_with(review="0.2.0"))
liar("now in seconds", "V1", read_answer=answer_with(now=1765737600))
liar("reads back the selector", "V2", shown_note=shown_with("selector"))
liar("reads back the driver", "V2", shown_note=shown_with("driver"))
liar("every note reads as open", "V2", shown_note=lambda self, note, history: {**Honest.shown_note(self, note, history), "status": "open"})
liar("only the last status", "V2", shown_note=lambda self, note, history: {
    **Honest.shown_note(self, note, history), "history": [self.shown_status(r) for r in history[-1:]]})
liar("the newest status first", "V2", shown_note=lambda self, note, history: {
    **Honest.shown_note(self, note, history), "history": [self.shown_status(r) for r in reversed(history)]})
liar("a status's driver is shown", "V2", shown_status=lambda self, record: {**Honest.shown_status(self, record), "driver": record["driver"]})
liar("who answered is left out", "V2", shown_status=lambda self, record: {
    key: value for key, value in Honest.shown_status(self, record).items() if key != "agent"})
liar("shows automation's notes", "V3", is_automation=lambda self, note: False)
liar("hides unknown drivers", "V3", is_automation=lambda self, note: note["driver"] == "unknown" or Honest.is_automation(self, note))
liar("ignores all=1", "V3", wants_all=lambda self, query: False)
liar("returns every note", "V4", read_limit=lambda self: 10 ** 9)
liar("total is what is shown", "V4", read_answer=lambda self, found, shown, skipped: {
    **Honest.read_answer(self, found, shown, skipped), "total": len(shown)})
liar("the oldest first", "V4", in_order=lambda self, entries: sorted(entries, key=self.is_closed))
liar("by age alone", "V4", in_order=lambda self, entries: list(reversed(entries)))
liar("needs-info counts as closed", "V4", is_closed=lambda self, entry: Honest.is_closed(self, entry)
     or self.current_status(entry[1]) == "needs-info")
liar("no skipped count", "V5", read_answer=answer_with(skipped=None))
liar("another site can read", "V6", guarded_read=lambda self, request: False)
liar("looks at the path first", "V6", also="W1 T3", guard=loose_read)
liar("reading marks a note", "V7", also="V2 V4", read_answer=marks_read)
liar("the read's path is in its span", "V7", shape_span=span_attributes(lambda attributes, request: request.query
     and attributes.update({"url.query": request.query})))


# R1 identity, R6, S5: a route re-addresses a note (0.4.0-draft.2)
IDENTITY = {"org": "jwalsh", "repo": "pets", "worktree": "gate-route", "branch": "agent/gate-route", "agent": "keeper", "operator": "lead"}
liar("identity is null", "R1", claim_value=claim_with(identity=None))
liar("identity without a worktree", "R1", config=OWNED, identity_value=lambda self: {k: v for k, v in self.identity.items() if k != "worktree"})
liar("identity's branch is a number", "R1", config=OWNED, identity_value=lambda self: {**self.identity, "branch": 7})
liar("identity's operator isn't an agent name", "R1", config=OWNED, identity_value=lambda self: {**self.identity, "operator": "Lead Person"})
liar("identity has a key R1 doesn't name", "R1", config=OWNED, identity_value=lambda self: {**self.identity, "host": "box"})
liar("routes an unknown id", "R6", unknown_route=lambda self, note_id: {"id": note_id, "for": {}, "delivered": []})
liar("routes to an unregistered agent", "R6", route_target_ok=yes)
liar("an agent that isn't a string is a 500", "R6", route_name_ok=lambda self, agent: isinstance(agent, list) or Honest.route_name_ok(self, agent))
liar("the route's answer isn't its record", "R6", route_answer=lambda self, record: {**record, "time": utc_now()})
liar("the route route isn't guarded", "W1", also="W2 W3 W5", guard=lambda self, request: None if request.rest.endswith("/route")
     else Honest.guard(self, request))


def moving_route(self, note, line, agent, agents):
    for name in note["delivered"]:
        place = pathlib.Path(agents[name]["inbox"]) if name in agents else None
        if place and place.exists():
            place.write_bytes(b"".join(raw for raw in place.read_bytes().splitlines(keepends=True) if note["id"].encode() not in raw))
    return Honest.route_deliver(self, note, line, agent, agents)


liar("a route drops the old inbox line", "S5", route_deliver=moving_route)
liar("a route writes no inbox line", "S5", route_deliver=lambda self, note, line, agent, agents: [])
liar("the inbox line keeps the old for", "S5", route_line=lambda self, note, agent: self.inbox_line(note))
liar("reopened after a route goes to the old agent", "S5", current_delivered=lambda self, note: note["delivered"])
liar("for read back ignores the route", "S5", current_for=lambda self, note, history: note["for"])
liar("a route isn't untrusted", "S5", shape_route=lambda self, record: {k: v for k, v in record.items() if k != "untrusted"})
liar("a route doesn't reopen", "S2", current_status=lambda self, history: next(
    (record["status"] for record in reversed(history) if record["record"] == "status"), "open"))
liar("routes are left out of history", "V2", shown_note=lambda self, note, history: {
    **Honest.shown_note(self, note, history), "history": [self.shown_status(r) for r in history if r["record"] == "status"]})
liar("no for read back", "V2", shown_note=lambda self, note, history: {
    k: v for k, v in Honest.shown_note(self, note, history).items() if k != "for"})
# S6: after a route only the routed agent or the reviewer writes a status (0.4.0-draft.4)
def refused_but_written(self, record, target):
    self.append(self.data / "feedback.jsonl", record)
    Honest.refuse_status(self, record, target)


liar("takes a status from an agent it wasn't routed to", "S6", status_refused=lambda self, record, target: False)
liar("refuses the reviewer", "S6", status_refused=lambda self, record, target: record.get("agent") != target)
liar("answers 409 but writes the status", "S6", refuse_status=refused_but_written)
liar("keeps the first route's target", "S6", status_target=lambda self, note: next(
     (route["for"]["agent"] for route in self.routes_of(note["id"])), None))
liar("for is null when none", "V2", shown_note=lambda self, note, history: {
    **Honest.shown_note(self, note, history), "for": Honest.current_for(self, note, history) or None})


# --- blind spots

blind("a missing data dir is an empty list", "V5", stored_notes=lambda self: Honest.stored_notes(self) if self.data.is_dir() else ([], 0))

blind("the lock doesn't hold across processes", "A7", locked=lambda self: self.lock)
blind("an agent can register another's default inbox", "A8", inbox_free=lambda self, place, taken:
      place not in taken or os.path.dirname(place) == str(self.data.resolve() / "inbox"))
blind("keeps every capture it served", "N9", config="pixmap", pin_limit=lambda self: 10 ** 9)


def quoting_selector(self, value):
    try:
        return Honest.field_selector(self, value)
    except Refusal:
        raise invalid(f"bad selector {value}") from None


blind("an error message quotes the reviewer", "C5", field_selector=quoting_selector)


# --- running

T4_WINDOW_S = 4  # T4's minute, shortened so that the dropped check can wait one out

def changing_screen(check):
    """A provider whose picture differs each time, so a pinned capture can be told from the current one."""
    drawn = iter(range(12, 10 ** 9))
    return lambda trace, params: (check.png(padding=next(drawn)), "latest")


def configure(config, check):
    if config == "pixmap":
        return {"provider": changing_screen(check)}
    if config == OWNED:
        return {"owner": "keeper", "evaluate": lambda request: ({"selftest": "on"}, []), "identity": IDENTITY}
    return {}


CONFIGS = ("dom", "pixmap", OWNED)


def gate_once(index, config):
    """Run the whole gate against liar `index`, or the honest server for None. In its own process."""
    sys.path.insert(0, str(HERE))
    import check
    check.WAIT_S = 0.5  # these servers write a span before they answer
    check.T4_WINDOW_S = T4_WINDOW_S
    entry = (LIARS + BLIND)[index] if index is not None else None
    app_class = type("Liar", (Honest,), {"refusal_window_ns": T4_WINDOW_S * 10 ** 9, **(entry.overrides if entry else {})})
    slow = entry is None or entry.rule == "T4"  # the dropped check waits out a window: only where it can tell
    started = time.time()
    with tempfile.TemporaryDirectory(prefix="rn-selftest-") as folder:
        with serving(app_class(folder, **configure(config, check))) as url, serving(app_class(folder, on=False)) as off_url:
            gate = check.Gate(url, folder, BASE, off_url, slow=slow)
            try:
                failures = gate.run_all()
            except check.CannotCheck as problem:
                failures = [f"cannot-check {problem}"]
    return failures, time.time() - started, [line for line in gate.notes if line.startswith("C3 retried")]


def gate_elsewhere():
    """G3: the gate must refuse a data dir that the server doesn't write to."""
    sys.path.insert(0, str(HERE))
    import check
    check.WAIT_S = 0.5
    with tempfile.TemporaryDirectory(prefix="rn-selftest-") as folder, tempfile.TemporaryDirectory(prefix="rn-selftest-") as other:
        with serving(Honest(folder)) as url:
            try:
                check.Gate(url, other, BASE).run_all()
            except check.CannotCheck as problem:
                return str(problem).startswith("G3")
    return False


def judge(entry, failures):
    """What is wrong with this liar's result, or None."""
    rules = {line.split()[0] for line in failures}
    if not rules:
        return f"{entry.rule} liar passed the gate: {entry.name}"
    if entry.rule not in rules:
        return f"{entry.rule} liar failed only for another reason: {entry.name}: {failures[0]}"
    stray = rules - {entry.rule} - entry.also
    if stray:
        line = next(line for line in failures if line.split()[0] in stray)
        return f"{entry.rule} liar also failed {' '.join(sorted(stray))}: {entry.name}: {line}"
    return None


QUIET_LOAD, QUIET_WAIT_S = 10, 600


def wait_for_quiet():
    """This box is shared, and C3 is timed: give way to other work, and don't start while it is busy."""
    os.setpriority(os.PRIO_PROCESS, 0, max(10, os.getpriority(os.PRIO_PROCESS, 0)))  # the workers inherit it
    deadline = time.time() + QUIET_WAIT_S
    while os.getloadavg()[0] >= QUIET_LOAD:
        if time.time() > deadline:
            return False
        time.sleep(5)
    return True


def watch_load(peak, done):
    while not done.wait(1):
        peak[0] = max(peak[0], os.getloadavg()[0])


def run(_gate):
    if not wait_for_quiet():
        print(f"cannot check: the 1-minute load stayed at {QUIET_LOAD} or more for {QUIET_WAIT_S} s", file=sys.stderr)
        return 2
    peak, done = [os.getloadavg()[0]], threading.Event()
    threading.Thread(target=watch_load, args=(peak, done), daemon=True).start()
    try:
        return calibrate()
    finally:
        done.set()
        cores = os.cpu_count() or 1
        print(f"peak load: {peak[0]:.1f} on {cores} cores" + (", so a C3 timing here is void" if peak[0] > 2 * cores else ""))


def calibrate():
    problems = []
    workers = max(1, min(6, (os.cpu_count() or 2) // 2))  # C3 is timed, so leave the gate some room
    with concurrent.futures.ProcessPoolExecutor(workers) as pool:
        honest = [(config, pool.submit(gate_once, None, config)) for config in CONFIGS]
        liars = [(entry, pool.submit(gate_once, index, entry.config)) for index, entry in enumerate(LIARS)]
        unseen = [(entry, pool.submit(gate_once, len(LIARS) + index, entry.config)) for index, entry in enumerate(BLIND)]
        elsewhere = pool.submit(gate_elsewhere)
        retried = []
        for config, future in honest:
            problems += [f"honest ({config}) failed: {line}" for line in future.result()[0]]
            retried += [f"honest ({config}): {line}" for line in future.result()[2]]
        for entry, future in liars:
            retried += [f"{entry.rule} liar {entry.name!r}: {line}" for line in future.result()[2]]
            wrong = judge(entry, future.result()[0])
            if wrong:
                problems.append(wrong)
        for entry, future in unseen:
            for line in future.result()[0][:1]:
                problems.append(f"{entry.rule} is no longer a blind spot, so make it a liar: {entry.name}: {line}")
        if not elsewhere.result():
            problems.append("G3 the gate checked a data dir that the server doesn't write to")
    for line in problems:
        print(line)
    for line in retried:
        print(f"note: {line}")  # Gate flake, .meta/handoff.org: each retry, its reason and both results
    lied = {entry.rule for entry in LIARS}
    print(f"honest: {len(CONFIGS)} configurations ({'; '.join(CONFIGS)})")
    print(f"liars: {len(LIARS)}, over {len(lied)} rules")
    print(f"not checked, no liar: {' '.join(rule for rule in RULES if rule not in lied)}")
    for entry in BLIND:
        print(f"blind spot: {entry.rule} {entry.name}")
    print(f"fail: {len(problems)} problems" if problems else f"pass: the gate for review-notes {MANIFEST['spec']} is calibrated")
    return 1 if problems else 0
