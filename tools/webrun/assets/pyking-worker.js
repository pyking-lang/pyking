// The Pyking compiler, and any Pyking it runs -- all on a thread of its own.
//
// This exists for one reason: a program that never terminates. The compiler
// on the main thread would freeze the whole tab, including the button you
// would use to stop it, and no amount of care in the UI can recover from
// that. On a worker the page stays responsive and `terminate()` reclaims
// everything immediately -- which is the only stop that works against a loop
// that is not checking for one.
//
// The compiler is one JavaScript file: src/ compiled by js_of_ocaml, which
// registers `pykCompile`, `pykRun` and friends on the global object (see
// src/web/pyking_web.ml). A program that imports the standard library has
// it fetched from lib/ the first time a module is named, and each module
// implemented in JavaScript is imported from its browser implementation --
// except `io` and `sys`, which this worker implements itself: standard
// output is the page's output pane, standard input and the arguments are
// what the page collected before the run, and `sys.exit` ends the run.
//
// Protocol. Every request carries an `id` and gets exactly one `result` or
// `error` in reply; `status`, `stdout`, `debug` and `stdin` may arrive in
// between, unsolicited -- the last is a line the program read, echoed so
// the transcript reads the way a terminal's would.
//
// A library that needs a page -- tinyweb -- posts {type: "page", module,
// data} itself, and the page answers with {type: "event", module, data},
// which carries no `id` and gets no reply: it is handed to that module's
// `pykDeliver`, which calls the functions the program gave it. So a run
// can go on after `run` has answered, until the next run or a stop.
// What a function called that way fails with arrives as `failure`, and a
// `sys.exit` in one as `exit` (docs/libraries.md, "A library that needs
// a page").
//
// `run` may carry `tinywebLog`, and {type: "tinywebLog", on} -- no `id`,
// no reply -- turns it on or off while a run goes on: tinyweb's log, each
// line as `debug`, which is what `pyk --tinyweb-log` prints on stderr --
// or, with `tinywebLog` "separate", each line as {type: "tinyweb", text},
// kept apart from what the program itself writes with `debug`. A
// "separate" run is a check -- a notebook comparing an answer with its
// solution -- whose page is only collected, never shown, so nothing
// answers tinyweb's `sdelay`: its clock moves on at once, as headless,
// and the log is what it would be. `run` may
// also carry `tinywebEvents`, the lines of an events file, delivered to
// tinyweb once the program's top level has ended and before `run`
// answers, and `tinywebUntil`, {events, patterns} -- a notebook task's
// compare-until block, each pattern a RegExp's source -- which ends the
// run once tinyweb's log has had `events` lines its patterns match. A run
// that ends so answers `until: true` and no `exit`, and a callback that
// ends it sends {type: "until"} in place of `exit`.
//
// `debug` debugs a program instead of running it; see "the debugger"
// below.
//
// The language server (src/lsp.ml) lives here too: `lsp` hands it one
// JSON-RPC message and answers the messages it sends back, and `lsp-idle`
// answers what it sends once the client has stopped typing -- the
// diagnostics. Both answer null where the bundle has no `pykLsp`.
//
// Every request may carry `warnings`, the -W flags the page's checks
// report with (pykSetWarnings); what a check finds arrives as {type:
// "warning", text}, a line as `pyk` prints it on stderr.
//
// `highlight` colours Pyking source as `pyk highlight` does
// (src/highlight.ml): {source, options} -- options {theme, font, size,
// background, spaces}, each optional -- answers {html, rtf, text}, and
// options it refuses are an `error`.
//
// So does the playground's REPL (src/repl_session.ml), on a worker of
// its own: `repl` with `action` "start" begins an empty session, "line"
// says whether text is a whole entry and how the next line is indented,
// and "submit" runs one entry, answering {errors, pending, bindings,
// exit?}. What the entry shows -- a value, a command's answer -- arrives
// as `show`, beside `stdout` and `debug`.

let loaded = false;
let libURL = null;
// How many runs there have been, which makes each run's modules fresh
// instances rather than the last run's (`importExternal`); and the
// modules the latest run imported, which a page's event is delivered to.
let runs = 0;
let live = {};

const reply = (id, value) => self.postMessage({ id, type: "result", value });
const fail = (id, message) => self.postMessage({ id, type: "error", message });
const status = (message) => self.postMessage({ type: "status", message });
const stdout = (text) => self.postMessage({ type: "stdout", text });
const debugOut = (text) => self.postMessage({ type: "debug", text });
const stdinEcho = (text) => self.postMessage({ type: "stdin", text });

