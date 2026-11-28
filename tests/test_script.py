"""Runs every test program against every target it does not exclude.

`tests/test_cases.toml` lists the programs, and for each the targets it
leaves out and why (`excluded`); each is compiled for every other
target, executed, and its output compared against the sibling `.out`
file. The summary lists every reason a case was left out somewhere.
`--only a.pyk,b.pyk` runs just those programs, `--target` just one
target or family. The same `.out` serves every target -- that is the point of the
exercise: a Pyking program means one thing, whichever backend ran it.

Two kinds of expected output, and the distinction is worth keeping
straight:

  <name>.out       what the program *prints* when it runs. Every backend
                   is compared against this one file.
  <name>.ast.out   what `-t pyking` prints for it: the program
                   pretty-printed with the types the checker inferred,
                   or -- for a `fail_typecheck_*` program -- the error it
                   was written to provoke. Only the `pyking` target
                   reads this.
  <name>.notail.out
  <name>.notail.ast.out
                   the same two, for a program compiled with
                   --no-tail-call-opt. Tail calls become loops before
                   anything else sees the program (see
                   docs/optimization.md), so these are what it is
                   without that pass: the `.notail.out` must match the
                   `.out` -- meaning is what the pass must not change --
                   while the `.notail.ast.out` shows the program as it
                   was written. Read by the `python_notail` and
                   `pyking_notail` targets.
  <name>.nosugar.ast.out
                   what `-t pyking --no-typechecking` prints for it: the
                   program as *written*, before default parameters and
                   named arguments are rewritten away
                   (see docs/desugar_args.md). It is what pins how the
                   sugar itself prints, since the `.ast.out` shows what
                   the rewrite built. Read by the `pyking_nosugar`
                   target, which -- like the flag it uses -- reads only
                   the file it is given, so a program that imports
                   cannot list it.

Beside those, two files a case may have and the manifest keys that go
with them:

  <name>.in        what the program reads on standard input. Every run
                   is given one, empty without the file.
  <name>.err       what it must write to standard error -- `debug`'s
                   lines -- on every target it lists.
  exit_code = N    the status it must end with, 0 by default.
  c_peak_mb = N    the most memory, in MB, a c23-gc build of it may
                   allocate (RLIMIT_DATA, which Linux enforces): what
                   tests that the collector frees what a program drops.
  release = true   compile it with --release; every compiled target must
                   then write nothing to standard error.
  <name>.events    the events a page delivers to it once its top level
                   has ended -- `click 4`, `frame 0.5` -- one per line.
  <name>.page      what it sends its page: the commands a headless
                   tinyweb writes, one per line, compared on every
                   target it lists (docs/libraries.md, "Testing a page").

A `typecheck_*` program therefore has *both*: its types are pinned by the
`.ast.out`, and it still runs on the backends like any other program, so
the two halves cannot drift apart.

How each target is executed:

  python  compile to a temp .py, run it with the Python of the target's
          version (python3.12, python3.14), compare stdout.
  nodejs  compile to a temp .js, run it with the node of the target's
          version (node 22, node 24), compare stdout.
  esm     compile to a temp .js (plus its wrappers and package.json), run
          the generated node driver -- that wrapper is what a user would
          run, so that is what gets tested.
  c89     compile to a temp .c, build it with `cc -std=c89`, run the
  c23     binary, compare stdout. All three standards run every C case:
          they share one backend and differ only in how the C is printed,
          so a difference between them is exactly the kind of bug worth
          catching.
  c23-gc  the same with `-std=c23 -DPYKING_GC` and the bdwgc collector
          (found by pkg-config, as pyk finds it): the C target with a
          collector, checked indexes, and the lists and closures plain C
          has no heap for.
  java8   compile to a temp .java, build it with `javac --release <8|17|21>`,
  java17  run the class with `java`, compare stdout. All three share one
  java21  backend and differ only in how the Java is printed, the same
          reason all three run here.
  ocaml   compile to a temp .ml, build it with the `ocamlopt -w +a` of the
          target's version (4.14, 5.5),
          run the binary, compare stdout. Every warning is on: the
          target's promise is clean OCaml, so a warning is a failure.
  html    no browser is needed: the page's embedded module is extracted
          and run under node with a small `document` stub that captures
          what the program writes into the page, which is then compared
          like any other output. See `run_html` for what that does and
          does not prove.
  interpret
          nothing is compiled: `pyk <file>` runs the program on the AST with
          src/interpreter.py and its stdout is compared like any other
          backend's. That comparison is the point -- the interpreter is a
          second definition of the language's semantics, and the cheapest
          way to keep it honest is to hold it to the same `.out` files
          the nine compiling targets are held to.

Every (target, program) pair is independent -- each compiles into a
temporary directory of its own and nothing is written back into the
repository -- so they are run by a pool of `--jobs` threads, one per
usable CPU by default (`make test`); `--jobs 1` runs them one at a time
(`make stest`). A finished result waits for the ones listed before it,
so the transcript is the same either way.
"""

import argparse
import glob
import os
import re
import shutil
import subprocess
import sys
import resource
import tempfile
import tomllib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import suite  # noqa: E402  (after sys.path, which is what finds it)

# What runs the compiler: the executable `make build` puts in the
# repository root. `--compiler` points the suite at another build of it,
# which is what a bisect or a second working tree wants.
PYK = os.path.join(".", "pyk")
DEFAULT_COMPILER = [PYK]
COMPILER = list(DEFAULT_COMPILER)


def runnable_anywhere(command):
    """`command` with its executable made absolute, where that executable
    is a path to a file. A program is run in a workdir of its own, so a
    command naming `./pyk` would not be found from there -- and the
    compiler's own built-in library path is derived from where its
    executable is, so absolute is also what makes `lib/` resolve.
    [String] -> [String]"""
    if command and os.path.exists(command[0]):
        return [os.path.abspath(command[0])] + list(command[1:])
    return list(command)
CASES_FILE = os.path.join("tests", "test_cases.toml")
# The `pyking` target compiles Pyking to Pyking: it runs the front end
# and prints the program back, with the types the checker inferred. That
# printed AST is compared against the `.ast.out` file, which is how a
# `typecheck_*.pyk` test pins those types down. See `run_pyking` below.
PYKING_TARGET = "pyking"
# Nor is `interpret` a backend: it compiles nothing either, and runs the
# program on the AST with src/interpreter.ml. It is still compared
# against the same `.out` as every compiling target, which is what makes
# it a test of the *language* rather than of the interpreter alone. Its
# subset is the type checker's (see `interpreter.check`), and every
# program is type-checked, so every program that runs at all lists it.
INTERPRET_TARGET = "interpret"

# A `typecheck_*` program must type-check, and its `.ast.out` holds the
# printed AST; it lists real backends too, so the program it describes is
# one that actually runs. A `fail_typecheck_*` one must *not* check, and
# its `.ast.out` holds the error message instead -- and it is checked and
# nothing more, since a program written to be refused is not one to run.
TYPECHECK_PREFIX = "typecheck_"
FAIL_TYPECHECK_PREFIX = "fail_typecheck_"
# The two targets that turn the tail-call pass off. `python_notail` runs
# the program without it and compares the same output the optimized one
# produced -- if those two ever differ, the pass changed what a program
# means. `pyking_notail` prints the AST without it, which is where a
# program's own shape is pinned once the pass has rewritten it.
PYKING_NOTAIL_TARGET = "pyking_notail"
PYTHON_NOTAIL_TARGET = "python12_notail"
NOTAIL_FLAG = "--no-tail-call-opt"
# The target that prints the program before the argument sugar is
# rewritten away, which is the only place that sugar's own printed form
# is pinned.
PYKING_NOSUGAR_TARGET = "pyking_nosugar"
NOSUGAR_FLAG = "--no-typechecking"
# The target that runs what `pyking` printed with the interpreter and
# compares it against the `.out`: the printed program must mean what the
# source does, evaluation order included.
PYKING_RERUN_TARGET = "pyking_rerun"
# What the `pyking` target compares against, beside the `.out` every
# backend shares.
AST_SUFFIX = ".ast.out"
# Beside a program, what it reads on standard input, and what it must
# write to standard error -- `debug`'s lines, and nothing else. Neither
# file is needed: a program with no `.in` reads an empty input, and one
# with no `.err` has its standard error left unchecked.
STDIN_EXTENSION = ".in"
STDERR_EXTENSION = ".err"
# A case with `release = true` is compiled with this, and must then
# write nothing to standard error: every `debug` is gone.
RELEASE_FLAG = "--release"
# One variable every run's environment carries, so that a case reading
# the environment has something pinned to compare against. The whole
# environment differs per machine and cannot be an expected output; one
# known variable in it can be. See tests/lib_sys_environment.pyk.
TEST_ENVIRONMENT = {"PYKING_TEST_ENV": "hello"}
os.environ.update(TEST_ENVIRONMENT)
# tinyweb with $PYKING_TINYWEB_LOG set shows no page: it writes each
# command it is sent to that file and delivers the events
# $PYKING_TINYWEB_EVENTS lists. Both are named relative to the directory
# a program runs in, which is its own workdir, so every run has files of
# its own. The `.events` file is copied there before the run and the log
# read back after it.
EVENTS_EXTENSION = ".events"
PAGE_EXTENSION = ".page"
PAGE_LOG = "pyking-page.log"
PAGE_EVENTS = "pyking-page.events"
os.environ.update({"PYKING_TINYWEB_LOG": PAGE_LOG, "PYKING_TINYWEB_EVENTS": PAGE_EVENTS})

