// node --test Linux/ui/test/*.test.mjs
// Loads js/presenter.js against a minimal fake DOM and Tauri bridge, and checks
// that every way of opening a file asks before compile_tex / convert_office.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

const source = readFileSync(new URL("../js/presenter.js", import.meta.url), "utf8");

/// Anything: callable, constructible, every property is another anything.
/// Stands in for the parts of the page these tests do not look at.
function anything() {
  const fn = function () {};
  return new Proxy(fn, {
    get: (_, key) => (key === Symbol.toPrimitive ? () => "" : key === "then" ? undefined : anything()),
    set: () => true,
    apply: () => anything(),
    construct: () => anything()
  });
}

function fakeElement(id) {
  const listeners = {};
  const classes = new Set();
  const element = {
    id,
    style: { display: id.endsWith("dialog") ? "none" : "", setProperty() {} },
    dataset: {},
    textContent: "",
    children: [],
    clientWidth: 0,
    clientHeight: 0,
    focused: false,
    classList: {
      add: (c) => classes.add(c),
      remove: (c) => classes.delete(c),
      contains: (c) => classes.has(c),
      toggle: (c, on) => ((on ?? !classes.has(c)) ? classes.add(c) : classes.delete(c), classes.has(c))
    },
    addEventListener: (type, fn) => (listeners[type] ||= []).push(fn),
    fire: (type, event = {}) => (listeners[type] || []).forEach((fn) => fn(event)),
    focus() { element.focused = true; },
    appendChild(child) { element.children.push(child); },
    querySelector: () => fakeElement("child"),
    append() {}
  };
  return new Proxy(element, {
    get: (target, key) => (key in target ? target[key] : anything()),
    set: (target, key, value) => ((target[key] = value), true)
  });
}

/// Boots presenter.js. `answers` maps a command to its result (or a function
/// of the args); every invoke is recorded in `calls`.
function boot(answers = {}, seed = {}) {
  const elements = new Map();
  const getElementById = (id) => {
    if (!elements.has(id)) elements.set(id, fakeElement(id));
    return elements.get(id);
  };
  const docListeners = {};
  const calls = [];
  const tauriListeners = {};
  const invoke = async (cmd, args) => {
    calls.push([cmd, args]);
    const a = answers[cmd];
    return typeof a === "function" ? a(args) : a ?? null;
  };
  const storage = new Map(Object.entries(seed));
  const context = vm.createContext({
    window: {
      __TAURI__: {
        core: { invoke, convertFileSrc: (p) => p },
        event: { listen: (name, fn) => { tauriListeners[name] = fn; }, emitTo() {} }
      },
      addEventListener() {}
    },
    document: {
      getElementById,
      querySelector: () => fakeElement("q"),
      createElement: () => fakeElement("new"),
      documentElement: { dataset: {} },
      addEventListener: (type, fn, capture) =>
        (docListeners[type] ||= []).push({ fn, capture: !!capture })
    },
    localStorage: {
      getItem: (k) => storage.get(k) ?? null,
      setItem: (k, v) => storage.set(k, String(v))
    },
    Board: { PENS: [{ color: "#fff" }] },
    Slides: anything(),
    TexNotes: anything(),
    makeSlides: () => anything(),
    NotesMarkup: anything(),
    IntersectionObserver: anything(),
    ResizeObserver: anything(),
    requestAnimationFrame: () => 0,
    cancelAnimationFrame() {},
    setInterval: () => 0,
    clearInterval() {},
    setTimeout: (fn) => 0,
    clearTimeout() {},
    console
  });
  vm.runInContext(source, context);
  const key = (k) => {
    const event = { key: k, defaultPrevented: false, propagationStopped: false,
      preventDefault() { this.defaultPrevented = true; },
      stopPropagation() { this.propagationStopped = true; } };
    for (const { fn } of (docListeners.keydown || []).filter((l) => l.capture)) fn(event);
    if (!event.propagationStopped) {
      for (const { fn } of (docListeners.keydown || []).filter((l) => !l.capture)) fn(event);
    }
    return event;
  };
  return { el: getElementById, calls, tauriListeners, storage, key };
}

