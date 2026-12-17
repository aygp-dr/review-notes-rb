/* Review notes: the page's half of spec.org, section O. One file, no dependencies.

   <script src="/review-notes.js" defer></script>     optional: data-base="/api/feedback" data-key="`"

   The page may say more, before or after this loads. Each value can be a function, called when it is needed:
   window.reviewNotes = {
     runner: {driver: "human", run: "r1", agent: "name"},   // who is driving the page (O3)
     aboutTrace: "32 hex digits",                           // the trace of what is on screen; none rather than a guess (N3)
     flags: {flags: {"new-save": "on"}, overridden: ["new-save"]},   // N4
     build: "abc1234",                                      // the sha that this page was built from
     ran: {page: "main.5f3a9c.js"},                         // what this tab runs, from the script itself (N10, O8)
     pixmap: {"pane": "2"},                                 // parameters for the app's own screen capture
     prefix: "app"                                          // for the first request only; the server then says its own
   };
   Everything from the server is shown as text, never as HTML (C4). */
(() => {
  "use strict";
  const script = document.currentScript;
  const base = script?.dataset.base || "/api/feedback";
  const openKey = script?.dataset.key || "`";
  const IMAGE_LIMIT = 1000000;
  const SNAPSHOT_LIMIT = 16384;

  const setting = (name) => {
    const value = window.reviewNotes?.[name];
    try { if (value !== undefined) return typeof value === "function" ? value() : value; } catch { return undefined; }
    return name === "flags" ? metaFlags() : undefined;
  };

  /** O11: the page's flags from <meta name="review-notes-flags">, when its script sets none. */
  function metaFlags() {
    try {
      const parsed = JSON.parse(document.querySelector('meta[name="review-notes-flags"]')?.content || "null");
      return parsed && typeof parsed === "object" ? parsed : undefined;
    } catch { return undefined; }
  }

  // --- O3: every request says who made it, on which trace

  let trusted = false;
  let claim = { prefix: setting("prefix") || "app", targets: [], agents: [], caps: {}, owner: undefined };
  for (const type of ["pointerdown", "keydown"]) {
    window.addEventListener(type, (event) => { trusted ||= event.isTrusted; }, { capture: true, passive: true });
  }

  const hex = (size) => Array.from(crypto.getRandomValues(new Uint8Array(size)), (byte) => byte.toString(16).padStart(2, "0")).join("");

  function runner() {
    const own = setting("runner") || {};
    return {
      driver: own.driver || (trusted && navigator.webdriver === false ? "human" : "unknown"),
      run: own.run || `review-${new Date().toISOString().slice(0, 10)}`,
      agent: own.agent,
    };
  }

  function send(path, { trace = hex(16), ...options } = {}) {
    const { driver, run, agent } = runner();
    const members = [[`${claim.prefix}.driver`, driver], [`${claim.prefix}.run`, run], ["gen_ai.agent.name", agent]];
    return fetch(base + path, {
      ...options,
      cache: "no-store",
      credentials: "same-origin",
      referrerPolicy: "origin", // the address may hold what where leaves out (O8)
      headers: {
        ...options.headers,
        traceparent: `00-${trace}-${hex(8)}-01`,
        baggage: members.filter(([, value]) => value).map(([key, value]) => `${key}=${encodeURIComponent(value)}`).join(","),
      },
    });
  }

  function aboutTrace() {
    const said = setting("aboutTrace") ?? document.querySelector('meta[name="traceparent"]')?.content.split("-")[1];
    return /^(?!0{32})[0-9a-f]{32}$/.test(said || "") ? said : undefined;
  }

  // --- small DOM helpers; text only ever goes in as text

  function make(tag, attributes = {}, ...children) {
    const element = document.createElement(tag);
    for (const [key, value] of Object.entries(attributes)) {
      if (key.startsWith("on")) element.addEventListener(key.slice(2), value);
      else if (value === true) element.setAttribute(key, "");
      else if (value !== false && value !== undefined) element.setAttribute(key, value);
    }
    element.append(...children);
    return element;
  }

  const STYLE = `
    :host { all: initial; }
    * { box-sizing: border-box; font: 14px/1.4 system-ui, sans-serif; }
    .bar, .panel, .hint { position: fixed; z-index: 2147483647; color: #1b1b1b; }
    .panel, .hint { background: #fff; border: 1px solid #767676; }
    .bar { right: 12px; bottom: 12px; display: flex; gap: 6px; }
    .bar button { margin: 0; padding: 6px 12px; background: #fff; border-radius: 4px; }
    /* from the top, so that a list that loads below the buttons never moves them */
    .panel { right: 12px; top: 12px; width: min(380px, calc(100vw - 24px)); max-height: calc(100vh - 24px); overflow: auto; padding: 12px; border-radius: 6px; box-shadow: 0 4px 18px rgb(0 0 0 / .3); }
    .panel.wide { width: min(820px, calc(100vw - 24px)); }
    .badge { position: fixed; z-index: 2147483647; left: 12px; bottom: 12px; padding: 3px 8px; border-radius: 4px; background: rgb(255 255 255 / .92); border: 1px solid #767676; color: #1b1b1b; font: 12px/1.4 ui-monospace, monospace; max-width: calc(100vw - 24px); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .hint { left: 50%; top: 12px; transform: translateX(-50%); padding: 6px 12px; border-radius: 4px; max-width: calc(100vw - 24px); }
    .shield { position: fixed; inset: 0; z-index: 2147483645; cursor: crosshair; }
    .mark { position: fixed; z-index: 2147483646; pointer-events: none; outline: 2px solid #b3005e; background: rgb(179 0 94 / .1); }
    h2 { font-size: 15px; font-weight: 600; margin: 0 0 8px; }
    label, fieldset { display: block; margin: 0 0 8px; padding: 0; border: 0; }
    legend { padding: 0; }
    fieldset label { display: inline-block; margin: 0 12px 0 0; }
    textarea, select { display: block; width: 100%; color: inherit; background: #fff; border: 1px solid #767676; border-radius: 3px; padding: 4px; }
    textarea { min-height: 90px; resize: vertical; }
    .answer { margin-top: 6px; } .answer textarea { min-height: 3em; } .answer button { margin-top: 4px; }
    button { color: inherit; background: #f1f1f1; border: 1px solid #767676; border-radius: 3px; padding: 5px 10px; margin: 0 6px 0 0; cursor: pointer; }
    button.main { color: #fff; background: #8f004b; border-color: #8f004b; }
    button[aria-pressed=true] { outline: 2px solid #8f004b; }
    :focus-visible { outline: 3px solid #005fcc; outline-offset: 1px; }
    .about { margin: 0 0 8px; overflow-wrap: anywhere; color: #444; }
    .problem { color: #a30000; }
    .thread { margin: 12px 0 0; padding: 8px 0 0; border-top: 1px solid #767676; }
    .thread ul { list-style: none; margin: 0; padding: 0; }
    .thread li { margin: 0 0 8px; padding: 0 0 0 8px; border-left: 3px solid #767676; overflow-wrap: anywhere; }
    .thread li li { margin: 4px 0 0; }
    .thread .words { margin: 0; white-space: pre-wrap; }
    canvas { display: block; max-width: 100%; max-height: 50vh; margin: 0 0 8px; border: 1px solid #767676; touch-action: none; cursor: crosshair; }`;

  // --- what the note is about

  /** A selector that finds only this element, or the closest that fits the limit. */
  function selectorOf(element) {
    const parts = [];
    for (let node = element; node && node.nodeType === Node.ELEMENT_NODE; node = node.parentElement) {
      const id = node.id && `#${CSS.escape(node.id)}`;
      if (id && document.querySelectorAll(id).length === 1) { parts.unshift(id); break; }
      const twins = node.parentElement ? [...node.parentElement.children].filter((other) => other.localName === node.localName) : [];
      parts.unshift(CSS.escape(node.localName) + (twins.length > 1 ? `:nth-of-type(${twins.indexOf(node) + 1})` : ""));
    }
    while ([...parts.join(" > ")].length > (claim.caps.selector || 512) && parts.length > 1) parts.shift();
    return parts.join(" > ");
  }

  function aboutElement(element) {
    const { x, y, width, height } = element.getBoundingClientRect();
    return {
      target: "dom",
      selector: selectorOf(element),
      rect: { x, y, width, height },
      // the server cuts to the limit, and counts code points; this only keeps a huge element off the wire
      snapshot: element.outerHTML.slice(0, 2 * SNAPSHOT_LIMIT).replace(/[\ud800-\udbff]$/, ""),
    };
  }

  // --- the overlay

  /** O9: which checkout this page is served from, as the claim says (R1 identity), with the page's flags and build. */
  function whereAmI() {
    const identity = claim.identity;
    if (!identity) return null;
    const flags = setting("flags")?.overridden || [];
    const parts = [identity.worktree, identity.branch, identity.agent, flags.length ? `ff ${flags.join(",")}` : "", setting("build")]
      .filter((part) => typeof part === "string" && part);
    return make("div", { class: "badge", role: "status", title: `${identity.org}/${identity.repo}` }, parts.join(" · "));
  }

  async function install() {
    if (setting("runner")?.driver === "bombadil") return; // O4
    const answer = await send("").catch(() => null);
    if (answer?.status !== 200) return; // O1: a server with notes off answers 204
    claim = { ...claim, ...(await answer.json()) };

    const host = make("review-notes-overlay");
    const root = host.attachShadow({ mode: "open" });
    const sheet = new CSSStyleSheet(); // not a <style>, which a page's style-src would block
    sheet.replaceSync(STYLE);
    root.adoptedStyleSheets = [sheet];
    const control = make("button", { class: "control", type: "button", "aria-keyshortcuts": openKey, onclick: () => start() }, "Review note");
    const reader = make("button", { class: "read", type: "button", onclick: () => read() }, "Notes here");
    const bar = make("div", { class: "bar" }, reader, control);
    const badge = whereAmI();
    root.append(...[badge, bar].filter(Boolean));
    document.body.append(host);

    let stop = null; // ends the current step
    let returnTo = null;
    let draft = "";

    function show(end, ...elements) {
      stop?.();
      root.replaceChildren(...[badge, ...elements].filter(Boolean));
      stop = end || (() => {});
    }

    function close() {
      stop?.();
      stop = null;
      root.replaceChildren(...[badge, bar].filter(Boolean));
      (returnTo?.isConnected ? returnTo : control).focus?.({ preventScroll: true });
      returnTo = null;
    }

    const isTyping = (event) => {
      const target = event.composedPath()[0];
      return target instanceof HTMLElement && (target.isContentEditable || target.matches("input, textarea, select"));
    };

    window.addEventListener("keydown", (event) => {
      if (stop && event.key === "Escape") {
        event.preventDefault();
        event.stopImmediatePropagation();
        close();
      } else if (!stop && event.key === openKey && !event.repeat && !event.ctrlKey && !event.metaKey && !event.altKey && !isTyping(event)) {
        event.preventDefault();
        start();
      }
    }, true);
    // keys typed into a note aren't the page's shortcuts
    for (const type of ["keydown", "keyup", "keypress"]) host.addEventListener(type, (event) => event.stopPropagation());

    function start() {
      returnTo ||= document.activeElement !== host && document.activeElement !== document.body ? document.activeElement : null;
      if (!claim.targets.includes("pixmap")) return pick();
      const about = aboutTrace();
      const element = make("button", { type: "button", class: "main", onclick: pick }, "An element");
      show(null, panel("What is the note about?",
        make("p", { class: "about" }, about ? "" : "This page hasn't said which trace it shows, so its screen can't be captured."),
        element,
        make("button", { type: "button", disabled: !about, onclick: () => capture(about) }, "The screen"),
        cancelButton()));
      element.focus();
    }

    // --- O6: what became of the notes for this route. Only the thread's own elements ever change in a refresh.

    let refresh = null; // loads the thread that is shown, if one is

    function ago(from, now) {
      const minutes = Math.max(0, Math.round((Date.parse(now) - Date.parse(from)) / 60000));
      if (Number.isNaN(minutes)) return "an unknown time";
      if (minutes < 1) return "less than a minute";
      const [count, unit] = minutes < 60 ? [minutes, "minute"] : minutes < 2880 ? [Math.round(minutes / 60), "hour"] : [Math.round(minutes / 1440), "day"];
      return `${count} ${unit}${count === 1 ? "" : "s"}`;
    }

    // V2: a history entry is a status or a route (S5); a kind this overlay doesn't know still gets a line
    const happened = (entry) => typeof entry.status === "string" ? entry.status
      : typeof entry.route === "string" ? `routed to ${entry.route}` : "changed";

    function noteItem({ id, time, kind, text, status, history }, now, answering) {
      // reopening is the reviewer's side of the thread, so it isn't an answer
      const answer = history.findLast((entry) => entry.status !== "reopened");
      return make("li", {},
        make("p", { class: "about" }, `${status}: ${kind}, filed ${ago(time, now)} ago. `
          + (answer ? `Last answered ${ago(answer.time, now)} ago.` : `No reply yet, after ${ago(time, now)}.`)),
        make("p", { class: "words" }, text),
        ...(history.length ? [make("ul", {}, ...history.map((entry) => make("li", {},
          make("p", { class: "about" }, [happened(entry), entry.sha && `in ${entry.sha}`, entry.agent && `by ${entry.agent}`, `${ago(entry.time, now)} ago`].filter(Boolean).join(", ")),
          ...(entry.reply ? [make("p", { class: "words" }, entry.reply)] : []))))] : []),
        ...(ANSWERABLE.includes(status) ? [answering(id)] : []));
    }

    // O7: the reviewer's side of a thread is a reopening with a reply
    const ANSWERABLE = ["needs-info", "fixed", "wontfix"];

    function thread() {
      const said = make("p", { class: "about", role: "status" }, "Loading notes.");
      const list = make("ul");
      const region = make("section", { class: "thread", "aria-label": "Notes on this page" }, said, list);
      const answers = new Map(); // note id -> its answer form, kept across refreshes with whatever is in it
      let latest = 0;

      function answering(id) {
        if (answers.has(id)) return answers.get(id);
        const field = make("textarea", { rows: 2, maxlength: claim.caps.reply || 2000, "aria-label": "Your answer" });
        const told = make("p", { class: "about", role: "status" });
        let sending = false; // not button.disabled, which would take the focus away
        const button = make("button", { type: "button", onclick: async () => {
          if (sending) return;
          if (!field.value.trim()) {
            told.textContent = "Write an answer first.";
            return;
          }
          sending = true;
          button.setAttribute("aria-busy", "true");
          let answer;
          let result;
          try {
            answer = await send(`/${encodeURIComponent(id)}`, { method: "POST", headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ status: "reopened", reply: field.value }) });
            result = await answer.json();
          } catch {
            result = null;
          }
          sending = false;
          button.removeAttribute("aria-busy");
          if (answer?.status !== 200) {
            told.textContent = `The answer wasn't taken: ${result?.error?.message || (answer ? `the server answered ${answer.status}` : "the server didn't answer")}.`;
            return;
          }
          answers.delete(id);
          refresh();
        } }, "Send answer");
        const form = make("div", { class: "answer" }, field, button, told);
        answers.set(id, form);
        return form;
      }

      refresh = async () => {
        const turn = latest += 1;
        let read = null;
        try {
          const answer = await send(`?${new URLSearchParams({ path: location.pathname })}`);
          if (answer.status !== 200) throw new Error();
          read = await answer.json();
        } catch {
          read = null;
        }
        if (turn !== latest || !region.isConnected) return; // a later refresh, or the panel is gone
        // From here on nothing waits, so the answer being written, its text, focus and caret, is moved and put back whole.
        const active = root.activeElement;
        const selection = active instanceof HTMLTextAreaElement ? [active.selectionStart, active.selectionEnd] : null;
        let items = [];
        let summary = "Couldn't load notes.";
        if (read) {
          const { now, total, skipped, notes } = read;
          const open = new Set(notes.filter((entry) => ANSWERABLE.includes(entry.status)).map((entry) => entry.id));
          for (const id of answers.keys()) if (!open.has(id)) answers.delete(id);
          items = notes.map((entry) => noteItem(entry, now, answering));
          summary = (total ? `${total} ${total === 1 ? "note" : "notes"} on this page` : "No notes on this page")
            + (total > notes.length ? `, the first ${notes.length} shown.` : ".")
            + (skipped ? ` ${skipped} stored ${skipped === 1 ? "line" : "lines"} couldn't be read, so some may be missing.` : "");
        }
        if (said.textContent !== summary) said.textContent = summary;
        list.replaceChildren(...items);
        if (active?.isConnected && root.activeElement !== active) {
          active.focus({ preventScroll: true });
          if (selection) active.setSelectionRange(...selection);
        }
      };
      return region;
    }

    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible" && root.querySelector(".thread")) refresh();
    });

    function read() {
      const done = cancelButton("Close");
      show(null, panel("Notes on this page", done, thread()));
      done.focus();
      refresh();
    }

    const panel = (title, ...children) => make("div", { class: "panel", role: "dialog", "aria-label": title }, make("h2", {}, title), ...children);
    const cancelButton = (label = "Cancel") => make("button", { type: "button", onclick: close }, label);

    // --- O2, O5: picking. A shield takes every pointer event, so the page's element never gets one.

    function pick() {
      let current = null;
      const mark = make("div", { class: "mark" });
      const hint = make("div", { class: "hint", role: "status" }, "Click an element, or move with the arrow keys and press Enter. Escape cancels.");
      const shield = make("div", { class: "shield" });
      const name = (element) => element.localName + (element.id ? `#${element.id}` : "");

      function choose(element) {
        if (!element || element === host || !(element instanceof Element)) return;
        current = element;
        const { x, y, width, height } = element.getBoundingClientRect();
        Object.assign(mark.style, { left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` });
      }
      const under = (event) => document.elementsFromPoint(event.clientX, event.clientY).find((element) => element !== host);
      const swallow = (event) => { event.preventDefault(); event.stopPropagation(); };
      const take = () => current && write(aboutElement(current), name(current));

      shield.addEventListener("pointermove", (event) => choose(under(event)));
      for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "dblclick", "auxclick", "contextmenu", "touchstart", "touchend"]) {
        shield.addEventListener(type, swallow, { passive: false });
      }
      shield.addEventListener("click", (event) => { swallow(event); choose(under(event)); take(); });

      const beside = (element, step) => {
        let other = element[step];
        while (other && (other === host || !other.getClientRects().length)) other = other[step];
        return other;
      };
      const inside = (element) => [...element.children].find((child) => child !== host && child.getClientRects().length);
      const moves = {
        ArrowUp: () => current.parentElement !== document.documentElement && current.parentElement,
        ArrowDown: () => inside(current),
        ArrowLeft: () => beside(current, "previousElementSibling"),
        ArrowRight: () => beside(current, "nextElementSibling"),
      };
      const keys = (event) => {
        if (event.key === "Escape") return; // handled above
        event.preventDefault();
        event.stopImmediatePropagation();
        if (event.key === "Enter") return take();
        choose(moves[event.key]?.());
        if (moves[event.key]) {
          current.scrollIntoView({ block: "nearest", inline: "nearest" });
          choose(current);
          hint.textContent = `${name(current)}. Enter picks it, Escape cancels.`;
        }
      };
      const keyup = (event) => { event.preventDefault(); event.stopImmediatePropagation(); };
      window.addEventListener("keydown", keys, true);
      window.addEventListener("keyup", keyup, true);
      show(() => {
        window.removeEventListener("keydown", keys, true);
        window.removeEventListener("keyup", keyup, true);
      }, shield, mark, hint);
      choose(returnTo || inside(document.body) || document.body);
    }

    // --- the app's own picture of the screen. It and the note go on one trace, so the server can pair them (N9).

    async function capture(about) {
      const trace = hex(16);
      const params = setting("pixmap") || {};
      let image = null;
      let problem = "";
      try {
        const answer = await send(`/capture?${new URLSearchParams({ trace: about, ...params })}`, { trace });
        if (answer.ok) image = await createImageBitmap(await answer.blob());
        else problem = "There is no picture of this screen, so the note will have none.";
      } catch {
        problem = "The picture didn't load, so the note will have none.";
      }
      write({ target: "pixmap", pixmap: params, about_trace: about }, "the screen", { trace, image, problem });
    }

    function drawing(image) {
      const canvas = make("canvas", { width: image.width, height: image.height, role: "img", "aria-label": "The captured screen. Drawing on it is optional." });
      const brush = canvas.getContext("2d");
      const strokes = [];
      let tool = "pen";
      let stroke = null;
      const limits = { strokes: claim.caps.strokes || 200, points: claim.caps.points || 5000 };

      function paint() {
        brush.drawImage(image, 0, 0);
        brush.strokeStyle = brush.fillStyle = "#e6007a";
        brush.lineWidth = Math.max(2, image.width / 300);
        brush.lineJoin = brush.lineCap = "round";
        for (const { tool: kind, points } of stroke ? [...strokes, stroke] : strokes) {
          const [first, ...rest] = points.map(([x, y]) => [x * image.width, y * image.height]);
          brush.beginPath();
          if (kind === "box" && rest.length) brush.rect(...first, rest[0][0] - first[0], rest[0][1] - first[1]);
          else { brush.moveTo(...first); for (const point of rest.length ? rest : [first]) brush.lineTo(...point); }
          brush.stroke();
        }
      }
      const at = (event) => {
        const box = canvas.getBoundingClientRect();
        const part = (value) => Math.min(1, Math.max(0, value));
        return [part((event.clientX - box.x) / box.width), part((event.clientY - box.y) / box.height)];
      };
      canvas.addEventListener("pointerdown", (event) => {
        if (strokes.length >= limits.strokes) return;
        canvas.setPointerCapture(event.pointerId);
        stroke = { tool, points: [at(event)] };
        paint();
      });
      canvas.addEventListener("pointermove", (event) => {
        if (!stroke) return;
        const used = strokes.reduce((total, { points }) => total + points.length, stroke.points.length);
        if (stroke.tool === "box") stroke.points[1] = at(event);
        else if (used < limits.points - 1) stroke.points.push(at(event));
        paint();
      });
      for (const type of ["pointerup", "pointercancel"]) {
        canvas.addEventListener(type, () => {
          if (stroke && (stroke.tool === "pen" || stroke.points.length === 2)) strokes.push(stroke);
          stroke = null;
          paint();
        });
      }
      const tools = ["pen", "box"].map((kind) => make("button", {
        type: "button", "aria-pressed": String(kind === tool),
        onclick: () => { tool = kind; tools.forEach((button, index) => button.setAttribute("aria-pressed", String(["pen", "box"][index] === kind))); },
      }, kind === "pen" ? "Pen" : "Box"));
      const undo = make("button", { type: "button", onclick: () => { strokes.pop(); paint(); } }, "Undo");
      paint();
      return { elements: [canvas, make("p", {}, ...tools, undo)], strokes, image: () => canvas.toDataURL("image/png") };
    }

    // --- the note

    /** Who A3 would pick for a note with no "for" from this page: rule 3 on the page's overridden flags, else the owner. */
    function routedTo() {
      const overridden = setting("flags")?.overridden || [];
      const matched = claim.agents.filter((entry) => entry.features.some((feature) => overridden.includes(feature)));
      if (matched.length === 1) return matched[0].agent;
      if (claim.owner && claim.agents.some((entry) => entry.agent === claim.owner)) return claim.owner;
      return null;
    }

    /**
     * O10: one plain choice, the rest folded away. On a worktree's page (the claim names its agent),
     * that agent, selected and labelled with its branch; else "whoever it concerns" (no "for": A3
     * decides). Then the operator, for a note that isn't about the work under way; then the others.
     */
    function whoFor() {
      const identity = claim.identity || {};
      const option = (value, label, selected = false) => make("option", { value: value ? JSON.stringify(value) : "", ...(selected ? { selected: "" } : {}) }, label);
      const working = identity.agent;
      const operator = identity.operator && identity.operator !== working ? identity.operator : null;
      const routed = routedTo();
      const first = working
        ? option({ agent: working }, identity.branch ? `${working} (${identity.branch})` : working, true)
        : option(null, routed ? `Whoever it concerns: ${routed}` : "Whoever it concerns: nobody yet (unrouted)");
      const shown = new Set([working, operator].filter(Boolean));
      const others = claim.agents.map((entry) => entry.agent).filter((agent) => !shown.has(agent));
      const features = [...new Set(claim.agents.flatMap((entry) => entry.features))].sort();
      const group = (label, kind, names) => names.length
        ? [make("optgroup", { label }, ...names.map((item) => option({ [kind]: item }, item)))] : [];
      return make("select", {},
        first,
        ...(operator ? [option({ agent: operator }, `Operator: ${operator}, not about this work`)] : []),
        ...(working ? [option(null, routed ? `Whoever it concerns: ${routed}` : "Whoever it concerns")] : []),
        ...group("Other agents", "agent", others),
        ...group("Features", "feature", features));
    }

    async function write(about, name, { trace, image, problem } = {}) {
      const text = make("textarea", { required: true, maxlength: claim.caps.text || 4000, oninput: () => { draft = text.value; } });
      text.value = draft;
      const kinds = ["bug", "feature"].map((kind) => make("input", { type: "radio", name: "kind", value: kind, checked: kind === "bug" }));
      const target = whoFor();
      const sketch = image && drawing(image);
      const said = make("p", { class: "about problem", role: "alert" }, problem || "");
      const submit = make("button", { type: "submit", class: "main" }, "Send note");
      const form = make("form", { onsubmit: async (event) => {
        event.preventDefault();
        if (!text.value.trim()) { said.textContent = "Write something first."; return text.focus(); }
        submit.disabled = true;
        said.textContent = "";
        await post(note(about, text.value, kinds.find((input) => input.checked).value, target.value, sketch), trace, said);
        submit.disabled = false;
      } },
      make("p", { class: "about" }, `About ${name}`),
      ...(sketch?.elements || []),
      make("label", {}, "Note", text),
      make("fieldset", {}, make("legend", {}, "Kind"), make("label", {}, kinds[0], " Bug"), make("label", {}, kinds[1], " Feature")),
      make("label", {}, "For", target),
      said, submit, cancelButton());
      const dialog = panel("Review note", form, thread());
      if (sketch) dialog.classList.add("wide");
      show(null, dialog);
      text.focus({ preventScroll: true });
      refresh();
      // who is registered may have changed since the page loaded (A2)
      const fresh = await send("").then((answer) => (answer.status === 200 ? answer.json() : null)).catch(() => null);
      if (fresh && target.isConnected && !target.value) {
        claim = { ...claim, owner: undefined, ...fresh };
        target.replaceChildren(...whoFor().childNodes);
      }
    }

    // --- O8: what ran, and where on the route

    const RAN_PART = /^[A-Za-z0-9._-]{1,64}$/, RAN_ID = /^[A-Za-z0-9._+-]{1,128}$/;
    function ran() {
      const parts = setting("ran");
      if (!parts || typeof parts !== "object" || Array.isArray(parts)) return undefined;
      const entries = Object.entries(parts).filter(([part]) => part !== "server");
      const fine = entries.length <= 8 && entries.every(([part, id]) => RAN_PART.test(part) && typeof id === "string" && RAN_ID.test(id));
      return fine && entries.length ? Object.fromEntries(entries) : undefined; // never made up, never half sent
    }

    const whole = (pattern, value) => {
      try { return new RegExp(`^(?:${pattern})$`).test(value); } catch { return false; }
    };
    const short = (value) => [...value].length <= 512;
    function where() {
      const fragment = location.hash.slice(1);
      if (!location.search && !fragment) return undefined;
      const allowed = claim.where?.params || {};
      const params = {}, seen = new Set();
      let dropped = 0;
      for (const [name, value] of new URLSearchParams(location.search)) {
        const keep = !seen.has(name) && Object.hasOwn(allowed, name) && short(name) && short(value)
          && Object.keys(params).length < 32 && whole(allowed[name], value);
        if (keep) params[name] = value; else dropped += 1;
        seen.add(name);
      }
      const found = { params };
      if (fragment) {
        if (claim.where?.hash && short(fragment) && whole(claim.where.hash, fragment)) found.hash = fragment; else dropped += 1;
      }
      found.dropped = Math.min(dropped, 10000);
      return found;
    }

    function note(about, text, kind, target, sketch) {
      const { flags, overridden } = setting("flags") || {};
      const build = setting("build");
      const body = { text, kind, path: location.pathname, about_trace: aboutTrace(), ...about };
      if (target) body.for = JSON.parse(target);
      if (flags) Object.assign(body, { flags, flags_overridden: overridden || [] });
      if (build) body.page_build = { sha: build };
      const parts = ran(), place = where();
      if (parts) body.ran = parts;
      if (place) body.where = place;
      if (sketch?.strokes.length) {
        body.strokes = sketch.strokes;
        const annotated = sketch.image();
        if (annotated.length * 0.75 < IMAGE_LIMIT) body.image = annotated; // the strokes say the same without it
      }
      return body;
    }

    async function post(body, trace, said) {
      let answer;
      let result;
      try {
        answer = await send("", { method: "POST", trace, headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
        result = await answer.json();
      } catch {
        result = null;
      }
      if (!said.isConnected) return; // cancelled meanwhile
      if (answer?.status !== 201) {
        said.textContent = `The note wasn't taken: ${result?.error?.message || (answer ? `the server answered ${answer.status}` : "the server didn't answer")}.`;
        return;
      }
      draft = "";
      const done = cancelButton("Close");
      show(null, panel(result.delivered.length ? "Note sent" : "Nobody received this note",
        make("p", { class: "about", role: "status" }, result.delivered.length
          ? `${result.delivered.join(", ")} received it.`
          : "It is stored, but no registered agent matched it."),
        make("p", { class: "about" }, result.id), done, thread()));
      done.focus();
      refresh();
    }
  }

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", install, { once: true });
  else install();
})();