# How many runs to keep in flight, when neither `--jobs` nor this says.
# See `default_jobs`.
JOBS_VARIABLE = "PYK_TEST_JOBS"


def is_typecheck_file(name):
    return name.startswith((TYPECHECK_PREFIX, FAIL_TYPECHECK_PREFIX))


def expected_path(source, target):
    """The file holding what this target should produce: the printed AST
    for the two pyking targets, the program's own output for every
    backend, each with `.notail` in front of it where the target turns
    the tail-call pass off."""
    stem = os.path.splitext(source)[0]
    if target == PYKING_TARGET:
        return stem + AST_SUFFIX
    if target == PYKING_NOTAIL_TARGET:
        return stem + ".notail" + AST_SUFFIX
    if target == PYTHON_NOTAIL_TARGET:
        return stem + ".notail.out"
    if target == PYKING_NOSUGAR_TARGET:
        return stem + ".nosugar" + AST_SUFFIX
    return stem + ".out"


# Every target the suite can run, in the order the summary lists them.
# The compiling ones are src/targets.ml's, spelled the same way; the four
# after them compile nothing (see the notes above each).
TARGETS = (
    "python12", "python14", "node22", "node24", "web2020", "web2024",
    "iweb2020", "iweb2024", "c89", "c99", "c23", "c23-gc", "java8", "java17",
    "java21", "ocaml4.14", "ocaml5.5", INTERPRET_TARGET, PYKING_TARGET,
    PYTHON_NOTAIL_TARGET, PYKING_NOTAIL_TARGET, PYKING_NOSUGAR_TARGET,
    PYKING_RERUN_TARGET,
)

# The unversioned name of each family, for `--target`: naming a family
# selects every version of it, which is what a change to one backend
# wants tested. A name that is already a target selects just that one.
FAMILIES = {
    "python": ["python12", "python14"],
    "node": ["node22", "node24"],
    "web": ["web2020", "web2024"],
    "iweb": ["iweb2020", "iweb2024"],
    "c": ["c89", "c99", "c23"],
    "c-gc": ["c23-gc"],
    "java": ["java8", "java17", "java21"],
    "ocaml": ["ocaml4.14", "ocaml5.5"],
}

# The target the warnings below name for "a program that runs": the
# Python family's default, which compiles the whole language.
PYTHON_TARGET = "python12"


# What a case runs on when the manifest says nothing else: every
# compiling target and the interpreter, and `pyking` too for a
# `typecheck_*` program, whose types are pinned. A `fail_typecheck_*`
# program runs on `pyking` alone. A case leaves a target out only by
# naming it -- or its family -- under `excluded`, with the reason; the
# optional targets (`python12_notail`, `pyking_notail`, `pyking_nosugar`,
# `pyking_rerun`) are added with `also`.
DEFAULT_TARGETS = (
    "python12", "python14", "node22", "node24", "web2020", "web2024",
    "iweb2020", "iweb2024", "c89", "c99", "c23", "c23-gc", "java8", "java17",
    "java21", "ocaml4.14", "ocaml5.5", INTERPRET_TARGET,
)
OPTIONAL_TARGETS = (PYTHON_NOTAIL_TARGET, PYKING_NOTAIL_TARGET, PYKING_NOSUGAR_TARGET,
                    PYKING_RERUN_TARGET)


# Under `--sample` (`make quicktest`): the latest version of each family
# and the targets that compile nothing. These four run on a random share
# of their cases, the rest on every case.
SAMPLED_TARGETS = tuple(FAMILIES[f][-1] for f in ("node", "web", "c", "c-gc", "java"))
QUICK_TARGETS = tuple(
    t for t in TARGETS
    if not any(t in members[:-1] for members in FAMILIES.values())
)


def quick_tasks(tasks, percent, seed):
    """The tasks a sampled run keeps: those on QUICK_TARGETS, with each of
    SAMPLED_TARGETS cut down to `percent` of its cases.
    [Task] -> Number -> Int -> [Task]"""
    kept = []
    for target in QUICK_TARGETS:
        mine = [task for task in tasks if task[0] == target]
        if target in SAMPLED_TARGETS:
            mine = suite.sample(mine, percent, seed, target)
        kept += mine
    return kept


def case_targets(case):
    """The targets one case runs on: the defaults for its kind, less what
    `excluded` names, plus what `also` adds. Case -> [String]"""
    name = case["file"]
    if name.startswith(FAIL_TYPECHECK_PREFIX):
        return [PYKING_TARGET]
    left_out = set()
    for key in case.get("excluded", {}):
        left_out.update(selected_targets(key))
    targets = [t for t in DEFAULT_TARGETS if t not in left_out]
    if name.startswith(TYPECHECK_PREFIX):
        targets.append(PYKING_TARGET)
    return targets + list(case.get("also", []))


def selected_targets(name):
    """The targets a --target argument selects: a whole family, or one
    target. String -> [String]"""
    if name in FAMILIES:
        return FAMILIES[name]
    if name in TARGETS:
        return [name]
    return []

# How the JavaScript targets are run.
#
# A node from 22.12 on guesses whether a .js file is an ES module, and
# that guess quietly makes under-declared output work -- output an older
# node then refuses. So the guess is turned off where it can be, and what
# is tested is what the compiler actually declares: a package.json beside
# the output, or a .mjs name.
#
# The flag that turns it off only exists from node 22.7, and an older
# node rejects an option it does not know rather than ignoring it. So it
# is offered and kept only if node takes it -- and a node too old for the
# flag is also too old to guess, which is the behaviour the flag is
# asking for in the first place.
def node_command(node):
    """`node`, with detection turned off where that is possible.
    [String] -> [String]"""
    flag = "--no-experimental-detect-module"
    try:
        probe = subprocess.run(node + [flag, "-e", ""], capture_output=True)
    except (FileNotFoundError, PermissionError):
        return node
    return node + [flag] if probe.returncode == 0 else node


# Each version of a target runs on a host of that version: what the
# version promises is the oldest host its output runs on, and only that
# host can show the promise is kept. A host is found by the variable
# naming it, then by the usual names, each asked its version; a target
# whose host is not found is skipped, and the summary says so.
def find_host(variable, candidates, flag, prefix):
    """The command running a host whose `flag` output starts with
    `prefix`, or None where none is found. `variable` is trusted as it
    is. String -> [String] -> String -> String -> [String]?"""
    named = os.environ.get(variable)
    if named:
        return named.split()
    for candidate in candidates:
        command = candidate.split()
        try:
            probe = subprocess.run(command + [flag], capture_output=True, text=True)
        except (FileNotFoundError, PermissionError):
            continue
        said = (probe.stdout + probe.stderr).strip()
        if probe.returncode == 0 and said.startswith(prefix):
            return command
    return None


