# review-notes (Ruby): architecture

For developers of the gem: its parts, where it keeps data, and three
diagrams of how a note moves. What to configure and run is in
[REFERENCE.md](REFERENCE.md). Rule ids (W1, A3, S5, ...) are
[spec.org](../spec.org)'s, which is the contract; this is one reading of it.

## Parts

- **Rack middleware** (`lib/review_notes/middleware.rb`, `config.rb`): the
  routes under `/api/feedback` (R, N, A, S, V, C, T) and the overlay at
  `/review-notes.js`, guarded by the middleware itself (W): loopback `Host`
  only, same-origin writes only, JSON only. Off unless the app's own
  configuration says `enabled: true`, exactly `true`; when off, everything
  under the base answers 204 with no body, and nothing in a request can turn
  it on (E1, E2). No Rails dependency; development only.
- **Store and lock** (`store.rb`, `delivery.rb`, `routes.rb`, `statuses.rb`):
  append-only JSON lines in the data dir. Every write takes one lock, an
  `flock` on `<data dir>/.lock` plus a mutex for threads (A7); a note's inbox
  lines are written before its `feedback.jsonl` line (A6). A worktree's
  server also takes the main data dir's lock when it writes an inbox there (A2).
- **CLI** (`exe/review-notes`, `cli.rb`): the agent's commands (P). They work
  on the files whether or not the app is running, under the same lock.
- **Overlay** (`overlay/review-notes.js`): the browser half, a copy of the
  file sealed by the host-app profile (`oracle/HOST-SEAL`), served byte for
  byte and never edited here.
- **Identity derivation** (`identity.rb`): org, repo, worktree, branch and
  agent from git (I), shared by the server's claim (R1), the CLI's `whoami`
  and `ReviewNotes.identity` for the app.
- **Bundled server** (`server.rb`): a small HTTP server on 127.0.0.1 for the
  conformance gate and the tests. It is not for production.

`spec.org`, `oracle/`, `gates/` and `overlay/` are copies of the spec's sealed
files (`oracle/SEAL`, `oracle/HOST-SEAL`) and are never edited here.

## Where data lives

With no `data_dir:`, each checkout gets its own data dir, from git (spec.org I):

```
${XDG_STATE_HOME:-~/.local/state}/review-notes/<org>/<repo>/<worktree>/
  .lock                     the lock (A7)
  feedback.jsonl            notes, statuses and routes, one record a line (N8, S2, S5)
  agents/<agent>.json       registrations (A2)
  owner.json                the server's owner (A9)
  inbox/<agent>.jsonl       each agent's inbox (A4); _unrouted.jsonl for nobody's (A5)
  feedback/<id>.png         a note's images (N9)
  traces.jsonl              spans (T)
  archive/                  what archive moved out (P6)
```

`<org>/<repo>` is the last two parts of the `origin` remote's URL (else a
`.../ghq/<host>/<org>/<repo>` path, else `_local/<dir>`); `<worktree>` is
`root` for the main checkout and the directory name of a linked worktree. Each
part is made safe for a path. The directory is created mode 700.

The agent name defaults the same way (I3): on a branch `agent/<task>` it is
`<task>`; in the main checkout the server's owner, else `root`; in any other
linked worktree, the worktree's directory name, not its branch, whether the
branch is `worktree-<name>` (Claude Code), `codex/<name>` (Codex), something
else, or a detached HEAD. A worktree at `.../foo` on `worktree-foo` is agent
`foo`. Before spec 0.4.0-draft.5 such a worktree took its branch as the
agent name.

Each value comes from the first of these that gives one (spec I):

1. the app's own configuration: `data_dir:` and `owner:` here, `--data-dir`,
   `--app` and a named agent for a command;
2. the environment: `REVIEW_NOTES_DATA_DIR`, `REVIEW_NOTES_AGENT`;
3. git, as above.

The owner (A9) comes from the app's configuration only; `REVIEW_NOTES_AGENT`
never makes a server's owner. `review-notes whoami` prints what a checkout
gets.

**`git config review-notes.*` is reserved.** The spec keeps the
`review-notes` section of git config (with `--worktree` too) for these values
in a later version; this one reads none of it, so setting
`review-notes.agent` changes nothing.

**Two caveats of keying on the directory name** (I4). Two linked worktrees
with the same directory name share a data dir. And `git worktree move`
changes the key, so the moved worktree starts on a new, empty data dir and
leaves the old one behind: move the old directory under
`<state>/review-notes/<org>/<repo>/` by hand if you want its notes. `whoami`
warns about both on standard error and still exits 0: about the first when
another worktree has the same name, and about the second when git's own id
for the worktree (the last part of `git rev-parse --git-dir`) isn't its
directory name, which also happens when the name was taken when it was
added (`b/feat` after `a/feat` gets the id `feat1`).

## A note, through the middleware

