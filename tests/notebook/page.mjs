// Drives a notebook page in a real, headless Chromium, over the DevTools
// protocol with node's own WebSocket -- no package needed -- and checks
// what its tasks and quizzes do, and what a reload onto a new build of the
// website would lose and keeps: tests/test_notebook.py serves
// tests/notebook/features.md and runs this against it, once in student
// mode and once in teacher mode.
//
// Usage: node page.mjs <chromium> <url> <student|teacher> <document>
// Writes {checks, failures} as JSON. <document> is the file the server
// serves, a copy: in teacher mode the driver edits it to see the page
// reload, and in both drawing.md beside it saves its picture there.

import fs from "node:fs";
import path from "node:path";

import { progress, start } from "../chromium.mjs";

const [browser, url, mode, served] = process.argv.slice(2);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// What runs in the page: helpers, then one script per phase, each
// answering [[label, ok, detail]].
const HELPERS = `
  const $ = (s, root = document) => root.querySelector(s);
  const $$ = (s, root = document) => [...root.querySelectorAll(s)];
  const hidden = (el) => !el || el.closest(".pkn-hidden") !== null;
  const nb = window.pykingNotebook;
  const task = (n) => $$(".pkn-taskbox")[n - 1];
  const quiz = (n) => $("#quiz-" + n);
  const settle = async (box) => {
    await new Promise((r) => setTimeout(r, 100));
    for (let i = 0; i < 300 && /Running|Checking/.test($("[data-r=feedback]", box).textContent); i++) {
      await new Promise((r) => setTimeout(r, 100));
    }
    return $("[data-r=feedback]", box).innerText;
  };
  const submit = async (n, source) => {
    if (source !== undefined) nb.cells.filter((c) => c.spec.attrs.task || c.spec.attrs.practice)[n - 1].setSource(source);
    $("[data-r=submit]", task(n)).click();
    return settle(task(n));
  };
  const answer = (n, chosen) => {
    const inputs = $$("input", quiz(n));
    for (const [k, input] of inputs.entries()) if (input.checked !== chosen.includes(k)) input.click();
    $("[data-r=submit]", quiz(n)).click();
    return $("[data-r=feedback]", quiz(n)).innerText;
  };
  const checks = [];
  const check = (label, ok, detail = "") => checks.push([label, !!ok, String(detail).slice(0, 300)]);
`;

const SOLUTION = JSON.stringify('import io\nimport sys\nline = io.read_line()\n'
  + 'print(line, "/", line)\nprint("args:", sys.args())\n');

const SILENT = JSON.stringify('import tinyweb as tw\ntw.web_init(0)\ntw.button("More")\n');
const COUNTER = JSON.stringify('use mutation\nimport tinyweb as tw\nvar n = 0\ntw.web_init(0)\n'
  + 'shown = tw.label("0")\ndef more():\n    n := n + 1\n    tw.set_text(shown, string(n))\n'
  + '    print(n)\ntw.button("More", on_click = more)\n');
const ARROWS = JSON.stringify('import tinyweb as tw\ntw.web_init(0)\ntw.canvas(50, 50)\n'
  + 'def pressed(key: String):\n    print(key)\ntw.on_key(pressed)\n');

