# Where spec.org leaves a choice, and what this implementation chose

spec.org is 0.4.0-draft.6 (a draft: no `oracle/SEAL`; 0.3.0's seal is in its
tag) and copied in unchanged. Each entry names the rule, the question, and the
choice made here.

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
  the same trace replaces the first. Where they are kept: below, under
  0.4.0-draft.4.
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

## Where its files are, by default (I)

- **`app_name:` and I2 (A9).** `app_name:` names the spans' service (default
  `app`) and nothing else. Until 0.4.0-draft.2's branch it also chose 0.3's
  data dir, `${XDG_STATE_HOME:-~/.local/state}/review-notes/<app_name>`, when
  given without `data_dir:`. That broke A9 ("Each checkout has its own data
  dir... Two servers with notes on never share one"): an app that names
  itself names itself the same in every checkout, so its main and worktree
  servers shared one dir. Each server's start (A9) registered its owner there,
  so every claim listed every server's owner (R1, A2), and a worktree's server
  read notes from the shared dir while `list` read the worktree's own (V1
  answered `total: 0` for notes `list` showed). A name for spans is not the
  app's configuration of a data dir, so it no longer replaces I2's. The order
  is `data_dir:`, then `REVIEW_NOTES_DATA_DIR`, then I2. An app kept on 0.3's
  dir passes it as `data_dir:`. The CLI's `--app NAME` still reads and writes
  0.3's path: a person names that directory, and it starts no server.
  (Since 0.4.0-draft.5 it comes before `REVIEW_NOTES_DATA_DIR`; below.)
- **Which checkout the middleware is in.** The app's working directory when
  the middleware is built (`Dir.pwd`, the app root under Rails and rackup);
  `checkout:` names another. The data dir is worked out when first needed, so
  an app that is off never runs git.
- **Two dirs only with I2's own.** A linked worktree reads and registers in
  the main data dir (P1, P5) only when its data dir is I2's default. With
  `--data-dir`, `REVIEW_NOTES_DATA_DIR` or `--app` (or `data_dir:` for the
  middleware), a command reads and writes that one dir: nothing says where
  that checkout's main dir would be.
- **org and repo for a linked worktree** come from the main checkout: the
  `origin` remote is shared, and the ghq and `_local` fallbacks read the
  main checkout's path (the parent of `--git-common-dir` when that is a
  `.git`), so every worktree of a repo has the same `<org>/<repo>`. A remote
  URL with fewer than two path parts (`host:repo.git`) falls through to the
  ghq path, then `_local`. In an scp-form URL the path is what follows the
  first `:`; in a `scheme://` URL, what follows the host.
- **Linked or main.** A checkout is linked when `--git-dir` and
  `--git-common-dir` differ, which is I1's test for the main checkout (its
  common dir is its own `.git`) and also covers worktrees of a bare repo.
- **Cutting to 64 or 48** can leave a dot or dash at the end; it is dropped
  after the cut too, so no part or agent name ends with one.
- **Unicode** is replaced one character (not byte) at a time: `wörk` is
  `w-rk`. Runs of `-` in a key are kept (I1 doesn't collapse them); in an
  agent name they are collapsed (I3).
- **The owner for I3** is read from the main data dir's `owner.json` (A9),
  which the main checkout's server writes when it starts; the CLI has no other
  way to know the app's configuration. `REVIEW_NOTES_AGENT` replaces I3's
  name, and must already be an agent name (exit 2 otherwise).
- **I4** compares keys, not directory names: two worktrees whose names are
  made safe to the same key warn, and so does a linked worktree named `root`,
  whose key is the main checkout's. (0.4.0-draft.5 adds a second warning;
  below.)
- **Mode 700 (I2)** applies to each directory the gem creates for a data dir,
  parents under `review-notes/` included, whether the dir is I2's or given.

## The command (P)

- **`--agent` defaults (P1).** `register`, `unregister` and `wait` name an
  agent, so they default to I3's. `list --agent` is a filter, and `list`
  without it still lists every note.
- **`register` in a linked worktree** writes its own dir's registration as
  0.3 did (with `--inbox` if given) and the same features to the main data
  dir with the inbox `--inbox` or else its own default inbox, whose
  `inbox/` directory it creates (A4: a missing parent is a failed delivery).
