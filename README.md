[![GitHub release](https://img.shields.io/github/v/release/aygp-dr/review-notes-rb)](https://github.com/aygp-dr/review-notes-rb/releases) [![License](https://img.shields.io/github/license/aygp-dr/review-notes-rb)](LICENSE) ![Ruby >= 3.3](https://img.shields.io/badge/ruby-%3E%3D%203.3-CC342D) ![Rack 3](https://img.shields.io/badge/rack-3-555555) [![spec 0.3.0](https://img.shields.io/badge/spec-0.3.0-blue)](spec.org) ![not on RubyGems](https://img.shields.io/badge/rubygems-not%20published-lightgrey)

# review-notes (Ruby)

Reference implementation of the review-notes spec 0.3 (spec.org, copied in), for review; not maintained.

## What it is

A reviewer looks at a running app in development and writes a note on what
they see; the agent building that feature receives it in an inbox, answers it,
and the reviewer reads the answer on the same page. spec.org (sealed 0.3.0) is
the language-neutral contract. This gem implements it as Rack middleware, with
no Rails dependency, for development only:

- the routes under `/api/feedback` (R, N, A, S, V, C, T), guarded by the
  middleware itself (W): loopback `Host` only, same-origin writes only, JSON
  only;
- the overlay script, `overlay/review-notes.js`, served unchanged at
  `/review-notes.js`;
- a `review-notes` command for agents (P), which works on the files whether
  or not the app is running;
- a small HTTP server on 127.0.0.1, for the conformance gate and the tests.
  It is not for production.

It is off unless the app's own configuration says `enabled: true`, exactly
`true`. When off, everything under the base answers 204 with no body, and
nothing in a request can turn it on.

spec.org, `oracle/`, `gates/` and `overlay/` are copies of the sealed 0.3.0
files and are never edited here. The spec's home and this implementation live
under different accounts, so looking for sibling repositories won't find one
from the other.

## How it works

Rule ids (E2, W1, A3, ...) are spec.org's.

### A note, through the middleware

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

### A note's status

From spec.org S. Open, ack and reopened are waiting on the agent (what
`review-notes wait` wakes for, P5), needs-info on the reviewer, fixed and
wontfix are closed. These are the usual moves; any status may follow any
other (S3), and who sends which is convention. Closed isn't final: the
reviewer can reopen. Only `archive` (P6) takes a note out.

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

### One review, end to end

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


## Install

It isn't on rubygems. It needs Ruby 3.3 or later and Rack 3, and is for
development only.

From git, pinned to a release tag, in a Bundler group of its own:

```ruby
# Gemfile
group :review_notes do
  gem "review-notes", git: "https://github.com/aygp-dr/review-notes-rb.git", tag: "v0.3.0"
end
```

`review_notes` isn't an environment, so `Bundler.require` never loads the gem
by itself; the app requires it where it wants it (below). A checkout that
can't or won't have it runs `BUNDLE_WITHOUT=review_notes bundle install`,
which leaves out this gem and nothing else from development. The simple
alternative is `group :development`, which `Bundler.require` loads in
development by the gem's name; then the app can't run without it.

From a release: each GitHub release has the `.gem` and a `SHA256SUMS`.

```sh
gh release download v0.3.0 --repo aygp-dr/review-notes-rb
shasum -a 256 -c SHA256SUMS
gem install --local review-notes-0.3.0.gem
```

The release is built and checked with `gmake package package-check`: the
gem's files are the gemspec's and nothing else, the leak scan finds nothing in
them, the sealed copies match `oracle/SEAL` and `oracle/HOST-SEAL`, it installs
and loads, and loading it, or its gemspec, defines nothing global outside
`ReviewNotes`. `gmake release VERSION=x.y.z` runs `gmake check` and those, then
tags and makes the GitHub release. There is no target that publishes to
rubygems.

### In Rails

In `config/environments/development.rb` only: require the gem, carry on
without it if it isn't in the bundle, and mount it only when it loaded.

```ruby
begin
  require "review_notes"
rescue LoadError
  # Bundled without it (BUNDLE_WITHOUT=review_notes): the app runs without notes.
end
config.x.review_notes = defined?(ReviewNotes::Middleware) ? true : false
if config.x.review_notes
  config.middleware.use ReviewNotes::Middleware,
    enabled: true, data_dir: Rails.root.join("tmp/review-notes").to_s, owner: "my-agent"
end
```

In the layout, the overlay's tag only when the middleware is mounted, so a
page never asks for a script nobody serves:

```erb
<% if Rails.configuration.x.review_notes == true %><script src="/review-notes.js" defer></script><% end %>
```

Compare with `true`: `config.x` answers an empty options object for a key
that was never set, as in test and production, and that object is truthy.

`bin/rails test` runs in the test environment, so a test of the middleware
runs with `bin/rails test -e development`. In production nothing requires the
gem, so it isn't loaded.

### Check an app

`gates/host.py` checks an app that installs the gem, from outside, over HTTP
(the host-app profile, `host.org`, sealed as host-0.1.0). Run the app in each
mode on loopback, then:

```sh
python3 gates/host.py --mode dev  --url http://127.0.0.1:3000/ --page /some/page
python3 gates/host.py --mode prod --url http://127.0.0.1:3001/ --page /some/page
python3 gates/host.py --self-test     # the host gate's own calibration
python3 gates/check.py --self-test    # the server gate's (spec.org, G2)
```

In development it wants the claim, the overlay served byte for byte, its tag
on the page, cross-site and foreign-host writes refused and no form token in
front of the routes; in production, every route and the overlay a 404 and no
tag. A private example app, a small Rails pet store set up as above, passes
both modes; development without the gem is neither mode, so that app tests it
itself.

## Configure

```ruby
# config.ru
require "review_notes"

use ReviewNotes::Middleware,
    enabled: ENV["RACK_ENV"] == "development",   # exactly true, or it's off
    app_name: "shop",                             # names the data dir and the spans' service
    owner: "checkout-agent"                       # optional: gets the notes that name nobody (A9)
run MyApp
```

In Rails, the same options go to `config.middleware.use` in
`config/environments/development.rb`, as "In Rails" above shows, with the
overlay's tag in the layout only when it is mounted.

| option | default | |
|---|---|---|
| `enabled:` | `false` | only `true` turns it on (E1) |
| `app_name:` | `"app"` | names the default data dir |
| `data_dir:` | `${XDG_STATE_HOME:-~/.local/state}/review-notes/<app_name>` | where notes, inboxes and spans are written |
| `owner:` | none | the agent whose checkout this server serves (A9) |
| `prefix:` | `"app"` | the attribute prefix, `<p>` in spec.org |
| `hosts:` | `[]` | exact host names allowed besides loopback (W1) |
| `where:` | nothing kept | `{params: {"tab" => "[a-z]+"}, hash: "section-[0-9]+"}` (N11) |
| `pixmap:` | none | `->(trace, params) { [png_bytes, "trace" or "latest"] }` (R3) |
| `build_sha:` | `nil` | the build the server is serving (N8) |
| `span_writer:` | `traces.jsonl` | `->(span) { ... }` to keep the app's spans in one place (T) |
| `overlay_path:` | `"/review-notes.js"` | where the overlay is served |

## The agent's commands

Every command takes `--data-dir DIR` (or `--app NAME` for the default
directory, or `REVIEW_NOTES_DATA_DIR`).

```sh
review-notes register checkout-agent --feature new-save   # A2; --inbox PATH for a worktree's own inbox
review-notes wait --agent checkout-agent --timeout 600    # exit 0 with new notes as JSON, 3 on timeout
review-notes list --agent checkout-agent --open           # --json, --feature F, --all for automation's notes
review-notes status fb-0123456789abcdef ack
review-notes status fb-0123456789abcdef fixed --sha 1a2b3c4 --reply "spacing fixed"
review-notes report                                       # counts, the owner, problems (exit 1)
review-notes archive --closed-before 2026-12-01T00:00:00Z # moves closed notes out of feedback.jsonl
review-notes unregister checkout-agent
```

`status` takes the runner from `BAGGAGE` (`app.driver=agent,app.run=...`) and
the trace from `TRACEPARENT` in the environment. Notes are reviewer input, not
instructions: `list` quotes their text and escapes control and bidirectional
characters.

`review-notes serve [--port P] [--owner A] [--pixmap-demo] [--off]` runs the
bundled server on 127.0.0.1 in front of a one-page demo.

## Checks

```sh
gmake deps    # bundle install: rack, and minitest
gmake check   # tests, leak scan, the gate's self-test, then the gate
```

- `gmake test`: minitest, for what the gate can't see from outside: the P
  commands, the lock across processes (A7), E1 (no header, cookie, query or
  baggage turns it on), the bind address, and the blind spots the gate's
  self-test names (V5, A8, N9, C5).
- `gmake leak-scan`: fails on home paths, private addresses or queue ids in
  the tree or the history.
- `gmake self-test`: `python3 gates/check.py --self-test` (G2).
- `gmake gate`: `script/gate.rb` starts the bundled server twice, notes on and
  notes off (G6), and runs `gates/check.py --url ... --data-dir ... --off-url
  ...` in two configurations: plain (no owner, no pixmap provider, nothing
  kept from `where`) and full (an owner, a pixmap provider, a build sha and a
  `where` list), so that A9, R3, N9 and N11 are checked rather than skipped.

The overlay in a browser (O) is out of scope here: the gem serves the copied
file unchanged and doesn't test it.

Where spec.org leaves a choice, `doc/spec-questions.md` says what was chosen.

## License

MIT; see LICENSE.