// What the website asks before it reloads a page onto a new build:
// whether a reload now would lose something -- a cell running, a page its
// program still shows -- and what was typed into a cell, kept across it.
const CELLS_KEPT = `(async () => { ${HELPERS}
  const cell = nb.cells[0];
  const original = cell.source();
  check("with nothing running, a reload loses nothing", !nb.busy());
  cell.setSource(${COUNTER});
  const ran = cell.run();
  check("a cell running is something to lose", nb.busy());
  await ran;
  check("and so is a page its program still shows", nb.busy() && cell.host?.used
    && !cell.host.frozen);
  nb.stop();
  check("until the program is stopped", !nb.busy() && cell.host.frozen);
  const key = "pyking-cells.edits:" + location.pathname;
  cell.setSource(original + "# edited\\n");
  nb.saveForReload();
  check("what was typed into a cell is kept for a reload onto a new build",
    JSON.parse(sessionStorage.getItem(key) ?? "{}")[cell.spec.id] === original + "# edited\\n",
    sessionStorage.getItem(key));
  cell.setSource(original);
  nb.restoreEdits();
  check("and put back after it, once", cell.source() === original + "# edited\\n"
    && sessionStorage.getItem(key) === null, cell.source());
  cell.setSource(original);
  nb.saveForReload();
  check("a cell as the page wrote it is not kept", sessionStorage.getItem(key) === null);

  // A program listening for keys has them while its page has the focus:
  // the arrows and the space bar go to it, and do not scroll the notebook.
  // Run as a reader does, with the button, so that no editor has the
  // focus; the page takes it once its renderer has mounted and been told
  // the program listens for keys.
  cell.setSource(${ARROWS});
  cell.ui.run.focus();
  cell.ui.run.click();
  const page = cell.ui.page;
  for (let i = 0; i < 100 && !page.matches(":focus-within"); i++)
    await new Promise((resolve) => setTimeout(resolve, 100));
  check("a page listening for keys takes the focus, and shows it",
    page.matches(":focus-within") && getComputedStyle(page).boxShadow !== "none",
    document.activeElement?.className + " " + getComputedStyle(page).boxShadow);
  const keys = ["ArrowDown", "ArrowUp", " ", "x"].map((key) => {
    const event = new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
    page.dispatchEvent(event);
    return event.defaultPrevented;
  });
  check("its arrows and space bar do not scroll the notebook, other keys are left alone",
    JSON.stringify(keys) === "[true,true,true,false]", JSON.stringify(keys));
  for (let i = 0; i < 100 && !/x/.test(cell.ui.stdout.textContent); i++)
    await new Promise((resolve) => setTimeout(resolve, 100));
  check("and the program is given every one of them",
    cell.ui.stdout.textContent === "ArrowDown\\nArrowUp\\n \\nx\\n",
    JSON.stringify(cell.ui.stdout.textContent));
  nb.stop();
  cell.setSource(original);
  return checks;
})()`;