// Where a running program's output goes: line by line as the program
// produces it, rather than gathered up and returned at the end -- so output
// made *before* a hang is still seen, which is exactly the case worth
// seeing. `debug` goes beside it, marked as what it is.
self.pykOnPrint = (text) => stdout(text);
self.pykOnDebug = (text) => debugOut(text);
self.pykOnShow = (text) => self.postMessage({ type: "show", text });
self.pykOnError = (text) => self.postMessage({ type: "failure", text });
self.pykOnExit = (code) => self.postMessage(self.pykTinywebUntil?.reached
  ? { type: "until" } : { type: "exit", code });
// A warning the check of a program found, one line as `pyk` prints it.
self.pykOnWarning = (text) => self.postMessage({ type: "warning", text });

// The -W flags the page asked for, as last handed to the compiler. Every
// request carries the page's, so a worker started afresh -- after a stop,
// or for the REPL -- checks with them too.
let warningFlags = null;

/** Hands the compiler the page's -W flags where they changed. Before the
 *  compiler has loaded there is nothing to hand them to, and the next
 *  request does it. [String] -> () */
function applyWarnings(flags) {
  const text = flags.join(" ");
  if (text === warningFlags || typeof self.pykSetWarnings !== "function") return;
  const answer = JSON.parse(self.pykSetWarnings(text));
  warningFlags = text;
  if (!answer.ok) status(answer.text);
}
// A browser implementation writes what it has to say to the console --
// that a function is not supported here, say -- and in this worker the
// console is the output pane.
console.log = (...parts) => stdout(parts.join(" ") + "\n");

// The standard library's files, fetched once each: what a program's
// imports read (`pykFetchSource`) and what a `web` compile ships beside the
// program (`pykLibraryFile`). A module named in a program is looked for
// under its own folder, so `io.pyk` and `io_external.pyk` are both
// lib/io/'s.
const library = new Map();

function libraryFile(path) {
  if (library.has(path)) return library.get(path);
  let text = null;
  if (libURL !== null) {
    try {
      text = fetchTextSync(libURL + path);
    } catch {
      text = null;
    }
  }
  library.set(path, text);
  return text;
}

self.pykLibraryFile = (path) => libraryFile(path);
self.pykFetchSource = (name) => {
  const found = /^([A-Za-z_][A-Za-z0-9_]*?)(_external)?\.pyk$/.exec(name);
  return found ? libraryFile(`${found[1]}/${name}`) : null;
};

self.onmessage = (event) => {
  const message = event.data;
  if (Array.isArray(message.warnings)) applyWarnings(message.warnings);
  const answer = (work) => {
    try {
      const value = work();
      if (value && typeof value.then === "function") {
        value.then((v) => reply(message.id, v),
                   (err) => fail(message.id, describe(err)));
      } else {
        reply(message.id, value);
      }
    } catch (err) {
      fail(message.id, describe(err));
    }
  };
  switch (message.type) {
    case "init":
      return answer(() => boot(message));
    case "compile":
      // A JSON string, which crosses postMessage as-is.
      // The program is supplied as a run supplies it, so a program that
      // imports compiles against the modules it names.
      return answer(() => {
        supply(message);
        return JSON.parse(
          self.pykCompile(message.source, message.target, message.name));
      });
    case "words":
      // What a page reads out of the compiler rather than keeping a copy
      // of: the words its editor highlights, the targets it offers, the
      // value formatter generated JavaScript is run with, and the
      // warnings its settings list.
      return answer(() => ({
        keywords: JSON.parse(self.pykKeywords()),
        builtins: JSON.parse(self.pykBuiltins()),
        targets: JSON.parse(self.pykTargets()),
        formatHelper: self.pykFormatHelper(),
        warnings: typeof self.pykWarnings === "function" ? JSON.parse(self.pykWarnings()) : [],
      }));
    case "analyze":
      return answer(() => analyze(message));
    case "highlight":
      return answer(() => highlight(message));
    case "lsp":
      return answer(() => (typeof self.pykLsp === "function"
        ? JSON.parse(self.pykLsp(message.message)) : null));
    case "lsp-idle":
      return answer(() => (typeof self.pykLspIdle === "function"
        ? JSON.parse(self.pykLspIdle()) : null));
    case "run":
      return answer(() => run(message));
    case "repl":
      return answer(() => repl(message));
    case "tinywebLog":
      tinywebLog(message.on);
      return undefined;
    case "debug":
      return answer(() => debugRequest(message));
    case "event":
      // While a program is debugged its page's events wait their turn:
      // one is delivered only when nothing else runs (`deliverQueued`).
      if (debug !== null) {
        if (message.data?.ev === "frame") {
          debug.queue = debug.queue.filter((queued) => !(queued.module === message.module
                                                         && queued.data?.ev === "frame"));
        }
        debug.queue.push(message);
        deliverQueued();
        return undefined;
      }
      try {
        live[message.module]?.pykDeliver?.(message.data);
      } catch (err) {
        self.pykOnError(describe(err));
      }
      return undefined;
    default:
      return fail(message.id, `unknown request '${message.type}'`);
  }
};

