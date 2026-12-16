# Where spec.org leaves a choice, and what this implementation chose

spec.org is sealed 0.3.0 and copied in unchanged. Each entry names the rule,
the question, and the choice made here.

## Routes and the guard

- **Overlay route (O, E2).** spec.org says the app serves
  `overlay/review-notes.js` but not where. It is served at `/review-notes.js`
  (the overlay's own example; `overlay_path:` changes it), only while enabled.
  When off, that path goes to the app like any other.
- **W2 on every method.** W2 names POST and V6 adds reads. The Origin and
  Sec-Fetch-Site check runs on every request under the base, the claim and
  OPTIONS included. It can only refuse more.
- **No Host (W1).** A 421, with problem `host`.
- **Span for a 404 or 405 (T2).** The table covers the five routes only. The
  span is named by the path: `/capture` is the capture span, `/<one segment>`
  the status span, the base by method (POST note, GET with `path` read,
  otherwise claim), and a deeper path the claim span. `url.path` for a deeper
  path is the base.
- **Claim span.** T2 allows none on success; one is written anyway.
- **A 500's problem word (T3)** is `internal`, which isn't in the manifest's
  list; no listed word fits.
- **Chunked bodies.** The bundled server reads `Content-Length` only; a body
  without one is empty. Under another Rack server, `rack.input` is read up to
  the limit plus one byte.

## The note

- **Null for an optional key** is treated as absent, at the top level and
  inside `for` and `where`. A `ran` part with a null id is a 400: a part
  names a build id or isn't sent.
- **Runner values from baggage** are kept only when they match
  `[A-Za-z0-9._:@+-]{1,128}`; anything else is ignored, as if absent. They
  are printed and stored, and self-reported anyway.
- **`pixmap` parameter values (C1 params).** Only the key pattern is given;
  values must be strings of the same pattern, in the note and in R3's query. A
  repeated query parameter is a 400.
- **`page_build.sha`** must be a string of N10's id pattern; a null sha is
  ignored. `page_build` that isn't an object is a 400.
- **Fields of the other target.** `selector`, `rect`, `snapshot` and
  `base_image` on a `pixmap` note are ignored and not stored; the base image of
  a pixmap note is the capture (N9).
- **`flags_overridden`** is stored only when it isn't empty. An empty
  `flags_overridden` with no `flags` is no flags at all.
- **Server-evaluated flags (N4).** This implementation never evaluates flags,
  so `flags_source` is always `page`.
- **`capture` when the provider says `trace` but the note has no
  `about_trace`** is `now`: nothing says which trace it is the screen for.
- **Pins (N9)** are keyed by the capture request's trace; a second capture on
  the same trace replaces the first.
- **`where` patterns (N11).** A pattern with `(?` or a back-reference
  (`\1`-`\9`, `\k`) is refused when the server starts; other syntax is trusted
  to mean the same in JavaScript and Ruby. Patterns match the whole value.
- **Time** is RFC 3339 UTC with milliseconds.

## Routing and the data dir

- **A6 with some inboxes written and one failed:** the span says `failed`, and
  `delivered` lists the ones that were written.
- **A8 tie-break.** `registered_at` is compared as a string (RFC 3339 UTC
  sorts as text); a registration without one sorts first.
- **A registration's inbox** must be an absolute path; one that isn't makes
  the registration invalid (skipped, reported by `report`).
- **Start-up (V5, A9)** is when the middleware is built, at app boot. It
  creates the data dir, `inbox/` and `feedback/`, and writes or removes
  `owner.json`. The lock file is `<data dir>/.lock`.
- **A reopening to an agent no longer registered (S4)** goes to that agent's
  default inbox.

## The command (P)

- **Runner and trace for `status` (P1)** come from `BAGGAGE` and `TRACEPARENT`
  in the environment, the W3C names for environment carriers. Its span has no
  `http.*` attributes and no `url.path`, and its service is `review-notes`.
- **`--agent A`** selects notes delivered to A or whose `for.agent` is A.
  **`--feature F`** selects notes whose `for.feature` is F; `report`'s
  per-feature counts use the same.
- **`list --json` and `wait`** print a JSON array of records, each with
  `status` set to the current status and a `history` as V2 shapes it.
- **Exit codes.** `status`: 0 stored, 1 unknown note, 2 a request S1 refuses.
  Every command: 2 for bad usage. `wait`: only 0 and 3, as P5 says, unless the
  usage is wrong.
- **`report`** checks `about_trace` and `review.feedback` spans against
  `traces.jsonl` only. An app with its own span writer keeps those spans
  elsewhere, and `report` can't see them.
- **`archive` with nothing to move** writes no archive file, prints that it
  archived 0 notes and exits 0. Images are moved after `feedback.jsonl` is
  replaced, so a crash in between leaves an image in place, never a note
  without one.
- **`--closed-before`** accepts what Ruby's `Time.iso8601` accepts, which
  includes a date without a time.
