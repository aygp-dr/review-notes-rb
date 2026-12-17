// The overlay in a browser (host.org D9): a note's history shows every entry,
// a route (S5) as "routed to <agent>", and an entry of a kind it doesn't
// know as a line of its own, never one that says only when.
//
//   node gates/overlay_check.mjs [--overlay overlay/review-notes.js] [--chrome chromium]
//   node gates/overlay_check.mjs --self-test
//
// It serves the overlay and a stub of the server's reads (R1 claim, V1 notes)
// on loopback, opens the page in headless Chromium, opens "Notes here" with a
// trusted click, and reads the thread. Node's standard library only; the
// browser is the one outside piece. Exit 0 pass, 1 fail, 2 couldn't check.
// --self-test runs it on the overlay as given, which must pass, and on a liar
// that labels history by status alone (the 0.2.0 overlay's bug), which must fail.
import { createServer } from "node:http";
import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const args = process.argv.slice(2);
const option = (name, fallback) => (args.includes(name) ? args[args.indexOf(name) + 1] : fallback);
const here = dirname(fileURLToPath(import.meta.url));
const overlayPath = option("--overlay", join(here, "..", "overlay", "review-notes.js"));
const chromeBin = option("--chrome", process.env.CHROME || "chromium");

const NOW = "2026-12-16T12:10:00Z";
const NOTES = {
  now: NOW, total: 1, skipped: 0,
  notes: [{
    id: "fb-00000000000000d9", time: "2026-12-16T12:00:00Z", kind: "bug", text: "D9 probe note", status: "fixed",
    for: { agent: "operator-d9" },
    history: [
      { status: "ack", time: "2026-12-16T12:01:00Z", agent: "worker-d9", reply: "handing it over" },
      { route: "operator-d9", time: "2026-12-16T12:02:00Z", agent: "worker-d9" },
      { status: "fixed", time: "2026-12-16T12:05:00Z", agent: "operator-d9", sha: "abc1234", reply: "done" },
      { time: "2026-12-16T12:06:00Z" },   // a kind of record this overlay doesn't know, with nothing else
    ],
  }],
};
const CLAIM = { spec: "0.4.0", targets: [], agents: ["worker-d9", "operator-d9"], caps: {} };
const PAGE = '<!DOCTYPE html><html><head><title>D9</title></head><body><p>D9 page</p><script src="/review-notes.js" defer></script></body></html>';

function serve(overlay) {
  const server = createServer((request, response) => {
    const url = new URL(request.url, "http://127.0.0.1");
    const send = (type, body) => { response.writeHead(200, { "Content-Type": type }); response.end(body); };
    if (url.pathname === "/") return send("text/html", PAGE);
    if (url.pathname === "/review-notes.js") return send("text/javascript", overlay);
    if (url.pathname === "/api/feedback") return send("application/json", JSON.stringify(url.searchParams.has("path") ? NOTES : CLAIM));
    response.writeHead(404); response.end();
  });
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve(server)));
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function browser() {
  const profile = mkdtempSync(join(tmpdir(), "rn-overlay-check-"));
  const child = spawn(chromeBin, ["--headless=new", "--no-first-run", "--no-default-browser-check",
    "--remote-debugging-address=127.0.0.1", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank"],
    { stdio: "ignore" });
  const portFile = join(profile, "DevToolsActivePort");
  for (let waited = 0; !existsSync(portFile) || !readFileSync(portFile, "utf8").includes("\n"); waited += 100) {
    if (waited > 20000 || child.exitCode !== null) throw new Error(`${chromeBin} didn't start`);
    await sleep(100);
  }
  const port = readFileSync(portFile, "utf8").split("\n")[0];
  const close = async () => {
    if (child.exitCode === null) {
      const exited = new Promise((resolve) => child.once("exit", resolve));
      child.kill();
      await exited;
    }
    rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  };
  return { port, close };
}

async function cdp(port) {
  const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
  const socket = new WebSocket(targets.find((target) => target.type === "page").webSocketDebuggerUrl);
  await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
  let sequence = 0;
  const pending = new Map();
  socket.onmessage = (event) => {
    const message = JSON.parse(event.data);
    if (!pending.has(message.id)) return;
    const { resolve, reject } = pending.get(message.id);
    pending.delete(message.id);
    if (message.error) reject(new Error(message.error.message)); else resolve(message.result);
  };
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    const id = ++sequence;
    pending.set(id, { resolve, reject });
    socket.send(JSON.stringify({ id, method, params }));
  });
  const evaluate = async (expression) => (await send("Runtime.evaluate", { expression, returnByValue: true })).result.value;
  return { send, evaluate, close: () => socket.close() };
}