function describe(err) {
  return err && err.message ? err.message : String(err);
}

function boot({ pykingURL, libURL: lib }) {
  libURL = lib ?? new URL("../lib/", pykingURL).href;
  if (loaded) return { stamp: self.pykStamp ?? null };
  status("loading compiler");
  // The manifest is never taken from a cache, and the bundle's URL names
  // its stamp, so a cached copy of an older compiler is never loaded.
  const manifest = JSON.parse(
    fetchTextSync(pykingURL + "manifest.json?t=" + Date.now()));
  const stamp = manifest.stamp ?? null;
  self.importScripts(pykingURL + manifest.bundle +
                     (stamp === null ? "" : "?v=" + encodeURIComponent(stamp)));
  if (typeof self.pykCompile !== "function") {
    throw new Error("the compiler bundle did not register pykCompile");
  }
  loaded = true;
  self.pykStamp = stamp;
  if (Array.isArray(arguments[0]?.warnings)) applyWarnings(arguments[0].warnings);
  status("ready");
  // Which compiler this worker is running, so the page can tell when the
  // one on disk has moved on (PykingRuntime, `_checkStamp`).
  return { stamp: self.pykStamp };
}

/** The program as the only source the page supplied: everything else it
 *  imports is the standard library, fetched as it is named. */
function supply({ source, name }) {
  self.pykSources = { [name]: source };
}

/** What a program needs before it runs: {ok, externals, stdin, args}, or
 *  a refusal in `compile`'s own shape. */
function analyze(message) {
  supply(message);
  return JSON.parse(self.pykAnalyze(message.name));
}

/** Pyking source coloured as `pyk highlight` colours it, or, given
 *  `lines` instead -- another language's code cut into [kind, text]
 *  spans a line -- those spans coloured the same way: {html, rtf,
 *  text}. Throws where the lines or the options are refused, or where
 *  the bundle has no highlighter.
 *  {source, lines?, options} -> {html, rtf, text} */
function highlight({ source = "", lines = null, options = {} }) {
  const entry = lines ? self.pykHighlightSpans : self.pykHighlight;
  if (typeof entry !== "function") {
    throw new Error("this compiler bundle has no highlighter: rebuild it with make");
  }
  const answer = JSON.parse(entry(lines ? JSON.stringify(lines) : String(source),
    JSON.stringify(options ?? {})));
  if (answer.error) throw new Error(answer.error);
  return answer;
}

/** Runs a program with the interpreter. Answers {ok:true, exit?} or a
 *  refusal. Synchronous where the program needs no JavaScript module
 *  imported, so a caller that cannot wait -- the test suite -- need not. */
/** Shows the tinyweb log, or stops showing it: each line as a `debug`
 *  line, which is how the page shows what `pyk --tinyweb-log` prints on
 *  stderr (lib/tinyweb/tinyweb_external_interpreter.js), or as a
 *  `tinyweb` message where `on` is "separate". (Bool | "separate") -> () */
function tinywebLog(on) {
  self.pykTinywebSimulated = on === "separate";
  self.pykTinywebLog = on === "separate"
    ? (line) => self.postMessage({ type: "tinyweb", text: line + "\n" })
    : on ? (line) => debugOut(line + "\n") : null;
}