The request pipeline: the guards W1-W3 in W5's order, all before the body is
read; then E2, N and C on the note, routing (A3, A5) and the write (A6, A7, T2, T3).

In a Rails app the middleware is added in development only, after Rails' own
middleware, so Rails' host check may refuse a foreign `Host` (403) before W1
does. In production the gem isn't loaded, and the base is the router's 404.
The guards run in W5's order, all before the body is read.

```mermaid
flowchart TD
  subgraph dev["Rails development: config/environments/development.rb"]
    direction TB
    rails["Rails middleware, Host check included"] --> rn["ReviewNotes::Middleware"]
    rn -->|"not under the base, not the overlay"| router["Rails router, the app"]
  end
  subgraph prod["Rails production"]
    prouter["Rails router"] --> p404["404: the gem isn't loaded"]
  end
  rn --> req["POST /api/feedback"]
  req --> off{"enabled: true?"}
  off -->|no| r204["204, no body, nothing written (E2, W5)"]
  off -->|yes| host{"Host is loopback? (W1)"}
  host -->|no| r421["421"]
  host -->|yes| origin{"same-origin? (W2)"}
  origin -->|no| r403["403"]
  origin -->|yes| json{"application/json? (W3)"}
  json -->|no| r415["415"]
  json -->|yes| valid{"a valid note? (N, C)"}
  valid -->|no| r400["400 or 413"]
  valid -->|yes| route["route (A3): for.agent, then for.feature, then an overridden flag, then the owner"]
  route --> lock["under the lock (A6, A7): inbox lines, or _unrouted (A5), then feedback.jsonl"]
  lock --> span["span review.feedback (T2)"]
  span --> r201["201 {id, trace_id, delivered}"]
  r421 & r403 & r415 & r400 --> refused["span with status ERROR and a problem word (T3), no record, no inbox line"]
```

## A note's status

The lifecycle from spec.org S, with route (S5): any status may follow any
other (S3), a route makes the note open again for its new agent, and after one
only that agent or the reviewer sets its status (S6).

Open, ack and reopened are waiting on the agent (what `review-notes wait`
wakes for, P5), needs-info on the reviewer, fixed and wontfix are closed.
Closed isn't final: the reviewer can reopen (O7). Only `archive` (P6) takes a
note out.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> open: reviewer files a note (R2)
  open --> ack: agent
  open --> needs_info: agent
  ack --> fixed: agent, with sha
  ack --> wontfix: agent, with reply
  ack --> needs_info: agent
  needs_info --> reopened: reviewer answers (O7)
  fixed --> reopened: reviewer (O7)
  wontfix --> reopened: reviewer (O7)
  reopened --> ack: agent
  ack --> open: route (S5)
  needs_info --> open: route (S5)
  reopened --> open: route (S5)
  fixed --> archived: archive --closed-before (P6)
  wontfix --> archived: archive --closed-before (P6)
  archived --> [*]
  state "needs-info" as needs_info
  classDef agent fill:#fde68a,color:#000
  classDef reviewer fill:#bfdbfe,color:#000
  classDef closed fill:#bbf7d0,color:#000
  class open,ack,reopened agent
  class needs_info reviewer
  class fixed,wontfix closed
```

## One review, end to end

The feedback loop as a sequence: registration (A2), the claim (R1, O1), a note
filed and delivered (R2, O2, O3, A6), the agent's wait and statuses (P1, P5), the reviewer reading back (V1, O6) and reopening (O7, S4).

The agent works from the data dir with the `review-notes` command; the
server needn't be running for that.

```mermaid
sequenceDiagram
  actor R as Reviewer
  participant O as Overlay (browser)
  participant M as ReviewNotes::Middleware
  participant D as Data dir
  actor A as Agent
  A->>D: review-notes register checkout-agent --feature F (A2)
  O->>M: GET /api/feedback
  M-->>O: 200 claim: agents, owner (R1, O1)
  R->>O: the note key, then picks an element and writes the note
  O->>M: POST /api/feedback, traceparent, baggage (O3)
  M->>D: inbox line, feedback.jsonl, span (A6, T2)
  M-->>O: 201 {id, delivered} (R2)
  O-->>R: who received it, or nobody (O2)
  A->>D: review-notes wait --agent checkout-agent (P5)
  D-->>A: the note, exit 0
  A->>D: review-notes status ID ack (P1)
  Note over A: fixes it and commits
  A->>D: review-notes status ID fixed --sha S --reply R
  O->>M: GET /api/feedback?path=/page (V1, O6)
  M-->>O: notes with status and replies
  O-->>R: fixed, the reply, how long ago
  alt the fix is right
    Note over R,A: closed (S3), and archive moves it out later (P6)
  else the fix is wrong
    R->>O: an answer
    O->>M: POST /api/feedback/ID status reopened, reply (O7, R4)
    M->>D: status record, and a line in the agent's inbox (S4)
    D-->>A: the next wait wakes (P5)
  end
```