- **`list` and `wait` over two dirs** print the notes oldest first by `time`;
  a tie (same millisecond) puts the worktree's own first. A dir that doesn't
  exist yet holds nothing. `wait` looks again every second, inside P5's 2.
- **`status` over two dirs** writes the status, its span and any S4 inbox
  line to the dir that holds the note, the worktree's own first; an id in
  neither is a 404 (exit 1).
- **`report` without `--all`** reports the one data dir. Its stray-inbox
  check (P2) knows the notes of the other dir the command reads, and of the
  data dir a registered inbox lives in, since P1 one inbox gets notes
  from two dirs.
- **`report --all` (P8)** reads every directory under I2's
  `<state>/review-notes/<org>/<repo>/`, `root` first and then by name, prints
  `== <key>: <dir>` and that dir's report, then `== all N data dirs under
  <dir>` and a totals line: counts by status, automation apart, and the number
  of problems. It exits 1 if any dir has a problem. `--data-dir` or `--app`
  with `--all` is bad usage (2); `REVIEW_NOTES_DATA_DIR` names one dir, so
  `--all` ignores it.
- **`whoami` (P7)** prints `org`, `repo`, `worktree`, `branch` (`-` when
  detached), `agent`, `data_dir` and `main_data_dir`, one to a line, and
  `warning` only when there is one; `--json` prints all eight keys, `null`
  for none. Since 0.4.0-draft.5 every I4 warning is also written to standard
  error (below). `agent` and `data_dir` are what the other commands would use,
  overrides included; `main_data_dir` is always I2's. It creates nothing.
- **`archive`** works on the one data dir it is given or derives, never on
  the main data dir from a worktree.

- **Runner and trace for `status` (P1)** come from `BAGGAGE` and `TRACEPARENT`
  in the environment, the W3C names for environment carriers. Its span has no
  `http.*` attributes and no `url.path`, and its service is `review-notes`.
- **`--agent A`** selects notes delivered to A or whose `for.agent` is A.
  **`--feature F`** selects notes whose `for.feature` is F; `report`'s
  per-feature counts use the same.
- **`list --json` and `wait`** print a JSON array of records, each with
  `status` set to the current status and a `history` as V2 shapes it.
- **Exit codes.** `status`: 0 stored, 1 unknown note or a status S6 refuses,
  2 a request S1 refuses.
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

## Routes and identity (0.4.0-draft.2)

- **The route's span (T2, R6).** T2 has no row for R6. The span is
  `review.feedback.route`, with `url.path` `<base>/{id}/route` and the
  attributes `<p>.feedback.id`, `<p>.feedback.route` (the agent) and
  `<p>.feedback.delivery` (`delivered` or `failed`). `route ID AGENT` writes
  the same span, without `http.*`, as `status` does.
- **Order of R6's answers.** An id that isn't an id is a 404 before the body
  is read; then the body (C2: `status_bytes` is its limit, malformed JSON and a
  non-object are 400s); then an agent that isn't a name is a 400; then, under
  the lock, an unknown note is a 404 and an agent that isn't registered a 400.
  Other keys in the body are ignored.
- **A route whose inbox can't be written (S5, A6).** Still a 200 and still
  recorded: the route's `delivered` is `[]`, the inbox line goes to
  `_unrouted.jsonl` so it is never dropped, and the span says `failed`. The
  note's `for` is still the route's. `delivered` is present on every route
  record, `[agent]` or `[]`.
- **Routing to the agent it is already for** is allowed: it writes another
  inbox line and reopens the note.
- **Which `for` and `delivered` (S5).** After a route, everything that reads a
  note's target uses the route's: V2's `for`, a reopening's inboxes (S4),
  `list --agent` and `--feature`, `wait`, and `report`'s per-agent and
  per-feature counts. `list --json` and `wait` print the record with `for` and
  `delivered` as they are now; the stored note line is never edited.
- **V2's route entry** is `{"route": <agent routed to>, "time", "agent"?}`,
  `agent` being the runner's label as in a status entry. A route record with
  `id`, `time` and `for.agent` is not counted in `skipped` (V5 predates
  routes).
- **`archive` (P6)** moves a note's route records with it, as it moves its
  status records, so no route is left behind without its note.
- **`route ID AGENT` exit codes.** 0 routed; 1 an unknown note or an agent
  that isn't registered; 2 bad usage, a name that isn't an agent's included.
- **The claim's `identity` (R1).** Derived from git (I1) when the server
  starts, from `checkout:` (default `Dir.pwd`), even when `data_dir:` or
  `REVIEW_NOTES_DATA_DIR` names the data dir: it says which checkout the server
  serves, not where its files are. `branch` is absent on a detached HEAD.
  `agent` is the `owner:` (A9) and absent without one; I3's name for a
  checkout without an owner isn't sent. Outside git the app doesn't know which
  checkout it is, so `identity` is absent rather than I1's `_local/...` key.
  `identity: false` leaves it out; a Hash with `org`, `repo` and `worktree`
  (strings) and optional `branch`, `agent` and `operator` is sent as given,
  with no operator added. Worked out once, so a branch switched while the
  server runs shows after a restart.
- **The claim's `identity.operator` (R1, 0.4.0-draft.3).** Present only when
  the checkout is a linked worktree (I1) and the main data dir (I2, `root`)
  has an `owner.json` (A9) naming a valid agent name; absent on the main
  checkout, with no owner, with an owner that isn't an agent name, outside
  git, and with `identity: false` or a Hash. The main data dir is I2's from
  the checkout's git, as the rest of `identity` is, whatever `data_dir:` or
  `main_data_dir:` say. It is read from `owner.json` on every claim and never
  kept, as registrations are (below): a coordinator that restarts with a new
  owner shows on a worktree's page without restarting the worktree's server.
  The cost is one small file read per `GET`.
- **The main data dir's registrations (A2)** count when the data dir is I2's
  own in a linked worktree, as for the commands, or when `main_data_dir:`
  names one. A missing main data dir has no registrations and is never
  created. Own win on a name; A8 is then applied across both, so two names
  never share an inbox. `report` reads one dir's registrations, as before.
- **Locks across two dirs (A7).** A line to an inbox inside the main data dir
  is written under that dir's lock as well as the worktree's own, own first.
  The main checkout's server only ever takes its own, so the order can't
  cycle. The lock is re-entrant per data dir within a thread.
- **`route` from a worktree (P10)** writes where the note is held, as `status`
  does. A note held in the worktree's own dir goes by both dirs'
  registrations; one held in the main data dir goes by the main data dir's
  only, which are what its server would see.

## Registrations are read, never kept (A2)

- **Where a claim's `agents` come from.** Each request reads `agents/` in the
  server's data dir and, in a linked worktree with I2's dir, the main data
  dir's; nothing is held between requests. The owner's registration (A9) is a
  file written at start, so removing it ends it like any other, and a server
  doesn't write it again until it restarts.

## Who may answer a routed note (S6, 0.4.0-draft.4)

- **When S6 applies.** Only once the note has a route record; the writer is
  compared with the last route's `for.agent`. Before any route, every agent's
  status is taken, as before.
- **The reviewer** is a status whose runner names no agent
  (`gen_ai.agent.name` absent, or not a runner value, which is ignored as
  absent). A driver alone (`<p>.driver=human`) doesn't name an agent.
- **R4's order.** The id (404), then the body (C2 and S1, 400 or 413), then,
  under the lock, an unknown note (404), then S6 (409). A refused status is
  never parsed into a record.
- **"Writes nothing" (S6)** means no status record in `feedback.jsonl` and no
  inbox line, a reopening's S4 line included. The refused request's span is
  still written, as T3 asks of every refusal, with status `ERROR`.
- **The problem word (T3)** is `routed`; T3's list has no word for it.
- **The message** names the agent the note was routed to and says that
  `route` sends it elsewhere. It quotes nothing from the request (C5): the
  name comes from the stored route record, which matched the agent pattern.
  The CLI prints the same message to standard error and exits 1.
- **The CLI's writer (P1).** `status` uses `gen_ai.agent.name` from
  `BAGGAGE`; without it, I3's agent (with `REVIEW_NOTES_AGENT` in its place,
  as for every command), which is then also the record's `agent`. An invalid
  `REVIEW_NOTES_AGENT` is bad usage (2), as for the other commands. The
  command's span now carries `gen_ai.agent.name` when an agent is named, as
  the server's span does. The reviewer has no way to answer from the CLI
  after a route without naming an agent; the page is the reviewer's tool.

## The identity for the app (I6, 0.4.0-draft.4)

- **The API** is `ReviewNotes.identity(dir = Dir.pwd, env: ENV)`, returning a
  frozen `ReviewNotes::CheckoutIdentity` (`Data.define`), its strings frozen
  too: `org`, `repo`, `worktree`, `branch`, `agent`, `data_dir`,
  `main_data_dir`; `#to_h` has symbol keys. A value object rather than a Hash,
  so a misspelt key is a `NoMethodError` rather than a `nil`.