function run(message) {
  tinywebLog(message.tinywebLog === "separate" ? "separate" : Boolean(message.tinywebLog));
  self.pykTinywebUntil = message.tinywebUntil
    ? { events: message.tinywebUntil.events, patterns: message.tinywebUntil.patterns }
    : null;
  const analysis = analyze(message);
  if (!analysis.ok) return analysis;
  const mine = own(message);
  const needed = analysis.externals.filter((name) => !(name in mine));
  runs += 1;
  live = {};
  const start = (imported) => {
    live = imported;
    self.pykExternals = { ...imported, ...pick(mine, analysis.externals) };
    supply(message);
    // A program that waits for its page (tinyweb's `sdelay`) answers a
    // promise of its end; the worker's event loop runs meanwhile, so the
    // page's events still arrive.
    return self.pykSettle(JSON.parse(self.pykRunProgram(
      message.name + (message.release ? "\nrelease" : ""))));
  };
  if (needed.length === 0) return start({});
  return Promise.all(needed.map((name) => importExternal(name)))
    .then((modules) => start(Object.fromEntries(
      needed.map((name, k) => [name, modules[k]]))))
    .then(async (result) => {
      const replay = live.tinyweb?.pykReplay;
      if (message.tinywebEvents && result.ok && result.exit === undefined && replay) {
        await replay(message.tinywebEvents);
      }
      return result;
    })
    .then(untilReached);
}

/** A run's answer, with `until` in place of the `exit` a compare-until
 *  limit ended it with. Object -> Object */
function untilReached(result) {
  if (!self.pykTinywebUntil?.reached || !result?.ok) return result;
  const { exit, ...rest } = result;
  return { ...rest, until: true };
}

// --- the debugger ---
//
// `debug` with an `action`: "start" begins debugging a program the way
// `run` runs one (src/debug_session.ml, through the bundle's pykDebug*
// entries), and the program then runs a slice at a time on this worker's
// event loop, so a request -- a pause among them -- is answered between
// slices. "command" goes on (continue, next, in, out, pause); the rest
// read where it stopped ("frames", "scopes", "variables"), evaluate
// ("evaluate", "set") or replace a file's breakpoints ("breakpoints");
// "stop" ends it. What changes arrives unsolicited as {type: "debugger",
// state, events}: state "running", "stopped", "idle" (the top level has
// ended and its page's events are awaited), "waiting" (it waits for its
// page's clock, tinyweb's `sdelay`, whose answer `awaitAnswer` hands
// over) or "ended".

// The program being debugged: whether its slices are running, the state
// the last slice left, the page events waiting their turn, whether one
// is being delivered, what the end of the callback running resolves,
// and whether the program has a page whose events are awaited.
let debug = null;

/** One debugger request (see above). Object -> Object */
function debugRequest(message) {
  switch (message.action) {
    case "start":
      return debugStart(message);
    case "command": {
      const answer = JSON.parse(self.pykDebugCommand(message.command));
      if (debug !== null) {
        debug.state = answer.state;
        debugLoop();
      }
      return answer;
    }
    case "breakpoints":
      return JSON.parse(self.pykDebugBreakpoints(JSON.stringify({
        file: message.file, breakpoints: message.breakpoints })));
    case "frames":
      return JSON.parse(self.pykDebugFrames());
    case "scopes":
      return JSON.parse(self.pykDebugScopes(String(message.frame)));
    case "variables":
      return JSON.parse(self.pykDebugVariables(String(message.ref)));
    case "evaluate":
      return JSON.parse(self.pykDebugEvaluate(`${message.frame ?? ""}\n${message.text}`));
    case "set":
      return JSON.parse(self.pykDebugSetVariable(`${message.ref}\n${message.name}\n${message.text}`));
    case "stop":
      self.pykDebugStop();
      debug = null;
      return {};
    default:
      throw new Error(`unknown debugger request '${message.action}'`);
  }
}

/** Starts debugging a program, as `run` starts running one: answers
 *  {ok:true, breakpoints} once it is ready, or a refusal. */