const STUDENT = [`(async () => { ${HELPERS}
  let r = nb.results();
  check("twelve open items, worth 12 with 9 to pass",
    r.total === 12 && r.solved === 0 && r.max === 12 && r.pass === 9, JSON.stringify(r));
  check("the rules show max and pass", /12\\s*points/.test($(".pkn-rules").innerText)
    && /Required passing score:\\s*9/.test($(".pkn-rules").innerText), $(".pkn-rules")?.innerText);
  check("a progress bar at the top and at the end", $$(".pkn-progress").length === 2);
  check("the solution is hidden, and can be asked for",
    hidden($("[data-r=solution]", task(1))) && !hidden($("[data-r=show]", task(1))));
  check("only the visible tests are shown", $$(".pkn-io", task(1)).length === 2,
    $$(".pkn-io", task(1)).length);
  check("a solution that is not available cannot be asked for",
    hidden($("[data-r=show]", task(3))));
  check("no answer key", $$(".pkn-answer-key").length === 0);
  {
    // A stdin field is as tall as its text, up to eight lines, and
    // scrolls beyond that; it follows what is typed.
    const field = $$("textarea.pkn-stdin").find((t) => t.value.trim() === "Grace");
    const before = field?.value;
    // Shown while it is measured: a cell shows it only once it knows the
    // program reads stdin, which may not have happened yet.
    const hiders = [];
    for (let el = field; el; el = el.parentElement) {
      if (el.classList.contains("pkn-hidden")) { hiders.push(el); el.classList.remove("pkn-hidden"); }
    }
    const type = (text) => {
      field.value = text;
      field.dispatchEvent(new Event("input", { bubbles: true }));
      return field.rows;
    };
    const lines = (n) => Array.from({ length: n }, (_, k) => "line " + (k + 1)).join("\\n");
    const shown = field?.rows;
    const three = field && type(lines(3));
    const eight = field && type(lines(8));
    const fitsEight = field && field.scrollHeight <= field.clientHeight + 1;
    const twelve = field && type(lines(12));
    const scrolls = field && field.scrollHeight > field.clientHeight + 1;
    const final = field && type(lines(3) + "\\n");
    const empty = field && type("");
    check("a stdin field shows each line of its text, up to eight, then scrolls",
      shown === 1 && three === 3 && eight === 8 && fitsEight && twelve === 8 && scrolls
      && final === 3 && empty === 1,
      JSON.stringify({ found: !!field, values: $$("textarea.pkn-stdin").map((t) => t.value).slice(0, 4),
        shown, three, eight, fitsEight, twelve, scrolls, final, empty }));
    if (field) type(before);
    for (const el of hiders) el.classList.add("pkn-hidden");
  }
  const norun = $$(".pkn-cell.pkn-norun");
  const printed = norun.find((c) => c.innerText.includes('print("shown, not run")'));
  check("a norun block is a cell, highlighted and read-only, with no Run button",
    norun.length >= 4 && norun.every((c) => !$(".pkn-run", c) && $(".pkn-cell-tags .pkn-copy", c))
    && nb.shown.every((c) => !c.editor || c.editor.getReadOnly())
    && !nb.cells.some((c) => c.element.classList.contains("pkn-norun")),
    norun.length + " norun cells");
  check("and what a norun block prints stands in its cell, as a run cell's does",
    printed && $(".pkn-cell-main > .pkn-io-stdout", printed)?.innerText.includes("shown, not run"),
    printed?.innerHTML.slice(0, 300));
  check("an ordinary cell's visible stdout is shown, a hidden one not",
    $$(".pkn-io-stdout").some((b) => b.innerText.includes("my out"))
    && !$$(".pkn-io").some((b) => b.innerText.includes("echo me"))
    && $$(".pkn-io-stderr").some((b) => b.innerText.includes("to stderr")));

  // Example blocks: the input each gives its task's solution, and what
  // the solution printed and drew with it, once it has run.
  for (let i = 0; i < 300 && $$(".pkn-example-wait").length; i++) await new Promise((r) => setTimeout(r, 100));
  const shows = $$(".pkn-example");
  const shownText = (box, kind) => $(".pkn-io-" + kind + " .pkn-io-text", box)?.textContent;
  check("an example shows its args and stdin, and what the solution printed with them",
    shows.length === 2 && $$(".pkn-io", shows[0])[0]?.innerText.includes("my 123")
    && shownText(shows[0], "stdin") === "Hello"
    && shownText(shows[0], "stdout") === 'Hello / Hello\\nargs: ["my", "123"]'
    && !$(".pkn-io-image", shows[0]),
    shows.map((b) => b.innerText).join(" | "));
  check("output = stdout,image shows what it drew too, and no args where there are none",
    shows[1] && $(".pkn-io-image canvas", shows[1]) !== null && $(".pkn-io-stdout", shows[1]) !== null
    && !shows[1].innerText.includes("args"),
    shows[1]?.innerHTML.slice(0, 300));
  check("an example's stdin and stdout can be copied",
    shows[0] && $(".pkn-io-stdin .pkn-copy", shows[0]) && $(".pkn-io-stdout .pkn-copy", shows[0]));

  let said = await submit(1);
  const asks = nb.cells.find((c) => c.spec.source.includes('print("hello", io.read_line(), sys.args())'));
  asks.setSource('import io\\nname = io.read_line("who? ")\\nprint("hi", name)\\n');
  await asks.run();
  for (let i = 0; i < 300 && asks.state !== "idle"; i++) await new Promise((r) => setTimeout(r, 100));
  check("a cell shows what its program writes, not what it reads",
    asks.ui.stdout.textContent === "who? hi Ada\\n", JSON.stringify(asks.ui.stdout.textContent));
  asks.reset();
  check("a wrong answer uses an attempt and points to the result diff",
    said.includes("Not completely correct. Please look at the result diff to see what was "
      + "expected and what your program did.") && said.includes("2 attempts left"), said);
  check("with the result diff's button in the box, under what it says",
    !hidden($("[data-r=feedback] [data-r=diff]", task(1)))
    && $("[data-r=feedback] [data-r=diff]", task(1)).previousElementSibling !== null,
    $("[data-r=feedback]", task(1)).innerHTML);
  said = await submit(1, ${SOLUTION});
  check("the right answer solves it, with full points",
    said.includes("Solved") && said.includes("5 of 5"), said);
  check("a solved task is marked", task(1).dataset.state === "solved"
    && $(".pkn-badge-solved", task(1)) !== null);
  $("[data-r=show]", task(1)).click();
  check("asking shows the solution", !hidden($("[data-r=solution]", task(1))));

  said = await submit(2, 'print("Hello, world")');
  check("a task with no solution is checked against its stdout", said.includes("Solved"), said);

  await submit(3);
  said = await submit(3);
  check("out of attempts, a task is failed and closed",
    task(3).dataset.state === "failed" && $("[data-r=submit]", task(3)).disabled
    && said.includes("No attempts"), said);

  said = await submit(4, ${SILENT});
  $("[data-r=diff]", task(4))?.click();
  await new Promise((r) => setTimeout(r, 300));
  const eventsDiff = $(".pkn-diff")?.innerText ?? "";
  check("an answer is sent the test's events, and fails where its clicks print nothing",
    said.includes("Not completely correct") && eventsDiff.includes("The output is not what it should be")
    && eventsDiff.includes("click"), said + " | " + eventsDiff.slice(0, 300));
  document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  said = await submit(4, ${COUNTER});
  check("and is solved where they print what the solution's do", said.includes("Solved"), said);

  said = answer(1, [1]);
  check("a wrong choice shows why", !hidden($("[data-explain='1']", quiz(1)))
    && $("[data-explain='1']", quiz(1)).innerText.includes("checker"), said);
  said = answer(1, [0]);
  check("the right choice solves the quiz", quiz(1).dataset.state === "solved"
    && said.includes("2 of 2"), said);

  said = answer(2, [1]);
  check("a checkbox quiz says a right answer was missed",
    said.includes("not checked") && said.includes("1 attempt left"), said);
  said = answer(2, [0]);
  check("out of attempts, an available quiz reveals its answers",
    quiz(2).dataset.state === "failed" && said.includes("marked")
    && $$("[data-mark]", quiz(2)).filter((m) => m.innerHTML !== "").length === 3, said);

  check("a quiz shows its question inside its box, then its rule",
    $(".pkn-quiz-question", quiz(3))?.innerText.includes("static type checking")
    && $(".pkn-quiz-hint", quiz(3)).innerText.includes("exactly 2 alternatives are correct"),
    $(".pkn-quiz-hint", quiz(3))?.innerText);
  said = answer(3, [1, 2]);
  check("one point per right answer, in its one attempt",
    quiz(3).dataset.state === "failed" && said.includes("1 of 2 points")
    && $("[data-r=badges]", quiz(3)).innerText.includes("1 of 2 points"), said);

  r = nb.results();
  check("the results: four solved, 8 points, not passed",
    r.solved === 4 && r.points === 8 && r.passed === false && r.done === false, JSON.stringify(r));
  check("the progress bar says so", $(".pkn-progress").innerText.includes("Received 8 of 12 points."), $(".pkn-progress").innerText);
  return checks;
})()`, "reload", `(async () => { ${HELPERS}
  const r = nb.results();
  check("progress is kept over a reload", r.solved === 4 && r.points === 8, JSON.stringify(r));
  check("so is the code of a task",
    nb.cells.filter((c) => c.spec.attrs.task)[0].source().includes("read_line"));
  check("and a failed task stays closed", $("[data-r=submit]", task(3)).disabled);
  window.confirm = () => true;
  $(".pkn-start-over").click();
  const after = nb.results();
  check("start over forgets every answer", after.solved === 0 && after.points === 0
    && nb.cells.filter((c) => c.spec.attrs.task)[0].source() === 'print("Add your code here")',
    JSON.stringify(after));
  return checks;
})()`, CELLS_KEPT];

