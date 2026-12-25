// node --test Linux/ui/test/*.test.mjs
// Runs js/texnotes.js in a VM with a stubbed Tauri `read_text`.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

const source = readFileSync(new URL("../js/texnotes.js", import.meta.url), "utf8");

/// TexNotes bound to an in-memory file system: { "/d/talk.tex": "…" }.
function texNotes(files) {
  const invoke = async (cmd, args) => {
    assert.equal(cmd, "read_text");
    return files[args.path] ?? null;
  };
  const context = vm.createContext({ window: { __TAURI__: { core: { invoke } } } });
  return vm.runInContext(source + "\nTexNotes", context);
}

// The VM's arrays come from another realm; compare plain copies.
const entries = (map) => JSON.parse(JSON.stringify([...map]));

const tex = (frames) =>
  "\\begin{document}\n" +
  frames.map((n) => `\\begin{frame}{F}x\\note{${n}}\\end{frame}\n`).join("") +
  "\\end{document}\n";
const nav = (ranges) =>
  ranges.map(([a, b]) => `\\headcommand {\\beamer@framepages {${a}}{${b}}}\n`).join("");

test("one page per frame without a .nav", async () => {
  const notes = await texNotes({ "/d/talk.tex": tex(["a", "b"]) }).load("/d/talk.pdf", 5);
  assert.deepEqual(entries(notes), [[0, "a"], [1, "b"]]);
});

test("frames beyond the page count are dropped without a .nav", async () => {
  const notes = await texNotes({ "/d/talk.tex": tex(["a", "b", "c"]) }).load("/d/talk.pdf", 2);
  assert.deepEqual(entries(notes), [[0, "a"], [1, "b"]]);
});

test(".nav ranges map overlays to their pages", async () => {
  const files = { "/d/talk.tex": tex(["a", "b"]), "/d/talk.nav": nav([[1, 3], [4, 4]]) };
  const notes = await texNotes(files).load("/d/talk.pdf", 4);
  assert.deepEqual(entries(notes), [[0, "a"], [1, "a"], [2, "a"], [3, "b"]]);
});

test("a page belongs to one frame: overlapping ranges are skipped", async () => {
  // Frame 2 claims pages 1–4 again; frame 3 continues normally after frame 1.
  const files = {
    "/d/talk.tex": tex(["a", "b", "c"]),
    "/d/talk.nav": nav([[1, 2], [1, 4], [3, 3]])
  };
  const notes = await texNotes(files).load("/d/talk.pdf", 4);
  assert.deepEqual(entries(notes), [[0, "a"], [1, "a"], [2, "c"]]);
});

test("empty frames take no pages", async () => {
  const files = { "/d/talk.tex": tex(["a", "b"]), "/d/talk.nav": nav([[3, 2], [3, 3]]) };
  const notes = await texNotes(files).load("/d/talk.pdf", 5);
  assert.deepEqual(entries(notes), [[2, "b"]]);
});

test("a crafted .nav cannot make the work quadratic or unbounded", async () => {
  // 20 000 frames, each claiming every page of a 10 000-page document, plus a
  // range with a number too large for parseInt.
  const frames = 20000;
  const ranges = [[1, "9".repeat(400)], ...Array.from({ length: frames - 1 }, () => [1, 10000])];
  const files = {
    "/d/talk.tex": tex(Array.from({ length: frames }, (_, i) => `n${i}`)),
    "/d/talk.nav": nav(ranges)
  };
  const started = Date.now();
  const notes = await texNotes(files).load("/d/talk.pdf", 10000);
  assert.ok(Date.now() - started < 5000, "took too long");
  assert.equal(notes.size, 10000);
  assert.ok([...notes.values()].every((n) => n === "n0"));
});
