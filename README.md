[![GitHub release](https://img.shields.io/github/v/release/aygp-dr/review-notes-rb)](https://github.com/aygp-dr/review-notes-rb/releases) [![License](https://img.shields.io/github/license/aygp-dr/review-notes-rb)](LICENSE) ![Ruby >= 3.3](https://img.shields.io/badge/ruby-%3E%3D%203.3-CC342D) ![Rack 3](https://img.shields.io/badge/rack-3-555555) [![spec 0.4.0](https://img.shields.io/badge/spec-0.4.0-blue)](spec.org) ![not on RubyGems](https://img.shields.io/badge/rubygems-not%20published-lightgrey)

# review-notes (Ruby)

Rack middleware that lets a reviewer pin notes on a running app in
development and sends each one to the coding agent working in that checkout.
It implements the review-notes spec 0.4.0, for review; it isn't maintained.

## What it does

A reviewer pins a note to an element of the dev app; the note reaches the
agent on that worktree, which answers it in place or routes it to the
operator on main. It borrows from
[annotation systems](https://wal.sh/research/annotation-systems/) (an anchor
on the page, a thread and a status per note), aimed at a coding agent rather
than a reader: the notes are records in the checkout's data dir, a
[context surface](https://wal.sh/research/context-surfaces/) the reviewer and
the agent share, and the agent gets them on a declared channel rather than
pasted into its chat
([agent-legible environments](https://wal.sh/research/2026-agent-legible-environments/)).

## Notes in a feature worktree

<img src="doc/images/notes-feature-worktree.png" width="600" alt="A pet shop's home page in development with the panel &quot;Notes on this page&quot; open. One note asks whether the shop opens on public holidays. Its thread: ack by home-page, handing it to the operator because the footer is the shared layout on main; routed to petstore-dev; ack by petstore-dev; fixed in 4b7e21c with a reply. A badge in the bottom-left corner reads &quot;home-page · agent/home-page · home-page · ff home-v2 · 43a54f0&quot;.">

The note went to the agent on `agent/home-page`, which handed it to the
operator on main; the fix came back with its commit. The badge names the
worktree, branch, agent, overridden flag and build.

## Why it helps

- Feedback lands with the agent and branch it concerns, with no copying into
  a chat.
- Notes are files: an agent waits on them (`review-notes wait`), answers
  with a command, and needs the app running for neither.
- The thread stays on the page, so the reviewer sees the answer, and the
  commit, where they asked.
- Development only: off unless enabled, never loaded in production.

## Install

Ruby 3.3+, Rack 3; not on RubyGems. Development only and off unless enabled:
see the [reference](doc/REFERENCE.md#scope-and-safety). In a Rails app:

1. **Gemfile**, in a group of its own:

   ```ruby
   group :review_notes do
     gem "review-notes", git: "https://github.com/aygp-dr/review-notes-rb.git", tag: "v0.4.1"
   end
   ```

2. **`config/environments/development.rb`**:

   ```ruby
   begin
     require "review_notes"
   rescue LoadError
     # bundled without it: the app runs without notes
   end
   config.x.review_notes = defined?(ReviewNotes::Middleware) ? true : false
   if config.x.review_notes
     config.middleware.use ReviewNotes::Middleware, enabled: true, owner: "my-agent"
   end
   ```

3. **The layout**, only when mounted:

   ```erb
   <% if Rails.configuration.x.review_notes == true %><script src="/review-notes.js" defer></script><% end %>
   ```

4. **`AGENTS.md`**: add [doc/agents-guide.md](doc/agents-guide.md), so every
   agent in a checkout runs the same loop.

## Reference

[doc/REFERENCE.md](doc/REFERENCE.md): scope and safety (off means 204, the
Host and Origin guards), configuration, the identity and data dirs, the
agent's commands, routing, the page's flags, the conformance gates, checks
and the release. The contract is [spec.org](spec.org); choices it leaves open
are in [doc/spec-questions.md](doc/spec-questions.md).

## License

MIT; see LICENSE.