// drawing.md, opened beside features.md: the picture its solution saves,
// a task submitted with git, and -- for a student -- answers that
// fail, the diff of the first test that did not match, and answers that
// pass.
const SQUARE = (color, grow = "") => JSON.stringify("import tinyweb as tw\nimport tinyweb.color as color\nimport io\n"
  + `size = int(io.read_line())${grow}\nc = tw.canvas(100, 100)\n`
  + `tw.rect(c, 10, 10, size, size, color.hex(0x${color.slice(1)}))\nprint(size)\n`);
const DOUBLING = (second) => JSON.stringify("import io\na = int(io.read_line())\n"
  + `b = int(io.read_line())\nprint(a * 2, ${second})\n`);
// Two beats of drums, each a list of the drums it plays in that order
// where the input names them (the hihat always), and a pause after the
// last where `rest`.
const DRUMS = (first, second, rest) => {
  const play = (drums) => drums.map((d) => d === "hihat" ? "tw.play(hihat)\n"
    : `if text.contains(line, "${d}"):\n    tw.play(${d})\n`).join("");
  return JSON.stringify("import io\nimport text\nimport tinyweb as tw\nline = io.read_line()\n"
    + 'kick = tw.load_sample("kick1.wav")\nsnare = tw.load_sample("snare1.wav")\n'
    + 'hihat = tw.load_sample("hihat1.wav")\n'
    + play(first) + "tw.sdelay(0.25)\n" + play(second) + (rest ? "tw.sdelay(0.25)\n" : ""));
};
const DRAWING = `(async () => { ${HELPERS}
  const until = async (test, ms = 30000) => {
    for (let i = 0; i < ms / 100; i++) {
      if (await test()) return true;
      await new Promise((r) => setTimeout(r, 100));
    }
    return false;
  };
  const picture = () => [...document.querySelectorAll(".pkn-prose img")]
    .find((img) => img.src.startsWith("blob:"));
  check("the picture a solution saves is made, and shown where the text names it",
    await until(() => picture()?.complete && picture().naturalWidth === 100),
    [...document.querySelectorAll(".pkn-prose img")].map((img) => img.src).join(" "));
  const git = task(3);
  check("a task submitted with git says so, with nothing to submit",
    !hidden($("[data-r=git]", git)) && /Please submit via your git account/.test($("[data-r=git]", git).innerText)
    && hidden($("[data-r=submit]", git)) && /submitted with git/.test($("[data-r=badges]", git).innerText),
    git.innerText);
  check("its note stands where Submit would",
    $("[data-r=git]", git).parentElement === $("[data-r=actions]", git), git.innerHTML.slice(0, 300));
  const gitCell = nb.cells.find((c) => c.spec.source.includes('print("you wrote"'));
  check("its code and its visible stdin are still shown",
    gitCell && !hidden(gitCell.element) && git.contains(gitCell.element) && !hidden($("[data-r=run]", gitCell.element))
    && $$(".pkn-io-stdin", git).some((b) => b.innerText.includes("pushed")), git.innerText);
  if (gitCell) {
    gitCell.ui.stdin.value = "pushed\\n";
    await gitCell.run();
    for (let i = 0; i < 300 && gitCell.state !== "idle"; i++) await new Promise((r) => setTimeout(r, 100));
  }
  check("and its code runs", gitCell?.ui.stdout.textContent === "you wrote pushed\\n",
    JSON.stringify(gitCell?.ui.stdout.textContent));
  // Copy to clipboard: a cell's code, a stdin box, and what a cell printed.
  const copied = [];
  const realWrite = navigator.clipboard?.writeText;
  try {
    Object.defineProperty(navigator, "clipboard", { configurable: true,
      value: { writeText: async (text) => { copied.push(text); } } });
    for (const button of [$(".pkn-cell-tags .pkn-copy", gitCell.element),
                          $(".pkn-io-stdin .pkn-copy", git),
                          $(".pkn-output .pkn-copy", gitCell.element)]) {
      button?.click();
      await new Promise((r) => setTimeout(r, 50));
    }
  } finally {
    if (realWrite) Object.defineProperty(navigator, "clipboard", { configurable: true,
      value: { writeText: realWrite } });
  }
  check("copy buttons copy a cell's code, a stdin box and a cell's output",
    JSON.stringify(copied) === JSON.stringify([gitCell.source(), "pushed", "you wrote pushed\\n"])
    && $(".pkn-io-stdin .pkn-copy", git).classList.contains("pkn-copied"),
    JSON.stringify(copied));
  check("every code, stdin and stdout field has a copy button",
    $$(".pkn-cell").every((c) => $(".pkn-cell-tags .pkn-copy", c))
    && $$(".pkn-io").every((b) => $(".pkn-copy", b))
    && $$("textarea.pkn-stdin").every((t) => $(".pkn-copy", t.parentElement))
    && $$(".pkn-static, .pkn-prose pre.pkn-code").every((c) => $(".pkn-copy", c.parentElement)),
    $$(".pkn-cell").length + " cells");
  check("the rules count it in the total, and say nothing of git",
    /9\\s*points in total/.test($(".pkn-rules").innerText) && !/git/.test($(".pkn-rules-limits").innerText),
    $(".pkn-rules").innerText);
  const r = nb.results();
  check("the totals leave it out, but max counts it", r.total === 3 && r.max === 9, JSON.stringify(r));
  if (nb.cfg.mode === "teacher") {
    check("a teacher sees its solution", !hidden($("[data-r=solution]", git)));
    return checks;
  }
  check("a student does not see its solution, nor a button for it",
    hidden($("[data-r=solution]", git)) && hidden($("[data-r=show]", git)));
  check("a split stdin block is shown once", $$(".pkn-io-stdin", task(2)).length === 1,
    $$(".pkn-io-stdin", task(2)).length);

  const diff = () => $("[data-r=diff]", task(1));
  check("no diff to see before a Submit", hidden(diff()));
  // The wrong answer also plays a tone and waits. Its solution says
  // run_on_submit = true, so Submit runs it in its cell first, as Run
  // does, which waits; checking it then does not,
  // and its picture in the diff makes no sound.
  const squareCell = nb.cells.filter((c) => c.spec.attrs.task)[0];
  squareCell.setSource(${SQUARE("#0000ff", " + 1\ntw.sound.tone(440.0)\ntw.sdelay(6.0)")});
  const count = $("[data-r=count]", task(1)).textContent;
  const feedback = () => $("[data-r=feedback]", task(1)).textContent;
  const started = performance.now();
  $("[data-r=submit]", task(1)).click();
  const ranFirst = await until(() => /Running your program/.test(feedback()), 2000);
  await until(() => /Checking/.test(feedback()), 30000);
  const checking = performance.now();
  let fb = await settle(task(1));
  const checked = performance.now();
  check("Submit runs the answer in its cell first", ranFirst
    && $("[data-r=count]", task(1)).textContent !== count, count + " " + feedback());
  check("and checks it only once that run has waited for its sdelay",
    checking - started >= 6000, Math.round(checking - started) + " ms");
  check("a drawing that is not the solution's fails", /Not completely correct/.test(fb), fb);
  check("checking an answer does not wait for its sdelay",
    checked - checking < 5000, Math.round(checked - checking) + " ms");
  check("and offers to see the diff", !hidden(diff()));
  const RealAudio = window.AudioContext;
  let sounding = 0;
  window.AudioContext = class extends RealAudio {
    constructor(...args) { super(...args); sounding += 1; }
  };
  diff().click();
  check("the diff shows both pictures", await until(() => $$(".pkn-diff canvas[data-tinyweb-id]").length === 2),
    $$(".pkn-diff canvas").length);
  await new Promise((r) => setTimeout(r, 300));
  window.AudioContext = RealAudio;
  check("the diff's pictures make no sound", sounding === 0, sounding + " audio contexts");
  const modal = $(".pkn-diff");
  const text = modal.innerText;
  check("the diff says what differs", /drew with tinyweb is not what it should be/.test(text),
    text.slice(0, 400));
  check("it names the two sides", /Your submission/.test(text) && /Possible solution/.test(text), text.slice(0, 200));
  check("it shows the test case's stdin and args",
    $$(".pkn-diff-case .pkn-io-text", modal).map((e) => e.innerText.trim()).join("|") === "10|(none)",
    $$(".pkn-diff-case .pkn-io-text", modal).map((e) => e.innerText).join("|"));
  const red = $$(".pkn-diff-line.pkn-diff-del", modal).map((e) => e.innerText);
  const green = $$(".pkn-diff-line.pkn-diff-add", modal).map((e) => e.innerText);
  check("what only the submission drew is red, what only the solution drew green",
    red.some((l) => l.includes("#0000ff")) && green.some((l) => l.includes("#ff0000"))
    && !red.some((l) => l.includes("#ff0000")),
    JSON.stringify([red, green]));
  check("output that differs only as diff-allowed allows is said to be the same",
    /Standard output\\s*the same/.test(text), text.slice(0, 600));
  check("and its lines are marked as an allowed difference",
    $$(".pkn-diff-line.pkn-diff-allowed", modal).map((e) => e.innerText).join(" ") === "11 10",
    $$(".pkn-diff-line.pkn-diff-allowed", modal).map((e) => e.innerText).join(" "));
  document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  check("Escape closes it", !$(".pkn-diff"));
  fb = await submit(1, ${SQUARE("#ff0000", " + 3")});
  check("a square three pixels too big fails", /Not completely correct/.test(fb), fb);
  fb = await submit(1, ${SQUARE("#ff0000", " - 2")});
  check("one two pixels too small, which diff-allowed allows, solves it", /Solved/.test(fb), fb);
  check("and the diff is gone", hidden(diff()));

  fb = await submit(2, ${DOUBLING("if a == 3 then 0 else b * 2")});
  check("an answer wrong on the second piece of input fails", /Not completely correct/.test(fb), fb);
  $("[data-r=diff]", task(2)).click();
  const second = await until(() => $(".pkn-diff")) && $(".pkn-diff");
  check("the diff is of that piece of input",
    $(".pkn-diff-case .pkn-io-text", second)?.innerText.trim() === "3\\n4",
    $(".pkn-diff-case .pkn-io-text", second)?.innerText);
  check("a line that differs is red on the left and green on the right",
    $$(".pkn-diff-del", second).some((e) => e.innerText === "6 0")
    && $$(".pkn-diff-add", second).some((e) => e.innerText === "6 8"),
    $$(".pkn-diff-table", second).map((e) => e.innerText).join(" | "));
  check("with no tinyweb, no pictures", $$(".pkn-diff canvas", second).length === 0);
  check("and no tinyweb sections, but the standard output",
    !/tinyweb:/.test(second.innerText) && /Standard output/.test(second.innerText),
    second.innerText.slice(0, 400));
  $("[data-r=close]", second.closest(".pkn-modal-backdrop")).click();
  check("its close button closes it", !$(".pkn-diff"));

  // A diff of two programs that print nothing, one of which only made an
  // empty canvas: its commands are shown, but no pictures and no output.
  const widget = nb.activities.map((a) => a.widgets[task(1).id]).find(Boolean);
  const quiet = (tinyweb, page) => ({ ok: true, stdout: "", stderr: "", exit: 0, tinyweb, page });
  widget.lastFailure = { problem: "What it drew with tinyweb is not what it should be.",
    stdin: "", args: "", test: {},
    answer: quiet('canvas "canvas" 100 100\\n', [["tinyweb", [{ op: "canvas", id: "canvas", width: 100, height: 100 }]]]),
    expected: quiet("", []) };
  await widget.showDiff();
  const empty = $(".pkn-diff").innerText;
  check("a diff where nothing is drawn shows no pictures", !/what each drew/.test(empty), empty);
  check("one where something was sent shows the commands", /the commands each sent/.test(empty), empty);
  check("one where nothing is printed shows no standard output", !/Standard output/.test(empty), empty);
  document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));

  // The drums: optional-last and any-order.
  fb = await submit(4, ${DRUMS(["hihat", "kick", "snare"], ["hihat"], false)});
  check("the snare a beat early fails", /Not completely correct/.test(fb), fb);
  $("[data-r=diff]", task(4)).click();
  const drums = await until(() => $(".pkn-diff")) && $(".pkn-diff");
  const yellow = $$(".pkn-diff-line.pkn-diff-allowed", drums).map((e) => e.innerText);
  const wrong = $$(".pkn-diff-line.pkn-diff-del, .pkn-diff-line.pkn-diff-add", drums).map((e) => e.innerText);
  check("its diff marks the drums in another order as allowed, and the snare as wrong",
    yellow.some((l) => l.includes("hihat1.wav")) && wrong.some((l) => l.includes("snare1.wav"))
    && !wrong.some((l) => l.includes("hihat1.wav")),
    JSON.stringify([yellow, wrong]));
  check("and its commands are not said to be the same", !/commands each sent its page\\s*the same/.test(drums.innerText),
    drums.innerText.slice(0, 600));
  document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  fb = await submit(4, ${DRUMS(["hihat", "kick"], ["hihat", "snare"], true)});
  check("drums of a beat in another order, and a pause at the end, solve it", /Solved/.test(fb), fb);
  widget.lastFailure = { ...widget.lastFailure,
    answer: quiet("", []), expected: quiet("", []), problem: "Your program ended with status 1, and should end with 0." };
  widget.lastFailure.answer.exit = 1;
  await widget.showDiff();
  const bare = $(".pkn-diff").innerText;
  check("and one where neither sent tinyweb anything shows no tinyweb sections",
    !/tinyweb:/.test(bare) && /ended with status 1/.test(bare), bare);
  document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  widget.lastFailure = null;
  return checks;
})()`;