- **The same values as `whoami --json` (P7)**: `REVIEW_NOTES_DATA_DIR`
  replaces `data_dir` and `REVIEW_NOTES_AGENT` replaces `agent`, as for every
  command; `main_data_dir` is always I2's. `branch` is nil when detached.
  Outside git it is I1's `_local/<dir>/root` key, as `whoami` prints it (the
  claim, by contrast, leaves `identity` out there). `warning` (I4) isn't part
  of it; `whoami` prints it.
- **When git runs.** Each call runs git (three to six short commands);
  nothing is cached, so a branch switched while the app runs shows on the
  next call. An app that calls it per request should keep the value itself.
  Loading the gem runs none.
- **An invalid `REVIEW_NOTES_AGENT`** raises `ArgumentError`, as the
  commands refuse it (exit 2), rather than handing the app a name no agent
  can have.

## Pins in the data dir (N9, 0.4.0-draft.4)

- **Layout.** `<data dir>/pins/` (mode 700, created by the first capture)
  holds two files a pin, `<name>.png` and `<name>.json`
  (`{trace_id, about_trace, params, source}`). `<name>` is the time in
  nanoseconds, 20 digits, then 8 random hex digits: made by the server, never
  from the request, and sorting by name sorts by time. The trace ids are in
  the JSON, not the name, since a request's `traceparent` chooses them.
