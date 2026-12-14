#!/usr/bin/env node
// Checks the browser panel's JavaScript without a browser.
//
//   node tests/panel_js_test.js
//
// The page carries one inline script and no test framework, so this reads
// `gui/panel.html`, parses the script, checks that every element id it reaches
// for exists in the markup, and runs the rendering functions against a stub DOM:
// the contact paging that keeps a 40000-entry directory from building 40000
// rows, the inbox and one open thread, the calls list, the transcript under it
// and the words a search marked, the settings form's rebuild guard, and the
// lines the dialer sends and what the page does with them.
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
      value: "",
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

console.log("== the lines the dialer sends ==");
const sent = [];
const notices = [];
const applied = [];
let refreshes = 0;
let renderedCalls = 0;
let renderedThread = 0;
const protocol = new Function(
  "S",
  "$",
  "esc",
  "CONTACT_ROWS",
  "applyState",
  "notice",
  "send",
  "refresh",
  "renderCallText",
  "renderThread",
  "dropRendered",
  `${slice("function resolveComposed(", "function handleLine(")}\n` +
    `${slice("function handleLine(", "async function poll()")}\n` +
    `${slice("function typeKey(", "function dial(")}\n` +
    `${slice("function sendSms(", "function wire(")}\n` +
    "return { handleLine, resolveComposed, typeKey, sendSms };",
)(
  S,
  (sel) => node(sel.replace(/^#/, "")),
  esc,
  CONTACT_ROWS,
  (msg) => applied.push(msg),
  (text, warn) => notices.push({ text: String(text), warn: !!warn }),
  (cmd) => sent.push(cmd),
  () => { refreshes += 1; },
  () => { renderedCalls += 1; },
  () => { renderedThread += 1; },
  () => {},
);
const { handleLine, resolveComposed, typeKey, sendSms } = protocol;
const lastNotice = () => notices[notices.length - 1] || { text: "", warn: false };
const took = (fn) => {
  const before = { sent: sent.length, notices: notices.length };
  fn();
  return { sent: sent.slice(before.sent), notices: notices.slice(before.notices), applied: applied.length };
};

handleLine({ type: "state", state: "active" });
check("a state line is applied, not handled here", applied.length === 1 && applied[0].state === "active", String(applied.length));

S.settingsGeneration = 0;
handleLine({ type: "settings", settings: { "account.user": "102" }, path: "/tmp/x.toml", capture_devices: [{ name: "hw:1", description: "mic" }] });
check(
  "a settings line fills the form and bumps its generation",
  S.settingsValues["account.user"] === "102" && S.configPath === "/tmp/x.toml" &&
    S.captureDevices.length === 1 && S.settingsGeneration === 1 && S.settingsLoaded === true,
  `user=${S.settingsValues["account.user"]} gen=${S.settingsGeneration} devices=${S.captureDevices.length}`,
);

S.contactRows = 600;
handleLine({ type: "contacts", items: [{ name: "a", number: "1" }] });
check(
  "a fresh phone book starts the list again from the first page",
  S.contactRows === CONTACT_ROWS && S.contacts.length === 1,
  `rows=${S.contactRows} contacts=${S.contacts.length}`,
);

S.callId = "c9";
S.callText = "";
const stale = took(() => handleLine({ type: "transcript", id: "c8", text: "someone else's words" }));
check(
  "a transcript for another call is dropped",
  S.callText === "" && renderedCalls === 0 && stale.sent.length === 0,
  `text=${JSON.stringify(S.callText)} renders=${renderedCalls}`,
);
handleLine({ type: "transcript", id: "c9", text: "stored words" });
check(
  "a transcript for the open call is shown",
  S.callText === "stored words" && renderedCalls === 1,
  `text=${JSON.stringify(S.callText)} renders=${renderedCalls}`,
);
handleLine({ type: "transcript", id: "c9", text: null });
check(
  "a call with no transcript says how one is made",
  S.callText.includes("no transcript stored") && S.callText.includes("ai.transcribe_cmd"),
  S.callText,
);

S.openPeer = "";
S.threadItems = [];
S.pending = [];
handleLine({ type: "thread", peer: "alice", items: [{ dir: "in", text: "hi" }] });
check(
  "the first thread reply opens that thread",
  S.openPeer === "alice" && S.threadItems.length === 1,
  `peer=${S.openPeer} items=${S.threadItems.length}`,
);
S.threadItems = [{ dir: "in", text: "old" }];
handleLine({ type: "thread", peer: "bob", items: [] });
check(
  "a thread reply for another peer does not replace the open one",
  S.openPeer === "alice" && S.threadItems.length === 1 && S.threadItems[0].text === "old",
  `peer=${S.openPeer} items=${JSON.stringify(S.threadItems)}`,
);
S.pending = [{ text: "queued" }, { text: "still going" }];
handleLine({ type: "thread", peer: "alice", items: [{ dir: "out", text: "queued" }] });
check(
  "a message the dialer stored stops being pending",
  S.pending.length === 1 && S.pending[0].text === "still going",
  JSON.stringify(S.pending),
);

const started = took(() => handleLine({ type: "sync", state: "started" }));
check(
  "a sync in progress is reported",
  S.syncing === true && started.notices[0].text === "syncing contacts…" && started.notices[0].warn === false,
  JSON.stringify(started.notices),
);
const synced = took(() => handleLine({ type: "sync", state: "done", count: 41010 }));
check(
  "a finished sync says how many and asks for the new book",
  S.syncing === false && synced.notices[0].text === "contacts updated (41010)" &&
    synced.sent.includes("contacts"),
  `${JSON.stringify(synced.notices)} sent=${JSON.stringify(synced.sent)}`,
);
const failedSync = took(() => handleLine({ type: "sync", state: "failed", message: "HTTP 404" }));
check(
  "a failed sync is a warning with the reason",
  failedSync.notices[0].text === "sync failed: HTTP 404" && failedSync.notices[0].warn === true,
  JSON.stringify(failedSync.notices),
);

S.summaryText = "";
handleLine({ type: "summary", state: "started" });
check("a summary in progress makes the button busy", S.summarising === true && renderedThread === 0, String(S.summarising));
handleLine({ type: "summary", state: "done", text: "they agreed" });
check(
  "a finished summary is stored and clears the notice",
  S.summarising === false && S.summaryText === "they agreed" && lastNotice().text === "",
  `summarising=${S.summarising} text=${S.summaryText} notice=${lastNotice().text}`,
);
const failedSummary = took(() => handleLine({ type: "summary", state: "failed", message: "no key" }));
check(
  "a failed summary empties the text and warns",
  S.summaryText === "" && failedSummary.notices[0].text === "summary failed: no key" &&
    failedSummary.notices[0].warn === true,
  JSON.stringify(failedSummary.notices),
);

const ready = took(() => handleLine({ type: "event", event: "ready", account: "102", domain: "pbx" }));
check(
  "a ready dialer is asked for settings and the lists",
  S.account === "102" && S.domain === "pbx" && ready.sent.includes("settings") && refreshes > 0,
  `sent=${JSON.stringify(ready.sent)} refreshes=${refreshes}`,
);

handleLine({ type: "event", event: "incoming_call", from: "5551234" });
check(
  "an incoming call is shown with its caller",
  S.incoming === true && S.caller === "5551234",
  `incoming=${S.incoming} caller=${S.caller}`,
);

S.openPeer = "alice";
const message = took(() => handleLine({ type: "event", event: "message", from: "alice", text: "are you there" }));
check(
  "a message for the open thread asks for it again",
  message.notices[0].text === "alice: are you there" && message.sent.includes("thread alice"),
  `${JSON.stringify(message.notices)} sent=${JSON.stringify(message.sent)}`,
);

S.pending = [{ text: "on my way" }];
handleLine({ type: "event", event: "message_sent", peer: "alice", text: "on my way" });
check(
  "a sent message stops being pending and is confirmed",
  S.pending.length === 0 && lastNotice().text === "sent to alice",
  `pending=${S.pending.length} notice=${lastNotice().text}`,
);
S.pending = [{ text: "hello" }];
handleLine({ type: "event", event: "message_sent", peer: "alice", text: "hello", delivered: false });
check(
  "a message the server did not confirm says so",
  S.pending.length === 0 && lastNotice().text.includes("did not confirm delivery"),
  lastNotice().text,
);
S.pending = [{ text: "hello" }];
handleLine({ type: "event", event: "message_failed", text: "hello", message: "no route" });
check(
  "a failed message stops being pending and warns",
  S.pending.length === 0 && lastNotice().text === "not sent: no route" && lastNotice().warn === true,
  `pending=${S.pending.length} notice=${lastNotice().text}`,
);

const ignored = took(() => handleLine({ type: "nonsense" }));
check("an unknown line is ignored quietly", ignored.notices.length === 0, JSON.stringify(ignored.notices));

console.log("== typing, dialling and sending ==");
S.contacts = [
  { name: "Alice Smith", number: "201" },
  { name: "Bob", number: "202" },
];
check("a contact's name resolves to its number", resolveComposed("alice smith") === "201", resolveComposed("alice smith"));
check("a number stays itself", resolveComposed(" 202 ") === "202", resolveComposed(" 202 "));
check("an unknown peer is used as typed, trimmed", resolveComposed(" 999 ") === "999", resolveComposed(" 999 "));
check("a partial name is not resolved", resolveComposed("alice") === "alice", resolveComposed("alice"));

S.callState = "idle";
node("number").value = "10";
typeKey("5");
check("an idle key appends to the number", node("number").value === "105", node("number").value);
S.callState = "active";
const key = took(() => typeKey("#"));
check(
  "a key during a call is sent as dtmf",
  key.sent.length === 1 && key.sent[0] === "dtmf #" && node("number").value === "105",
  `sent=${JSON.stringify(key.sent)} number=${node("number").value}`,
);

S.openPeer = "alice";
S.pending = [];
node("draft").value = "  see you at 5 ";
const draft = took(() => sendSms());
check(
  "sending a draft queues its text and clears the box",
  draft.sent[0] === "sms alice see you at 5" && S.pending.length === 1 &&
    S.pending[0].text === "see you at 5" && node("draft").value === "",
  `sent=${JSON.stringify(draft.sent)} pending=${JSON.stringify(S.pending)} draft=${JSON.stringify(node("draft").value)}`,
);
S.pending = [];
node("draft").value = "   ";
const blank = took(() => sendSms());
check("a blank draft sends nothing", blank.sent.length === 0 && S.pending.length === 0, JSON.stringify(blank.sent));
S.openPeer = "";
node("draft").value = "hello";
const noPeer = took(() => sendSms());
check("a draft with no thread open sends nothing", noPeer.sent.length === 0, JSON.stringify(noPeer.sent));

console.log("");
console.log(`passed: ${pass} failed: ${fail}`);
process.exit(fail === 0 ? 0 : 1);