// One run: the overlay's text in, failures out ([] is a pass).
async function check(overlay) {
  const server = await serve(overlay);
  const chrome = await browser();
  const page = await cdp(chrome.port);
  try {
    const shadow = `document.querySelector("review-notes-overlay")?.shadowRoot`;
    const until = async (expression, what) => {
      for (let waited = 0; waited < 15000; waited += 100) {
        if (await page.evaluate(`(() => { try { return !!(${expression}); } catch { return false; } })()`)) return;
        await sleep(100);
      }
      throw new Error(`timed out: ${what}`);
    };
    await page.send("Page.navigate", { url: `http://127.0.0.1:${server.address().port}/` });
    await until(`${shadow}.querySelector(".read")`, "the overlay's Notes here button");
    const [x, y] = await page.evaluate(`(() => { const box = ${shadow}.querySelector(".read").getBoundingClientRect(); return [box.x + box.width / 2, box.y + box.height / 2]; })()`);
    for (const type of ["mousePressed", "mouseReleased"]) {
      await page.send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
    }
    await until(`${shadow}.querySelectorAll(".thread li li").length === 4`, "four history entries");
    const lines = await page.evaluate(`[...${shadow}.querySelectorAll(".thread li li > p.about")].map((p) => p.textContent)`);
    const failures = [];
    lines.forEach((line, index) => {
      const said = line.split(", ").filter((part) => !/ ago$/.test(part)).join(", ");
      if (!said.trim()) failures.push(`D9 history entry ${index + 1} says only when: ${JSON.stringify(line)}`);
    });
    if (!/^routed to operator-d9\b/.test(lines[1] || "")) failures.push(`D9 the route reads ${JSON.stringify(lines[1])}, not "routed to operator-d9"`);
    if (!/\bby worker-d9\b/.test(lines[1] || "")) failures.push(`D9 the route doesn't name who routed it: ${JSON.stringify(lines[1])}`);
    return failures;
  } finally {
    page.close();
    await chrome.close();
    server.close();
  }
}

function liar(overlay) {
  const honest = /const happened = \(entry\) => [^;]+;/;
  if (!honest.test(overlay)) throw new Error("the self-test can't find happened() to plant its fault");
  return overlay.replace(honest, "const happened = (entry) => entry.status;");
}

try {
  const overlay = readFileSync(overlayPath, "utf8");
  if (args.includes("--self-test")) {
    const own = await check(overlay);
    const planted = await check(liar(overlay));
    const calibrated = own.length === 0 && planted.length > 0 && planted.every((line) => line.startsWith("D9"));
    console.log(`honest: ${own.length ? own.join("; ") : "pass"}`);
    console.log(`liar (route labelled by status alone): ${planted.length ? planted.join("; ") : "PASSED, which it must not"}`);
    console.log(calibrated ? "overlay check calibrated" : "overlay check NOT calibrated");
    process.exit(calibrated ? 0 : 1);
  }
  const failures = await check(overlay);
  for (const line of failures) console.log(line);
  console.log(failures.length ? "overlay check: FAIL" : "overlay check: pass (D9)");
  process.exit(failures.length ? 1 : 0);
} catch (error) {
  console.log(`overlay check: couldn't check: ${error.message}`);
  process.exit(2);
}