function debugStart(message) {
  if (typeof self.pykDebugStart !== "function") {
    throw new Error("this compiler bundle has no debugger: rebuild it with make");
  }
  if (debug !== null) self.pykDebugStop();
  debug = null;
  tinywebLog(message.tinywebLog === "separate" ? "separate" : Boolean(message.tinywebLog));
  self.pykTinywebUntil = null;
  const analysis = analyze(message);
  if (!analysis.ok) return analysis;
  const mine = own(message);
  const needed = analysis.externals.filter((name) => !(name in mine));
  runs += 1;
  live = {};
  const start = (imported) => {
    live = imported;
    self.pykExternals = { ...imported, ...pick(mine, analysis.externals) };
    supply(message);
    const answer = JSON.parse(self.pykDebugStart(JSON.stringify({
      main: message.name,
      files: [message.name],
      stopOnEntry: Boolean(message.stopOnEntry),
      justMyCode: message.justMyCode !== false,
      release: Boolean(message.release),
      breakpoints: message.breakpoints ?? [],
    })));
    if (answer.ok) {
      debug = {
        looping: false, state: "running", queue: [], delivering: false,
        waiter: null, page: analysis.externals.includes("tinyweb"),
      };
      debugLoop();
    }
    return answer;
  };
  if (needed.length === 0) return start({});
  return Promise.all(needed.map((name) => importExternal(name)))
    .then((modules) => start(Object.fromEntries(
      needed.map((name, k) => [name, modules[k]]))));
}

/** Runs the program a slice at a time until it stops, waits or ends,
 *  telling the page what changed. */
function debugLoop() {
  if (debug === null || debug.looping) return;
  debug.looping = true;
  const slice = () => {
    if (debug === null) return;
    let answer;
    try {
      answer = JSON.parse(self.pykDebugRun("5000"));
    } catch (err) {
      answer = { state: "ended", events: [
        { kind: "done", failure: { ok: false, text: describe(err) } }] };
    }
    for (const e of answer.events) {
      if (e.kind === "callback") {
        if (e.failure) self.pykOnError(e.failure.text);
        const waiter = debug.waiter;
        debug.waiter = null;
        waiter?.();
      }
    }
    let state = answer.state;
    // A program with no page has nothing to wait for once its top level
    // has ended.
    if (state === "idle" && !debug.page) state = "ended";
    const changed = state !== debug.state || answer.events.length > 0;
    debug.state = state;
    if (changed) self.postMessage({ type: "debugger", state, events: answer.events });
    if (state === "ended") {
      self.pykDebugStop();
      debug = null;
      return;
    }
    if (state === "running") {
      setTimeout(slice, 0);
    } else {
      debug.looping = false;
      if (state === "waiting") awaitAnswer(answer.waiting);
      if (state === "idle" || state === "waiting") deliverQueued();
    }
  };
  setTimeout(slice, 0);
}

/** The program being debugged waits for its page (tinyweb's `sdelay`):
 *  once the promise kept under `id` settles, the answer is handed to the
 *  session and the slices go on. The page's events are delivered
 *  meanwhile, as they are while the program runs. Number -> () */
function awaitAnswer(id) {
  if (debug === null || debug.answering === id) return;
  debug.answering = id;
  const waits = self.pykWaits;
  const promise = waits?.get(id);
  waits?.delete(id);
  Promise.resolve(promise).then((value) => {
    if (debug === null) return;
    debug.answering = null;
    self.pykDebugAnswer(`${id}\n${JSON.stringify(value ?? null)}`);
    debug.state = "running";
    debugLoop();
  });
}

/** A callback the page made, now running in the debugger: a promise of
 *  its end, which the slices resolve (stub.js, `pyk_revive`). */
self.pykDebugAwait = () => new Promise((resolve) => {
  if (debug === null) return resolve();
  debug.waiter = resolve;
  debug.state = "running";
  debugLoop();
});

/** Delivers the next page event that waited, once nothing else runs. */
function deliverQueued() {
  if (debug === null || debug.delivering
      || (debug.state !== "idle" && debug.state !== "waiting")) return;
  const next = debug.queue.shift();
  if (next === undefined) return;
  debug.delivering = true;
  const done = () => {
    if (debug === null) return;
    debug.delivering = false;
    deliverQueued();
  };
  let answer;
  try {
    answer = live[next.module]?.pykDeliver?.(next.data);
  } catch (err) {
    self.pykOnError(describe(err));
  }
  if (answer && typeof answer.then === "function") answer.then(done, done);
  else done();
}

// The REPL's modules implemented in JavaScript: the worker's own `io`
// and `sys` -- with nothing to read and no arguments -- and each other
// one as an entry first imports it, kept for the rest of the session.
let replModules = null;

/** One request of the REPL: "start", "line", "complete" or "submit" (see above).
 *  An entry importing tinyweb is refused here: its page is the Run's. */