# For each host: the variable naming it, the commands tried, the flag
# asking its version and what that answers, and what the summary calls
# it when it is missing.
HOST_SPECS = {
    "python3.12": ("PYTHON_3_12", ["python3.12", "python3", sys.executable],
                   "--version", "Python 3.12", "Python 3.12"),
    "python3.14": ("PYTHON_3_14", ["python3.14", "python3", sys.executable],
                   "--version", "Python 3.14", "Python 3.14"),
    "node22": ("NODE_22", ["node22", "node"], "--version", "v22.", "node 22"),
    "node24": ("NODE_24", ["node24", "node"], "--version", "v24.", "node 24"),
    "ocaml4.14": ("OCAMLOPT_4_14", ["ocamlopt4.14", "ocamlopt-4.14", "ocamlopt"],
                  "-version", "4.14", "OCaml 4.14"),
    "ocaml5.5": ("OCAMLOPT_5_5", [os.environ.get("OCAMLOPT", "ocamlopt"), "ocamlopt"],
                 "-version", "5.5", "OCaml 5.5"),
}

# Which host each target needs. A page runs its modules under node, of
# the edition its ES version names.
HOST_OF = {
    "python12": "python3.12", "python14": "python3.14",
    PYTHON_NOTAIL_TARGET: "python3.12",
    "node22": "node22", "node24": "node24",
    "web2020": "node22", "web2024": "node24",
    "iweb2020": "node22", "iweb2024": "node24",
    "ocaml4.14": "ocaml4.14", "ocaml5.5": "ocaml5.5",
}


def found_hosts():
    """Every host this machine has, by name, a node with its detection
    turned off. () -> {String: [String]}"""
    hosts = {}
    for name, (variable, candidates, flag, prefix, _) in HOST_SPECS.items():
        command = find_host(variable, candidates, flag, prefix)
        if command is not None:
            hosts[name] = node_command(command) if name.startswith("node") else command
    return hosts


HOSTS = found_hosts()


def host(target):
    """The command running what `target` compiled to. String -> [String]"""
    return HOSTS[HOST_OF[target]]


def missing_host(target):
    """Why `target` cannot run here, or None where it can.
    String -> String?"""
    if target in FAMILIES["c-gc"] and COLLECTOR is None:
        return ("no bdwgc found, which every c23-gc program links; install it "
                "(brew install bdw-gc, apt install libgc-dev)")
    name = HOST_OF.get(target)
    if name is None or name in HOSTS:
        return None
    variable, _, _, _, described = HOST_SPECS[name]
    return f"no {described} found; set ${variable}"

# The compiler used for the C targets; `cc` is the standard name.
C_COMPILER = os.environ.get("CC", "cc")


def find_collector():
    """Where bdwgc, the collector every C program links, is: the flags
    finding its header and the ones linking it, found the way `pyk` finds
    them (src/execution.ml) -- pkg-config, then the usual prefixes -- or
    None. () -> ([String], [String])?"""
    try:
        cflags = subprocess.run(["pkg-config", "--cflags", "bdw-gc"],
                                capture_output=True, text=True)
        libs = subprocess.run(["pkg-config", "--libs", "bdw-gc"],
                              capture_output=True, text=True)
        if cflags.returncode == 0 and libs.returncode == 0 and libs.stdout.split():
            return cflags.stdout.split(), libs.stdout.split()
    except OSError:
        pass
    for prefix in ["/opt/homebrew", "/usr/local", "/opt/local", "/usr"]:
        if os.path.exists(os.path.join(prefix, "include", "gc.h")):
            if prefix == "/usr":
                return [], ["-lgc"]
            return ["-I" + os.path.join(prefix, "include")], ["-L" + os.path.join(prefix, "lib"), "-lgc"]
    return None


COLLECTOR = find_collector()

# The JDK tools used for the Java targets; `javac`/`java` are the standard
# names on `PATH`.
JAVA_COMPILER = os.environ.get("JAVAC", "javac")
JAVA_RUNTIME = os.environ.get("JAVA", "java")


# Stands in for the browser: the generated page's only contact with the
# outside world is the element it prints into, so a `document` with one
# accumulating `textContent` is the whole of what it needs.
#
# `document` is declared here rather than assigned onto `globalThis`,
# because the stub and the program share one module scope: a Pyking
# program binding `globalThis` would emit a `const globalThis` that this
# text then reads before its initializer runs. `document` itself is safe
# to name, being one of the words `target_js_core.py` renames a Pyking
# binding away from.
DOM_STUB = """let __pykCaptured = '';
const document = {
  getElementById: () => ({
    get textContent() { return __pykCaptured; },
    set textContent(value) { __pykCaptured = value; },
  }),
};
"""
DOM_FLUSH = "\nprocess.stdout.write(__pykCaptured);\n"

SCRIPT_RE = re.compile(r'<script type="module">\n(.*?)\n</script>', re.S)


# A Pyking loop need never end (PYKING.md, "Leaving a loop"), so a test
# that gets one wrong hangs rather than fails. Nothing here should take
# anywhere near this long.
STEP_TIMEOUT = 300


def run(cmd, cwd=None, stdin=None):
    """Runs cmd with `stdin` as its standard input -- always given, so a
    program reading it reaches the end of it rather than the harness's
    own terminal."""
    try:
        return subprocess.run(
            cmd, capture_output=True, text=True, timeout=STEP_TIMEOUT, cwd=cwd,
            input=stdin or "",
        )
    except subprocess.TimeoutExpired as expired:
        return subprocess.CompletedProcess(
            cmd, 1, (expired.stdout.decode(errors="replace") if isinstance(expired.stdout, bytes) else (expired.stdout or "")),
            f"timed out after {STEP_TIMEOUT} seconds",
        )
    except OSError as error:
        # A command that cannot be executed at all. The one that happens
        # is ./pyk built on another machine and copied in by a shared or
        # synced working tree, which is ENOEXEC -- and it can land in the
        # middle of a run, so it is reported as a failed step rather than
        # raised, where it would end the whole suite with a traceback and
        # no summary.
        return subprocess.CompletedProcess(
            cmd, 1, "",
            f"cannot run {cmd[0]}: {error.strerror}. If that is ./pyk, it "
            "was built for another platform -- `make clean` and build again.",
        )


class Invocation:
    """How one program is run: what it is passed, what it reads on its
    standard input, the flags it is compiled with, and the exit status
    it is expected to end with."""

    def __init__(self, arguments=(), stdin=None, flags=(), exit_code=0,
                 quiet=False, c_peak_mb=None):
        self.arguments = list(arguments)
        # The most memory a C build of the program may hold at once, in
        # MB: what the collector is tested by (docs/target_c.md, "Memory").
        self.c_peak_mb = c_peak_mb
        self.stdin = stdin
        self.flags = list(flags)
        self.exit_code = exit_code
        # A release build has every `debug` removed, so it writes nothing
        # to standard error at all.
        self.quiet = quiet


class Output:
    """What a program that ran wrote: standard output, which every run
    is compared on, and standard error, which a `.err` file pins."""

    def __init__(self, stdout, stderr):
        self.stdout = stdout
        self.stderr = stderr


def executed(result, invocation):
    """The output of a program that ran, as `(Output, error)`.

    A program that dies part-way still has whatever it printed first on
    stdout, so comparing that alone would call a crash a pass as long as
    the surviving prefix matched. The exit status is the difference, and
    every runner goes through here so that none of them forgets it. The
    status expected is the manifest's `exit_code`, 0 unless it says
    otherwise."""
    if result.returncode != invocation.exit_code:
        return None, (
            f"the program exited with status {result.returncode}"
            + (f", not {invocation.exit_code}" if invocation.exit_code else "")
            + f"\n{result.stderr}"
        )
    return Output(result.stdout, result.stderr), None


def compile_to(source, target, output, flags=()):
    """Compiles source for target so that its main file is `output`, with
    every other file beside it, as the runners expect. `pyk compile`
    writes into build/ beside the executable it is asked for, so this
    asks for one named after `output` with --no-build -- the runners
    build with their own, stricter flags -- and moves build/'s files up."""
    directory = os.path.dirname(output)
    executable = os.path.join(directory, os.path.splitext(os.path.basename(output))[0])
    compiled = run(
        COMPILER + ["compile", "--target", target, "--no-build", "--output", executable]
        + list(flags)
        + [source]
    )
    build = os.path.join(directory, "build")
    if compiled.returncode == 0 and os.path.isdir(build):
        for name in os.listdir(build):
            shutil.move(os.path.join(build, name), os.path.join(directory, name))
        os.rmdir(build)
    return compiled


# The Python backend builds a per-turn factory (`__pyk_turn1`) for a
# `def` written inside a loop, so that each turn's functions keep that
# turn's bindings -- see PYKING.md, "Names and scoping". It is the one
# construct that makes generated Python look unlike its source, so it is
# also the one worth pinning: a program that never writes a `def` inside
# a loop must never produce one.
FACTORY_MARKER = "__pyk_turn"

