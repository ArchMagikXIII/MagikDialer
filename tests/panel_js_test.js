#!/usr/bin/env node
// Checks the browser panel's JavaScript without a browser.
//
//   node tests/panel_js_test.js
//
// The page carries one inline script and no test framework, so this reads
// `gui/panel.html`, parses the script, checks that every element id it reaches
// for exists in the markup, and runs `renderContacts()` against a stub DOM to
// pin the paging that keeps a 40000-entry directory from building 40000 rows.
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

console.log("");
console.log(`passed: ${pass} failed: ${fail}`);
process.exit(fail === 0 ? 0 : 1);