const TEACHER = [`(async () => { ${HELPERS}
  check("the solution is shown, with no button", !hidden($("[data-r=solution]", task(1)))
    && hidden($("[data-r=show]", task(1))));
  check("even one that is not available", !hidden($("[data-r=solution]", task(3))));
  check("every test is shown", $$(".pkn-io", task(1)).length === 4,
    $$(".pkn-io", task(1)).length);
  check("every quiz has its answer key", $$(".pkn-answer-key").length === 3);
  check("hidden output under a cell is shown too",
    $$(".pkn-io").some((b) => b.innerText.includes("echo me")));
  check("a quiz's button says Submit", $("[data-r=submit]", quiz(1))?.innerText === "Submit");
  check("a one_point_correct quiz does not count its attempts",
    !$("[data-r=badges]", quiz(3)).innerText.includes("attempt"),
    $("[data-r=badges]", quiz(3)).innerText);

  for (let i = 0; i < 1200 && nb.checked === undefined; i++) await new Promise((r) => setTimeout(r, 100));
  const reports = $$(".pkn-check:not(.pkn-check-summary)");
  check("the checks ran", nb.checked !== undefined && nb.checked.length === 0,
    JSON.stringify(nb.checked));
  check("a check under every task, quiz, cell and the rules",
    reports.length === 13 + nb.cells.filter((c) => !c.spec.attrs.task && !c.spec.attrs.practice
      && !c.spec.attrs.solution).length + 1,
    reports.length);
  check("each of them says no problems, in green",
    reports.every((r) => $(".pkn-check-good", r)?.innerText.includes("no problems")),
    reports.map((r) => r.innerText).join(" | "));
  check("so does the line at the top",
    $(".pkn-check-summary .pkn-check-good")?.innerText.includes("no problems found in this notebook"),
    $(".pkn-check-summary")?.innerText);
  check("a quiz's check is right below it and its answer key",
    quiz(1).nextElementSibling?.classList.contains("pkn-answer-key")
    && quiz(1).nextElementSibling.nextElementSibling?.classList.contains("pkn-check"));
  return checks;
})()`, "edit", `(async () => { ${HELPERS}
  for (let i = 0; i < 1200 && nb.checked === undefined; i++) await new Promise((r) => setTimeout(r, 100));
  const scroller = document.scrollingElement;
  check("the page reloaded where it was scrolled to",
    Math.abs(scroller.scrollTop - Number(sessionStorage.getItem("scrolled"))) < 5,
    scroller.scrollTop + " " + sessionStorage.getItem("scrolled"));
  const bad = $$(".pkn-check").filter((r) => $(".pkn-check-bad", r));
  check("the edited file's problem is shown where it is, in red",
    bad.length === 2 && bad.some((r) => r.innerText.includes("an answer block belongs right after its quiz"))
    && bad.some((r) => r.classList.contains("pkn-check-summary") && r.innerText.includes("1 problem found")),
    bad.map((r) => r.innerText).join(" | "));
  return checks;
})()`];