# src/opt_tailcall.ml names the worker it builds for a mutually recursive
# group `tail_group1`, `tail_group2`, ... The OCaml target is compiled
# from the program as written, since OCaml eliminates tail calls itself
# (see docs/optimization.md), so one of these appearing in generated
# OCaml means the pass ran where it should not have.
GROUP_MARKER = "tail_group"


# A loop header either starts its line (`for x in xs:`) or is what a
# binding is bound to (`total = loop acc = 0 for x in xs:`); both open a
# loop body.
LOOP_HEADER = re.compile(r"^(for|while|loop)\b|=\s*(for|while|loop)\b")


def has_def_inside_loop(source):
    """Whether `source` writes a `def` anywhere inside a `for`, `while`
    or `loop` body.

    Indentation is the block structure in Pyking, in strict multiples of
    four, so reading it off the text is exact rather than a guess. A
    line continued inside an open bracket (see PYKING.md, "Lines and
    continuation") is part of the line before it, and its own
    indentation means nothing, so those are joined first."""
    open_blocks = []          # (indent, opened by a loop?)
    for indent, stripped in _logical_lines(source):
        while open_blocks and indent <= open_blocks[-1][0]:
            open_blocks.pop()
        if stripped.startswith("def ") and any(
            is_loop for _, is_loop in open_blocks
        ):
            return True
        open_blocks.append((
            indent,
            bool(LOOP_HEADER.search(stripped)) or stripped == "loop:",
        ))
    return False


def _logical_lines(source):
    """Every statement line of `source` as (indent, text), with comments
    and blank lines dropped and continuation lines joined onto the line
    that opened the bracket."""
    lines = []
    depth = 0
    with open(source) as f:
        for line in f:
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            if depth and lines:
                lines[-1] = (lines[-1][0], lines[-1][1] + " " + stripped)
            else:
                lines.append((len(line) - len(line.lstrip()), stripped))
            depth = max(0, depth + _bracket_change(stripped))
    return lines


def _bracket_change(text):
    """How many brackets this line leaves open, counting only what is
    code: a bracket inside a string literal or after a `#` is text."""
    depth = 0
    quote = None
    i = 0
    while i < len(text):
        c = text[i]
        if quote:
            if c == "\\":
                i += 1
            elif c == quote:
                quote = None
        elif c in "'\"":
            quote = c
        elif c == "#":
            break
        elif c in "([":
            depth += 1
        elif c in ")]":
            depth -= 1
        i += 1
    return depth


def run_python(source, workdir, modules, invocation, target):
    return _run_python(source, workdir, [], invocation, target)


def _run_python(source, workdir, flags, invocation, target):
    generated = os.path.join(workdir, "program.py")
    compiled = compile_to(source, target, generated,
                          flags + invocation.flags)
    if compiled.returncode != 0:
        return None, compiled.stderr
    with open(generated) as f:
        code = f.read()
    if FACTORY_MARKER in code and not has_def_inside_loop(source):
        return None, (
            f"generated a per-turn factory ({FACTORY_MARKER}*) for a program "
            "with no `def` inside a loop -- ordinary programs must compile to "
            "ordinary Python"
        )
    return executed(
        run(host(target) + [generated] + invocation.arguments, cwd=workdir,
            stdin=invocation.stdin),
        invocation)


def run_node(source, workdir, modules, invocation, target):
    """Runs the compiled ES module under node.

    The generated package.json beside it is what makes a plain `.js` an
    ES module to node; without it the `import` lines would be read as
    CommonJS and fail, so running this exercises that too."""
    generated = os.path.join(workdir, "program.js")
    compiled = compile_to(source, target, generated, invocation.flags)
    if compiled.returncode != 0:
        return None, compiled.stderr
    return executed(
        run(host(target) + [generated] + invocation.arguments, cwd=workdir,
            stdin=invocation.stdin),
        invocation)


def run_web(source, workdir, modules, invocation, target):
    """Compiles the page, then runs the module it loads, under node.

    The `web` target emits the same ES modules `node` does and prints to
    the console, so the program itself runs identically here; what is
    checked on top is that the page exists and really does load that
    module. A browser would be needed to prove it renders, and one is a
    heavy dependency for an otherwise stdlib-only repository."""
    page = os.path.join(workdir, "program.html")
    compiled = compile_to(source, target, page, invocation.flags)
    if compiled.returncode != 0:
        return None, compiled.stderr
    with open(page) as f:
        text = f.read()
    if "await import('./program.js');" not in text:
        return None, "the generated page does not load ./program.js"
    # What runs is the page's own script -- the loader that imports the
    # program and writes out what `io.write` left unfinished -- taken out
    # of the page as a module of its own.
    found = re.search(r'<script type="module">\n(.*?)</script>', text, re.S)
    if found is None:
        return None, "the generated page has no module script"
    loader = os.path.join(workdir, "page.js")
    with open(loader, "w") as f:
        f.write(found.group(1))
    # The `web` target writes no package.json -- a browser does not read
    # one -- so running its module under node needs the harness to say
    # what a browser would have taken for granted.
    with open(os.path.join(workdir, "package.json"), "w") as f:
        f.write('{\n  "type": "module"\n}\n')
    return executed(
        page_status(run(host(target) + [loader] + invocation.arguments,
                        cwd=workdir, stdin=invocation.stdin)),
        invocation)


def page_status(result):
    """A page's run with the `exited with status N` line it ends on, where
    `sys.exit` stopped it, made the run's exit status: a page has no
    status of its own, and that line is how it reports one.
    CompletedProcess -> CompletedProcess"""
    found = re.search(r"exited with status (-?[0-9]+)\n\Z", result.stdout)
    if found and result.returncode == 0:
        result.stdout = result.stdout[: found.start()]
        result.returncode = int(found.group(1))
    return result


# The driver that runs an `iweb` page's program outside a browser: the
# page's own script is three lines of glue around `pykRunProgram`, and
# this is the same glue with node's filesystem in place of `fetch`. What
# it proves is that the interpreter, the sources and the external
# modules the page ships really do run the program; that a browser
# parses the page is `make -C tools/playground e2e`'s business.
IWEB_DRIVER = """
import fs from 'fs';
const here = process.argv[2];
const files = fs.readdirSync(here);
globalThis.pykSources = Object.fromEntries(
  files.filter((f) => f.endsWith('.pyk'))
       .map((f) => [f, fs.readFileSync(here + '/' + f, 'utf8')]));
globalThis.pykExternals = {};
const modules = files.filter((f) => f.endsWith('.js') && f !== 'pyking.js');
for (const f of modules) {
  // An external module is an ES module, but node decides that from
  // the file extension and the nearest package.json -- and an `iweb`
  // program has neither, because nothing about it runs under node: a
  // browser reading `<script type="module">` needs no such hint. So
  // the copy this driver imports is named .mjs, which says it outright
  // and leaves pyking.js (a classic script) read as one. A sibling it
  // imports -- tinyweb's page -- is renamed the same way, so every copy
  // is made before any is imported.
  fs.writeFileSync(here + '/' + f.slice(0, -3) + '.pyk-test.mjs',
    fs.readFileSync(here + '/' + f, 'utf8')
      .replace(/from "\\.\\/([A-Za-z0-9_]+)\\.js"/g, 'from "./$1.pyk-test.mjs"'));
}
for (const f of modules) {
  // An implementation is `<module>_external.js`, and the compiler asks
  // for it by the *module's* name -- a module is up to two files and
  // this is the host's half of one.
  const stem = f.slice(0, -3);
  const name = stem.endsWith('_external')
    ? stem.slice(0, -'_external'.length) : stem;
  globalThis.pykExternals[name] = await import(here + '/' + stem + '.pyk-test.mjs');
}
// `print` writes through the `io` library's browser implementation,
// which the page ships whatever the program imports -- as the page does.
const io = globalThis.pykExternals.io;
globalThis.pykOnPrint = (line) => io.write(line);
globalThis.pykOnDebug = (line) => process.stderr.write(line);
await import(here + '/pyking.js');
// The request the page itself makes: the main file, and `release` on a
// second line where the page was compiled with --release.
const page = fs.readFileSync(here + '/program.html', 'utf8');
const request = page.match(/pykRunProgram\\('([^']*)'\\)/)[1].replace(/\\\\n/g, '\\n');
const result = JSON.parse(pykRunProgram(request));
io.flush();
if (!result.ok) {
  process.stderr.write(result.stage + ': ' + result.text + '\\n');
  process.exit(1);
}
// The page writes `exited with status N` where `sys.exit` ended the
// program with N; outside a page that is the process's own status.
else if (result.exit) console.log(`exited with status ${result.exit}`);
"""


