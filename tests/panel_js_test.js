#!/usr/bin/env node
// Checks the browser panel's JavaScript without a browser.
//
//   node tests/panel_js_test.js
//
// The page carries one inline script and no test framework, so this reads
// `gui/panel.html`, parses the script, checks that every element id it reaches
// for exists in the markup, and runs the rendering functions against a stub DOM:
// the contact paging that keeps a 40000-entry directory from building 40000
// rows, the inbox and one open thread,
// the calls list, the transcript under it and the words a search marked, and
// the settings form's rebuild guard.
// `tests/panel_test.sh` covers the HTTP API and `tests/gui_smoke.sh` the QML
// panel; neither loads this file, which is why it is checked here.
"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

let pass = 0;
let fail = 0;

function check(label, ok, detail) {
  if (ok) {
    pass += 1;
    console.log("  PASS  " + label);
  } else {
    fail += 1;
    console.log("  FAIL  " + label + (detail ? " (" + detail + ")" : ""));
  }
}

const htmlPath = path.join(__dirname, "..", "gui", "panel.html");
const html = fs.readFileSync(htmlPath, "utf8");

const blocks = [...html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
check("the page has exactly one inline script", blocks.length === 1, `${blocks.length} found`);
const script = blocks.join("\n");

console.log("== the script parses ==");
try {
  new vm.Script(script, { filename: "panel.html" });
  check("it parses as JavaScript", true);
} catch (e) {
  check("it parses as JavaScript", false, e.message);
}

console.log("== every element the script reaches for exists ==");
const ids = new Set([...html.matchAll(/\bid="([^"]+)"/g)].map((m) => m[1]));
const wanted = [...new Set([...script.matchAll(/\$\("#([^"]+)"\)/g)].map((m) => m[1]))];
const missing = wanted.filter((id) => !ids.has(id));
check(
  `${wanted.length} referenced ids all exist in the markup`,
  wanted.length > 0 && missing.length === 0,
  missing.length ? `missing ${missing.join(", ")}` : "no ids referenced",
);

// The page is one script with no modules, so the two pieces under test are
// lifted out by their surrounding text. A moved marker fails loudly instead of
// checking nothing.
function slice(startMarker, endMarker) {
  const a = script.indexOf(startMarker);
  const b = script.indexOf(endMarker, a + 1);
  if (a < 0 || b < 0 || b <= a) throw new Error(`markers moved: ${startMarker} .. ${endMarker}`);
  return script.slice(a, b).trim().replace(/;+$/, "");
}

function lift(startMarker, endMarker) {
  return new Function(`return (${slice(startMarker, endMarker)});`)();
}

console.log("== escaping ==");
const esc = lift("function esc(", "// The line a call matched");
check("markup characters are escaped", esc('<b>&"') === "&lt;b&gt;&amp;&quot;", esc('<b>&"'));
check("a single quote is escaped", esc("it's") === "it&#39;s", esc("it's"));

console.log("== the contact list pages ==");
const nodes = {};
function node(id) {
  if (!nodes[id]) {
    nodes[id] = {
      textContent: "",
      innerHTML: "",
      scrollTop: 0,
      scrollHeight: 0,
      disabled: false,
      classList: {
        hidden: null,
        toggle(_name, on) {
          this.hidden = !!on;
        },
      },
    };
  }
  return nodes[id];
}

let listHTML = "";
const S = { search: "", contactRows: 200, contacts: [], syncing: false };
const renderSource = slice("const CONTACT_ROWS", "function renderThreads");
const { renderContacts: render, CONTACT_ROWS } = new Function(
  "S",
  "$",
  "setHTML",
  "esc",
  `${renderSource}\nreturn { renderContacts, CONTACT_ROWS };`,
)(S, (sel) => node(sel.replace(/^#/, "")), (_sel, markup) => {
  listHTML = markup;
}, esc);

check(
  "a page of contacts is a sensible size",
  CONTACT_ROWS >= 100 && CONTACT_ROWS <= 1000,
  String(CONTACT_ROWS),
);
check(
  "a search and a new phone book both start again from the first page",
  (script.match(/S\.contactRows = CONTACT_ROWS;/g) || []).length === 2,
  "reset sites: " + (script.match(/S\.contactRows = CONTACT_ROWS;/g) || []).length,
);

const rows = () => (listHTML.match(/<li /g) || []).length;
const caption = () => node("contactmeta").textContent;
const moreHidden = () => node("morecontacts").classList.hidden;

const contacts = Array.from({ length: 1000 }, (_, i) => ({
  name: "Contact " + i,
  number: "9" + String(i).padStart(5, "0"),
}));

S.contacts = contacts;
render();
check("1000 contacts draw 200 rows", rows() === 200, `${rows()} rows`);
check(
  "the caption says how many were left out",
  caption() === "1000 of 1000 contacts, first 200 shown",
  caption(),
);
check("the show-more button is visible", moreHidden() === false);

S.contactRows = 400;
render();
check("the next page draws the next 200 rows", rows() === 400, `${rows()} rows`);
check("and the caption follows it", caption() === "1000 of 1000 contacts, first 400 shown", caption());

S.contactRows = 200;
S.search = "contact 99";
render();
check("a search still pages the matches", rows() === 11, `${rows()} rows`);
check("the caption reports the matches", caption() === "11 of 1000 contacts", caption());
check("the button hides when every match is shown", moreHidden() === true);

S.search = "nobody";
render();
check("a search with no match draws no rows", rows() === 0, `${rows()} rows`);
check("and says so", caption() === "0 of 1000 contacts", caption());

S.search = "";
S.contacts = contacts.slice(0, 50);
render();
check("a short phone book draws every row", rows() === 50, `${rows()} rows`);
check("the caption has no page note", caption() === "50 of 50 contacts", caption());
check("and the button stays hidden", moreHidden() === true);

S.contacts = [{ name: "A & B <script>", number: '12"3' }];
render();
check("a contact is escaped into its row", !listHTML.includes("<script>") && listHTML.includes("&amp;"), listHTML);
check("a number's quote is escaped", listHTML.includes("&quot;"), listHTML);

console.log("== the inbox and one thread ==");
const fmtTime = lift("function fmtTime(", "function fmtDuration(");
const threadsSource = slice("function renderThreads(", "function renderCalls(");
const threadHTML = {};
const renderedThreads = {};
const threadNode = (sel) => node(sel.replace(/^#/, ""));
const { renderThreads, renderThread } = new Function(
  "S",
  "$",
  "setHTML",
  "esc",
  "fmtTime",
  "rendered",
  `${threadsSource}\nreturn { renderThreads, renderThread };`,
)(S, threadNode, (sel, markup) => {
  renderedThreads[sel] = markup;
  threadHTML[sel] = markup;
}, esc, fmtTime, renderedThreads);

S.threads = [
  { peer: "alice", last: "see you at 5", unread: 2, at: Date.now() },
  { peer: "bob", last: "ok", unread: 0, at: Date.now() },
];
S.threadQuery = "";
renderThreads();
check(
  "a conversation renders one row",
  (threadHTML["#threadlist"].match(/<li data-peer=/g) || []).length === 2,
  threadHTML["#threadlist"],
);
check(
  "an unread count is badged",
  threadHTML["#threadlist"].includes('<span class="unread">2</span>'),
  threadHTML["#threadlist"],
);

S.threads = [{ peer: 'a<b"c', last: "x", unread: 0, at: Date.now() }];
renderThreads();
check(
  "a peer is escaped into its row",
  threadHTML["#threadlist"].includes("&lt;b&quot;c") && !threadHTML["#threadlist"].includes("a<b"),
  threadHTML["#threadlist"],
);

S.threads = [];
S.threadQuery = "nobody";
renderThreads();
check(
  "a search with no conversation says so",
  threadHTML["#threadlist"] === '<li class="muted">no conversations match</li>',
  threadHTML["#threadlist"],
);

S.openPeer = "";
renderThread();
check(
  "with no thread open the index is shown",
  node("msgs-index").classList.hidden === false && node("msgs-thread").classList.hidden === true,
  `index hidden=${node("msgs-index").classList.hidden} thread hidden=${node("msgs-thread").classList.hidden}`,
);

S.openPeer = "alice";
S.threadItems = [
  { dir: "in", text: "hi there", at: Date.now() },
  { dir: "out", text: "hello", at: Date.now() },
];
S.pending = [{ text: "on my way" }];
node("bubbles").scrollHeight = 640;
renderThread();
check("opening a thread names the peer", node("threadpeer").textContent === "alice", node("threadpeer").textContent);
check(
  "each message is a bubble on its own side",
  threadHTML["#bubbles"].includes('class="bubble in"') && threadHTML["#bubbles"].includes('class="bubble out"'),
  threadHTML["#bubbles"],
);
check(
  "a message still being sent is shown as pending",
  threadHTML["#bubbles"].includes('class="bubble out pending"') && threadHTML["#bubbles"].includes("on my way"),
  threadHTML["#bubbles"],
);
check(
  "a new thread scrolls to its newest message",
  node("bubbles").scrollTop === 640,
  String(node("bubbles").scrollTop),
);

node("bubbles").scrollTop = 0;
renderThread();
check(
  "an unchanged thread keeps the reader's scroll position",
  node("bubbles").scrollTop === 0,
  String(node("bubbles").scrollTop),
);

S.threadItems = [];
S.pending = [];
S.summaryText = "a summary";
S.summarising = true;
renderThread();
check(
  "an empty thread says to say something",
  threadHTML["#bubbles"].includes("no messages yet"),
  threadHTML["#bubbles"],
);
check(
  "a summary is shown above the thread",
  node("summary").classList.hidden === false && node("summary").textContent === "a summary",
  `hidden=${node("summary").classList.hidden} text=${node("summary").textContent}`,
);
check(
  "the ai button is busy while a summary is made",
  node("threadai").textContent === "…" && node("threadai").disabled === true,
  `text=${node("threadai").textContent} disabled=${node("threadai").disabled}`,
);

console.log("== the calls list and a transcript ==");
const fmtDuration = lift("function fmtDuration(", "// --- rendering");
S.history = [];
S.historyQuery = "";
S.callId = "";
S.callText = "";
const { markWords, historyCommand } = new Function(
  "esc",
  "S",
  `${slice("function markWords(", "function setHTML(")}\n` +
    `${slice("function historyCommand(", "function threadsCommand(")}\n` +
    "return { markWords, historyCommand };",
)(esc, S);

const callsSource = slice("function renderCalls(", "function settingValue(");
const callHTML = {};
const { renderCalls, renderCallText, closeCallText } = new Function(
  "S",
  "$",
  "setHTML",
  "esc",
  "markWords",
  "fmtTime",
  "fmtDuration",
  `${callsSource}\nreturn { renderCalls, renderCallText, closeCallText };`,
)(S, (sel) => node(sel.replace(/^#/, "")), (sel, markup) => {
  callHTML[sel] = markup;
}, esc, markWords, fmtTime, fmtDuration);

check("a search with no words asks for the plain history", historyCommand() === "history", historyCommand());
S.historyQuery = "  invoice  ";
check(
  "a search sends the words to the dialer",
  historyCommand() === "history 20 invoice",
  historyCommand(),
);
S.historyQuery = "";

// The transcript line is the one a search matched on, so the words it was
// found by are marked; the line is escaped piece by piece so a "<" in it
// cannot become markup.
check("an unsearched line is only escaped", markWords('a<b"c', "") === "a&lt;b&quot;c", markWords('a<b"c', ""));
check(
  "a matched word is marked",
  markWords("the invoice is paid", "INVOICE") === "the <mark>invoice</mark> is paid",
  markWords("the invoice is paid", "INVOICE"),
);
check(
  "every word of the search is marked",
  markWords("invoice paid today", "invoice today") ===
    "<mark>invoice</mark> paid <mark>today</mark>",
  markWords("invoice paid today", "invoice today"),
);
check(
  "a marked line still escapes markup",
  markWords("<b>invoice</b>", "invoice") ===
    "&lt;b&gt;<mark>invoice</mark>&lt;/b&gt;",
  markWords("<b>invoice</b>", "invoice"),
);
check(
  "overlapping matches are not marked twice",
  markWords("abc", "ab bc") === "<mark>ab</mark>c",
  markWords("abc", "ab bc"),
);

S.history = [
  { id: "c1", peer: "alice", dir: "in", status: "answered", duration: 95, at: Date.now(), talk: "08s / 1m 27s", turns: 3, summary: "a delivery timeslot" },
  { id: "c2", peer: "bob", dir: "out", status: "missed", duration: 0, at: Date.now() },
];
S.historyQuery = "";
S.callId = "";
renderCalls();
check(
  "each call is one row",
  (callHTML["#calllist"].match(/<li data-peer=/g) || []).length === 2,
  callHTML["#calllist"],
);
check(
  "the direction of the call is on the row",
  callHTML["#calllist"].includes("← alice") && callHTML["#calllist"].includes("→ bob"),
  callHTML["#calllist"],
);
check(
  "the call's status and length are shown",
  callHTML["#calllist"].includes("answered · 1m 35s") && callHTML["#calllist"].includes("missed"),
  callHTML["#calllist"],
);
check(
  "the talk split and turn count are shown",
  callHTML["#calllist"].includes("08s / 1m 27s") && callHTML["#calllist"].includes("3 turns"),
  callHTML["#calllist"],
);
check(
  "the transcript button names its call",
  callHTML["#calllist"].includes('data-read="c1"') && callHTML["#calllist"].includes('data-read="c2"'),
  callHTML["#calllist"],
);
check(
  "a call with no length shows none",
  !/data-read="c2"[^]*?0m 0s/.test(callHTML["#calllist"]),
  callHTML["#calllist"],
);

S.history = [{ id: 'a"b', peer: 'x<y', dir: "in", status: "answered", at: Date.now() }];
renderCalls();
check(
  "a peer and an id are escaped into the row",
  callHTML["#calllist"].includes("x&lt;y") && callHTML["#calllist"].includes('data-read="a&quot;b"'),
  callHTML["#calllist"],
);

S.historyQuery = "invoice";
S.history = [
  { id: "c3", peer: "carol", dir: "in", status: "answered", at: Date.now(), match: "the invoice is paid" },
  { id: "c4", peer: "dave", dir: "out", status: "answered", at: Date.now() },
];
renderCalls();
check(
  "a matched call carries the line it was found on",
  callHTML["#calllist"].includes('<li data-peer="carol" class="wrap">') &&
    callHTML["#calllist"].includes("match: the <mark>invoice</mark> is paid"),
  callHTML["#calllist"],
);
check(
  "a call with no match is not wrapped",
  callHTML["#calllist"].includes('<li data-peer="dave">'),
  callHTML["#calllist"],
);

S.history = [];
renderCalls();
check(
  "a search with no call says so",
  callHTML["#calllist"] === '<li class="muted">no calls match</li>',
  callHTML["#calllist"],
);
S.historyQuery = "";

S.callId = "";
S.callText = "stored words";
renderCallText();
check(
  "with no transcript open the panel is hidden",
  node("calltext-wrap").classList.hidden === true,
  String(node("calltext-wrap").classList.hidden),
);

S.history = [{ id: "c5", peer: "erin", dir: "in", status: "answered", at: Date.now() }];
S.callId = "c5";
S.callText = "the words stored at hangup";
renderCallText();
check(
  "an open transcript names the call's peer",
  node("calltext-wrap").classList.hidden === false && node("calltext-peer").textContent === "erin",
  `hidden=${node("calltext-wrap").classList.hidden} peer=${node("calltext-peer").textContent}`,
);
check(
  "the stored text reaches the panel as text, not markup",
  node("calltext").textContent === "the words stored at hangup",
  node("calltext").textContent,
);

S.callId = "gone";
renderCallText();
check(
  "a transcript for a call no longer in the list names its id",
  node("calltext-peer").textContent === "gone",
  node("calltext-peer").textContent,
);

S.callId = "c5";
renderCallText();
closeCallText();
check(
  "closing a transcript clears it",
  S.callId === "" && S.callText === "" && node("calltext-wrap").classList.hidden === true,
  `id=${JSON.stringify(S.callId)} text=${JSON.stringify(S.callText)} wrapper hidden=${node("calltext-wrap").classList.hidden}`,
);

console.log("== the settings form ==");
const rowsSource = slice("const ROWS", "const S = {");
const settingsSource = slice("function settingValue(", "function render()");
const form = {};
const settings = new Function(
  "S",
  "$",
  "esc",
  `${rowsSource}\nlet builtSettings = -1;\n${settingsSource}\nreturn { renderSettings, ROWS, built: () => builtSettings };`,
)(S, (sel) => node(sel.replace(/^#/, "")), esc);
const { ROWS, renderSettings } = settings;

const fieldCount = ROWS.filter((row) => !row.section).length;
const sectionCount = ROWS.filter((row) => row.section).length;
S.settingsValues = {
  "server.register": "false",
  "audio.codec": "opus",
  "account.password": "s3cret",
  "account.display_name": 'a"b<c',
};
S.settingsGeneration = 1;
S.configPath = "/tmp/dialer.toml";
S.captureDevices = [{ name: "hw:1", description: "USB mic" }];
S.playbackDevices = [];
renderSettings();
const formHTML = () => node("form").innerHTML;
check(
  `the ${fieldCount} fields and ${sectionCount} sections become one row each`,
  (formHTML().match(/class="fieldrow"/g) || []).length === fieldCount &&
    (formHTML().match(/<h3>/g) || []).length === sectionCount,
  `${(formHTML().match(/class="fieldrow"/g) || []).length} rows, ` +
    `${(formHTML().match(/<h3>/g) || []).length} headings`,
);
check(
  "a secret field is a password input",
  formHTML().includes('type="password" data-kind="text" data-key="account.password"'),
  "account.password control",
);
check(
  "a false checkbox is unchecked",
  /data-key="server\.register"(?! checked)/.test(formHTML()) &&
    !/data-key="server\.register" checked/.test(formHTML()),
  "server.register control",
);
check(
  "a choice selects the stored value",
  formHTML().includes('<option value="opus" selected>opus</option>'),
  "audio.codec control",
);
check(
  "a device field offers the default and the dialer's devices",
  formHTML().includes('list="devices-capture"') &&
    formHTML().includes('<datalist id="devices-capture">') &&
    formHTML().includes('<option value="">system default</option>') &&
    formHTML().includes('<option value="hw:1">USB mic</option>'),
  "audio.capture_device control",
);
check(
  "a value is escaped into its input",
  formHTML().includes('value="a&quot;b&lt;c"') && !formHTML().includes('value="a"b'),
  "account.display_name control",
);
check(
  "the form says where the config is read from",
  node("configpath").textContent === "config: /tmp/dialer.toml",
  node("configpath").textContent,
);

S.settingsValues["server.local_ip"] = "10.0.0.9";
renderSettings();
check(
  "the same generation is not rebuilt, so half-typed values survive",
  !formHTML().includes("10.0.0.9"),
  "rebuilt on an unchanged generation",
);
S.settingsGeneration += 1;
renderSettings();
check(
  "a new generation rebuilds it",
  formHTML().includes('value="10.0.0.9"'),
  "stale form after a new generation",
);
check("only a new generation reaches the page", settings.built() === S.settingsGeneration, String(settings.built()));

console.log("");
console.log(`passed: ${pass} failed: ${fail}`);
process.exit(fail === 0 ? 0 : 1);