- **Written whole.** Each file is written to a temporary name (mode 600) and
  renamed, the image first; the `.json` makes it a pin, so a reader never
  finds a pin without its image. Dropping one removes the `.json` first.
- **Under A7's lock.** Adding (with the replacement and the trim to the last
  32) and finding both take the data dir's lock, as every other write does,
  so a worker never reads a pin another is replacing. A find reads only the
  small `.json` files and the one image it uses.
- **The last 32 by time** are the 32 newest names across every process; the
  clocks are one machine's. Files in `pins/` that aren't a pin's are left
  alone and don't count.
- **Not archived or reported.** `archive` (P6) and `report` don't look at
  `pins/`; a pin is a cache of what the reviewer saw, and the note's own base
  image is copied to `feedback/` when the note is filed. Pins survive a
  restart now, so "no pin" (N9) means dropped, never restarted.
- **Proved across processes** in `test/pins_test.rb`: two Ruby processes,
  each with its own middleware on one data dir and a provider that answers
  differently; the capture in one, the note in the other, and the note's
  `capture` and base image are the first process's. Puma isn't a dependency,
  so the processes aren't puma workers.

## The page's flags (O11, 0.4.0-draft.4)

- **Nothing in the server.** The overlay reads the meta element and sends
  `flags` and `flags_overridden`; the server checks them as N4 says and
  stores them, as before. The gem renders no meta element itself: it doesn't
  know the app's flags. README, "The page's flags", shows a Rails layout
  that renders it with `tag.meta` and `json_escape`.
- **Overrides** (`?ff=` or otherwise) are the app's; the gem reads no query
  parameter for flags.

## Order, I3, I4 and I7 (0.4.0-draft.5)