def run_iweb(source, workdir, modules, invocation, target):
    """Runs an `iweb` program the way its page does, under node.

    Nothing is compiled for this target: the page ships the Pyking
    sources and the interpreter built to JavaScript, so what runs is the
    program itself, interpreted. That is why it supports the whole
    language where a backend supports a subset -- and why its output is
    compared against the same `.out` as every other target."""
    page = os.path.join(workdir, "program.html")
    compiled = compile_to(source, target, page, invocation.flags)
    if compiled.returncode != 0:
        return None, compiled.stderr
    driver = os.path.join(workdir, "run-iweb.mjs")
    with open(driver, "w") as f:
        f.write(IWEB_DRIVER)
    return executed(
        page_status(run(host(target) + [driver, workdir, os.path.basename(source)]
                        + invocation.arguments, cwd=workdir, stdin=invocation.stdin)),
        invocation)


def run_c(source, workdir, modules, invocation, target):
    """Compiles to C, builds it with the system compiler, runs the binary.
    `-pedantic` is on: the point of having a `c89` target at all is that
    its output really is C89, and a compiler that merely tolerates it
    would hide the difference from `c23`. c23-gc is built as c23 with
    the collector, and with PYKING_GC, which the libraries' C reads."""
    generated = os.path.join(workdir, "program.c")
    compiled = compile_to(source, target, generated, invocation.flags)
    if compiled.returncode != 0:
        return None, compiled.stderr
    binary = os.path.join(workdir, "program")
    standard = target.removesuffix("-gc")
    cflags, libs = (COLLECTOR[0] + ["-DPYKING_GC"], COLLECTOR[1]) if target != standard else ([], [])
    built = run(
        [C_COMPILER, f"-std={standard}", "-pedantic"] + cflags + ["-o", binary]
        + [os.path.join(workdir, name + ".c") for name in modules]
        + [generated]
        # The collector, then the math library's functions, which are
        # libm's, which a Linux C library keeps apart; last, since a
        # library resolves what the files before it left open.
        + libs + ["-lm"]
    )
    if built.returncode != 0:
        return None, built.stderr
    if invocation.c_peak_mb is not None:
        result = run_limited([binary] + invocation.arguments, workdir,
                             invocation.stdin, invocation.c_peak_mb)
        if result.returncode != 0 and invocation.exit_code == 0:
            return None, (f"the program needed more than the {invocation.c_peak_mb} MB "
                          f"its case allows (status {result.returncode}): what it "
                          f"dropped was not collected\n{result.stderr}")
        return executed(result, invocation)
    return executed(
        run([binary] + invocation.arguments, cwd=workdir,
            stdin=invocation.stdin),
        invocation)


def run_limited(cmd, cwd, stdin, megabytes):
    """Runs cmd as `run` does, with the memory it may allocate held to
    `megabytes` (RLIMIT_DATA): past it an allocation fails and the
    program stops. Only Linux enforces the limit, so only Linux sets it:
    macOS refuses the setrlimit call outright (which surfaced as
    "Exception occurred in preexec_fn"), and there the case only checks
    the output. The kernel's own peak count is no use here, since the
    child starts as a copy of this harness. -> CompletedProcess"""
    def limit():
        cap = megabytes * 1024 * 1024
        resource.setrlimit(resource.RLIMIT_DATA, (cap, cap))
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=STEP_TIMEOUT,
                              cwd=cwd, input=stdin or "",
                              preexec_fn=limit if sys.platform.startswith("linux") else None)
    except subprocess.TimeoutExpired as expired:
        return subprocess.CompletedProcess(cmd, 1, (expired.stdout.decode(errors="replace") if isinstance(expired.stdout, bytes) else (expired.stdout or "")),
                                           f"timed out after {STEP_TIMEOUT} seconds")


def run_java(source, workdir, modules, invocation, version):
    """Compiles to Java, builds it with `javac --release <version>`, runs
    the class with `java`. The class is named `Program` here rather than
    whatever the backend would pick by default -- `--output` always names
    it explicitly (see `src/target_java.ml`), so the test harness's own
    naming choice never has to match the source file's."""
    generated = os.path.join(workdir, "Program.java")
    compiled = compile_to(source, version, generated, invocation.flags)
    if compiled.returncode != 0:
        return None, compiled.stderr
    release = version.removeprefix("java")
    # Every module calls into the runtime the compiler writes beside them.
    built = run(
        [JAVA_COMPILER, "--release", release, "-d", workdir]
        + [os.path.join(workdir, java_class_name(name) + ".java")
           for name in modules]
        + [os.path.join(workdir, "PykRuntime.java"), generated]
    )
    if built.returncode != 0:
        return None, built.stderr
    return executed(
        run([JAVA_RUNTIME, "-cp", workdir, "Program"] + invocation.arguments,
            cwd=workdir, stdin=invocation.stdin),
        invocation)


def run_ocaml(source, workdir, modules, invocation, target):
    """Compiles to OCaml, builds it with `ocamlopt`, runs the binary.

    The bytecode compiler would do as well, but the native one is the
    stricter reader of the two and is what a user would reach for. The
    generated module is compiled with no interface beside it, so an
    unused top-level binding is exported rather than dead -- which is
    exactly right for a translated Pyking program, where the top level's
    bindings are the program's own."""
    generated = os.path.join(workdir, "program.ml")
    compiled = compile_to(source, target, generated, invocation.flags)
    if compiled.returncode != 0:
        return None, compiled.stderr
    with open(generated) as f:
        code = f.read()
    if GROUP_MARKER in code:
        return None, (
            f"generated a merged tail-call group ({GROUP_MARKER}*) -- OCaml "
            "eliminates tail calls itself, so this target compiles the "
            "program as written and the pass must not have run"
        )
    binary = os.path.join(workdir, "program")
    # The modules first, each interface before its implementation: OCaml
    # links in the order it is given, and that is also the order the
    # modules' top levels run in.
    sources = []
    for name in modules:
        # An external module is copied rather than generated, so it has
        # no interface beside it: OCaml infers one from the source.
        interface = os.path.join(workdir, name + ".mli")
        if os.path.exists(interface):
            sources.append(interface)
        sources.append(os.path.join(workdir, name + ".ml"))
    # Built *in* the workdir, as src/execution.ml builds in the output
    # directory. From anywhere else, `-I workdir` and an absolute source
    # path let ocamlopt reach one module by two routes, and it refuses
    # the pair as making "inconsistent assumptions" over an interface.
    built = run(
        host(target)
        + ["-w", "+a-70", "-I", "+unix", "unix.cmxa", "-I", workdir,
           "-o", binary]
        + sources + [generated],
        cwd=workdir,
    )
    if built.returncode != 0:
        return None, built.stderr
    # `-w +a` turns every warning on: the point of a target whose output
    # is meant to be clean OCaml is that a compiler reading it has nothing
    # to say about it, so a warning here is a bug worth seeing. The one
    # exception, `-70`, is "this module has no .mli" -- a fact about how
    # the module is being built here, not about the code in it.
    complaints = about_the_code(built.stderr)
    if complaints:
        return None, f"the OCaml compiler warned about generated code:\n{complaints}"
    return executed(
        run([binary] + invocation.arguments, cwd=workdir,
            stdin=invocation.stdin),
        invocation)


# `$OCAMLOPT` may name a wrapper rather than the compiler, and
# `ocamlfind` -- the usual one -- writes its own diagnostics to the same
# stream. They are about the *installation* rather than about anything
# that was compiled: a switch whose `ld.conf` names a `stublibs`
# directory that is not there produces two of them on every single
# invocation. Reading those as "the generated code is not clean" would
# fail every OCaml case on a machine whose opam switch is merely untidy,
# which is what this filter is for. A real warning comes from the
# compiler and is not prefixed this way.
TOOL_NOISE_PREFIX = "ocamlfind:"