let output = { checks: 0, failures: [] };
let chrome = null;
try {
  chrome = await start(browser, "pyk-notebook-");
  const { send } = chrome;
  const { targetId } = await send("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await send("Target.attachToTarget", { targetId, flatten: true });
  await send("Runtime.enable", {}, sessionId);
  const evaluate = async (expression) => {
    const result = await send("Runtime.evaluate",
      { expression, awaitPromise: true, returnByValue: true }, sessionId);
    if (result.exceptionDetails) {
      throw new Error(result.exceptionDetails.exception?.description || result.exceptionDetails.text);
    }
    return result.result.value;
  };
  const ready = async () => {
    for (let i = 0; i < 600; i++) {
      await sleep(100);
      try {
        if (await evaluate("!!window.pykingNotebook && "
          + "document.querySelector('.pkn-status')?.textContent.includes('ready')")) return;
      } catch {
        /* still loading */
      }
    }
    throw new Error("the notebook did not become ready");
  };
  progress(`${mode}: loading the page`);
  await send("Page.navigate", { url }, sessionId);
  await ready();
  await evaluate("localStorage.clear(); location.reload(); true");
  await ready();
  const phases = mode === "teacher" ? TEACHER : STUDENT;
  for (const [k, phase] of phases.entries()) {
    progress(`${mode}: step ${k + 1}/${phases.length}${phase === "reload" ? ", reloading" : ""}`);
    if (phase === "reload") {
      await evaluate("location.reload(); true");
      await ready();
      continue;
    }
    if (phase === "edit") {
      // The server was started on a copy: edit it, and the page reloads
      // itself, scrolled where it was.
      const at = await evaluate("window.notReloaded = true; document.scrollingElement.scrollTop = 400; "
        + "sessionStorage.setItem('scrolled', String(document.scrollingElement.scrollTop)); "
        + "document.scrollingElement.scrollTop");
      fs.appendFileSync(served, "\n```answer\n-> lost\n```\n");
      let reloaded = false;
      for (let i = 0; i < 100 && !reloaded; i++) {
        await sleep(100);
        try {
          reloaded = await evaluate("!window.notReloaded");
        } catch {
          /* reloading */
        }
      }
      output.checks += 1;
      if (!reloaded) output.failures.push(`${mode}: the page reloads when its file changes`);
      await ready();
      continue;
    }
    for (const [label, ok, detail] of await evaluate(phase)) {
      output.checks += 1;
      if (!ok) output.failures.push(`${mode}: ${label}${detail ? ": " + detail : ""}`);
    }
  }

  progress(`${mode}: drawing.md`);
  const saved = path.join(path.dirname(served), "square.png");
  fs.rmSync(saved, { force: true });
  await evaluate("localStorage.clear(); true");
  await send("Page.navigate", { url: url + "?doc=drawing.md" }, sessionId);
  await ready();
  for (const [label, ok, detail] of await evaluate(DRAWING)) {
    output.checks += 1;
    if (!ok) output.failures.push(`${mode}: ${label}${detail ? ": " + detail : ""}`);
  }
  let written = false;
  for (let i = 0; i < 50 && !written; i++) {
    written = fs.existsSync(saved)
      && fs.readFileSync(saved).subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]));
    if (!written) await sleep(100);
  }
  output.checks += 1;
  if (!written) output.failures.push(`${mode}: the picture is saved beside the document as a PNG`);
} catch (error) {
  output = { checks: output.checks + 1, failures: [...output.failures, `${mode}: ${error.message}`] };
} finally {
  if (chrome) await chrome.stop();
}
process.stdout.write(JSON.stringify(output));
