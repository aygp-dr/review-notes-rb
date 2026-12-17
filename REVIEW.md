# Reviewing the Ruby code

Written 2026-12-16 against 5213b67 (spec.org sealed 0.3.0; the files are now sealed 0.4.0). Prune a rule when
the code it cites moves.

## Scope

Covers `lib/`, `exe/`, `review-notes.gemspec` and `test/`: what the
conformance gate cannot see. `gates/check.py` is black-box: HTTP against the
bundled server (`lib/review_notes/server.rb`) in front of `Demo`, plus a read
of the data dir (`script/gate.rb:21-23`). It never runs the middleware inside
another Rack stack, under Puma, in more than one process, or with the feature
off unless given `--off-url`. Rules the gate already enforces (routes, status
codes, record shapes, limits) are not repeated here.

Not covered: `spec.org`, `oracle/`, `gates/`, `overlay/`. They are copies of
the sealed 0.4.0 files. **Important:** any diff that edits them. The probe is
`shasum -a 256 -c oracle/SEAL` (covers spec.org, oracle/manifest.json,
gates/check.py; `overlay/` and `gates/selftest.py` are not in the seal, and
nothing in this repo runs the probe).

Review the diff. Problems that predate it go in a separate list, not as
findings on the change. One finding per root cause: cite the most specific
rule below and fold its consequences into that one finding.

"Read" below means the code was read; "ran" means a script was run on
2026-12-16 with Ruby 3.4.5, Rack 3.2.9, actionpack/railties 8.1.4.1.

## Severity

| Important | Nit unless behaviour changes |
|---|---|
| a response object shared between requests, or frozen | wording of messages that the gate doesn't check |
| the gemspec loading code or defining a constant | `doc/spec-questions.md` drift, when the code is right |
| a write to the data dir outside `Store#locked` | performance of whole-file scans at dev scale |
| anything in a request reaching `enabled`, `owner` or `data_dir` | README examples |
| a change to an E1/A7 guard without a test that tries to get past it | |

## 1. Middleware order in a Rack or Rails stack

The middleware answers everything under `base` itself and never calls the app
for those paths (`middleware.rb:24-27`). Every middleware *above* it sees the
request first and the response last. The README's Rails line,
`config.middleware.use`, puts it last, below Rails' whole default stack
(`railties .../default_middleware_stack.rb:17-93`): HostAuthorization,
Static, Executor, Runtime, MethodOverride, RequestId, Cookies, Session,
Rack::Head, ETag, TempfileReaper. What that does, each ran unless marked:

- **Fixed on agent/off-204.** `Middleware#off` now builds a new Array,
  headers Hash and body for every off request; the `OFF` constant is gone.
  Test: `test/off_response_test.rb` (`OffResponseTest`): with `enabled:
  false`, GET, HEAD and POST under the base, two requests each, wrapped in
  `Rack::Lint`, in `Rack::TempfileReaper` plus `Rack::Head`, and in a
  middleware that sets a header with `||=` as `Rack::Runtime` does; each
  must be a 204 with no body and only its own header. Ran: on the old code
  it fails (`LintError: response is frozen`, `FrozenError`, and the second
  request carrying the first one's header); a shared but unfrozen Array
  still fails the header test. Not re-run after the fix: the Rails app. The
  finding as recorded:
  **Important (bug, present at 5213b67): the off response is one frozen
  Array shared by every request.** `OFF = [204, {...}, [].freeze].freeze`
  (`middleware.rb:10`), returned as is at `:25`. Rack's SPEC requires a
  non-frozen Array, and middlewares above it assign into it:
  `Rack::TempfileReaper` does `response[2] = ...`, `Rack::Head` does the
  same on HEAD, `ActionDispatch::Executor` does `response.pop` when the
  server doesn't offer `rack.response_finished`. Ran: a Rails 8.1.4.1 app in
  development with `config.middleware.use ReviewNotes::Middleware, enabled:
  false` answers GET, HEAD and POST `/api/feedback` with **500 FrozenError**
  and the debug page, where E2 says 204 with no body and W5 says an off
  server reveals nothing. `Rack::Lint` rejects it ("response is frozen").
  The headers Hash inside is not frozen but is shared: ran,
  `Rack::Runtime` wrote `x-runtime` into `Middleware::OFF[1]`, so the first
  request's value is sent forever; `ActionDispatch::RequestId` writes
  `x-request-id` into the same Hash on every request, so where nothing above
  raises first (an `api_only` app has no TempfileReaper), one request's id
  can go out on another thread's response (read, not run). Not
  seen by the tests (`test_helper.rb:33` calls the middleware bare) nor the
  gate (the bundled server doesn't touch the response). Every response must
  be a fresh Array with a fresh headers Hash; a test that wraps the
  middleware in `Rack::Lint` and `Rack::TempfileReaper` with `enabled:
  false` fails on the current code.
- **Host.** In a Rails development app `ActionDispatch::HostAuthorization`
  runs first: ran, `Host: evil.example` gets Rails' 403, not W1's 421, and
  no span is written (T3). Stricter, not weaker. A name added with the gem's
  `hosts:` must also be in Rails' `config.hosts`, or Rails refuses it first.
- **Body read ahead of the guard.** `Rack::MethodOverride` parses a POST
  body when its type is form or absent. Ran: a 5 MB POST with no
  Content-Type had 4,194,306 bytes read by MethodOverride before the
  middleware answered 415; with `application/json` the middleware read
  2,800,001 (the limit plus one, as C2 wants). So W5's "all before the body
  is read" and C2 hold only for what this gem reads. MethodOverride also
  turns a POST with `X-HTTP-Method-Override: GET` into a GET (ran: 200
  claim). Harmless here because W2 runs on every method
  (`middleware.rb:78-79`), not only POST; a diff that narrows W2 to POST
  makes it matter.
- **Puma buffers the whole body** into memory or a tempfile before the app
  is called, unless `http_content_length_limit` is set (read:
  `puma-8.2.0/lib/puma/client.rb:611-650`). C2's "never read in full" is a
  property of the bundled server only.
- **CSRF.** Rails' forgery protection is in controllers, below the router,
  so it never sees these routes (W6 holds by position). A Rack-level token
  middleware placed above this one (rack-protection's token checks, or the
  app's own) would 403 the agent's and the gate's POSTs before W2. Read, not
  run.
- **Static files.** `ActionDispatch::Static` serves `public/` before this
  middleware: a `public/review-notes.js` shadows the overlay, and a file
  under `public/api/feedback` is served even when off.
- **Mounting.** `base` is compared with `PATH_INFO` (`middleware.rb:24`),
  which excludes `SCRIPT_NAME`. Inside a `map` block or a mounted engine the
  base moves with the mount and the overlay's requests miss it.

What the middleware assumes about `env`: `PATH_INFO`, `REQUEST_METHOD`,
`QUERY_STRING`, `HTTP_HOST`, `HTTP_ORIGIN`, `HTTP_SEC_FETCH_SITE`,
`CONTENT_TYPE`, `CONTENT_LENGTH`, `HTTP_TRACEPARENT`, `HTTP_BAGGAGE`, and
`rack.input` (optional, `&.read` at `:289`). `HTTP_HOST` is trusted as sent;
a proxy above that rewrites Host to `127.0.0.1` defeats W1.

## 2. The gemspec runs in every environment

Bundler evaluates the gemspec of a path or git gem in every environment,
production included, even when the gem is only in the development group.
Incident, 5213b67: the gemspec `require_relative`d `version.rb`, which
defined `ReviewNotes` in production. Now it reads the version as text
(`review-notes.gemspec:5`).

- **Important:** any `require`, `require_relative`, `load`, reference to
  `ReviewNotes`, shell-out (`git ls-files` and the like) or file write in
  the gemspec. Ran: `Gem::Specification.load` defines no constant and loads
  no file; a scratch app with the gem in `:development` and
  `BUNDLE_WITHOUT=development` has `defined?(ReviewNotes) == nil` after
  `Bundler.require(:default)`.
- `version.rb` changes only together with the gemspec's regex
  (`VERSION = "x.y.z"`, double quotes). Another spelling makes the version
  nil and breaks `bundle install` in every environment.
- `lib/review-notes.rb` exists so `Bundler.require` finds the gem by name; it
  must stay a one-line `require_relative`.
- Nit: `spec.files` uses `Dir[...]`, relative to the working directory.
  Bundler and `gem build` evaluate from the gemspec's directory (ran: 23
  files); `Gem::Specification.load` from elsewhere gets only
  `exe/review-notes`.

## 3. The lock, threads and processes

`Store#locked` (`store.rb:46-55`) is one process-wide Mutex
(`Store::THREADS`, `:23`) and then `flock(LOCK_EX)` on `<data dir>/.lock`,
re-entrant within a fiber via `Mutex#owned?`. Granularity: the whole data
dir, every Store in the process, and every writer: notes
(`middleware.rb:187-194`), statuses (`statuses.rb:30-40`), registrations
(`store.rb:133`), `owner.json` (`middleware.rb:51`), spans (`:33`, through
`Store#append`), archive (`cli.rb:253-273`). Appends open the file per write
(`store.rb:59`) because `archive` renames a new `feedback.jsonl` into place.

- **Important:** a write to the data dir or an inbox outside `locked`, or a
  second lock (another path, a per-file Mutex). Mechanisms it prevents:
  `archive` reads `feedback.jsonl`, writes the kept lines to a temporary
  file and renames it over the original (`cli.rb:264-270`), so a status
  appended in between goes to the old inode and is gone; a note's inbox
  lines and its `feedback.jsonl` line (A6 order) split by another writer's
  lines; a status checked against `note_record` and then appended after the
  note was archived. The lock path `.lock` is this gem's choice
  (`doc/spec-questions.md`); another tool writing the same data dir is
  serialized only if it takes the same file.
- Present at 5213b67, low: note images are written before the lock
  (`middleware.rb:238-247`). A7 says the lock covers every write to the data
  dir. Names are server-made, so no two writers collide, but a request that
  fails after this leaves orphan PNGs in `feedback/`.
- Readers take no lock (`store.rb:62-74`, `Reading`, `list`, `wait`,
  `report`). A reader that catches a line mid-write parses it as nil: V's
  `skipped` goes up by one and `report` exits 1 with "lines that aren't
  JSON". Ran on APFS: 0 torn reads in 863 reads against a writer appending
  lines of 1 KB to 300 KB. POSIX doesn't promise that on other filesystems.
- `Statuses.append` parses the whole `feedback.jsonl` under the lock
  (`statuses.rb:31`, `store.rb:78-80`); every span write waits behind it.
  Ran: 0.15 s at 31.5 MB (10,000 notes). Nit at dev scale.
- `span_writer:` and `pixmap:` are the app's lambdas, called from request
  threads without the lock (`middleware.rb:33`, `:231`, `:262`). They must
  be thread-safe themselves.
- Present at 5213b67, moderate: pins (N9) live in memory per process
  (`pins.rb:6-13`, `middleware.rb:17`). Under Puma in cluster mode the
  capture (R3) and the note can land on different workers: the note gets
  the provider's current screen (`capture: "now"`), not the one the
  reviewer drew on. Read, not run.
- Guard: `test/lock_test.rb:13` (another process holds the lock),
  `:28` (4 processes and 4 threads, 3000-byte lines, every line whole). A
  change to `locked` or `append` comes with a test that tries to get past
  it.

## 4. Rack env

The middleware writes no `env` key (`grep` over `lib/`: only the bundled
server builds an env). It reads `rack.input` once, at most limit + 1 bytes
(`middleware.rb:289`), and never rewinds; since those requests never reach
the app, nothing below is affected. Paths outside the base pass through
untouched, except GET `overlay_path` while enabled (`:23`), which shadows an
app route of the same path. Queries are parsed by hand (`:300-305`), so no
`rack.request.*` cache is filled.

**Important:** a diff that calls `@app` for a path under the base, writes an
`env` key, or reads `rack.input` before W1-W3 (`:78-81`).

## 5. Off means 204, and nothing in a request turns it on

`Config#initialize` sets `@enabled = enabled.equal?(true)` once
(`config.rb:23`); there is no writer. When off, `Middleware#initialize`
does nothing to disk (`:18`; `test/enable_test.rb:25`), the overlay path
goes to the app (`:23`), and every method on every path under the base gets
`OFF` (`:25`) before Host, Origin or body are looked at. The only `ENV`
read in `lib/` is the default data dir at construction (`config.rb:61`).

The gate can't flip a running server, so E2 needs a second server built
off: `--off-url` (G6); without it the gate prints "E2 not checked".
`script/gate.rb:21-23` builds that server, but it is the bundled one, so
the frozen response in section 1 passes the gate.

**Important:** a diff that reads a header, cookie, query, body, baggage or
`ENV` at request time and lets it reach `enabled`, `owner` or `data_dir`;
moves the off check after any other env read than `PATH_INFO` and
`REQUEST_METHOD`; or adds a writer to `Config`. Guard:
`test/enable_test.rb:16` (only `true`), `:31` (headers, cookie, baggage,
query, methods, foreign Host), `:51` (owner). A change here comes with a
case added there.

## 6. Start-up writes, and the default data dir

`Middleware.new` with `enabled: true` creates the data dir, registers the
owner and writes `owner.json`, or deletes it when `owner:` is nil
(`middleware.rb:40-52`). Rails builds the middleware stack at boot, so this
runs in `rails console`, `rails runner` and rake tasks too. Ran: after
`initialize!`, before any request, the data dir held `.lock`, `agents/`,
`feedback/`, `inbox/`, `owner.json`.

Present at 5213b67, moderate: the default data dir is
`$XDG_STATE_HOME/review-notes/<app_name>` and `app_name` defaults to `"app"`
(`config.rb:20`, `:60-64`). Two apps that set neither `app_name:` nor
`data_dir:`, or two checkouts of one app, share one data dir: notes on `/`
from one show on the other's page (V), registrations route across them, and
`owner.json` names whichever booted last. The README's Rails example avoids
it with a data dir under the app's `tmp/`; the `config.ru` example doesn't.