def about_the_code(stderr):
    """What the OCaml compiler said about the file, with the wrapper's
    own remarks about its installation dropped."""
    return "\n".join(
        line
        for line in stderr.splitlines()
        if line.strip() and not line.startswith(TOOL_NOISE_PREFIX)
    )


def run_interpret(source, workdir, modules, invocation):
    """Runs the program with the interpreter, and compares what it
    printed against the same `.out` every compiling target is compared
    against.

    Nothing is written to the work directory: `pyk <file>` produces no file
    at all, which is the whole difference between this and the nine
    targets above it. The exit status still goes through `executed`, so
    a program that prints its output and *then* hits a runtime error is a
    failure rather than a pass."""
    # The program runs in the workdir, so that one writing a file
    # writes it there; the path it is named by therefore has to be
    # absolute.
    # `--` so the program's arguments are not read as this compiler's.
    # `--release` is a compiling flag, so the interpreter never takes it.
    passed = ["--"] + invocation.arguments if invocation.arguments else []
    return executed(
        run(COMPILER + [os.path.abspath(source)] + passed, cwd=workdir,
            stdin=invocation.stdin),
        invocation)


def run_pyking(source, workdir, modules, invocation):
    """Compiles `source` to Pyking. Nothing is executed.

    For a `typecheck_*` program the result is its pretty-printed AST:
    the checker writes the types it inferred into it (`x: Int = 1`), so
    printing it is what the `.ast.out` records, and any error is a
    failure. The same program's `.out` records what it *prints*, checked
    by the backends it lists.

    For a `fail_typecheck_*` program it is the other way round -- the
    checker is *expected* to reject it, so the error message becomes the
    output to compare and type-checking cleanly is the failure."""
    return _pyking(
        source,
        invocation.flags,
        expect_failure=os.path.basename(source).startswith(FAIL_TYPECHECK_PREFIX),
    )


def _pyking(source, flags, expect_failure):
    """Runs `pyk compile -t pyking --stdout` with these extra flags, and
    answers with whichever stream this program is expected to produce."""
    result = run(
        COMPILER + ["compile", "-t", PYKING_TARGET, "--stdout"]
        + flags + [source]
    )
    if expect_failure:
        if result.returncode == 0:
            return None, (
                "expected type checking to fail, but it succeeded and "
                f"printed:\n{result.stdout}"
            )
        return result.stderr, None
    if result.returncode != 0:
        return None, result.stderr
    return result.stdout, None


def run_python_notail(source, workdir, modules, invocation):
    """Runs the program with the tail-call pass off. Its output is
    compared against `.notail.out`, which must hold exactly what the
    `.out` does: the pass may make a program run in less space, never
    make it mean something else."""
    return _run_python(source, workdir, [NOTAIL_FLAG], invocation, PYTHON_TARGET)


def run_pyking_notail(source, _workdir, modules, invocation):
    """Prints the program with the tail-call pass off, so the
    `.notail.ast.out` holds the program as it was written.

    The two pyking targets never disagree about whether a program
    checks: the pass runs only on programs that already do, and cannot
    turn one into a program that does not (docs/optimization.md, "Why
    one check is enough"). What they disagree about is the *shape* they
    print."""
    return _pyking(source, [NOTAIL_FLAG] + invocation.flags, expect_failure=False)


def run_pyking_nosugar(source, _workdir, modules, invocation):
    """Prints the program with the front end stopped after symbolize, so
    the `.nosugar.ast.out` holds the defaults and named arguments as
    they were written rather than what Desugar_args built from them.

    The flag reads no imported file, so a program that imports one
    cannot list this target."""
    return _pyking(source, [NOSUGAR_FLAG], expect_failure=False)


def run_pyking_rerun(source, workdir, modules, invocation):
    """Prints the program with `-t pyking`, writes that beside the
    modules it imports, runs it with the interpreter and compares what
    it printed against the `.out`: the printed program has to mean what
    the one written does."""
    printed = run(COMPILER + ["compile", "-t", PYKING_TARGET, "--stdout", source])
    if printed.returncode != 0:
        return None, printed.stderr
    for stem in modules:
        for found in glob.glob(os.path.join(os.path.dirname(source), stem + ".*")):
            shutil.copy(found, workdir)
    target = os.path.join(workdir, os.path.basename(source))
    with open(target, "w") as handle:
        handle.write(printed.stdout)
    passed = ["--"] + invocation.arguments if invocation.arguments else []
    return executed(
        run(COMPILER + [target] + passed, cwd=workdir, stdin=invocation.stdin),
        invocation)


RUNNERS = {
    PYKING_TARGET: run_pyking,
    PYKING_NOTAIL_TARGET: run_pyking_notail,
    PYKING_NOSUGAR_TARGET: run_pyking_nosugar,
    PYKING_RERUN_TARGET: run_pyking_rerun,
    PYTHON_NOTAIL_TARGET: run_python_notail,
    INTERPRET_TARGET: run_interpret,
    "python12": lambda s, w, m, a: run_python(s, w, m, a, "python12"),
    "python14": lambda s, w, m, a: run_python(s, w, m, a, "python14"),
    "node22": lambda s, w, m, a: run_node(s, w, m, a, "node22"),
    "node24": lambda s, w, m, a: run_node(s, w, m, a, "node24"),
    "web2020": lambda s, w, m, a: run_web(s, w, m, a, "web2020"),
    "web2024": lambda s, w, m, a: run_web(s, w, m, a, "web2024"),
    "iweb2020": lambda s, w, m, a: run_iweb(s, w, m, a, "iweb2020"),
    "iweb2024": lambda s, w, m, a: run_iweb(s, w, m, a, "iweb2024"),
    "c89": lambda s, w, m, a: run_c(s, w, m, a, "c89"),
    "c99": lambda s, w, m, a: run_c(s, w, m, a, "c99"),
    "c23": lambda s, w, m, a: run_c(s, w, m, a, "c23"),
    "c23-gc": lambda s, w, m, a: run_c(s, w, m, a, "c23-gc"),
    "java8": lambda s, w, m, a: run_java(s, w, m, a, "java8"),
    "java17": lambda s, w, m, a: run_java(s, w, m, a, "java17"),
    "java21": lambda s, w, m, a: run_java(s, w, m, a, "java21"),
    "ocaml4.14": lambda s, w, m, a: run_ocaml(s, w, m, a, "ocaml4.14"),
    "ocaml5.5": lambda s, w, m, a: run_ocaml(s, w, m, a, "ocaml5.5"),
}