const settle = () => new Promise((r) => setImmediate(r));
const ran = (calls, cmd) => calls.some(([c]) => c === cmd);
const dialogOpen = (env) => env.el("trust-dialog").style.display === "flex";

for (const [kind, file, command] of [
  ["compile", "/home/u/talk/talk.tex", "compile_tex"],
  ["convert", "/home/u/talk/talk.pptx", "convert_office"]
]) {
  for (const route of ["open dialog", "drop", "recent"]) {
    test(`${route}: ${kind} waits for the prompt and Cancel runs nothing`, async () => {
      const answers = { pick_file: file, file_exists: false, [command]: { ok: false, log: "x" } };
      // The recents list is rendered once at startup, from localStorage.
      const env = boot(answers, route === "recent" ? { recents: JSON.stringify([file]) } : {});
      if (route === "open dialog") env.el("open-btn").fire("click");
      if (route === "drop") env.tauriListeners["tauri://drag-drop"]({ payload: { paths: [file] } });
      if (route === "recent") {
        const box = env.el("recents");
        assert.equal(box.children.length, 1, "recents not rendered");
        box.children[0].fire("click");
      }
      await settle();
      assert.ok(dialogOpen(env), "no prompt");
      assert.ok(!ran(env.calls, command), `${command} ran before the answer`);
      assert.ok(env.el("trust-cancel").focused, "Cancel is not the default");
      assert.match(env.el("trust-detail").textContent, /runs code from the document|run code from it/);
      env.el("trust-cancel").fire("click");
      await settle();
      assert.ok(!dialogOpen(env));
      assert.ok(!ran(env.calls, command));
    });
  }

  test(`${kind}: confirming runs ${command} once`, async () => {
    const env = boot({ pick_file: file, file_exists: false, [command]: { ok: false, log: "boom" } });
    env.el("open-btn").fire("click");
    await settle();
    env.el("trust-ok").fire("click");
    await settle();
    await settle();
    assert.equal(env.calls.filter(([c]) => c === command).length, 1);
    assert.equal(env.el("hud-detail").textContent, "boom");
  });
}

test("a second request while the prompt is open is refused", async () => {
  const env = boot({ pick_file: "/d/a.tex", file_exists: false, compile_tex: { ok: false, log: "" } });
  env.el("open-btn").fire("click");
  await settle();
  assert.ok(dialogOpen(env));
  env.tauriListeners["tauri://drag-drop"]({ payload: { paths: ["/d/b.pptx"] } });
  env.el("open-btn").fire("click");
  await settle();
  assert.equal(env.el("trust-title").textContent, "Compile a.tex?");
  assert.equal(env.calls.filter(([c]) => c === "pick_file").length, 2); // the click itself still asks for a file
  env.el("trust-ok").fire("click");
  await settle();
  await settle();
  assert.equal(env.calls.filter(([c]) => c === "compile_tex").length, 1);
  assert.ok(!ran(env.calls, "convert_office"));
});

test("Escape cancels the prompt", async () => {
  const env = boot({ pick_file: "/d/a.tex", file_exists: false });
  env.el("open-btn").fire("click");
  await settle();
  const e = env.key("Escape");
  assert.ok(e.defaultPrevented);
  await settle();
  assert.ok(!dialogOpen(env));
  assert.ok(!ran(env.calls, "compile_tex"));
});

test("a sibling PDF opens without a prompt", async () => {
  const env = boot({ pick_file: "/d/a.tex", file_exists: true });
  env.el("open-btn").fire("click");
  await settle();
  assert.ok(!dialogOpen(env));
  assert.ok(!ran(env.calls, "compile_tex"));
});