function repl({ action, text = "" }) {
  if (typeof self.pykReplStart !== "function") {
    throw new Error("this compiler bundle has no REPL: rebuild it with make");
  }
  if (action === "start") {
    replModules = own({ stdin: "", args: [] });
    return JSON.parse(self.pykReplStart());
  }
  if (action === "line") return JSON.parse(self.pykReplLine(text));
  if (action === "complete") return JSON.parse(self.pykReplComplete(text));
  if (replModules === null) replModules = own({ stdin: "", args: [] });
  const needed = JSON.parse(self.pykReplImports(text))
    .filter((name) => !(name in replModules));
  if (needed.includes("tinyweb")) {
    return {
      errors: ["tinyweb draws on a page of its own, so it cannot be imported "
               + "at the REPL: write the program in the editor and press Run."],
      pending: text,
      bindings: null,
    };
  }
  const submit = () => {
    self.pykExternals = replModules;
    return JSON.parse(self.pykReplSubmit(text));
  };
  if (needed.length === 0) return submit();
  return Promise.all(needed.map((name) => importExternal(name)))
    .then((modules) => {
      needed.forEach((name, k) => { replModules[name] = modules[k]; });
      return submit();
    });
}

function pick(table, names) {
  return Object.fromEntries(names.filter((n) => n in table).map((n) => [n, table[n]]));
}

/** A module's implementation for the interpreter, imported from lib/ --
 *  `<name>_external_interpreter.js` where the library has one, and its
 *  browser implementation otherwise; a fresh instance for each run,
 *  since a module keeps what a program gave it. */
function importExternal(name) {
  const at = (kind) => libURL + `${name}/${name}_external_${kind}.js`;
  const kind = existsSync(at("interpreter")) ? "interpreter" : "browser";
  return import(at(kind) + `?run=${runs}`);
}

/** The worker's own `io` and `sys`: the page's output pane for standard
 *  output, the text it collected for standard input, and the arguments it
 *  was given. The rest of `sys` answers as its browser implementation
 *  does -- not supported -- saying so in the pane. */
function own(message) {
  const input = { text: message.stdin ?? "", at: 0 };
  const atEnd = () => input.at >= input.text.length;
  const line = () => {
    if (atEnd()) return "";
    const end = input.text.indexOf("\n", input.at);
    const stop = end < 0 ? input.text.length : end;
    let taken = input.text.slice(input.at, stop);
    input.at = end < 0 ? input.text.length : end + 1;
    if (taken.endsWith("\r")) taken = taken.slice(0, -1);
    return taken;
  };
  const list = (items) => {
    const array = items.slice();
    array.pykList = true;
    return array;
  };
  const unsupported = (what) =>
    stdout(`sys.${what}: not supported in a browser\n`);
  return {
    io: {
      write: (text) => stdout(text),
      write_line: (text) => stdout(text + "\n"),
      prompt_line: (prompt) => {
        stdout(prompt);
        const read = line();
        stdinEcho(read + "\n");
        return read;
      },
      read: () => {
        const rest = input.text.slice(input.at);
        input.at = input.text.length;
        return rest;
      },
      is_eof: () => atEnd(),
    },
    sys: {
      args: () => list(message.args ?? []),
      env: () => { unsupported("env"); return list([]); },
      prog_name: () => { unsupported("prog_name"); return ""; },
      prog_path: () => { unsupported("prog_path"); return ""; },
      // lib/sys's `exit` is written in Pyking over this one, so that it
      // answers whatever type its caller wants (lib/sys/sys.pyk).
      host_exit: (code) => {
        const stop = new Error(`exit ${code}`);
        stop.pykExit = code;
        throw stop;
      },
    },
  };
}

/** Whether the server has a file at url. String -> Bool */
function existsSync(url) {
  const request = new XMLHttpRequest();
  request.open("HEAD", url, false);
  try {
    request.send(null);
  } catch {
    return false;
  }
  return request.status === 200;
}

// Synchronous on purpose: `importScripts` is synchronous too, and neither
// the boot nor an import resolved in the middle of checking a program has
// anything to interleave with. A worker may block; the page may not.
function fetchTextSync(url) {
  const request = new XMLHttpRequest();
  request.open("GET", url, false);
  request.send(null);
  if (request.status !== 200 && request.status !== 0) {
    throw new Error(`cannot fetch ${url}: ${request.status}`);
  }
  return request.responseText;
}