def load_cases():
    """The manifest, with a warning for anything that has drifted out of
    step with the files actually on disk."""
    with open(CASES_FILE, "rb") as f:
        cases = tomllib.load(f)["cases"]
    # A module a program imports is not a case of its own: it is not a
    # program, and it is compiled and run only as part of the one that
    # imports it. It is still a file the manifest accounts for, which is
    # what keeps the "not listed" warning honest.
    imported = {name for case in cases for name in case.get("modules", [])}
    listed = {case["file"] for case in cases}
    on_disk = {os.path.basename(p) for p in glob.glob(os.path.join("tests", "*.pyk"))}
    for missing in sorted(on_disk - listed - imported):
        print(f"WARNING: tests/{missing} is not listed in {CASES_FILE}")
    for missing in sorted((listed | imported) - on_disk):
        print(f"WARNING: {CASES_FILE} lists {missing}, which does not exist")
    # A library module is not in tests/ and is not a case: it lives
    # under lib/, and the compiler finds it on its own search path. It is
    # still named in the manifest, so it is still checked.
    for case in cases:
        for name in case.get("libs", []):
            if library_module_missing(name):
                print(f"WARNING: {CASES_FILE} lists library module {name} "
                      "for {}, and no lib/*/ holds it".format(case["file"]))
    for name in sorted(listed & imported):
        print(
            f"WARNING: {name} is both a program of its own and a module "
            f"another program imports; a module is listed only under the "
            f"program that imports it"
        )
    # A case says what it leaves out and why, never which targets it
    # runs on: the list is worked out here, once, for every reader.
    for case in cases:
        name = case["file"]
        if "targets" in case:
            print(
                f"WARNING: {name} lists `targets`; a case runs everywhere "
                f"and leaves a target out with `excluded`"
            )
        for key, reason in case.get("excluded", {}).items():
            if not selected_targets(key):
                print(f"WARNING: {name} excludes {key!r}, which is no target or family")
            if not isinstance(reason, str) or not reason.strip():
                print(f"WARNING: {name} excludes {key!r} without a reason")
        if name.startswith(FAIL_TYPECHECK_PREFIX) and ("excluded" in case or "also" in case):
            print(
                f"WARNING: {name} is named {FAIL_TYPECHECK_PREFIX}*, so it runs "
                f"on {PYKING_TARGET} alone and takes no `excluded` or `also`"
            )
        for extra in case.get("also", []):
            if extra not in OPTIONAL_TARGETS:
                print(f"WARNING: {name} adds {extra!r}, which is not an optional target")
        case["targets"] = case_targets(case)
    # The naming convention and the manifest have to agree about which
    # programs have their types pinned, and about which of those are also
    # run, so that neither can drift silently.
    for case in cases:
        name = case["file"]
        targets = case["targets"]
        checks = name.startswith(TYPECHECK_PREFIX)
        fails = name.startswith(FAIL_TYPECHECK_PREFIX)
        uses_pyking = PYKING_TARGET in targets

        if (checks or fails) and not uses_pyking:
            print(
                f"WARNING: {name} is named {TYPECHECK_PREFIX}* or "
                f"{FAIL_TYPECHECK_PREFIX}* but does not list the "
                f"{PYKING_TARGET} target"
            )
        if uses_pyking and not (checks or fails):
            print(
                f"WARNING: {name} uses the {PYKING_TARGET} target "
                f"but is named neither {TYPECHECK_PREFIX}* nor "
                f"{FAIL_TYPECHECK_PREFIX}*"
            )
        # The pass must not change what a program means, and the pair of
        # outputs is where that is checked -- so a program that runs one
        # way should run the other.
        if PYTHON_NOTAIL_TARGET in targets and PYTHON_TARGET not in targets:
            print(
                f"WARNING: {name} lists {PYTHON_NOTAIL_TARGET} but not "
                f'"{PYTHON_TARGET}"; the two outputs are only worth comparing '
                f"together"
            )
        # A program whose types are pinned must also be a program that
        # runs: `python` compiles the whole language, so a
        # `typecheck_*` file that does not list it is describing
        # something nothing ever executes.
        if checks and PYTHON_TARGET not in targets:
            print(
                f"WARNING: {name} pins its types but lists no backend; add "
                f'"{PYTHON_TARGET}" so the program it describes is one that runs'
            )
        # The interpreter runs the checker's fragment, so a program whose
        # types are pinned is one it can run -- and the cheapest check
        # that the two agree is to actually run it.
        if checks and INTERPRET_TARGET not in targets:
            print(
                f"WARNING: {name} pins its types but does not list "
                f'"{INTERPRET_TARGET}"; the interpreter runs exactly the '
                f"fragment the checker accepts"
            )
        # Every program is type-checked, and the interpreter runs what
        # the checker accepts, so a program that runs at all runs there
        # -- one importing an external module included, which the
        # interpreter reaches through its OCaml implementation (see
        # docs/libraries.md).
        if not fails and INTERPRET_TARGET not in targets:
            print(
                f'WARNING: {name} does not list "{INTERPRET_TARGET}"; every '
                f"program that runs at all runs under the interpreter"
            )
        # A `fail_typecheck_*` program is written to be refused, so there
        # is nothing to run and no `.out` to compare.
        if fails and targets != [PYKING_TARGET]:
            print(
                f"WARNING: {name} is named {FAIL_TYPECHECK_PREFIX}* so it "
                f'must list exactly targets = ["{PYKING_TARGET}"]'
            )
        # The pass may make a program run in less space; it may never
        # make it print something else. Where both files exist, that is
        # a rule the suite can simply read.
        optimized = expected_path(os.path.join("tests", name), "python")
        plain = expected_path(os.path.join("tests", name), PYTHON_NOTAIL_TARGET)
        if os.path.exists(optimized) and os.path.exists(plain):
            with open(optimized) as f:
                first = f.read()
            with open(plain) as f:
                second = f.read()
            if first != second:
                print(
                    f"WARNING: {name}'s .out and .notail.out differ; the "
                    f"tail-call pass must not change what a program prints"
                )
        for target in targets:
            path = expected_path(os.path.join("tests", name), target)
            if not os.path.exists(path):
                print(f"WARNING: {name} lists {target} but {path} is missing")
    return cases


def invocation_for(case, target):
    """How one case is run on one target: the manifest's `arguments`,
    `exit_code` and `release`, and the sibling `.in` file as standard
    input. `release` compiles with --release, which the interpreter
    does not take -- it runs the program as written.
    Case -> String -> Invocation"""
    source = os.path.join("tests", case["file"])
    stdin_path = os.path.splitext(source)[0] + STDIN_EXTENSION
    stdin = None
    if os.path.exists(stdin_path):
        with open(stdin_path) as f:
            stdin = f.read()
    release = bool(case.get("release")) and target != INTERPRET_TARGET
    return Invocation(
        arguments=case.get("arguments", []),
        stdin=stdin,
        flags=[RELEASE_FLAG] if release else [],
        exit_code=case.get("exit_code", 0),
        quiet=release and target != PYKING_TARGET,
        c_peak_mb=case.get("c_peak_mb"),
    )


def plan(cases):
    """Every (target, program) run the manifest declares, in the order
    their results are reported.
    [Case] -> [(String, String, [String], Invocation)]"""
    return [
        (
            target,
            os.path.join("tests", case["file"]),
            module_names(case),
            invocation_for(case, target),
        )
        for target in TARGETS
        for case in cases
        if target in case["targets"]
    ]


def module_names(case):
    """Every file one program is built from besides its own, as the stem
    each is generated or copied under, dependencies first -- the order
    they must be compiled, linked and run in. The `libs` come first: a
    library never imports a module from tests/, and a module in tests/
    may import a library.

    A module is up to two files, and each is a stem of its own: the
    implementation of `foo_external.pyk` is `foo_external`, and the file
    generated from `foo.pyk` is `foo`. The implementation comes first,
    since the generated half calls into it. Case -> [String]"""
    stems = []
    for name in case.get("libs", []):
        stems += library_stems(name)
    for name in case.get("modules", []):
        stems.append(os.path.splitext(name)[0])
    return stems


def library_stems(name):
    """The file stems one library under lib/ contributes, implementation
    first. A library is up to two files and either may be absent.
    String -> [String]"""
    stems = []
    if glob.glob(os.path.join("lib", "*", name + "_external.pyk")):
        stems.append(name + "_external")
    if glob.glob(os.path.join("lib", "*", name + ".pyk")):
        stems.append(name)
    return stems


def library_module_missing(name):
    """Whether no library under lib/ holds the module `name` in either
    half. String -> Bool"""
    return library_stems(name) == []


def java_class_name(module_name):
    """What src/target_java.ml calls the file it compiles a module to;
    Java requires the class and its file to share a name.
    String -> String"""
    return "".join(
        word[:1].upper() + word[1:] for word in re.findall(r"[A-Za-z0-9]+", module_name)
    )


def run_case(target, source, modules, invocation):
    """Runs one program on one target and words the result, rather than
    printing it: a run this far from the reporting loop is one that can
    happen on any thread. `modules` names the modules the program
    imports, dependencies first, which the compiler writes beside the
    program's own output and which the targets that link a program have
    to be given in that order. `invocation` says what the program itself
    is passed and reads, which is how `sys.args()` and `io` are tested at
    all -- the manifest and the `.in` file are the only places a run's
    input can be written down.
    String -> String -> [String] -> [String] -> (String, Bool)"""
    with open(expected_path(source, target)) as f:
        expected = f.read()
    stem = os.path.splitext(source)[0]
    page = None
    with tempfile.TemporaryDirectory() as workdir:
        if os.path.exists(stem + EVENTS_EXTENSION):
            shutil.copyfile(stem + EVENTS_EXTENSION, os.path.join(workdir, PAGE_EVENTS))
        actual, error = RUNNERS[target](source, workdir, modules, invocation)
        if os.path.exists(os.path.join(workdir, PAGE_LOG)):
            with open(os.path.join(workdir, PAGE_LOG)) as f:
                page = f.read()

    label = f"target {target}: {source}"
    if error is not None:
        return f"{label} FAILED\n--- compile/run error ---\n{error}", True
    if isinstance(actual, Output):
        stderr_path = os.path.splitext(source)[0] + STDERR_EXTENSION
        if invocation.quiet and actual.stderr:
            return (
                f"{label} FAILED\n"
                f"--- a release build wrote to standard error ---\n"
                f"{actual.stderr}",
                True,
            )
        if (not invocation.quiet and target != PYKING_TARGET
                and os.path.exists(stderr_path)):
            with open(stderr_path) as f:
                expected_stderr = f.read()
            if actual.stderr != expected_stderr:
                return (
                    f"{label} FAILED\n"
                    f"--- expected standard error ---\n{expected_stderr}"
                    f"--- actual standard error ---\n{actual.stderr}",
                    True,
                )
        page_path = stem + PAGE_EXTENSION
        if target != PYKING_TARGET and os.path.exists(page_path):
            with open(page_path) as f:
                expected_page = f.read()
            if page != expected_page:
                return (
                    f"{label} FAILED\n"
                    f"--- expected page ---\n{expected_page}"
                    f"--- actual page ---\n{page or ''}",
                    True,
                )
        actual = actual.stdout
    if actual == expected:
        return f"{label} OK.\n", False
    return (
        f"{label} FAILED\n"
        f"--- expected output ---\n{expected}"
        f"--- actual output ---\n{actual}",
        True,
    )