- **The order (I's preamble)** was already the gem's for the middleware:
  `data_dir:`, then `REVIEW_NOTES_DATA_DIR`, then I2; `owner:` only from the
  app, never from `REVIEW_NOTES_AGENT`. One change, in the CLI: `--app NAME`
  (0.3's directory, named by the person running it) now comes before
  `REVIEW_NOTES_DATA_DIR`, as the app's configuration comes before the
  environment; it came after. The order is `--data-dir`, `--app`,
  `REVIEW_NOTES_DATA_DIR`, I2. An agent named on the command line comes
  before `REVIEW_NOTES_AGENT`, as before. The CLI's owner for I3 is still
  the main data dir's `owner.json`, which only the server writes, from its
  configuration.
- **`git config review-notes.*` is unread.** The gem's only git config read
  is `remote.origin.url` (I1). `test_review_notes_git_config_is_unread` sets
  `review-notes.agent`, `.owner` and `.dataDir`, shared and `--worktree`,
  and checks the identity, `whoami --json` and the middleware's config are
  the same as without them.
- **I3 in a linked worktree** returns the key (I1's `worktree` part, made
  an agent name), whatever the branch, unless the branch is `agent/<task>`.
  The main checkout is unchanged: its branch never named it.
- **I4's second warning: git's id.** The id is the last part of
  `git rev-parse --git-dir`, only in a linked worktree. Git makes the id
  from the directory name with what a ref name can't hold replaced (a space
  or `~` becomes `-`, `..` becomes `.`, a leading `.` becomes `-`, a `.lock`
  ending is dropped; checked against git 2.56), so a literal comparison
  would warn about `Spike 3` (id `Spike-3`) that was never moved. The gem
  warns when the id is neither the name made that way nor the key. A name
  git makes differently in some case not listed is a false warning, never a
  missed move: a moved worktree's id is its old name.
- **Where `whoami` warns.** Each I4 warning is one `warning: ...` line on
  standard error, with or without `--json`, and the exit stays 0. Standard
  output is as in draft.4: the `warning` key (JSON) and line (text) still
  carry only the duplicate-key warning, so a reader of the JSON sees the
  same eight keys and values. The git-id warning is on standard error only.
- **I7: the identity goes on spans.** I7 applies "when an implementation
  puts the identity on telemetry"; the gem now does, so a span written
  through an app's own `span_writer:` (one file for many checkouts) says
  which checkout wrote it. A server's span gets the claim's identity (R1:
  derived at start, a given Hash, or none with `identity: false` or outside
  git), its agent being `owner:`; a command's span (`status`, `route`) gets
  `whoami`'s, its agent when it is a valid name. Names: `vcs.owner.name`,
  `vcs.repository.name`, `vcs.ref.head.name` and `vcs.ref.head.type`
  (`branch`, both absent when detached), `<p>.worktree`, `<p>.agent`.
  On every span, refused ones included (T3): they describe the server, not
  the input.
- **No `gen_ai.agent.name` for the identity.** On these spans
  `gen_ai.agent.name` is already the runner's (Terms, T2, and S6 reads it),
  so writing the checkout's agent there would make the two
  indistinguishable. I7 makes it a MAY; the gem doesn't.

## The refusal cap (T4, 0.4.0-draft.6)

- **Per process, not shared.** T4 says "a server"; here each process that
  serves the data dir keeps its own windows, in memory, under a mutex for its
  threads. Several processes on one data dir write at most 60 such spans a
  minute per word each, so growth is still bounded (by 60 × processes × 2
  words a minute). A shared cap would need a counter file under the lock on
  every refusal, which is the cost a flood is meant not to cause. A restart
  starts fresh windows and loses the count, as T4 allows.
- **Which refusals.** Only the words `host` (W1) and `origin` (W2): the
  only two refusals raised before the request's own context is adopted.
  Every other refusal, `internal` included, keeps one span each (T3).
- **The window** is measured on the monotonic clock, so a change of wall
  time neither ends a window early nor stretches it. It starts at the first
  span of a word and lasts 60 s; the next window starts at the first refusal
  of that word at or after its end, and that span is always written.
- **`dropped` when the next span is much later.** The count is carried until
  the next span of that word is written, however long after; that span gets
  it, and the count goes to 0. A count is never put on a span of the other
  word, and never on a span inside the window that dropped it.
- **A span writer from the app (T)** gets the same capped stream: the cap
  decides whether a span is written, before the writer is called.
- **Test seam.** `RefusalCap.new(window_s:, clock:)` takes the window length
  and the clock for tests; the middleware always builds it with the defaults
  (60 spans, 60 s), and no configuration option changes them.
