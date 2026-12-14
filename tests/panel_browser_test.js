#!/usr/bin/env node
// Drives gui/panel.html in a real Chromium and checks what it looks like.
//
//   node tests/panel_browser_test.js
//
// The other panel suites stop at the HTTP API (`tests/panel_test.sh`) and the
// script under a stub DOM (`tests/panel_js_test.js`); neither proves the page
// draws, that the tabs switch, or that the card fits a phone. This does, by
// serving the panel from the built binary and talking to headless Chromium
// over `--remote-debugging-pipe`, so there is no HTTP port, no WebSocket and
// no npm package: node's own `child_process` and a JSON framing are enough.
//
// Skips (exit 0) when no Chromium-family browser is installed or the binary is
// not built, which is the CI case: a green run there still says nothing about
// the page's look.
"use strict";

const { spawn } = require("node:child_process");
const { existsSync, mkdirSync, mkdtempSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let pass = 0;
let fail = 0;
let skipped = 0;

function check(label, ok, detail) {
  if (ok) {
    console.log(`  PASS  ${label}`);
    pass += 1;
  } else {
    console.log(`  FAIL  ${label}${detail === undefined ? "" : ` (${detail})`}`);
    fail += 1;
  }
}

function skip(label) {
  console.log(`  SKIP  ${label}`);
  skipped += 1;
}

const browsers = [
  "brave-origin",
  "brave-browser",
  "brave",
  "chromium",
  "chromium-browser",
  "google-chrome",
  "google-chrome-stable",
  "microsoft-edge",
];

function findBrowser() {
  for (const name of browsers) {
    const which = require("node:child_process").spawnSync("sh", ["-c", `command -v ${name}`], {
      encoding: "utf8",
    });
    if (which.status === 0 && which.stdout.trim()) return which.stdout.trim();
  }
  return null;
}

// Minimal CDP client over the pipe pair Chromium gives us on fds 3 and 4.
// Messages are JSON separated by NUL bytes.
class Pipe {
  constructor(child) {
    this.toBrowser = child.stdio[3];
    this.fromBrowser = child.stdio[4];
    this.buffer = Buffer.alloc(0);
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Map();
    this.fromBrowser.on("data", (chunk) => this.read(chunk));
  }

  read(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    for (;;) {
      const end = this.buffer.indexOf(0);
      if (end === -1) return;
      const text = this.buffer.subarray(0, end).toString("utf8");
      this.buffer = this.buffer.subarray(end + 1);
      let message;
      try {
        message = JSON.parse(text);
      } catch {
        continue;
      }
      if (message.id !== undefined && this.pending.has(message.id)) {
        const { resolve, reject } = this.pending.get(message.id);
        this.pending.delete(message.id);
        if (message.error) reject(new Error(JSON.stringify(message.error)));
        else resolve(message.result);
      } else if (message.method) {
        const waiting = this.listeners.get(message.method) || [];
        for (const fn of waiting.splice(0)) fn(message.params);
      }
    }
  }

  send(method, params = {}, sessionId) {
    const id = this.nextId++;
    const payload = { id, method, params };
    if (sessionId) payload.sessionId = sessionId;
    this.toBrowser.write(JSON.stringify(payload) + "\0");
    return new Promise((resolve, reject) => this.pending.set(id, { resolve, reject }));
  }

  once(method) {
    return new Promise((resolve) => {
      if (!this.listeners.has(method)) this.listeners.set(method, []);
      this.listeners.get(method).push(resolve);
    });
  }
}

async function waitFor(label, fn, tries = 100) {
  for (let i = 0; i < tries; i += 1) {
    if (await fn()) return true;
    await sleep(100);
  }
  return false;
}

async function main() {
  const repo = join(__dirname, "..");
  const bin = join(repo, "zig-out", "bin", "voipdialer");
  const browser = findBrowser();

  if (!browser) {
    console.log("== skipping: no Chromium-family browser installed");
    return 0;
  }
  if (!existsSync(bin)) {
    console.log("== skipping: zig-out/bin/voipdialer is not built");
    return 0;
  }

  const tmp = mkdtempSync(join(tmpdir(), "voipdialer-browser-"));
  mkdirSync(join(tmp, "store"), { recursive: true });
  const port = 25098;
  writeFileSync(
    join(tmp, "dialer.toml"),
    `[server]
host = "127.0.0.1"
port = ${port}
register = false

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "${tmp}/store"
`,
  );

  const panel = spawn(bin, ["--config", join(tmp, "dialer.toml"), "panel"], {
    env: { ...process.env, VOIPDIALER_NO_BROWSER: "1" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let panelLog = "";
  panel.stdout.on("data", (d) => (panelLog += d));
  panel.stderr.on("data", (d) => (panelLog += d));

  let child = null;
  const cleanup = () => {
    try {
      child?.kill("SIGKILL");
    } catch {}
    try {
      panel.kill("SIGTERM");
    } catch {}
  };
  process.on("exit", cleanup);

  try {
    const served = await waitFor("panel url", () => /http:\/\/127\.0\.0\.1:\d+\/[0-9a-f]{32}\//.test(panelLog));
    const url = panelLog.match(/http:\/\/127\.0\.0\.1:\d+\/[0-9a-f]{32}\//)?.[0];

    console.log("== the panel is served ==");
    check("the page is served on a tokenised loopback URL", served, url || panelLog.slice(0, 120));
    if (!served) return 1;

    child = spawn(browser, [
      "--headless=new",
      "--no-sandbox",
      "--disable-gpu",
      "--disable-dev-shm-usage",
      "--remote-debugging-pipe",
      `--user-data-dir=${join(tmp, "profile")}`,
      "about:blank",
    ], { stdio: ["ignore", "ignore", "ignore", "pipe", "pipe"] });

    const cdp = new Pipe(child);
    const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
    await cdp.send("Page.enable", {}, sessionId);

    const evaluate = async (expression) => {
      const r = await cdp.send(
        "Runtime.evaluate",
        { expression, returnByValue: true, awaitPromise: true },
        sessionId,
      );
      if (r.exceptionDetails) throw new Error(`${expression} -> ${JSON.stringify(r.exceptionDetails)}`);
      return r.result.value;
    };
    const screenshot = async (name) => {
      const shot = await cdp.send("Page.captureScreenshot", { format: "png" }, sessionId);
      writeFileSync(join(tmp, `${name}.png`), Buffer.from(shot.data, "base64"));
    };

    console.log("== it loads in Chromium ==");
    const loaded = cdp.once("Page.loadEventFired");
    await cdp.send("Page.navigate", { url }, sessionId);
    await loaded;
    await waitFor("state", () => true, 12); // let the poll stream deliver state

    check("the document loaded", (await evaluate("document.title")) === "voipdialer", await evaluate("document.title"));
    check(
      "the header names the account and server",
      (await evaluate("document.querySelector('#card').innerText")).includes(`1001 · 127.0.0.1`),
    );
    check(
      "an unregistered dialer is shown as such",
      (await evaluate("document.querySelector('#card').innerText")).includes("not registered"),
    );
    check(
      "the dial pad has all twelve keys",
      (await evaluate("document.querySelectorAll('#pad button[data-key]').length")) === 12,
      await evaluate("document.querySelectorAll('#pad button[data-key]').length"),
    );

    console.log("== every tab switches and draws ==");
    for (const tab of ["dial", "contacts", "msgs", "calls", "setup"]) {
      const shown = await evaluate(`(() => {
        const button = document.querySelector('nav button[data-tab="${tab}"]');
        button.click();
        const visible = [...document.querySelectorAll('main section')]
          .filter(s => !s.classList.contains('hidden'))
          .map(s => s.id);
        return { active: button.classList.contains('on'), visible };
      })()`);
      check(
        `the ${tab} tab opens and hides the others`,
        shown.active && shown.visible.length === 1 && shown.visible[0] === `tab-${tab}`,
        JSON.stringify(shown),
      );
    }
    const inputValues = async () =>
      await evaluate("[...document.querySelectorAll('input')].map(i => i.value).join(',')");
    const filled = await waitFor(
      "the setup form",
      async () => (await inputValues()).includes(String(port)),
      50,
    );
    check(
      "the setup form shows the config the dialer was started with",
      filled,
      await inputValues(),
    );
    await screenshot("setup");
    await evaluate(`document.querySelector('[data-tab="dial"]').click()`);
    await screenshot("dial");

    console.log("== it fits a phone ==");
    for (const width of [320, 390, 412]) {
      await cdp.send(
        "Emulation.setDeviceMetricsOverride",
        { width, height: 844, deviceScaleFactor: 1, mobile: true },
        sessionId,
      );
      await waitFor("reflow", () => true, 3);
      const overflow = await evaluate(
        "document.documentElement.scrollWidth - document.documentElement.clientWidth",
      );
      check(`nothing overflows sideways at ${width}px`, overflow <= 0, `${overflow}px`);
    }
    await cdp.send(
      "Emulation.setDeviceMetricsOverride",
      { width: 390, height: 844, deviceScaleFactor: 1, mobile: true },
      sessionId,
    );
    await waitFor("reflow", () => true, 3);
    const phone = await evaluate(`(() => {
      const r = document.getElementById('card').getBoundingClientRect();
      return [Math.round(r.left), Math.round(r.width)];
    })()`);
    check("the card fills a phone-sized viewport", phone[0] === 0 && phone[1] === 390, JSON.stringify(phone));
    await screenshot("phone");

    console.log("== sizes back up ==");
    await cdp.send(
      "Emulation.setDeviceMetricsOverride",
      { width: 532, height: 900, deviceScaleFactor: 1, mobile: false },
      sessionId,
    );
    await waitFor("reflow", () => true, 3);
    const wide = await evaluate(`(() => {
      const r = document.getElementById('card').getBoundingClientRect();
      return [Math.round(r.width), Math.round(r.left)];
    })()`);
    check("a wide window keeps the card at its maximum width", wide[0] === 400 && wide[1] > 0, JSON.stringify(wide));

    console.log(`  (screenshots in ${tmp})`);
    await cdp.send("Browser.close").catch(() => {});
  } finally {
    cleanup();
  }
  return fail === 0 ? 0 : 1;
}

main()
  .then((code) => {
    console.log();
    console.log(`== ${pass} passed, ${fail} failed, ${skipped} skipped`);
    process.exit(fail === 0 ? 0 : 1);
  })
  .catch((err) => {
    console.log(`  FAIL  the run threw: ${err.message}`);
    console.log();
    console.log(`== ${pass} passed, ${fail + 1} failed, ${skipped} skipped`);
    process.exit(1);
  });