def outcomes(tasks, jobs):
    """The result of every task, always in the order the tasks were
    listed. With `jobs` above one they are run by a pool and a finished
    result waits for the ones before it, so what the suite prints does
    not depend on how the work happened to be scheduled.
    [(String, String, [String], [String])] -> Int
    -> iterator of (String, String, Bool)"""
    if jobs == 1:
        for task in tasks:
            report, failed = run_case(*task)
            yield task[0], report, failed
        return
    pool = ThreadPoolExecutor(max_workers=jobs)
    try:
        futures = [pool.submit(run_case, *task) for task in tasks]
        for (target, _, _, _), future in zip(tasks, futures):
            report, failed = future.result()
            yield target, report, failed
    finally:
        # Not `with`: that waits for every queued task, so an interrupted
        # run would sit through the whole suite before reporting it.
        pool.shutdown(wait=False, cancel_futures=True)


def default_jobs():
    """How many runs to keep in flight when nothing asks for a number.

    The affinity mask rather than `os.cpu_count()`: inside a VM or a
    container that is the count of CPUs this process may actually use,
    which is what the pool should be sized to. () -> Int"""
    requested = os.environ.get(JOBS_VARIABLE)
    if requested:
        return positive(requested, JOBS_VARIABLE)
    try:
        return len(os.sched_getaffinity(0))
    except AttributeError:
        return os.cpu_count() or 1


def positive(value, what):
    """The value as a job count, or a usage error. String -> String -> Int"""
    if not value.isdigit() or int(value) < 1:
        raise SystemExit(f"{what}: expected a positive number, not {value!r}")
    return int(value)


def parse_args(argv):
    """How many runs this invocation wants in flight, and what command
    runs the compiler. [String] -> (Int, [String])"""
    percent, seed, argv = suite.sample_flags(argv)
    parser = argparse.ArgumentParser(
        description="Runs every test program on every target it declares."
    )
    parser.add_argument(
        "-j",
        "--jobs",
        metavar="N",
        type=lambda value: positive(value, "--jobs"),
        help=(
            "how many test runs to keep in flight (default: the number of "
            f"usable CPUs, or ${JOBS_VARIABLE}); 1 runs them one at a time"
        ),
    )
    parser.add_argument(
        "--compiler",
        metavar="CMD",
        help=(
            "the command that runs the compiler, split on spaces "
            f"(default: {' '.join(DEFAULT_COMPILER)})"
        ),
    )
    parser.add_argument(
        "--target",
        metavar="NAME",
        help=(
            "run only this target, or every version of this family "
            f"({', '.join(sorted(FAMILIES))}); default: all of them"
        ),
    )
    parser.add_argument(
        "--only",
        metavar="FILES",
        help=(
            "run only these programs, comma-separated names from "
            "tests/test_cases.toml (`adt_option.pyk`, or without `.pyk`)"
        ),
    )
    arguments = parser.parse_args(argv)
    jobs = arguments.jobs if arguments.jobs is not None else default_jobs()
    compiler = (
        runnable_anywhere(
            arguments.compiler.split() if arguments.compiler else DEFAULT_COMPILER)
    )
    only = None
    if arguments.target:
        only = selected_targets(arguments.target)
        if not only:
            parser.error(
                f"unknown target {arguments.target!r}; expected one of "
                f"{', '.join(TARGETS)}, or a family "
                f"({', '.join(sorted(FAMILIES))})"
            )
    files = None
    if arguments.only:
        files = {name if name.endswith(".pyk") else name + ".pyk"
                 for name in (part.strip() for part in arguments.only.split(","))
                 if name}
    return jobs, compiler, only, percent, seed, files


def main():
    global COMPILER
    jobs, COMPILER, only, percent, seed, files = parse_args(sys.argv[1:])
    cases = load_cases()
    if files is not None:
        unknown = sorted(files - {case["file"] for case in cases})
        if unknown:
            print(f"test_script.py: no case {', '.join(unknown)} in "
                  f"tests/test_cases.toml", file=sys.stderr)
            sys.exit(2)
        cases = [case for case in cases if case["file"] in files]
    tasks = plan(cases)
    if only is not None:
        # The manifest is still read whole -- its warnings are about the
        # suite as a whole, not about the targets being run -- and only
        # the runs are narrowed.
        tasks = [task for task in tasks if task[0] in only]
    if percent is not None:
        tasks = quick_tasks(tasks, percent, seed)
    # A target whose host this machine lacks is skipped, not failed.
    skipped = {}
    for target in TARGETS:
        reason = missing_host(target)
        if reason is not None and any(task[0] == target for task in tasks):
            skipped[target] = reason
    tasks = [task for task in tasks if task[0] not in skipped]
    shown = TARGETS if only is None else tuple(t for t in TARGETS if t in only)
    shown = tuple(t for t in shown if t not in skipped)
    if percent is not None:
        shown = tuple(t for t in shown if t in QUICK_TARGETS)
    passed = {target: 0 for target in shown}
    failed = {target: 0 for target in shown}

    print(f"{len(tasks)} runs on {jobs} worker{'' if jobs == 1 else 's'}.")
    if percent is not None:
        print(f"Sampled: {percent:g}% of the cases on "
              f"{', '.join(t for t in SAMPLED_TARGETS if t in shown)}, "
              f"seed {seed}; every case on the other targets.")
    for target, report, did_fail in outcomes(tasks, jobs):
        print(report, end="")
        if did_fail:
            failed[target] += 1
        else:
            passed[target] += 1

    print()
    print("  per target:")
    # Width taken from the names themselves rather than fixed, so the
    # columns stay lined up whatever a target is called -- `pyking_notail`
    # is already longer than every backend name.
    width = max(len(target) for target in shown)
    for target in shown:
        total = passed[target] + failed[target]
        print(
            f"    {target:<{width}} {passed[target]:5d} passed, "
            f"{failed[target]:4d} failed  (of {total} supported cases)"
        )
        suite.target_tally(target, passed[target], failed[target])
    total_passed = sum(passed.values())
    total_failed = sum(failed.values())
    # Counted from the tasks that ran rather than from the manifest: with
    # `--target` most programs do not support the one target named, and
    # saying how many the manifest holds would not describe this run.
    programs = len({task[1] for task in tasks})
    suite.footer(
        "programs", total_passed, total_failed,
        f"{programs} program{'' if programs == 1 else 's'} over "
        f"{len(shown)} target{'' if len(shown) == 1 else 's'}")

    print_exclusions(cases, shown)
    if skipped:
        print()
        print("  skipped:")
        for target, reason in skipped.items():
            print(f"    {target}: {reason}")

    if total_failed:
        sys.exit(1)


def print_exclusions(cases, shown):
    """Prints, per reason, how many cases leave which targets out -- the
    manifest's only way of not running a case somewhere.
    [Case] -> [String] -> ()"""
    reasons = {}
    for case in cases:
        for key, reason in case.get("excluded", {}).items():
            targets = [t for t in selected_targets(key) if t in shown]
            if targets:
                reasons.setdefault((key, reason), []).append(case["file"])
    if not reasons:
        return
    print()
    print("  excluded:")
    for (key, reason), files in sorted(reasons.items()):
        print(f"    {key}: {reason} ({len(files)} case{'' if len(files) == 1 else 's'})")


if __name__ == "__main__":
    main()
