# Fixed-width integers, bytes, and the standard library they open up

## Status: what is built and what is left

*As of 2026-12-03. Work items W1–W50 are listed in "Order of
implementation" below.*

**Built: phase 1, W1–W6** (CHANGELOG, Unreleased):

- **W1, the easy and safe convention**, written down in
  `docs/libraries.md`: a function that can fail answers a default,
  which its last parameter `default` can change; its twins `_option`
  and `_result` answer an Option and a Result. Actions answer a `Bool`.
- **W2, conversions with a default**: `int(s, d)`, `float(s, d)`,
  `bool(s, d)`, `char(x, d)`, lowered by `lower_try.ml` so no backend
  implements them.
- **W3, safe parsing**: the builtins `int_option`, `float_option`,
  `bool_option`, `char_option`, and `text.find_option`. `text.parse_int`
  and `text.try_parse_*` were dropped.
- **W4, `sys.exit` answers any type**, as `panic` does.
- **W5, `?` and `??`** on every target, lowered to `match` by
  `src/lower_try.ml`, refused at the top level and in lambdas,
  comprehensions, `while` conditions, guards and defaults, with error
  messages that suggest the fix.
- **W6, `fs` made defined**: `fs.FsError`, `fs.message`,
  `read_text_result`, `write_text_result`; `read_text` answers a
  default and `write_text` a `Bool`; strict UTF-8 on every target.
- On the way: a branch of a value-form `if` or `match` may end in
  `return`; the safe twins were renamed from a `try_` prefix to the
  `_option` and `_result` suffixes; the language reference gained a
  page on error handling; and several backend bugs were fixed (OCaml
  `return` in value-form branches, Java Float and Int comparison by
  reference, and others listed in the CHANGELOG).

**Built: phase 1b, files, W16a–W16e** (CHANGELOG, Unreleased):

- **W16a, `fs.path`** in pure Pyking, and **`sys.os()`**.
- **W16b, `fs` for text files and directories**: every function of
  3.3 but the binary ones, each with its `_result` twin, on every
  target, the C host on POSIX; `sys.current_dir`, `set_current_dir`
  and `set_current_dir_result`.
- **W16c, a line at a time**: `fold_lines`, `for_lines`,
  `count_lines`, `Reader`, `Writer`, `with_reader`, `with_writer`,
  `with_appender`, and the error `Closed`.
- **W16d, `fs.glob`**.
- **W16e, Windows in the C host**: written (UTF-16 paths, the Win32
  calls of 3.6), but **not yet compiled or run on Windows**, since no
  Windows toolchain was at hand; `read_link` answers `Other` there.
- Where the build departs from Part 3, Part 3 now says what was built
  (3.10).

**Left: W7–W15, W16f, W17–W50**, none of them started:

- **Phase 2, integers and bytes (W7–W13, W16f), next**: type aliases (W7),
  the six integer types and `Byte` (W8, the largest item), `ints`
  (W9), the `Bytes` type (W10) and right after it binary files in `fs`
  (W16f), the `bytes` module (W11), `io` with bytes (W12), and the
  `\u{...}` escape (W13).
- **Phase 3, text and the system (W14–W19)**: UTF-8 and UTF-16, the
  new `text` functions, `sys` complete, running programs, and fast
  String walking.
- **Phase 4, data formats (W20–W27)**: `Set`, `json`, `regex`, `csv`,
  `url`, `hash`, typed JSON, `toml`.
- **Phase 5, libraries for programs and teaching (W28–W36)**: `test`
  and `assert`, `args`, `time`, `queue` and `heap`, `stats`,
  `terminal`, `log`, `random` generators and `bigint`.
- **Phase 6, designs of their own (W39–W50)**: each needs its own
  design document first.

Questions 4 and 5 under "Questions still open" are about choices phase
1 has already built (easy actions answer `Bool`; the builtins take a
default); they remain open only in case those choices are reversed.

---

This began as a proposal; phase 1 has since been built (see the status
above). It covers:

- fixed-width integer types: `Int8`, `Int16`, `Int32`, `UInt8`,
  `UInt16`, `UInt32`, and `Byte` as another name for `UInt8`, and
  what division by zero does with them;
- bytes: lists of them, `[Byte]`, and a packed type of their own,
  `Bytes`, with conversions between the two;
- converting text to and from UTF-8 and UTF-16;
- a complete `fs` module for files and directories, with reading a
  piece at a time, compared with seven other languages;
- a complete `sys` module, with running other programs, and how
  programs deal with differences between operating systems;
- what the `text` module has and what it could gain;
- a new `regex` module;
- a new `json` module, and whether TOML belongs in it;
- a `?` operator for Option and Result, and its alternatives;
- Base64, and where it belongs;
- other libraries a standard library usually has, and gaps in the
  ones Pyking has now;
- the order in which to build all of this.

Each part gives the alternatives, their pros and cons, and a
recommendation. The recommendations are collected in "The
recommendations in one table" just below, and the order of the work
right after it, in "Order of implementation". The decisions already taken, and the questions still
open, are listed at the end.

Two conventions run through every part: how the libraries offer an
"easy" function next to a "safe" one, and how bytes are represented.
They come first, because everything after them uses them.

---

## The recommendations in one table

| Topic | Recommendation |
|---|---|
| Integer types | Six builtin types: `Int8`, `Int16`, `Int32`, `UInt8`, `UInt16`, `UInt32`, plus `Byte` as an alias of `UInt8`. Arithmetic wraps around, the same on every target. `Int` stays as it is. |
| Literals | An integer literal takes the type its context expects (`b: Byte = 200`). With no context it is an `Int`, as today. A literal out of range for its type is refused at compile time. |
| Mixing types | Refused, as `Int` with `Float` is. Conversions are written: `int8(x)`, `uint16(x)`, `byte(x)`. |
| Conversions | From an integer, wrap around. From a Float, clamp to the range (NaN gives 0). From a String, parse, giving the default (0, or one passed in) when it is not a number or is out of range. From a Char: `Int8` and `UInt8` take ASCII only, `Int16` too, `UInt16` takes the character's UTF-16 code unit, and the 32-bit types take the code point. Anything that does not fit gives 0. |
| Division by zero | A runtime error on every target for the new types, with `ints.checked_div` (Option) and `ints.div_or` (a default) beside it. The alternatives are compared in 1.9. |
| Library for the types | One module `ints`, whose functions are overloaded by type: `checked_add`, `wrapping_mul`, `saturating_sub`, `count_ones`, `rotate_left`, `to_be_bytes` and others. |
| Bytes | Both: `[Byte]`, a list that can be matched and is fine for a few bytes, and `Bytes`, a builtin, packed and immutable type for real data. `bytes(xs)` and `list(b)` convert between them. Library functions answer `Bytes` and take either. |
| UTF-8 and UTF-16 | `text.to_utf8`, `text.from_utf8`, `text.to_utf16`, `text.from_utf16`, plus `_result` twins. These are functions in `text`, not `text::` names. |
| Easy and safe | Every function that can fail comes twice. The easy one has a plain name and answers a **default value** on failure, which the caller can pass as the last parameter (`fs.read_text(path, default = "")`). The safe twin has the suffix `_option` where it answers an Option and `_result` where it answers a Result (`fs.read_text_result`, `int_option`); a function with no plain form has no suffix. The naming is compared with other languages in 0.2. |
| `fs` | One module `fs`, with a submodule `fs.path` of pure functions on String paths. Names follow Rust's `std::fs`, with Python's where Rust's are awkward. One error type, `fs.FsError`. Whole files, directories, and folds and readers and writers handed to a function that closes them; no free handles until the language has resources. Listings are sorted. Compared with Rust, C, C++, Java, Scala, Haskell and OCaml in Part 3. |
| `sys` | Arguments, environment, the operating system and the target, working directory, exit. Running programs: `sys.shell` for a quick shell command, and `sys.run` and `sys.Command` for the safe, portable way with no shell in between. |
| Operating-system differences | Query them at run time with `sys.os()`. Hide them inside the libraries (paths, running programs). Leave compile-time conditions for later. |
| `text` | About 35 new functions: `find_option`, `split_once`, `pad_left`, `compare`, Char tests such as `is_digit`, `hex`. |
| `regex` | A module of its own, written in Pyking. Linear time, using the RE2/Rust syntax, with no backreferences. The same answers on every target. |
| `toml` | A separate module `toml` with its own datatype, `Toml` (`TString`, `TInt`, `TDatetime`, `TTable`, ...), not part of `json`: TOML has dates and no null. Accessors like `json`'s, and `toml.to_json` to convert. Compared in 7.6. |
| `json` | A datatype `Json` whose cases are named `JNull`, `JBool`, `JInt`, `JFloat`, `JString`, `JList` and `JObject` (the alternatives are compared in 7.2). Objects are a `Map`, which keeps the keys' order. `json.parse` and `json.write`, plus path accessors that answer Option. Decoding into structs comes later. |
| `?` | A postfix `?` operator, as in Rust, for Option and for Result, inside functions only. **Refused at the top level** of a program. Also `??`, which gives a default value. |
| Base64 and hex | In a `bytes` module, next to the `Bytes` type they act on: `bytes.to_base64(b)`, `bytes.from_base64(s)`, `bytes.to_hex(b)`. Percent-encoding goes to a later `url` module. The alternatives, and their names in other languages, are in Part 9. |
| Order | Error conventions and `?` first (built), then **files** (`fs`, high priority), the integer types, `Bytes`, `text`, `sys`, `json`, `regex`, then the other libraries and the language gaps, as numbered work items in "Order of implementation" just below. |

---

## Order of implementation

Each work item is a complete change in the sense of CLAUDE.md:

- every target, the interpreter, the REPL, the LSP and the debugger;
- tests on every target, including `fail_*` cases for each error
  message;
- PYKING.md, `docs/`, the CHANGELOG, the website and `PYKING-LLM.md`
  in the same change.

The items are numbered, grouped into phases, and ordered so that each
uses only what came before it. "Size" is a rough guide: small is a few
days, medium a week or two, large several weeks.

### Phase 1: the conventions, and `?`

**Done** (CHANGELOG, Unreleased), with three things found on the way:
an OCaml backend bug (a `return` inside a value-form branch was taken as
the branch's value), a Java backend bug (Floats bound from `let`
expressions compared by reference), and a branch of a value-form `if`
or `match` may now end in `return`, which the lowering of `?` needs.
The conversions' defaults are lowered by `lower_try.ml` too, so no
backend implements them. After it, the safe twins were renamed from a
`try_` prefix to the `_option` and `_result` suffixes (0.2), `text`'s
`parse_int` and `try_parse_*` were dropped for the builtins `int(s, d)`
and `int_option(s)`, `float_option`, `bool_option` and `char_option`, and the
language reference gained a page on error handling.

| # | Work item | Depends on | Size |
|---|---|---|---|
| W1 | **The easy and safe convention** written down in `docs/libraries.md` (0.1, 0.2): defaults as a last `default` parameter, actions answering `Bool`, `_option` twins answering Option and `_result` twins Result | | Small |
| W2 | **The builtin conversions take a default**: `int(s, d)`, `float(s, d)`, `bool(s, d)`, `char(x, d)` (0.1) | W1 | Small |
| W3 | **Safe parsing**: the builtins `int_option`, `float_option`, `bool_option` and `char_option`, and `text.find_option` (Part 5) | W1 | Small |
| W4 | **`sys.exit` answers any type**, as `panic` does (4.2) | | Small |
| W5 | **`?` and `??`**: parser, checker (8.4), elaboration into `match` and `return` in evaluation order, refusal at the top level, the debugger's stepping, the grammars, `fail_*` cases | | Medium |
| W6 | **`fs` made defined**: today's three functions follow W1, with `FsError` and `read_text_result`, before the rest of `fs` (W16a–W16f) | W1 | Small |

### Phase 1b: files, next

File handling has high priority, so `fs` comes right after phase 1 and
before the integer types. It was W16 in phase 3, after `Bytes`; it is
split so that text files, directories and paths need nothing that is
not built already. Only the binary functions need `Bytes`, so they are
W16f in phase 2, right after W10. The design, and the alternatives to
this order, are in Part 3 (3.9).

| # | Work item | Depends on | Size |
|---|---|---|---|
| W16a | **`fs.path`** (3.5), in pure Pyking, and `sys.os()`, which it needs to know Windows | | Small |
| W16b | **`fs`, text and directories** (3.3, without bytes and `glob`): `read_lines`, `write_lines`, `append_text`, `create_new`, the `is_` functions, `metadata`, `size`, `modified`, every directory function, temporary files, `canonical`, `set_readonly`; `sys.current_dir` and `set_current_dir`; every target, the C host on POSIX | W6, W16a | **Large**, mostly the C host and tests |
| W16c | **Reading and writing a piece at a time** (3.4): `fold_lines`, `for_lines`, `count_lines`, `Reader`, `Writer`, `with_reader`, `with_writer`, `with_appender`, and the error `Closed` | W16b | Medium |
| W16d | **`fs.glob`** (3.3) | W16b | Small |
| W16e | **Windows in the C host** (3.6) | W16b, W16c | Medium, whenever a Windows machine is at hand |

### Phase 2: integers and bytes

| # | Work item | Depends on | Size |
|---|---|---|---|
| W7 | **Type aliases**, `type Name = T` (10.2), so that `Byte` can be declared rather than built in | | Small |
| W8 | **The six integer types and `Byte`**: literal typing and range errors (1.3), operators with wrapping and Go's shift rule (1.4), conversions and the Char rules (1.5), division by zero (1.9), printing, patterns, the boundary, every backend (1.7), the interpreter in both builds, REPL, LSP, DAP, grammars | W7 (or `Byte` built in) | **Large**, the biggest item |
| W9 | **`ints`**, generated (1.8) | W8 | Medium |
| W10 | **The `Bytes` type** (0.3): `bytes(...)`, `list(b)`, indexing, slices, `+`, `==`, `for`, the prelude's sets, printing, Map keys, the boundary, every backend | W8 | Medium |
| W16f | **Binary files in `fs`**: `read_bytes`, `write_bytes`, `append_bytes`, binary readers and writers with `seek` and `position` (3.3, 3.4). The one part of `fs` that needs `Bytes`, so it is here rather than in phase 1b. | W10, W16c | Medium |
| W11 | **The `bytes` module**: searching, splitting, `concat`, reading numbers at a position, hex and Base64 (0.3, Part 9) | W10 | Medium |
| W12 | **`io` with bytes**: `io.read_bytes() -> Bytes`, `io.write_bytes(b)`, for filters such as a `base64` command (10.2) | W10 | Small |
| W13 | **A `\u{...}` escape** in String and Char literals (2.2) | | Small |

### Phase 3: text and the system

| # | Work item | Depends on | Size |
|---|---|---|---|
| W14 | **`text`, UTF-8 and UTF-16** (Part 2) | W8, W10 | Medium |
| W15 | **`text`, first round of new functions**: Char tests, `compare` and `less`, splitting, trimming, padding, numbers to text, `quote` (5.2) | W3 | Medium |
| W16 | *Moved and split: W16a–W16e in phase 1b, W16f in phase 2* | | |
| W17 | **`sys`, complete** (4.2, 4.3): environment, `family()`, `target()` (`os()` comes with W16a, the working directory with W16b) | W1 | Medium |
| W18 | **Running programs** (4.4): `shell`, `shell_output`, `run`, `run_result`, `call`, `Command`, `Output` with `Bytes` forms | W17, W10 | **Large**: the C host's processes, on POSIX and Windows |
| W19 | **Strings walked fast**: `text.to_array(s) -> Array(Char)` on the host, and a check that every library walks Strings once (10.2) | | Small |

### Phase 4: data formats

| # | Work item | Depends on | Size |
|---|---|---|---|
| W20 | **`Set(T)`** as a builtin collection, with `MutSet` (10.1) | | Medium |
| W21 | **`json`**: the datatype (7.2), `parse` and `write` (7.3), accessors and paths (7.4 A and B), builders | W5, W15 | Medium |
| W22 | **`regex`**: the pattern parser, a Pike VM, the API (Part 6) | W5, W15, W19 | Large, mostly tests |
| W23 | **`csv`** (10.1) | W15 | Small |
| W24 | **`url`**: parsing, percent-encoding (`url.encode`, `url.decode`), query strings (9.2, 10.1) | W14 | Small |
| W25 | **`hash`**: `crc32`, `fnv1a`, `sha1`, `sha256`, `md5` over `Bytes` (10.1) | W9, W10 | Medium |
| W26 | **Typed JSON**: `json.encode` and `json.decode` as builtins for structs and datatypes (7.4 E) | W21 | Medium |
| W27 | **`toml`**: a module of its own with its own datatype `Toml`, reading first and writing later, `toml.to_json`, and the accessors `json` has (7.6) | W21; W40 for 64-bit integers, W30 for dates | Medium |

### Phase 5: libraries for programs and teaching

| # | Work item | Depends on | Size |
|---|---|---|---|
| W28 | **`test`, `assert` and `pyk test`**: an `assert(cond, message)` builtin removed in release mode as `debug` is, `test.equal`, and a command that finds and runs `test_*` functions (10.1, 10.2) | | Medium |
| W29 | **`args`**: command-line parsing with `--help` (10.1) | W17 | Small |
| W30 | **`time`, extended**: `time.ticks()` in milliseconds, `time.sleep`, durations, date arithmetic, ISO 8601 (10.1) | | Medium |
| W31 | **`queue` and `heap`**: a double-ended queue and a priority queue, immutable and mutable (10.1) | | Small |
| W32 | **`stats`**: mean, median, variance, standard deviation (10.1) | | Small |
| W33 | **`terminal`**: colours, clearing, cursor, size, reading a key (10.1) | W17 | Medium |
| W34 | **`log`**: levels and timestamps on standard error (10.1) | W30 | Small |
| W35 | **`random`, generator values**: seeded generators besides the global one, and `uuid4` (10.1, 10.2) | | Small |
| W36 | **`bigint`** (and later `decimal`): integers of any size, in pure Pyking (10.1) | | Medium |
| W37 | *Moved to phase 1b: W16c* | | |
| W38 | *Moved to phase 1b: W16d* | | |

### Phase 6: designs of their own

These change the language more deeply. Each needs its own design
document before work starts.

| # | Work item | Why | Size |
|---|---|---|---|
| W39 | **Division by zero on `Int`** defined as a runtime error, as for the new types (1.9) | Removes a difference between targets; changes the meaning of already broken programs | Small, once agreed |
| W40 | **`Int64` and `UInt64`** (1.2) | File sizes, milliseconds, 64-bit hashes; hard on JavaScript and the playground's interpreter | Large |
| W41 | **Generic numeric code**: type classes or constrained generics, so that `sum`, `max` and `sort` are written once for every number type (1.8, 10.2) | Six new integer types multiply today's hand-written overloads | Large |
| W42 | **User-defined indexing**, `v["key"]`, for `json`, `Bytes` and library containers (7.4 C, 10.2) | Probably comes with W41 | Medium |
| W43 | **Resources**: a `with` statement or another way to close files and processes (3.4, 10.2) | Needed for free file handles (3.4 B) and running processes alongside the program | Medium |
| W44 | **Processes in the background**: `sys.spawn`, `wait`, `kill`, pipes (4.4) | Needs W43, and probably W46 | Medium |
| W45 | **`http`**: a client, then perhaps a small server (10.1) | Host-specific, and asynchronous in the browser | Large |
| W46 | **Concurrency**: threads, channels or async (10.1) | The targets differ most here | Large |
| W47 | **`unicode`**: full case mapping, categories, normalisation (10.1) | Large tables | Medium |
| W48 | **`compress`**: DEFLATE, gzip, zip (10.1) | A few thousand lines of Pyking | Large |
| W49 | **A `b"..."` literal for `Bytes`** (0.3) | Only if `bytes([...])` turns out awkward | Small |
| W50 | **A filesystem in the browser** for `fs` (3.6, 3.8): the playground's files, or the Origin Private File System | So that `fs` works in the playground, the notebook and web pages | Medium |

**What can run in parallel.** Phase 1b is built, apart from testing
W16e on Windows. W7–W8 come next.
After W8 and W10, items W11–W15 are independent of each other, as are
W20 and W23–W25 later. Phase 5 items depend on little and can be
picked up whenever someone has time. Phase 6 waits for its design
documents.

---

## Part 0: Two conventions every library follows

### 0.1 Easy functions with a default, and safe functions

Pyking has Option and Result now, but its libraries were written
before it did. `fs.read_text` on a file that is not there is
*undefined* (`lib/fs/fs_external.pyk` says so), and `int("x")` is 0.
PYKING.md, under "Conversions", says that these defaults stand in
until there is an option type. That time has come, and every new
library needs a rule for what a failure does.

**What a failure can do in an easy function:**

| | Idea | Seen in | Pros | Cons |
|---|---|---|---|---|
| A | Only safe functions: everything that can fail answers Result or Option | Rust, Haskell, Elm, Go (with a second result) | Honest; nothing is hidden | Scripts get noisy: every call needs a `match`, an `unwrap` or a `?` |
| B | Stop the program | Python and Java without catching, Rust's `unwrap` | Short; a mistake is seen at once | Pyking has no `try`/`except`, so nothing can recover; a teaching program dies on a missing file |
| C | **Answer a default value**, which the caller may choose | Python's `dict.get(k, default)`, `getattr(o, name, default)` and `next(it, default)`; Java's `Map.getOrDefault`; Kotlin's `getOrElse` and `toIntOrNull() ?: 0`; Rust's `unwrap_or`; Ruby's `fetch(k, default)`; Pyking's own `int("x")`, which is 0 | The program goes on; the caller decides what "nothing" means; consistent with the builtin conversions Pyking already has | A failure can go unnoticed when the default is also a real answer: an empty file and a missing file both read as `""`. That is what the safe version is for. |
| D | Leave it undefined | Pyking's `fs` today | Nothing to implement | The worst of both: nothing to recover from, and nothing defined either |

**Decision: C.** Every function that can fail has an easy form that
answers a default value on failure, and a safe twin, named `..._option`
or `..._result`, that says what went wrong.

**How the default is given.** The easy form takes it as its **last
parameter, named `default`**, with a natural default of its own, so
most calls leave it out:

```
fs.read_text(path: String, default: String = "") -> String
fs.read_lines(path: String, default: [String] = []) -> [String]
int(s: String, default: Int = 0) -> Int           # the builtin conversion
json.parse(s: String, default: Json = JNull) -> Json
sys.env_var(name: String, default: String = "") -> String

name = fs.read_text("name.txt")                      # "" if it cannot be read
port = int(sys.env_var("PORT"), 8080)               # the builtin's default
port = fs.read_text(path, default = "(none)")        # or by name
```

The details:

- **The natural default** is the empty value of the result type: `""`,
  `0`, `0.0`, `false`, `[]`, an empty `Bytes`, an empty `Map`, `JNull`.
  It is written in the signature, so the documentation and the LSP's
  signature help show it.
- **The parameter's name.** `default` is short and is the word Python,
  Java and Kotlin use. Alternatives: `otherwise`, `fallback`, `or_else`
  (taken by Option's library, with another meaning). `default` is not a
  keyword in Pyking, so it is free to use.
- **A named argument cannot be written on an overloaded call** (PYKING.md,
  "Static overloading"). So a function with a `default` parameter
  should not be overloaded, or the documentation shows the default
  passed positionally. The proposal below avoids overloading easy
  functions where that matters.
- **A default computed only when needed.** A default that is expensive
  to compute can use the safe form with `option.unwrap_or_else` or
  `??` (8.6): `fs.read_text_result(p) ?? make_template()`. The easy form
  takes a value, not a function, to stay simple.

**Actions, which have no value to answer** (`fs.write_text`,
`fs.remove_file`, `sys.set_current_dir`):

| | Easy form answers | Pros | Cons |
|---|---|---|---|
| A | `Bool`: true when it worked | A program can check it with one `if`, or ignore it; C's functions and many APIs do this | A Bool in tail position of a function answering `()` is a type error, so `fs.write_text(...)` as a function's last line needs `()` after it |
| B | `()`, and the failure is ignored | Nothing to write | A failed write goes unnoticed |
| C | `()`, and the program stops | Failures are seen | Contradicts the decision above |

**Recommendation: A.** The easy form of an action answers `true` when it
worked and `false` when it did not. The safe form answers `Result((),
E)`, which says why. Discarding a `Bool` statement is allowed without
a warning in Pyking, so a script can simply write
`fs.write_text("out.txt", s)`. A warning for a discarded `Bool` from an
action could come later, if forgotten failures turn out to matter.

**The builtin conversions** (`int`, `float`, `bool`, `char` and the new
`int8` and the others) already follow this rule: `int("x")` is 0. They
can gain the same optional second argument, so that `int(s, -1)` is
−1 when `s` is not a number. This is a small change to each builtin,
and it makes the convention the same for builtins and libraries. The
builtins also gain safe twins answering an Option, `int_option(s) ->
Option(Int)`, `float_option`, `bool_option` and `char_option` (built; see the
decisions).

**The safe form is the real implementation**, and the easy form is
written over it in Pyking:

```
public def read_text(path: String, default: String = "") -> String:
    match read_text_result(path):
        case Ok(s): s
        case Error(_): default
```

### 0.2 What to call the safe form

How other languages tell the two forms apart:

| Language | Failing or default form | Safe form | The marking |
|---|---|---|---|
| Rust | `v[i]` (panics), `x.unwrap_or(d)` | `v.get(i)`, `"42".parse()`, `u8::try_from(n)`, `a.checked_add(b)`, `v.try_reserve(n)` | No single rule: safe is often the plain name, and `try_` and `checked_` mark the safe one where a plain one exists |
| Python | `d[k]`, `s.index(x)` (raise) | `d.get(k)`, `s.find(x)` (−1), `next(it, None)` | Different words for each pair |
| C# (.NET) | `int.Parse(s)` (throws) | `int.TryParse(s, out n)`, `dict.TryGetValue(k, out v)` | A `Try` prefix, used consistently across the whole library |
| Kotlin | `s.toInt()`, `xs.first()` (throw) | `s.toIntOrNull()`, `xs.firstOrNull()`, `m.getOrElse(k) { d }`, `getOrDefault` | An `OrNull` suffix, used consistently |
| Scala | `xs.head`, `s.toInt` (throw) | `xs.headOption`, `s.toIntOption`, `Try { ... }` | An `Option` suffix |
| OCaml | `List.find`, `int_of_string`, `Hashtbl.find` (raise) | `List.find_opt`, `int_of_string_opt`, `Hashtbl.find_opt` | An `_opt` suffix, used consistently since 4.05 |
| Haskell | `head`, `read`, `fromJust` (crash) | `readMaybe`, `lookup`, `headMay` (the `safe` package) | A `Maybe`/`May` suffix, where it exists |
| Swift | `try! f()` (crashes) | `Int("x")` (Optional), `try? f()` | Optional answers by default; keywords for the rest |
| Zig | | `try f()`, `f() catch default` | Errors are part of every type; keywords |
| Go | | `n, err := strconv.Atoi(s)`; `v, ok := m[k]` | Every fallible call answers an error; no marking needed |
| Java | `Integer.parseInt`, `list.get` (throw) | `Map.getOrDefault`, `Optional`-returning methods in newer APIs | No rule |
| Ruby | `h.fetch(k)`, `Integer(s)` (raise) | `h[k]` (nil), `s.to_i` (0), `h.fetch(k, d)` | A `!` suffix marks the "dangerous" form of a method |
| Elm | | `String.toInt : String -> Maybe Int` | Everything is safe; there is no failing form |

**The candidates for Pyking**, where the easy form has the plain name:

| | Marking | Example | Pros | Cons |
|---|---|---|---|---|
| A | `try_` prefix | `fs.try_read_text(p)`, `text.try_parse_int(s)` | C#'s `TryParse` and Rust's `try_from`; reads as "try to read"; the safe forms sort together in a listing | The word suggests `try`/`except` to Python programmers; a `try` keyword could never be added |
| B | `_option` / `_result` suffix | `fs.read_text_result(p)`, `int_option(s)` | OCaml's `_opt` and Haskell's `readMaybe`/`readEither`, spelled as the types are; says what comes back; each twin sorts beside its plain form in a listing and in completion | Two suffixes to remember; long; the important part comes last; a function changing from Option to Result changes its name (as its type changes anyway) |
| C | `_or_none` suffix | `text.parse_int_or_none(s)` | Kotlin's `toIntOrNull`; very clear for Options | Wrong for Results, which carry an error |
| D | `maybe_` prefix | `fs.maybe_read_text(p)` | Haskell's vocabulary | Sounds unsure rather than safe |
| E | `checked_` prefix | `fs.checked_read_text(p)` | Rust's integer functions | Long; in Rust it means arithmetic |
| F | `safe_` prefix | `fs.safe_read_text(p)` | Says exactly what it is | Implies the easy form is unsafe, though it is defined |
| G | A submodule: `fs.try.read_text`, `fs.safe.read_text` | | One plain name per function | Two imports in a program that mixes them; `try` as a module name |
| H | Safe form plain, easy form marked: `fs.read_text` answers Result, `fs.read_text_or(p, d)` answers the default | Rust's own style (`unwrap_or`) | Pushes people to the safe form; `_or` reads well with a default | Breaks every program that uses `read_text` today; scripts get the long names |

**Decision: B, the `_option` and `_result` suffixes** (first A, `try_`,
was built; it was renamed before a release). The name says what comes
back, each twin sorts beside its plain form, and it avoids the word
`try`, which a Python programmer reads as `try`/`except`. `_result` is
spelled out rather than `_res`, which no language uses and which reads
as "resource" or "response" too, and `_option` rather than OCaml's
`_opt` for the same symmetry: each suffix is its type's name. H is a
real alternative and reads
nicely (`read_text_or(p, "")`), but it would break existing programs.

**The suffix marks a twin, and nothing else.** About 80 library
functions already answer an Option with no plain form -- `list.first`,
`list.find`, `map.lookup`, `list.maximum` -- and keep their names, as
OCaml's do: `find_opt` exists because there is a `find`. A new function
gets both forms where a default makes sense, and only the Option or
Result form, under its plain name, where none does. The pair is decided
when the function is first written, since adding a plain twin later
means renaming the other.

### 0.3 Bytes: `[Byte]` and `Bytes`, both

UTF-8, files that are not text, Base64, hashing and processes all deal
in bytes. Whatever the bytes are held in is part of every one of those
APIs. There are three ways to hold them:

| | Representation | Pros | Cons |
|---|---|---|---|
| A | `[Byte]`, a list | Needs nothing new beyond `Byte`. Can be matched (`case [0xFF, 0xD8, ..rest]`), compared, printed, and built with comprehensions. Immutable, as Pyking values are by default. | A list cell per byte: on most targets 16 to 40 bytes of memory per byte of data, so a 10 MB file takes about 300 MB. Getting byte `i` takes time proportional to `i`. |
| B | `Array(Byte)` | Indexing in constant time | Making one needs `use mutation`. It is a mutable store, so a function receiving one cannot know nobody changes it. |
| C | `Bytes`, a new builtin type, packed and immutable | Fast and compact: one byte of memory per byte. It is what Python's `bytes`, Haskell's `ByteString`, Rust's `Vec<u8>`/`&[u8]`, Go's `[]byte`, Java's `byte[]` and JavaScript's `Uint8Array` are. | One more builtin type for every backend, the interpreter, the REPL and the debugger |

**Decision: both A and C.** A list for a few bytes and for matching;
`Bytes` for data. Arrays (B) stay available as a mutable buffer for
building `Bytes` (see "Building" below).

#### The `Bytes` type

A `Bytes` is an immutable sequence of `Byte`s, held packed. It is a
builtin collection, like `Map`, so the builtins and the syntax that
work on collections work on it.

| Operation | Meaning |
|---|---|
| `bytes(xs)` | From a `[Byte]` |
| `bytes(a)` | From an `Array(Byte)`, a `DynArray(Byte)` or a view, copied as they are now |
| `bytes(n, b)` | `n` copies of the byte `b` |
| `bytes()` | Empty |
| `list(b)` | Back to a `[Byte]`: the prelude's `list` builtin set gains a member |
| `array(b)`, `dynarray(b)` | To a mutable store, under `use mutation` |
| `len(b)`, `b[i]`, `b[i:j]` | Length, one byte (a `Byte`), a slice (a `Bytes`). A slice may share the original's memory on hosts where that is cheap (Python's `memoryview`, `Uint8Array.subarray`, OCaml's `Bytes.sub_string` copies), since nothing can change either. |
| `a + b` | Joined |
| `==`, `!=` | Byte by byte. `<` is refused, as it is on Strings; `bytes.compare` gives an order. |
| `for x in b`, `[f(x) for x in b]` | Walk the bytes; a comprehension makes a list |
| `fmap`, `filter`, `foldl`, `any`, `all` | The prelude's sets gain `bytes::` members; `fmap(f, b)` answers `Bytes` when `f` answers `Byte` |
| `string(b)`, `print(b)` | `bytes([137, 80, 78, 71])`, as a Map prints as `map([...])`. The alternative is Python's `b'\x89PNG'`, which is shorter for text-like data but needs escapes. |
| A key of a `Map` | Allowed, as Strings are |
| Patterns | Not matched directly: `match list(b[0:4]):` |

**A literal for `Bytes`?** Python has `b"PNG\x00"`. It could come later
as `b"..."` with `\xHH` escapes. Until then, `bytes([0x89, 0x50, 0x4E,
0x47])` works, since integer literals take the type `Byte` from the
context (1.3). Not needed for a first version.

**Building `Bytes` piece by piece.** `+` copies, so building a large
`Bytes` with `+` in a loop is slow, as with Strings. Three ways:

- `bytes.concat(parts: [Bytes]) -> Bytes`, which joins many at once
  (the way `text.join` does for Strings). Functional, and recommended.
- A `DynArray(Byte)` under `use mutation`, then `bytes(d)` at the end.
- A dedicated builder type (Java's `ByteArrayOutputStream`, Go's
  `bytes.Buffer`). It adds nothing that the first two do not do.

**Per target:**

| Target | `Bytes` is | Notes |
|---|---|---|
| python | `bytes` | |
| node, web | `Uint8Array` | Equality needs a helper; `string` writes it as `bytes([...])` |
| c | A struct holding a length and a `uint8_t *`, managed as Strings are | |
| java | `byte[]` | Java's `byte` is signed: reading masks with `& 0xFF`. Equality with `Arrays.equals`. |
| ocaml | `string` (immutable bytes) | |
| interpreter | A value `VBytes of string` | |

**At the external-module boundary** `Bytes` is allowed, as the host
types above. This matters: `fs.read_bytes` can then hand over a file's
contents in one piece, without building a list.

#### Which form the library functions use

| | Rule | Pros | Cons |
|---|---|---|---|
| A | Answer `Bytes`; take `Bytes` only; convert with `bytes(xs)` and `list(b)` | One version of each function | A program working with lists writes the conversion |
| B | Answer `Bytes`; take either, through an overload pair (`bytes::` and `list::`) | Callers pass what they have | Twice the definitions for every function taking bytes; and named arguments cannot be written on overloaded calls |
| C | Two versions of everything: `to_utf8` answering `Bytes` and `to_utf8_list` answering `[Byte]` | Each caller gets what it wants | Doubles the API |

**Recommendation: A, plus list overloads for the few small functions
where lists are natural** (`text.to_utf8` of a Char, `ints.from_be_bytes`
of four bytes). The functions in this proposal are written that way:
a function producing bytes answers `Bytes`; one taking bytes takes
`Bytes`. `list(...)` and `bytes(...)` are one call away.

#### The `bytes` module

The type is builtin; its functions are a library, as `map` is for
`Map`:

| Group | Functions |
|---|---|
| Searching | `find(b, part) -> Option(Int)`, `contains`, `starts_with`, `ends_with`, `count` |
| Splitting and joining | `split(b, sep) -> [Bytes]`, `concat(parts)`, `join(parts, sep)` |
| Comparing | `compare(a, b) -> Int` |
| Reading numbers at a position | `u16_be(b, i) -> UInt16`, `u16_le`, `i16_be`, `u32_be`, `u32_le`, `i32_be`, ... : what binary formats (PNG, WAV, ZIP) need; Python's `struct`, Java's `ByteBuffer`, Go's `encoding/binary` |
| Text forms | `to_hex`, `from_hex`, `to_base64`, `from_base64`, `to_base64_url`, `from_base64_url` (Part 9) |
| Small conveniences | `is_empty`, `first`, `last`, `reverse` |

The searching and splitting functions are what Python's `bytes` and
Go's `bytes` package have. They are pure Pyking over `b[i]`, which is
constant time on every target.

---

## Part 1: Fixed-width integers

### 1.1 What `Int` is today, and why that matters

PYKING.md promises that an `Int` holds **at least** the signed 32-bit
range, and **leaves it undefined past that**. The targets really do
differ there: the interpreter has 63 bits, the playground's
interpreter 32, C and Java 32 (wrapping), Python unlimited precision,
and JavaScript doubles exact to 2^53. Nothing is inserted to make them
agree.

Fixed-width types change this. Their whole point is that `200 + 100`
on a `UInt8` is **44 on every target**: wrapping around is the
meaning, not an accident of the host. So, unlike `Int`, these types
**must** be normalised in the generated code wherever the host would
compute more bits. That cost is accepted only where a program asks for
it, by choosing one of these types.

### 1.2 The types

| Type | Range | Alias |
|---|---|---|
| `Int8` | −128 to 127 | |
| `Int16` | −32 768 to 32 767 | |
| `Int32` | −2 147 483 648 to 2 147 483 647 | |
| `UInt8` | 0 to 255 | `Byte` |
| `UInt16` | 0 to 65 535 | |
| `UInt32` | 0 to 4 294 967 295 | |

**`Byte` as an alias.** `Byte` is `UInt8` itself, not a separate type
like it. So a `[Byte]` *is* a `[UInt8]`, and error messages print
whichever name the source wrote (or `Byte` when nothing decides,
since byte data is the common case). The alternative, a distinct type
(Haskell `newtype`, Rust's `u8` versus a newtype), would catch mixing
"a byte of data" with "a small number". That safety is rarely wanted,
and it would mean conversions in both directions everywhere. Go makes
`byte` an alias of `uint8` for the same reason.

**Is a general `type Name = T` alias feature needed?** Not for this.
`Byte` can be a builtin alias, as `Option` is a builtin datatype. A
general type-alias declaration is worth adding on its own merits
(Part 10.2), and `Byte` could then be written with it in the prelude.

**What about `Int64` and `UInt64`?** They were not asked for, and they
are harder:

- JavaScript needs `BigInt`, which is slow and cannot mix with
  `number`.
- The interpreter compiled with js_of_ocaml has 32-bit ints, and
  OCaml's `Int64` is boxed.

They are needed later for file sizes past 2 GiB, timestamps in
milliseconds, and hash functions such as FNV-64 and SHA-512. So the
design below is written so that 64-bit types fit in later, and they
are listed under "Gaps" (Part 10.2).

**Should `Int` become `Int32`, or `Int64`?** No. `Int` stays "at least
32 bits, undefined past that". Making it exactly 32 bits would slow
down the Python, OCaml and JavaScript targets for every program.
Making it 64 bits would need `BigInt` in JavaScript. Programs that need
an exact width now have one to choose.

### 1.3 Literals

How does `x: Byte = 200` type-check, when `200` is an `Int` literal
today?

| | Idea | Seen in | Pros | Cons |
|---|---|---|---|---|
| A | A literal takes the type its context expects, and is an `Int` where nothing expects anything | Rust (an integer literal is any integer type, inferred), Haskell (`fromInteger`), Swift, Go (untyped constants) | `b + 1` just works; `xs: [Byte] = [0x89, 0x50]` reads well | The checker needs to carry "some integer literal" for a while, though it already does this for `Int` versus `Float` defaulting |
| B | Suffixes: `200u8`, `-5i16` | Rust (optional), C (`200u`) | Explicit and simple to check | Noisy, especially in lists; a reader has to learn the suffixes |
| C | Only conversions: `byte(200)` | Java (`(byte) 200`) | Nothing new in the checker | Clumsy: `b + byte(1)` everywhere, and `[byte(0x89), byte(0x50), ...]` |

**Recommendation: A**, with these rules:

- A literal whose expected type is a fixed-width type has that type.
  The expectation comes from an annotation, a parameter, the other
  operand of an operator (`b + 1`), a list's other elements, or a
  pattern's subject.
- With no expectation, a literal is an `Int`, as today. `def add(a,
  b): a + b` stays `(Int, Int) -> Int`.
- **A literal out of range for its type is a compile-time error**, as
  a literal past 32 bits is now. For `x: Int8 = 200` the message reads
  something like `200 is an Int8 here, whose range is -128 to 127; write
  int8(200) to wrap it around`.
- `-128` for an `Int8` is allowed: unary minus on a literal is folded
  into the literal before the range check. (For `Int` this is not done
  today, which is why `-2147483648` is refused. `Int32` should accept
  `-2147483648`, and `Int` could be changed to match while this is
  built.)
- Hexadecimal and binary literals stand for the bit pattern only in
  the unsigned types. `x: Int8 = 0xFF` is refused, because 255 is out
  of range; write `int8(0xFF)`, which is −1. Rust behaves this way, and
  it avoids C's surprise where `0xFF` silently becomes −1.
- Suffixes (B) are not added. They can come later if lists of mixed
  literals turn out awkward.

### 1.4 Operators

| Operators | On the fixed types | Notes |
|---|---|---|
| `+`, `-`, `*` | Both operands of one type; the result wraps around | Two's complement, the same on every target |
| `/`, `%` | Truncate toward zero, as on `Int` | Division by zero, and `Int8` −128 / −1: see 1.9 |
| `^` (power) | Wraps around | The exponent has the same type; a negative one (signed types only) is a runtime error, as on `Int` |
| `==`, `!=`, `<`, ... | Both operands of one type | Unsigned compare as unsigned, so `UInt32` 4 000 000 000 > 1 |
| `&`, `|`, `xor`, `~`, and the words `and`, `or`, `not` | Bitwise | `~` on `UInt8` 0 is 255 |
| `<<` | The bits shifted past the width are lost | |
| `>>` | Arithmetic (sign-filling) on signed types, logical on unsigned | As in Rust, Go, C and Java (Java's `>>>` is not needed) |
| unary `-` | Signed types: wraps (−(−128) is −128). Unsigned: refused | |

**Mixed types are refused**, as `Int` with `Float` is: `b + n` with a
`Byte` and an `Int` is a type error that names `int(b)` and `byte(n)`.
The alternative, widening automatically (C's integer promotions, or
Java's `byte + byte` being an `int`), is the main source of bugs that
Pyking's rule already avoids.

**Division by zero**, and the one division that overflows (`Int8`
−128 / −1), have a section of their own: 1.9.

**Shifting by the width or more.** C makes this undefined behaviour.
Java and JavaScript use only the low five bits of the count. Rust
panics in debug builds. Go defines it: shifting left or logically by
at least the width gives 0, and an arithmetic right shift gives 0 or
−1. **Recommendation: Go's rule.** It is the only one that is both
defined and unsurprising, and its cost is one comparison per shift by
a count that is not a constant. A negative count is a runtime error.

**Overflow: wrap, trap or saturate?**

| | Behaviour | Seen in | Pros | Cons |
|---|---|---|---|---|
| A | Wrap around (modular) | C unsigned, Java, Go, Rust in release builds, Zig's `+%` | What bytes, checksums and hashes need; cheap | A silent overflow in counting code goes unnoticed |
| B | Runtime error | Rust in debug builds, Swift, Ada | Catches bugs | Hashing and checksum code would need the special wrapping operators everywhere; a check on every operation |
| C | Saturate | DSP code, Rust's `saturating_*` | Good for pixels and sound | Surprising as a default |

**Recommendation: A for the operators, with B and C available as
functions** (`ints.checked_add`, `ints.saturating_add`; see 1.8). The
types are mostly wanted for bytes, bit manipulation, binary formats
and hashing, and all of those want wrapping.

### 1.5 Conversions

Builtins named after their types, like `int` and `char` today: `int8`,
`int16`, `int32`, `uint8`, `uint16`, `uint32` and `byte` (the same as
`uint8`). And the existing builtins learn the new types: `int(x)`,
`float(x)`, `string(x)`, `bool(x)`, `char(x)`. Each takes an optional
second argument, the default to answer where there is no right answer
(0.1): `byte("300", 255)` is 255.

**Into a fixed type:**

| From | Rule | Alternatives |
|---|---|---|
| `Int` or another fixed type | Keep the low bits (wrap around). `byte(300)` is 44, `int8(200)` is −56, `uint8(-1)` is 255. The default argument is not used: wrapping always has an answer. | Clamp to the range (`byte(300)` = 255), or give the default. Wrapping is what C casts, Java casts, Rust's `as` and Go conversions do, and what byte manipulation needs: `byte(n >> 8)` takes the next byte. Clamping is offered as `ints.saturating_from`, and the default as `ints.checked_from` with `??` (1.8). |
| `Float` | Truncate toward zero, then clamp to the range; NaN gives the default (0) | This is Rust's rule for `as` since 1.45. Java truncates to an `int` and then wraps, which is surprising. C makes it undefined. |
| `String` | Parse as `int` does; out of range or not a number gives the default (0) | The safe version is `uint8_option(s) -> Option(UInt8)`, which follows `int_option`. |
| `Char` | See the table below | |
| `Bool` | 1 or 0 | |

**From a Char**, as decided:

| Into | Rule | `'A'` | `'é'` (U+00E9) | `'€'` (U+20AC) | `'👑'` (U+1F451) |
|---|---|---|---|---|---|
| `Int8`, `UInt8` (`Byte`) | The code point if it is ASCII (0 to 127), otherwise the default | 65 | 0 | 0 | 0 |
| `Int16` | The code point if it is ASCII, otherwise the default | 65 | 0 | 0 | 0 |
| `UInt16` | **Its UTF-16 code unit**: the code point when it is below 65 536 (the Basic Multilingual Plane), otherwise the default, since such a character needs two units (a surrogate pair) | 65 | 233 | 8364 | 0 |
| `Int32`, `UInt32` | The code point, which always fits | 65 | 233 | 8364 | 128081 |

Notes on these rules:

- **`UInt16` is UTF-16.** `uint16(c)` is what Java's `(int) 'é'` and
  JavaScript's `"é".charCodeAt(0)` give, and it agrees with
  `text.to_utf16(c)` whenever that has one unit. For a character
  outside the Basic Multilingual Plane, `text.to_utf16(c)` gives both
  units, and `uint16(c)` gives the default (0). The alternative, the
  first unit of the pair (the high surrogate, as Java's `charAt(0)`
  gives), would silently give half a character. That is wrong more
  often than it is useful.
- **`Int16` stays ASCII.** It cannot hold the code units above 32 767
  as positive numbers, and the alternative, giving them as negative
  bit patterns (as Java's `(short) c` does), would make `int16('€')`
  −25 172. That is a number nobody wants. ASCII keeps `Int16` honest.
- **Latin-1 for `UInt8`** (code points up to 255, so `byte('é')` = 233,
  as Python's `'é'.encode('latin-1')`) is not proposed. It would make
  `byte(c)` look like an encoding, and it is wrong as UTF-8. The
  encoding functions in Part 2 are the right tool.
- `int8(c)` and `uint8(c)` give the same answers, since every ASCII
  code fits both.

**Out of a fixed type:**

| To | Rule |
|---|---|
| `int(x)` | The value. It is exact for every type but `UInt32`: values above 2 147 483 647 are past what `Int` promises. They are exact on Python, OCaml, the interpreter and JavaScript, and wrap on C, Java and the playground. This is the one place the new types meet `Int`'s "undefined", and the documentation must say so. `Int64` would remove it. |
| `float(x)` | The value, exactly |
| `string(x)` | Decimal, as `print` writes it: a `Byte` 255 prints as `255`. For hexadecimal, `text.hex(x)` (Part 5). |
| `bool(x)` | True for 1, false otherwise, as `bool` on `Int` is today |
| `char(x)` | The inverse of the Char rules above. From `Int8`, `UInt8` and `Int16`: the ASCII character, or `'\0'` (or the default given) for anything else. From `UInt16`: the character with that code unit, or `'\0'` for a surrogate (55 296 to 57 343), which is half of a pair and no character on its own. From `Int32` and `UInt32`: any code point, as `char(n)` on `Int` is. |

### 1.6 Everywhere else the types reach

- **Patterns**: `case 0xFF:` on a `Byte` checks the literal's range.
  Exhaustiveness needs a `case _`, as for `Int`.
- **Indexing** stays `Int` only: `xs[i]` with `i: Byte` is refused,
  with `int(i)` named. The alternative, any integer type, is
  convenient but invites `UInt32` indexes past `Int`.
- **`range`** stays `Int` only, for the same reason.
- **`len`** stays `Int`.
- **Printing**: in decimal, inside lists and tuples too: `[255, 0]`.
  A `[Byte]` does not print as `b'...'` the way Python's does; a
  `Bytes` prints as `bytes([255, 0])` (0.3).
- **`-t pyking`** prints the type names, with `Byte` where it was
  written.
- **The external-module boundary**: one row per type in
  `docs/modules.md`'s table. Python `int`; JavaScript `number`; C
  `int8_t` and the others (`signed char`, `short` and `long` in `c89`);
  Java `byte`, `short` and `int` for the signed types, and `int` holding
  the value for `UInt8`, `UInt16` and `UInt32` (as a bit pattern for
  `UInt32`); OCaml `int`. An implementation in a host language must
  give back a value in range. The boundary normalises it, cheaply, so
  a careless host function cannot break the type's promise.
- **The REPL, the LSP** (hover and inlay hints print the types), **the
  debugger** (the values view), **the editor grammars** (the type
  names and the new builtins as keywords), and the **help** and
  **PYKING.md**.
- **`PYKING-LLM.md`** gains rows: Python's `s.encode()` becomes
  `text.to_utf8(s)`, a `Bytes`; Python's `b"..."` becomes
  `bytes([...])`; and `x & 0xFF` to keep a byte becomes the type
  `Byte`, which wraps by itself.

### 1.7 How each target computes them

The rule for every target: compute in whatever the host has, then
normalise the result to the width. Normalising is cheap and local; the
code shows it as a small helper so the generated code stays readable.

| Target | Signed 8 and 16 | Unsigned 8 and 16 | `Int32` | `UInt32` |
|---|---|---|---|---|
| python | `((x + 128) & 0xFF) - 128` (helpers `_i8(x)`, `_i16(x)`) | `x & 0xFF` | `_i32(x)` | `x & 0xFFFFFFFF` |
| node, web | `(x << 24) >> 24`, `(x << 16) >> 16` | `x & 0xFF`, `x & 0xFFFF` | `x | 0`, with `Math.imul` for `*` | `x >>> 0`, with `Math.imul(a, b) >>> 0` for `*`; division with `Math.trunc` |
| c | `int8_t`, `int16_t` from `<stdint.h>`, computed in `int` and cast back | `uint8_t`, `uint16_t` | Computed in `uint32_t` and converted back, because signed overflow is undefined behaviour in C. The conversion back is implementation-defined, but every mainstream compiler wraps it. | `uint32_t` |
| c89 | `signed char`, `short` (exactly 8 and 16 bits on every compiler Pyking supports) | `unsigned char`, `unsigned short` | `long`, masked | `unsigned long`, masked |
| java | `byte`, `short`, which wrap by themselves when cast back | `int` masked with `& 0xFF`, `& 0xFFFF` (or `char` for `UInt16`) | `int`, which wraps | `int` as a bit pattern, with `Integer.compareUnsigned`, `divideUnsigned`, `remainderUnsigned` and `toUnsignedString` |
| ocaml, and the interpreter | Native `int`, normalised by shifting (`(x lsl 55) asr 55`) | `x land 0xFF` | `(x lsl 31) asr 31` with 63-bit ints | `x land 0xFFFFFFFF` |
| interpreter in the playground (js_of_ocaml, 32-bit `int`) | the same | the same | Native, which wraps by itself | A bit pattern in a 32-bit `int`, with unsigned compare, divide and print, as in Java |

The last row is the one subtle case: the playground's interpreter
cannot hold 4 000 000 000 in an OCaml `int`. The interpreter's
`UInt32` operations must therefore be written as bit-pattern
operations, and its tests must run in the playground build too.

**In the interpreter**, the value type gains one constructor,
`VFixed of kind * int`, or one per kind. One constructor keeps the
evaluator's operator dispatch small: a single
`normalise kind (op a b)`.

**Cost of the work.** This touches the lexer (nothing new: literals
stay as they are), the checker (literal typing, operators, conversions,
range errors), elaboration, the interpreter, all backends, the
external-module boundary, the REPL, LSP, DAP, grammars and help. It is
the largest single item here. The checker part (literals that wait for
their type) is where most of the thought goes. The backends are a
matter of applying the table above consistently, with tests that every
target gives the same `.out`.

### 1.8 A library for the types: `ints`

Rust gives each integer type a namespace of functions (`u8::MAX`,
`checked_add`, `wrapping_mul`, `count_ones`, `to_be_bytes`, ...). So
do Java (`Integer.bitCount`, `Integer.toUnsignedString`, ...) and Go
(`math/bits`). Pyking's equivalent:

| | Layout | Pros | Cons |
|---|---|---|---|
| A | One module `ints`, each function overloaded by type (`def uint8::checked_add(a: UInt8, b: UInt8) -> Option(UInt8)`, `def int16::checked_add(...)`), and called as `ints.checked_add(a, b)` | One import; the arguments pick the right one, as `math.abs` does for `Int` and `Float` | Constants cannot be overloaded (they have no arguments), so they need their own names: `ints.uint8_max` |
| B | One module per type: `uint8.max`, `uint8.checked_add` | Mirrors Rust exactly; constants read well | Six modules, six imports in a program that uses several |
| C | One module with submodules: `import ints.uint8 as u8`, `u8.max` | Both A's single library and B's names | The calls are not shared between types, so generic code cannot use them |

**Recommendation: A**, with the constants as `ints.uint8_max`,
`ints.int16_min` and so on. Also give `Int` the same functions
(`int::checked_add` and the rest) wherever they make sense.

What `ints` holds (each for every fixed type, and for `Int` where it
makes sense):

| Group | Functions |
|---|---|
| Range | `int8_min`, `int8_max`, ..., `uint32_max` |
| Checked (Option) | `checked_add`, `checked_sub`, `checked_mul`, `checked_div`, `checked_rem`, `checked_neg`, `checked_shl`, and `checked_from(n: Int) -> Option(T)`, which is the safe conversion |
| With a default | `div_or(a, b, default)`, `rem_or(a, b, default)`: the easy forms of division (1.9) |
| Wrapping | `wrapping_add` and so on, named although they equal the operators, so code can say what it means |
| Saturating | `saturating_add`, `saturating_sub`, `saturating_mul`, and `saturating_from(n: Int)` |
| Bits | `count_ones`, `count_zeros`, `leading_zeros`, `trailing_zeros`, `rotate_left`, `rotate_right`, `reverse_bits`, `swap_bytes`, `bit(x, k) -> Bool`, `set_bit`, `clear_bit` |
| Bytes | `to_be_bytes(x) -> Bytes`, `to_le_bytes`, `from_be_bytes(b: Bytes) -> Option(T)`, `from_le_bytes`, and the same taking a `[Byte]` (Rust's names; Java's `ByteBuffer` and Python's `int.to_bytes(n, 'big')` do the same). Reading at a position inside a larger `Bytes` is `bytes.u32_be(b, i)` and friends (0.3). |
| Arithmetic | `abs` (signed: −128 stays −128 for `Int8`, as Rust's `wrapping_abs`), `min`, `max`, `clamp`, `pow`, `gcd`, `div_euclid` and `rem_euclid` (remainders that are never negative) |
| Text | `to_string_radix(x, base)` and `parse_radix(s, base) -> Option(T)`; the same in `text` as `text.hex` and so on (Part 5) |

All of it is pure Pyking, written once per type. Six types times
around forty functions is a lot of repeated code. Two ways to avoid
writing it by hand:

- **Generate it**: a script (`tools/lib/gen_ints.py`) writes
  `lib/ints/ints.pyk` from one template per function, and a test
  checks that the file is up to date.
- **A language feature for generic numeric code**, such as type
  classes or an interface that `Int8` to `UInt32` implement. This is
  much bigger, and it is discussed in Part 10.2. Not for now.

**Recommendation: generate it.**

### 1.9 Division by zero, and the one division that overflows

Two integer divisions have no right answer:

- **`a / 0` and `a % 0`**, for every integer type.
- **The smallest value divided by −1**, for the signed types:
  `Int8` −128 / −1 would be 128, which an `Int8` cannot hold. The same
  goes for −32 768 in `Int16` and −2 147 483 648 in `Int32`. The
  remainder, −128 % −1, is mathematically 0, but on x86 the
  instruction that computes it traps as well.

Whatever Pyking decides, it must be the same on every target, which
the hosts do not give for free.

#### What the hosts and other languages do

| Language or host | `a / 0` on integers | `MIN / -1` |
|---|---|---|
| C, C++ | Undefined behaviour. On x86 the process usually dies with SIGFPE; on ARM the instruction answers 0 | Undefined behaviour; SIGFPE on x86 |
| Java, Kotlin, Scala | `ArithmeticException` | `MIN` (wraps) |
| C# | `DivideByZeroException` | `OverflowException` |
| Python | `ZeroDivisionError` | No overflow (unlimited integers) |
| JavaScript | No integers: `1 / 0` is `Infinity`, and `Infinity \| 0` is 0 | `-2147483648 / -1 \| 0` is −2 147 483 648 |
| Rust | Panic | Panic, in release builds too; `wrapping_div` gives `MIN`, `checked_div` gives `None` |
| Go | Panic (a compile error when the divisor is the constant 0) | `MIN` (the specification says it wraps) |
| Swift | Trap (crash) | Trap |
| Zig | Undefined in release builds, a panic in safe builds; `@divTrunc` and friends | The same |
| OCaml | `Division_by_zero` exception | `min_int` (wraps) |
| Haskell | `divide by zero` exception | Exception for `Int` |
| Gleam, Pony, Lean, Coq/Rocq, Isabelle | **Answers 0** | Gleam and Pony: wraps; the proof assistants have no overflow |
| RISC-V hardware | Answers −1 (all bits set) for `/`, and `a` itself for `%` | `MIN`, and 0 for `%` |
| WebAssembly | Traps | Traps |
| Pyking's `Int` today | Undefined (the targets differ) | Undefined |

#### The alternatives

| | Rule | Pros | Cons | Cost per division |
|---|---|---|---|---|
| A | **Undefined**, as `Int` is today | Nothing to implement; no cost | The new types exist to be defined everywhere, and this would be their one hole. C crashes, Java throws, JavaScript answers 0: three answers for one program. | None |
| B | **A runtime error**: the program stops with `division by zero` (and `the division -128 / -1 overflows Int8`) | Bugs are seen where they happen; what Python, Java, Rust, Go, OCaml and Haskell programmers expect | A program cannot recover, since Pyking has nothing to catch with. That is why the safe and easy functions sit beside the operator (below). | One comparison with zero, and for signed types one more test for `MIN / -1`. Only where the divisor is not a constant other than 0 or −1. |
| C | **Answer 0** (and `a % 0` is `a`, so that `a == (a / b) * b + a % b` still holds) | Total: no division ever fails. It matches Pyking's own rule that `int("x")` answers 0 instead of failing, and Gleam, Pony and the proof assistants do it. | A real bug (dividing by a count that is 0) gives a plausible wrong answer and goes unnoticed. Most programmers do not expect it. | The same as B |
| D | **Answer the default given**: operators cannot take a parameter, so this is only possible as functions | Fits 0.1 exactly | Not an operator rule at all; it is how the library functions below work | |
| E | **Saturate**: `a / 0` is the type's largest value (or smallest, for negative `a`), as IEEE floats give infinity | Mirrors Float, where `1.0 / 0.0` is `inf` | A made-up number that looks real; nobody else does it for integers | The same as B |
| F | **Refuse statically**, by making the divisor's type say it is not zero (`NonZero(UInt8)`) | Nothing can fail at run time | Every division needs a check and a conversion first. Far too heavy for a teaching language. | None at run time |
| G | **Wrap `MIN / -1`, and stop on `/ 0`** (Java's, Go's and OCaml's mix) | The overflow case follows the types' general wrapping rule (1.4) | Two different behaviours to explain | The same as B |

#### Recommendation

**For `/` and `%` on the new types: B, a runtime error, with `MIN /
-1` wrapping as in G.** That means:

- `a / 0` and `a % 0` stop the program with `division by zero`, on
  every target. A divisor that is the literal 0 is refused at compile
  time, as Go does.
- `MIN / -1` answers `MIN`, and `MIN % -1` answers 0, following the
  rule that arithmetic on these types wraps around (1.4). This is what
  Java, Go and OCaml do.

The reasoning: a division by zero is almost always a bug, and Pyking
is used for teaching, where a clear stop with the line number helps
more than a quiet 0. The default-value convention (0.1) still applies,
through functions in `ints`, so a program that expects zero divisors
says so:

| Function | Answers | Seen as |
|---|---|---|
| `ints.checked_div(a, b) -> Option(T)` | `None` for `b == 0` and for `MIN / -1` | Rust's `checked_div` |
| `ints.div_or(a, b, default) -> T` | The default for `b == 0` | Pyking's easy-form rule |
| `ints.wrapping_div(a, b) -> T` | The same as `/` | Rust's `wrapping_div` |
| `ints.checked_rem`, `ints.rem_or`, `ints.div_euclid`, `ints.rem_euclid` | The same for `%`, and the remainder that is never negative | |

C remains a defensible choice, and it is the most "Pyking" in spirit:
nothing ever stops the program. If that matters more than finding bugs,
switch to C. Only the operators' meaning and the error messages
change; the functions above stay the same.

**And `Int`?** Its division by zero is undefined today. Making it B as
well, everywhere, would cost the same comparison, and it would remove
one of the few places where Pyking programs differ between targets.
This is recommended as a separate, later change (W39 in "Order of implementation"), since it
changes the meaning of existing programs, if only ones that were
already broken.

**Cost, per target.** Python, Java, OCaml and Rust-like hosts already
stop the program, but with their own messages. So every target gets a
helper that checks and calls Pyking's runtime error, for the message to
be the same everywhere:

| Target | Division on the new types |
|---|---|
| python | `_div8(a, b)`: check, then `int(a / b)` truncated toward zero (Python's `//` rounds down) |
| node, web | Check, then `Math.trunc(a / b)`, normalised |
| c | Check (and the `MIN / -1` test, which would otherwise be SIGFPE on x86), then the C division |
| java | Check, so the error is Pyking's rather than `ArithmeticException`; Java already wraps `MIN / -1` |
| ocaml, interpreter | Check, then `/` normalised |

A constant divisor other than 0 and −1 needs no check, and the
backends can see that.

---

## Part 2: UTF-8 and UTF-16

### 2.1 Names

The request suggests `text::string_utf8`. In Pyking, `::` is part of
an overloaded definition's name (`int::abs`); a module's function is
`text.name`. So the functions are `text.<name>`. For the names
themselves:

| | Names | Seen in |
|---|---|---|
| A | `text.to_utf8(s)`, `text.from_utf8(bs)`, `text.to_utf16(s)`, `text.from_utf16(us)` | Rust's `String::from_utf8`; Java's `getBytes(UTF_8)`; Haskell's `encodeUtf8`/`decodeUtf8` |
| B | `text.encode_utf8(s)`, `text.decode_utf8(bs)` | Python's `s.encode('utf-8')`, `b.decode('utf-8')`; Haskell |
| C | `text.string_utf8(s)`, `text.utf8_string(bs)` | The request |
| D | `text.encode(s, "utf-8")`, with the encoding as a String | Python, Java `Charset` |

**Recommendation: A.** `to_` and `from_` say the direction without
needing to know what "encode" means, and they match `text.from_code`
and `text.from_chars`, which exist already. D is rejected: an encoding
named in a String is checked only at run time, and there are only two
to support.

### 2.2 The functions

| Function | Type | Notes |
|---|---|---|
| `to_utf8(s)` | `(String) -> Bytes` | Cannot fail: every Pyking String is valid Unicode |
| `char::to_utf8(c)` | `(Char) -> [Byte]` | One to four bytes, as a list, since a character's bytes are few and are often matched. Overloaded with the String version, so `text.to_utf8('é')` works too. |
| `from_utf8(b, default = '\u{FFFD}')` | `(Bytes, Char) -> String` | Easy: an invalid sequence becomes the `default` character, U+FFFD unless another is given (`'?'`, or `'\0'` to mark it). This is the easy form's default (0.1) applied per bad sequence, as Rust's `from_utf8_lossy` and Python's `errors='replace'` do. |
| `list::from_utf8(xs)` | `([Byte]) -> String` | The same from a list (an overload, as in 0.3) |
| `from_utf8_result(b)` | `(Bytes) -> Result(String, Utf8Error)` | `Utf8Error(position: Int)`, where the first bad byte is; Rust's `from_utf8` |
| `to_utf16(s)` | `(String) -> [UInt16]` | Surrogate pairs for code points above U+FFFF; no byte-order mark |
| `char::to_utf16(c)` | `(Char) -> [UInt16]` | One or two units. When it is one, it equals `uint16(c)` (1.5). |
| `from_utf16(us, default = '\u{FFFD}')` | `([UInt16], Char) -> String` | A lone surrogate becomes the default character |
| `from_utf16_result(us)` | `([UInt16]) -> Result(String, Utf16Error)` | |
| `to_utf16_le(s)`, `to_utf16_be(s)` | `(String) -> Bytes` | UTF-16 as bytes, in either byte order: Windows files and Java's serialization use them |
| `from_utf16_le(b)`, `from_utf16_be(b)`, and `_result` twins | `(Bytes) -> String` | |
| `utf8_length(s)` | `(String) -> Int` | Bytes, without building them: what a protocol's length field needs |
| `utf16_length(s)` | `(String) -> Int` | What JavaScript's `.length` and Java's `length()` count |

UTF-16 units are a `[UInt16]` list, not a packed type. A packed
`UInt16` sequence is rarely needed; `Array(UInt16)` serves where it
is. (The escape `'\u{FFFD}'` above is proposed syntax: Pyking has no
`\u` escape yet, and `text.from_code(0xFFFD)` is the way to write it
today. A `\u{...}` escape is listed in "Order of implementation" (W13).)

**Why the easy decode replaces rather than giving a default String.**
Under the rule in 0.1, the easy form could answer a whole default
String (`""`) when anything is wrong. Replacing only the bad sequences
keeps the rest of the text, which is almost always what a program
reading text from outside wants. Browsers, Python's
`errors='replace'` and most text editors do the same. The `_result`
twin is there for a program that must know.

### 2.3 Pure Pyking or the host?

Pure Pyking is simple to write (the Base64 example in this repository
already does UTF-8 by hand) and gives the same answers everywhere. It
is slow for long Strings on C and OCaml, where `text.code(s[i])`
walks from the start of the String. Two remedies, both inside the
library:

- walk the String once with `text.chars(s)`, which the host already
  does in one pass; or
- add one host function, `host_utf8(s) -> Bytes` (C and OCaml already
  store UTF-8, so this is a copy), and do the rest in Pyking.

**Recommendation: the second.** Pure Pyking does the decoding and the
UTF-16 work; the host only hands over its bytes. Every target agrees,
because the rules live in one place.

---

## Part 3: The `fs` module: files and directories

File handling has **high priority**: it is the next work after phase 1
(see "Order of implementation", phase 1b, and 3.9). This part proposes
the whole library: every function, where its code lives, the design
questions with their alternatives, and how Rust, C, C++, Scala, Java,
Haskell and OCaml answer the same questions. Python is in the tables
too, since it is what most Pyking programmers know.

### 3.1 Today

After phase 1 (W6), `fs` has `read_text`, `write_text`, `exists`,
`read_text_result`, `write_text_result`, the datatype `FsError` and
`message`. Text is read and written as UTF-8, strictly, on every
target, and line endings are kept. There is no directory listing, no
deleting, no appending, no reading a piece at a time and no binary
data. The browser has no filesystem: `fs_external_browser.js` fails
every call with `Unsupported`.

### 3.2 What other languages do, and the design questions

#### The overall shape

| Language | Whole-file calls | Reading a piece at a time, and closing | Errors | What a path is | Order of a directory listing |
|---|---|---|---|---|---|
| Rust | `fs::read_to_string`, `fs::read`, `fs::write` | `File`, `BufReader::lines`; closed when it goes out of scope (`Drop`) | `Result<T, io::Error>`, with `kind()` to match on | `Path` / `PathBuf` | unspecified |
| C | none: `fopen`, `fread`, `fclose` by hand | `FILE *`, `fgets`, POSIX `getline`; closed by hand with `fclose` | a return code and `errno` | `char *` | unspecified; ISO C has no directories at all, POSIX has `opendir` |
| C++ | none in the standard; `ifstream` and `rdbuf` | `ifstream`, `getline`; closed by its destructor (RAII) | `std::filesystem` throws `filesystem_error`, or fills an `error_code&` in its other overload | `std::filesystem::path` | unspecified |
| Java | `Files.readString`, `readAllLines`, `readAllBytes`, `writeString` | `Files.newBufferedReader`, `Files.lines`; closed by try-with-resources | checked exceptions: `NoSuchFileException`, `AccessDeniedException`, ... | `Path` | unspecified |
| Scala | os-lib (in the Scala Toolkit): `os.read`, `os.write`; the standard library has `scala.io.Source` and Java's `Files` | `os.read.lines.stream`; `scala.util.Using` closes | Java's exceptions, or `Try` | `os.Path`, always absolute, and `os.RelPath` | os-lib sorts by default |
| Haskell | `readFile`, `writeFile`, `appendFile` (lazy `String`; `Data.Text.IO` and `Data.ByteString` are strict) | `withFile` and `hGetLine`; `withFile` closes when its function returns | `IOException`, tested with `isDoesNotExistError` and others | `FilePath`, which is `String` | unspecified |
| OCaml | `In_channel.input_all` with `In_channel.with_open_text` (4.14), `In_channel.input_lines` (5.1) | `in_channel`, `input_line`; `with_open_text` closes; `In_channel.fold_lines` (5.1) | the exception `Sys_error` holding only a String; `Unix_error` with a code | `string` | unspecified (`Sys.readdir`) |
| Python | `Path.read_text`, `read_bytes`, `write_text` | `open` and the `with` statement | an exception class per kind: `FileNotFoundError`, `PermissionError`, ... | `str` or `pathlib.Path` | unspecified (`os.listdir`) |

What this shows:

- **Whole-file functions are what most programs want.** Rust (1.26),
  Java (`readString`, Java 11) and OCaml (`input_all`, 4.14) all added
  them late, after people wrote the same five lines over and over. C
  and C++ still have none. Pyking has them already and keeps them as
  the first thing a program reaches for.
- **Closing is tied to a scope everywhere it is safe**: Rust's `Drop`,
  C++'s destructors, Java's try-with-resources, Python's `with`, and,
  in the two functional languages, a function that is handed the open
  file and closes it when it returns (Haskell's `withFile`, OCaml's
  `with_open_text`). Only C leaves it to the programmer. Pyking has no
  destructors and no `with` statement, and is functional, so the
  Haskell and OCaml way fits it (3.4).
- **Errors a program can match on** (Rust's `ErrorKind`, Java's and
  Python's exception classes) are more useful than OCaml's `Sys_error`
  string, which a program can only print. Pyking already has the
  datatype `FsError` (3.3).
- **Paths as plain strings** work well in C, Haskell, OCaml and
  Python's `os.path`; a type of its own is what Rust, C++, Java and
  Scala chose (3.5).
- **No language but Scala's os-lib sorts a listing.** Pyking promises
  the same output on every target, so it sorts (3.3).

#### The design questions

| # | Question | Alternatives | Recommendation | Where |
|---|---|---|---|---|
| Q1 | How is the library split into modules? | A: one module `fs`, with a submodule `fs.path`. B: several modules, `fs`, `path` and `file`, as OCaml (`Sys`, `Filename`, `In_channel`) and Haskell (`directory`, `filepath`) split it. C: streams in `io`, as Python's `open` and OCaml's `Stdlib` have them. | A | 3.7 |
| Q2 | Whose names? | Rust's, Python's, Scala os-lib's, or C++'s | Rust's, with Python's where Rust's are awkward | below |
| Q3 | Easy forms, and their safe twins | the convention of 0.1: a default, a `Bool` for an action, a `_result` twin | as 0.1, without exceptions | 3.3 |
| Q4 | What an error is | a datatype per kind, a struct with a kind and a message, a String | the datatype `FsError` (built in phase 1), with one case more, `Closed` | 3.3 |
| Q5 | Big files | whole files only; handles that are opened and closed; a function handed the open file; folding over lines | whole files, then folds and functions handed a reader or a writer; no free handles until the language has resources (W43) | 3.4 |
| Q6 | What a path is | a String, or a type `Path` | a String, with `fs.path` functions on it | 3.5 |
| Q7 | Separators on Windows | `/` everywhere, or `\` on Windows | `/` when writing, both when reading | 3.5 |
| Q8 | Order of a listing | the host's, or sorted | sorted, by code point | 3.3 |
| Q9 | Binary files before `Bytes` exists? | wait for `Bytes`; use `[Int]` now; or text first and bytes later | text first, now; the bytes functions when `Bytes` comes (W10), with names of their own so nothing changes | 3.9 |
| Q10 | File sizes past 2 GiB | `Int` documented; `Float`; wait for `Int64` | `Int`, documented, then `Int64` (W40) | 3.3 |

**Q2, the names.** The table shows each operation in the eight
languages and in the proposal:

| Operation | Rust (`std::fs`) | C (ISO and POSIX) | C++ (`std::filesystem`) | Java (`Files`) | Scala (os-lib) | Haskell (`directory`, `System.IO`) | OCaml | Python | **Pyking** |
|---|---|---|---|---|---|---|---|---|---|
| Read text | `read_to_string` | (by hand) | (by hand, `ifstream`) | `readString` | `os.read` | `readFile` | `In_channel.input_all` | `Path.read_text` | `read_text` |
| Read lines | `read_to_string` then `lines` | (`fgets` loop) | (`getline` loop) | `readAllLines` | `os.read.lines` | `lines <$> readFile` | `In_channel.input_lines` | `read_text().splitlines()` | `read_lines` |
| Read bytes | `read` | `fread` | (by hand) | `readAllBytes` | `os.read.bytes` | `ByteString.readFile` | `In_channel.input_all` (binary) | `Path.read_bytes` | `read_bytes` |
| Write | `write` | `fputs` | `ofstream <<` | `writeString` | `os.write.over` | `writeFile` | `Out_channel.output_string` | `write_text` | `write_text` |
| Append | `OpenOptions::append` | `fopen(p, "a")` | `std::ios::app` | `StandardOpenOption.APPEND` | `os.write.append` | `appendFile` | `Open_append` | `open(p, "a")` | `append_text` |
| Exists | `Path::exists` | `stat` | `exists` | `exists` | `os.exists` | `doesPathExist` | `Sys.file_exists` | `exists` | `exists` |
| Is a file, a directory | `is_file`, `is_dir` | `stat` with `S_ISREG`, `S_ISDIR` | `is_regular_file`, `is_directory` | `isRegularFile`, `isDirectory` | `os.isFile`, `os.isDir` | `doesFileExist`, `doesDirectoryExist` | `Sys.is_regular_file`, `Sys.is_directory` | `is_file`, `is_dir` | `is_file`, `is_dir` |
| Size, time changed | `metadata` | `stat` | `file_size`, `last_write_time` | `size`, `getLastModifiedTime` | `os.size`, `os.mtime` | `getFileSize`, `getModificationTime` | `Unix.stat` | `stat` | `size`, `modified`, `metadata` |
| List a directory | `read_dir` | `opendir`, `readdir` | `directory_iterator` | `list` | `os.list` | `listDirectory` | `Sys.readdir` | `os.listdir`, `iterdir` | `list_dir` |
| List a tree | (the `walkdir` crate) | `nftw` | `recursive_directory_iterator` | `walk` | `os.walk` | (none) | (none) | `os.walk` | `walk` |
| Make a directory | `create_dir` | `mkdir` | `create_directory` | `createDirectory` | `os.makeDir` | `createDirectory` | `Sys.mkdir` | `mkdir` | `create_dir` |
| ... with its parents | `create_dir_all` | (none) | `create_directories` | `createDirectories` | `os.makeDir.all` | `createDirectoryIfMissing True` | (none) | `makedirs` | `create_dir_all` |
| Remove a file | `remove_file` | `remove`, `unlink` | `remove` | `delete` | `os.remove` | `removeFile` | `Sys.remove` | `unlink` | `remove_file` |
| Remove an empty directory | `remove_dir` | `rmdir` | `remove` | `delete` | `os.remove` | `removeDirectory` | `Sys.rmdir` | `rmdir` | `remove_dir` |
| Remove a tree | `remove_dir_all` | (none) | `remove_all` | (none: `walk` and `delete`) | `os.remove.all` | `removeDirectoryRecursive` | (none) | `shutil.rmtree` | `remove_dir_all` |
| Rename | `rename` | `rename` | `rename` | `move` | `os.move` | `renamePath` | `Sys.rename` | `rename` | `rename`, `move` |
| Copy a file | `copy` | (none) | `copy_file` | `copy` | `os.copy` | `copyFile` | (none) | `shutil.copy` | `copy_file` |
| Copy a tree | (none) | (none) | `copy` with `recursive` | (none) | `os.copy` | (none) | (none) | `shutil.copytree` | `copy_dir_all` |
| Temporary directory | `env::temp_dir` | (`TMPDIR`) | `temp_directory_path` | `java.io.tmpdir` | `os.temp.dir` | `getTemporaryDirectory` | `Filename.get_temp_dir_name` | `tempfile.gettempdir` | `temp_dir` |
| A new temporary file | (the `tempfile` crate) | `mkstemp`, `tmpfile` | (none) | `createTempFile` | `os.temp` | `openTempFile` | `Filename.temp_file` | `tempfile.mkstemp` | `make_temp_file` |
| Absolute, links resolved | `canonicalize` | `realpath` | `canonical` | `toRealPath` | (paths are absolute) | `canonicalizePath` | `Unix.realpath` | `resolve` | `canonical` |
| Line by line, closed after | `BufReader::lines` and `Drop` | `fgets` and `fclose` | `getline` and RAII | `Files.lines` in try-with-resources | `os.read.lines.stream` | `withFile`, `hGetLine` | `In_channel.with_open_text`, `fold_lines` | `with open(p) as f: for line in f` | `with_reader`, `fold_lines`, `for_lines` |

The choice:

- A: Rust's names throughout. They are precise (`remove_dir` against
  `remove_dir_all`), plain snake_case, and Pyking's Option and Result
  already use Rust's names.
- B: Python's. Familiar to Pyking's audience, but spread over `os`,
  `shutil` and `pathlib`, and abbreviated (`rmtree`, `makedirs`,
  `unlink`).
- C: Scala os-lib's (`os.remove.all`). Neat, but built on objects with
  `apply`, which Pyking does not have; as submodules they would be
  `fs.remove.all`, and `fs.remove` could not be both a function and a
  submodule.
- D: C++'s. `remove` that removes either a file or an empty directory
  is convenient, but `create_directories` and `is_regular_file` are
  long, and C++ has no whole-file functions to borrow.

**Recommendation: A, Rust's names**, with `read_text` and `write_text`
kept (Python's, and already in the module), and Python's clearer words
where Rust's are awkward: `list_dir` rather than `read_dir`, which
sounds as if it reads files.

### 3.3 The proposed API

Every function that can fail comes in two forms (0.1):

- **The easy form** answers a default value on failure. A function that
  reads takes the default as its last parameter, `default`, with the
  empty value as its own default. An action (writing, removing, making
  a directory) answers a `Bool`: `true` when it worked.
- **The `_result` twin** answers `Result(T, FsError)`, or
  `Result((), FsError)` for an action. It is the one to write `?` after.

The tables list the easy form; each has a `_result` twin unless the
table says otherwise. Paths are Strings (3.5).

```
text = fs.read_text("notes.txt")                    # "" if it cannot be read
text = fs.read_text("notes.txt", default = "(none)")
if not fs.write_text("out.txt", text):
    eprint("could not write out.txt")

match fs.read_text_result("config.json"):           # when the reason matters
    case Ok(s): use_config(s)
    case Error(fs.NotFound(_)): use_defaults()
    case Error(e): eprint(fs.message(e))

def copy_notes(dir: String) -> Result((), fs.FsError):  # with ?
    fs.create_dir_all_result(dir + "/backup")?
    for name in fs.list_dir_result(dir)?:
        if fs.path.extension(name) == Some("txt"):
            fs.copy_file_result(fs.path.join(dir, name),
                                fs.path.join_all([dir, "backup", name]))?
    Ok(())
```

**Errors.** The datatype built in phase 1, with one case more:

```
datatype FsError:
    NotFound(path: String)
    PermissionDenied(path: String)
    AlreadyExists(path: String)
    NotADirectory(path: String)
    IsADirectory(path: String)
    DirectoryNotEmpty(path: String)
    InvalidUtf8(path: String)
    Closed(path: String)                # new: a reader or writer used after its function returned (3.4)
    Unsupported(operation: String)      # the browser, or a host without it
    Other(path: String, message: String)

fs.message(e: FsError) -> String        # "no such file: notes.txt"
```

The alternatives for the error type were:

- one datatype with a case per kind, as above (Rust's `io::ErrorKind`,
  Java's and Python's exception classes);
- a struct holding a kind and a message (Rust's `io::Error`, C's
  `errno` with `strerror`);
- just a String (OCaml's `Sys_error`).

The datatype is built (phase 1): a program can `match` on `NotFound(_)`
to make the file, which a String does not allow, and `Other` keeps the
host's own message.

**Reading and writing whole files:**

| Function | Easy form's type | Notes |
|---|---|---|
| `read_text(path, default = "")` | `-> String` | Built. UTF-8, strictly: a file that is not valid UTF-8 gives the default, and `InvalidUtf8` in the twin. Line ends are kept. |
| `read_lines(path, default = [])` | `-> [String]` | Split as `text.lines` does: no line ends, and `\r\n` counts as one |
| `write_text(path, s)` | `-> Bool` | Built. Makes the file, or replaces its contents. UTF-8 with no byte-order mark; line ends are not changed. |
| `write_lines(path, lines)` | `-> Bool` | Each line followed by `\n` |
| `append_text(path, s)` | `-> Bool` | Makes the file if it is missing |
| `create_new(path, s)` | `-> Bool` | `false` when the file is there already: the safe way to claim a name (Rust's `OpenOptions::create_new`, C's `O_EXCL`, Java's `CREATE_NEW`) |
| `read_bytes(path, default = bytes())` | `-> Bytes` | With `Bytes` (W10, item W16f) |
| `write_bytes(path, b)`, `append_bytes(path, b)` | `-> Bool` | With `Bytes` (W16f); `fs.write_bytes(p, bytes(xs))` for a list |

**Asking about paths.** These cannot fail, so they have no `_result`
twin, except `metadata`:

| Function | Type | Notes |
|---|---|---|
| `exists(path)` | `-> Bool` | Built. Kept as it is: a file. |
| `is_file(path)`, `is_dir(path)`, `is_symlink(path)` | `-> Bool` | `false` when nothing is there |
| `metadata(path)` | `-> Option(Metadata)` | `struct Metadata(kind: Kind, size: Int, modified: Int, readonly: Bool)`, with `Kind` being `File`, `Dir`, `Symlink` or `Other`. `modified` is in seconds since 1970, as `time.instant` is. `None` when nothing is there; `metadata_result` gives the reason. An Option rather than a default, because there is no natural empty `Metadata`. |
| `size(path, default = 0)` | `-> Int` | The file's size in bytes |
| `modified(path, default = 0)` | `-> Int` | Seconds since 1970 |

`exists` answering `false` for a directory differs from Rust's
`Path::exists` and Python's `exists`, which answer `true`. It is built
so (phase 1), and `is_dir` covers the other case; a program asking
"is anything there?" writes `fs.exists(p) or fs.is_dir(p)`.

**File sizes (Q10).** `size` as an `Int` is only promised up to 2 GiB,
since an `Int` holds at least the signed 32-bit range. Three ways to
handle it: accept and document it; use a `Float`, which is exact to
2^53; or wait for `Int64`. **Recommendation: `Int`, documented, and
`Int64` when that type exists** (W40). A `Float` for a byte count would
be odd for ever after. Every target but plain C computes the full size
in practice.

**Directories:**

| Function | Easy form's type | Notes |
|---|---|---|
| `list_dir(path, default = [])` | `-> [String]` | The entries' names, without `.` and `..`, **sorted by code point**, so a program prints the same on every system (Q8). Every host lists in its own order. |
| `list_paths(path, default = [])` | `-> [String]` | The same entries, joined to `path` |
| `walk(path, default = [])` | `-> [String]` | Every file and directory below `path`, as paths, depth-first, sorted within each directory. Symlinks to directories are not followed (Python's default, and Rust's `walkdir`'s). |
| `glob(pattern)` | `-> [String]` | `*`, `?`, `[abc]` and `**`, matched in Pyking over `walk`, sorted. Finding nothing is not a failure, so no `_result` twin. |
| `create_dir(path)` | `-> Bool` | The parent must exist |
| `create_dir_all(path)` | `-> Bool` | Makes the parents too; `true` if it is there already |
| `remove_file(path)` | `-> Bool` | |
| `remove_dir(path)` | `-> Bool` | Only an empty directory |
| `remove_dir_all(path)` | `-> Bool` | The directory and everything in it. Symlinks are removed, not followed. |
| `remove(path)` | `-> Bool` | A file or an empty directory, whichever it is (C++'s `remove`) |
| `rename(from, to)` | `-> Bool` | On one filesystem, replacing `to` where the host allows it. Atomic on Unix. |
| `move(from, to)` | `-> Bool` | `rename`, or copy and then remove when `rename` cannot cross filesystems (Python's `shutil.move`) |
| `copy_file(from, to)` | `-> Bool` | The contents, replacing `to` |
| `copy_dir_all(from, to)` | `-> Bool` | A tree, made of `create_dir_all` and `copy_file` in Pyking |
| `temp_dir()` | `-> String` | The system's directory for temporary files; cannot fail |
| `make_temp_dir(prefix, default = "")`, `make_temp_file(prefix, default = "")` | `-> String` | A new, unique one, made at once so no other program can take the name; the caller removes it |
| `canonical(path, default = "")` | `-> String` | Absolute, with symlinks, `.` and `..` resolved. Something must be there. |
| `set_readonly(path, flag)` | `-> Bool` | The one permission bit every system has |
| `read_link(path, default = "")`, `symlink(target, link)` | | Low priority: Windows needs special rights to make a symlink |

**A default cannot be another parameter.** Pyking evaluates a default
in the scope the `def` is written in ("Default parameters"), so
`canonical(path, default = path)` is not possible, and the default is
`""`. A program wanting the path back writes `fs.canonical(p, p)`.

The current directory belongs to the process rather than the
filesystem, so `current_dir` and `set_current_dir` go in `sys` (Rust
puts them in `std::env`, Python in `os`, C++ has
`std::filesystem::current_path`). They come with phase 1b nonetheless
(W16b), since relative paths need them.

### 3.4 Big files, and reading a piece at a time

Everything in 3.3 reads or writes a whole file at once. A log of a few
gigabytes, or a program that writes its output as it goes, needs
another way (Q5):

| | Idea | Seen in | Pros | Cons |
|---|---|---|---|---|
| A | Whole files only | Python's `Path.read_text`, Scala's `os.read` | Simple; nothing to close | Large files do not fit in memory |
| B | Free handles: `open`, `read_line`, `write`, `close` | C's `FILE *`, Python's `open`, Rust's `File`, Java's streams | Complete: random access, several files open at once, a file kept open between calls | Pyking has nothing that closes a handle by itself: no destructors (Rust, C++), no `with` (Python, Java). A forgotten `close` leaks the handle, as in C. |
| C | A function handed the open file, which is closed when it returns: `fs.with_reader(path, f)` | Haskell's `withFile`, OCaml's `In_channel.with_open_text`, Scala's `Using`, Ruby's `File.open` with a block | Closing is guaranteed; reads like Python's `with` | The reader can escape the function, as a Haskell handle can; it must then be defined what using it does |
| D | Folding over the lines: `fs.fold_lines(path, init, f)` | OCaml's `In_channel.fold_lines`, Haskell's streaming libraries, Java's `Files.lines().reduce` | Constant memory, functional, nothing to close | Only reads, only lines |

**Recommendation: A, C and D together, and B later**, when the
language has a way to close resources (W43). C and D give everything
except keeping a file open between unrelated calls, and neither can
leak.

**Folding and walking over lines (D):**

| Function | Type | Notes |
|---|---|---|
| `fold_lines(path, init, f)` | `(String, a, (a, String) -> a) -> a` | `f` gets the value so far and each line, without its line end. The easy form answers `init` when the file cannot be opened, and what it has folded so far when reading fails part way; `fold_lines_result` answers the error. |
| `for_lines(path, f)` | `(String, (String) -> ()) -> Bool` | For a program that prints, or uses `use mutation` |
| `count_lines(path, default = 0)` | `-> Int` | `fold_lines` counting; common enough to name |

```
total = fs.fold_lines("sales.csv", 0, lam (sum, line). sum + int(text.split(line, ",")[2], 0))
fs.for_lines("log.txt", lam line. if text.contains(line, "ERROR") then print(line) else ())
```

**Readers and writers (C):**

| Function | Type | Notes |
|---|---|---|
| `with_reader(path, f, default)` | `(String, (Reader) -> a, a) -> a` | Opens the file for reading, hands `f` a `Reader`, closes it when `f` returns, and answers what `f` answered; `default` when the file cannot be opened. `with_reader_result` answers `Result(a, FsError)`. |
| `with_writer(path, f, default)` | `(String, (Writer) -> a, a) -> a` | Opens the file for writing, replacing what it held; flushed and closed when `f` returns |
| `with_appender(path, f, default)` | `(String, (Writer) -> a, a) -> a` | The same, appending |
| `read_line(r, default = "")` | `(Reader) -> String` | The next line, without its line end. The default at the end, or on an error. |
| `read_line_option(r)` | `(Reader) -> Option(String)` | `None` at the end: the form for a loop, since an empty line and the end are different |
| `read_chars(r, n)` | `(Reader, Int) -> String` | Up to `n` characters; fewer at the end |
| `read_rest(r)` | `(Reader) -> String` | Everything left |
| `is_eof(r)` | `(Reader) -> Bool` | As `io.is_eof` |
| `write(w, s)`, `write_line(w, s)` | `(Writer, String) -> Bool` | As `io.write` and `io.write_line` |
| `flush(w)` | `(Writer) -> Bool` | |

Each of these has a `_result` twin but `read_line_option` and
`is_eof`. The names are `io`'s on purpose: a reader is to a file what
`io` is to standard input, so a program moves from one to the other by
adding a parameter.

```
def first_error(r: fs.Reader) -> Option(String):
    match fs.read_line_option(r):
        case None: None
        case Some(line):
            if text.starts_with(line, "ERROR") then Some(line) else first_error(r)

found = fs.with_reader("server.log", first_error, None)   # stops reading at the first match

def squares(w: fs.Writer):
    for i in range(1, 1001):
        fs.write_line(w, string(i * i))

fs.with_writer("squares.txt", squares, ())
```

`first_error` is a tail call, so it reads a file of any length in
constant space on every target.

**What `Reader` and `Writer` are.** A struct holding the host's number
for the open file, and its path for messages. The number is an `Int`,
which crosses the boundary on every target (3.6). A reader or writer is
an effect, as `print` and `io.read_line` are, so none of this needs
`use mutation`.

**A reader that escapes.** `f` can answer the reader itself, or keep it
in a closure, and use it after `with_reader` has closed it. The
alternatives:

- undefined, as a closed `FILE *` is in C: rejected, since every
  target would do something different;
- a runtime error, as Haskell's "handle is closed": consistent, but a
  crash;
- **the defined failure of the convention (recommended)**: an easy form
  answers its default, a twin answers `Error(Closed(path))`. The host
  never reuses a number, so a closed reader cannot reach a file opened
  later.

A type system that keeps the reader from escaping (Rust's lifetimes,
Haskell's `ST`-style rank-2 types) is far more than Pyking needs here.

**Binary files and random access** come with `Bytes` (W16f):
`with_binary_reader` and `with_binary_writer`, `read_bytes(r, n)`,
`write_bytes(w, b)`, `seek(r, position)` and `position(r)`. A position
is a count of bytes, which is why seeking is only offered on binary
readers: a byte offset into UTF-8 text can fall inside a character.

**Choosing how a file is opened.** Rust has `OpenOptions` and C a mode
string (`"r+"`, `"a"`); Java takes a list of `StandardOpenOption`s.
Pyking has a function per common case (`with_writer`,
`with_appender`, `create_new`). A struct of options can be added if
programs need the rarer combinations; nothing above would change.

### 3.5 Paths

**What a path is (Q6):**

- A: a String, as C, Haskell (`FilePath = String`), OCaml, Go's
  `filepath` and Python's `os.path` have it, and as `fs` has it today.
- B: a type of its own: Rust's `PathBuf`, C++'s `std::filesystem::path`,
  Java's `Path`, Scala os-lib's `os.Path`, Python's `pathlib`.

B keeps a path apart from other text, and in those languages gives
methods and an operator (`/` in C++, Python and Scala). But it costs a
conversion at every use, and Pyking has no methods or user-defined
operators to make it pay: `fs.path.parent(p)` reads the same whichever
type `p` is. **Recommendation: A**, with a submodule of pure functions
on Strings:

| `fs.path` function | Type | Python | Rust | C++ | Java | Haskell (`filepath`) | OCaml (`Filename`) |
|---|---|---|---|---|---|---|---|
| `join(a, b)`, `join_all(parts)` | `-> String` | `os.path.join` | `Path::join` | `operator/` | `resolve` | `</>` | `concat` |
| `parent(p)` | `-> Option(String)` | `dirname` | `parent` | `parent_path` | `getParent` | `takeDirectory` | `dirname` |
| `file_name(p)` | `-> Option(String)` | `basename` | `file_name` | `filename` | `getFileName` | `takeFileName` | `basename` |
| `stem(p)`, `extension(p)` | `-> Option(String)` | `splitext` | `file_stem`, `extension` | `stem`, `extension` | (none) | `takeBaseName`, `takeExtension` | `remove_extension`, `extension` |
| `with_extension(p, ext)` | `-> String` | `with_suffix` | `with_extension` | `replace_extension` | (none) | `replaceExtension` | (none) |
| `is_absolute(p)` | `-> Bool` | `isabs` | `is_absolute` | `is_absolute` | `isAbsolute` | `isAbsolute` | `is_relative`, negated |
| `normalize(p)` | `-> String` | `normpath` | (none) | `lexically_normal` | `normalize` | `normalise` | (none) |
| `components(p)` | `-> [String]` | `Path.parts` | `components` | iterating a `path` | iterating a `Path` | `splitDirectories` | (none) |
| `relative_to(p, base)` | `-> Option(String)` | `relpath` | `strip_prefix` | `lexically_relative` | `relativize` | `makeRelative` | (none) |
| `native(p)` | `-> String` | (none) | (none) | `make_preferred` | (none) | (none) | (none) |
| `separator` | `String` | `os.sep` | `MAIN_SEPARATOR` | `preferred_separator` | `File.separator` | `pathSeparator` | `dir_sep` |

None of these touches the disk, so they never fail and have no twins.
`extension` answers it without the dot (Rust's way; Python's keeps the
dot): `extension("a.tar.gz")` is `Some("gz")`.

**Separators on Windows (Q7).** Windows accepts `/` in almost every
API, so:

- `path.join` writes `/` on every system, so a program's output is the
  same everywhere.
- Every `path` function reads both `/` and `\` as separators when
  `sys.os()` is `"windows"`, and takes `C:` and `\\server\share` as
  the start of an absolute path. Python's `PureWindowsPath` does the
  same.
- `path.native(p)` gives the path back with `\`, for a message to a
  Windows user.

The alternative is `\` on Windows throughout, as Python's `os.path` and
C++'s `preferred_separator` have it. Then a program's printed paths
differ between systems, and its tests need two expected outputs.

### 3.6 Per target

| Target | Implemented with |
|---|---|
| python | `pathlib`, `os`, `shutil`, `tempfile` |
| node | `fs` (the synchronous functions), `os.tmpdir`; a reader is a file descriptor with a buffer of its own, since node has no synchronous line reader |
| web, iweb | Every function fails with `Unsupported`; `exists` and the `is_` functions answer `false`. A filesystem in the page comes later (W50). |
| c | `stdio`; on POSIX `dirent.h`, `sys/stat.h`, `unistd.h`, `mkdtemp`, `realpath`, `nftw`; on Windows (`#ifdef _WIN32`, W16e) `_wfopen`, `FindFirstFileW`, `CreateDirectoryW`, `MoveFileExW`, `GetFullPathNameW`, with UTF-8 turned into UTF-16 (`MultiByteToWideChar`) at each call. Without that, non-ASCII paths fail on Windows. |
| java | `java.nio.file.Files` and `Path`, which cover all of it on every system |
| ocaml, interpreter | `Sys` (`readdir`, `mkdir`, `rmdir`, `remove`, `rename`, `is_directory`), `In_channel` and `Out_channel` for readers and writers, and `Unix` (`stat`, `lstat`, `realpath`, `readlink`, `symlink`), which is linked already |

**The boundary.** Only `Int`, `Float`, `String`, `Char` and `Bool`
cross it on every target; a list does not cross on Java or plain C, and
a Result nowhere (`docs/modules.md`, "What may cross the boundary").
So:

- **Errors** cross as phase 1 built them: each host keeps the last
  failure, as C's `errno` does, and `host_error()` and
  `host_error_text()` answer its kind and its words. `fs.pyk` turns them
  into an `FsError`. The kinds are numbered alike on every host, in
  `fs_external.pyk`; `Closed` becomes kind 10.
- **A listing** crosses one name at a time: `host_list(path) -> Int`
  reads the directory and answers how many entries it has, and
  `host_entry(i) -> String` answers each. `fs.pyk` builds the list and
  sorts it, so every host sorts alike.
- **A reader or writer** is a number: `host_open(path, mode) -> Int`
  (−1 on failure), `host_read_line(n) -> String`, `host_at_end(n) ->
  Bool`, `host_write(n, s)`, `host_close(n)`. Each host keeps a table of
  its open files and never reuses a number.
- **Metadata** is a few scalar calls on one `stat` the host keeps:
  `host_stat(path) -> Int` (the kind, or −1), then `host_size()`,
  `host_modified()` and `host_readonly()`.

**Lists on plain C.** The functions answering a list (`read_lines`,
`list_dir`, `walk`, `glob`) need `c23-gc` among the C targets, as every
list does. `fold_lines`, `for_lines` and the readers are the way to
work through a file on `c99`.

### 3.7 Where the code lives (Q1)

A library is a directory under `lib/` with the module in two halves
(`docs/modules.md`, "A module in two halves"): the Pyking half, and the
declarations of what the host provides, with one implementation of
those per target. `fs` keeps that shape:

| File | What is in it |
|---|---|
| `lib/fs/fs.pyk` | The Pyking half: `FsError` and `message`, `Metadata` and `Kind`, `Reader` and `Writer`, every easy form and its `_result` twin, and what is written in Pyking over the host: `walk`, `glob`, `copy_dir_all`, `move`'s fallback, `fold_lines`, `with_reader` and the others, and sorting. It also holds the submodule `fs.path` (`public def path.join(...)` and so on: PYKING.md, "Submodules"), which is pure Pyking. |
| `lib/fs/fs_external.pyk` | The host's half, declared: only scalar types, as 3.6 describes |
| `lib/fs/fs_external.py` | Python |
| `lib/fs/fs_external_node.js` | node |
| `lib/fs/fs_external_browser.js` | web and iweb: `Unsupported` |
| `lib/fs/fs_external.c` | the C targets, POSIX and later Windows |
| `lib/fs/fs_external.ml` | the OCaml target, and the interpreter, which loads it as a plugin |
| `lib/fs/FsExternal.java` | Java |

The alternatives were:

- **A: one module `fs` with the submodule `fs.path` (recommended).**
  One `import fs` gives a program everything. `fs.path` needs no host,
  so it adds nothing to the six implementations.
- **B: separate modules**, `fs` for the filesystem, `path` for paths
  and `file` for readers and writers, as OCaml (`Sys`, `Filename`,
  `In_channel`) and Haskell (the `directory` and `filepath` packages)
  split them. Each is smaller, but a program needs two or three
  imports for one task. Worse, a module named `path` takes a name that
  nearly every program uses for a variable.
- **C: readers and writers in `io`**, as Python's builtin `open` and
  OCaml's `Stdlib.open_in` are. It puts files next to standard input,
  but then `io` needs the filesystem's errors, and the browser's `io`,
  which has no files, grows functions that all fail.

`fs.pyk` will be long, perhaps 1500 lines with its documentation. That
is the price of A; the documentation comments are what the website's
library page for `fs` is generated from, so each public function needs
one, with an example that is tested.

**What else changes**, as CLAUDE.md asks of every library change:
`docs/libraries.md` (the convention, with `fs` as its example),
PYKING-LLM.md (a row for what a Python programmer would get wrong:
`exists` is false for a directory, listings are sorted, no `open`
but `with_reader`), the help and website library pages, the CHANGELOG,
examples in `essentials/` and `web_examples/`, the playground and the
notebook (where `fs` fails with `Unsupported` until W50), and tests:
`tests/fs_*.pyk` on every target, each making and removing its own
temporary directory, plus `fail_*` cases for the checker's messages.

### 3.8 Not in this proposal

- **Free handles**, opened and closed by hand (3.4 B): after W43.
- **Sizes past 2 GiB** on every target: with `Int64` (W40).
- **A filesystem in the browser** (W50): the playground already keeps
  files, and the Origin Private File System is the browser's own. Then
  `fs` would work in the playground, the notebook and web pages.
- **Unix permissions and owners** (`fs.unix.set_mode`, `chown`):
  they fail on Windows, so in a submodule of their own, when asked for.
- **Watching for changes, locking files, memory-mapped files**: rare
  in the programs Pyking is for.
- **Writing a file atomically** (to a temporary file, then `rename`):
  a `write_text_atomic` is a few lines over `make_temp_file` and
  `rename` once those exist; it can be added when wanted.

### 3.9 Order of the work

File handling comes **right after phase 1**, before the integer types,
as **phase 1b** in "Order of implementation". The original plan had
`fs` in phase 3, after `Bytes`; it is moved forward and split, so text
files, directories and paths come first (W16a–W16e, phase 1b). Only the
binary functions need `Bytes`, so they stay behind as W16f in phase 2,
right after W10 (Q9):

| # | Work item | Depends on | Size |
|---|---|---|---|
| W16a | **`fs.path`** (3.5), in pure Pyking, and `sys.os()`, which it needs to know Windows | | Small |
| W16b | **`fs`, text and directories** (3.3, without bytes and `glob`): `read_lines`, `write_lines`, `append_text`, `create_new`, the `is_` functions, `metadata`, `size`, `modified`, every directory function, `temp_dir` and the temporary files, `canonical`, `set_readonly`; `sys.current_dir` and `set_current_dir`; on every target, the C host on POSIX | W6, W16a | **Large**, mostly the C host and tests |
| W16c | **Reading and writing a piece at a time** (3.4): `fold_lines`, `for_lines`, `count_lines`, `Reader` and `Writer`, `with_reader`, `with_writer`, `with_appender`, `Closed` | W16b | Medium |
| W16d | **`fs.glob`** (3.3) | W16b | Small |
| W16e | **Windows in the C host** (3.6): UTF-16 paths, `FindFirstFileW` and the rest. The other targets' hosts are portable already. | W16b, W16c | Medium |
| W16f | **Binary files**: `read_bytes`, `write_bytes`, `append_bytes`, binary readers and writers with `seek` and `position`. **In phase 2**, not 1b, since it needs `Bytes`. | W10, W16c | Medium |

W16a to W16d make a complete library for text files, and none of them
waits for anything outside phase 1, so they can start at once. W16e
can be done whenever someone with a Windows machine is free. W16f is
listed here because it belongs to `fs`, but it is scheduled in phase
2, right after `Bytes` (W10), since it cannot come before it. Two alternatives were weighed:

- **Keep `fs` after `Bytes`**, as first planned: one change instead of
  six, but `Bytes` waits for the integer types (W8, the largest item),
  so files would wait months for something most programs do not need.
- **`read_bytes` as `[Int]` now**: no wait, but it would be renamed or
  kept for ever beside the `Bytes` version. Since the binary functions
  have names of their own, adding them later changes nothing that came
  before, so there is no reason to give them a temporary type.

### 3.10 What was built, and where it departs from this part

Phase 1b (W16a–W16e) is built as 3.3 to 3.7 describe, with these
differences, each found while building it:

- **Parameters are called `name`, not `path`**, in `fs.pyk` and
  `fs_external.pyk`, and so are the fields of `FsError`
  (`NotFound(name)`). A submodule's name is taken in the whole of its
  module (PYKING.md, "Submodules"), so a module with `fs.path` cannot
  also have a parameter `path`. A program is not affected: its own
  variable `path` sits beside `fs.path.join` without trouble. Go's `os`
  package uses `name` the same way.
- **`Metadata` holds three Bools**, `is_file`, `is_dir` and
  `is_symlink`, rather than a datatype `Kind`: `Kind`'s case `Other`
  would clash with `FsError`'s, and Rust's `Metadata` answers the same
  three questions. `metadata` follows a symbolic link, and `is_symlink`
  says whether the path itself was one. The `size` of a directory is 0
  on every target, since the hosts disagree on it.
- **`read_line_result` answers `Result(Option(String), FsError)`**:
  `Ok(None)` at the end, so the end and an error are told apart.
- **Failures are made alike in Pyking**, before the host is asked:
  removing a directory with `remove_file` is `IsADirectory`, a file
  with `remove_dir` is `NotADirectory`, a directory that is not empty
  is `DirectoryNotEmpty`, and reading a directory is `IsADirectory`.
  The hosts answer these differently (macOS says `EPERM` where Linux
  says `EISDIR`).
- **`copy_dir_all` copies a symbolic link to a directory as a link**,
  so a link cannot make the copy go round for ever; a link to a file is
  copied by its contents.
- **`glob`** without a wildcard answers the path where something is
  there. A pattern is written with `/`.
- **`fs` imports `list`, `text` and `sys`**: `fs.path` asks `sys.os()`
  whether `\` separates.
- **Plain C** compiles every function that neither answers nor builds a
  list. `move` is among those that do not compile there: its fallback
  across filesystems copies a tree, which lists directories. So are
  `walk`, `glob`, `copy_dir_all` and `remove_dir_all`.
- **Java** cannot change the directory a JVM works in, so `sys` keeps
  the one a program sets in the system property `pyking.cwd`, and
  `FsExternal` resolves every relative path against it.
- **The boundary** is as 3.6 says, with the errno-style `host_error`
  phase 1 built: `host_stat(name, follow)` answers the kind and keeps
  the size, the time and the read-only bit for the calls after it;
  `host_list` and `host_entry` list a directory; an open file is a
  number the host never gives out twice. Kind 10 is `Closed`, 11 the
  end of a file (for `read_line`), and 12 a rename across filesystems,
  which `move` copies past.
- **On Windows** the C host's `read_link` answers `Other`: reading a
  link's target there needs `DeviceIoControl` and a reparse buffer,
  left for when the branch can be tested.

---

## Part 4: The `sys` module

### 4.1 Today

`args`, `env`, `env_get`, `env_has`, `prog_name`, `prog_path` and
`exit`.

### 4.2 Proposed

**The process and its environment:**

| Function | Type | Python | Rust |
|---|---|---|---|
| `args()` | `-> [String]` | `sys.argv[1:]` | `env::args().skip(1)` |
| `prog_name()`, `prog_path()` | `-> String` | `sys.argv[0]` | `env::current_exe` |
| `env()` | `-> [(String, String)]` | `os.environ` | `env::vars` |
| `env_var(name, default = "")` | `-> String` | `os.environ.get(k, d)` | `env::var(k).unwrap_or(d)` |
| `env_var_option(name)` | `-> Option(String)` | `os.environ.get(k)` | `env::var(k).ok()` |
| `env_get(name)`, `env_has(name)` | | (kept) | |
| `set_env(name, value)`, `remove_env(name)` | `-> Bool` | `os.environ[k] = v` | `env::set_var` |
| `exit(code)` | `-> a` (never answers) | `sys.exit` | `process::exit` |
| `current_dir()` | `-> String` | `os.getcwd` | `env::current_dir` |
| `set_current_dir(path)` | `-> Bool`, and `set_current_dir_result` | `os.chdir` | `env::set_current_dir` |
| `home_dir(default = "")` | `-> String`, and `home_dir_option` answering Option | `Path.home` | `env::home_dir` |
| `pid()` | `-> Int` | `os.getpid` | `process::id` |
| `cpu_count()` | `-> Int` | `os.cpu_count` | `available_parallelism` |

`set_env` and `set_current_dir` change process-wide state. The
alternatives: only under `use mutation`, or always allowed. A library
cannot see its importer's `use` lines, and `print` is not restricted
either. **Recommendation: always allowed**, with the documentation
saying that it changes the whole program.

`exit` answers any type (it never returns), as `panic` does, so it
fits in an expression: `match ...: case Error(e): sys.exit(1)`. The
current `exit` answers `()`, which should change.

**Where the program runs:**

| Function | Answers | Notes |
|---|---|---|
| `os()` | `"linux"`, `"macos"`, `"windows"`, `"freebsd"`, `"browser"`, `"unknown"` | Rust's `std::env::consts::OS`, Python's `sys.platform`, Go's `runtime.GOOS` |
| `family()` | `"unix"`, `"windows"`, `"browser"` | Rust's `consts::FAMILY`, Python's `os.name` |
| `arch()` | `"x86_64"`, `"aarch64"`, ... | Not every host knows: on JavaScript and Java it is read from the runtime |
| `target()` | `"interpreter"`, `"python"`, `"node"`, `"web"`, `"iweb"`, `"c"`, `"java"`, `"ocaml"` | Pyking's own. It lets a program print which target ran it, or skip something one target cannot do. |
| `path_separator`, `line_ending`, `exe_suffix` | `"/"` or `"\\"`; `"\n"` or `"\r\n"`; `""` or `".exe"` | Values, not functions |

Should `os()` answer a String or a datatype (`Linux | MacOS | Windows |
...`)? A datatype catches spelling mistakes, but a new system breaks
every exhaustive `match` on it. **Recommendation: a String**, as Rust,
Python and Go do, documented with its fixed list of values.

### 4.3 Handling differences between systems

| | Idea | Seen in | Pros | Cons |
|---|---|---|---|---|
| A | Ask at run time: `if sys.os() == "windows": ...` | Python, Java, JavaScript | Nothing new in the language | The code for every system is compiled on every system, so it must type-check everywhere. That is fine in Pyking, since a missing function is a library's run-time `Unsupported`. |
| B | Compile-time conditions: `#[cfg(windows)]` (Rust), build tags and `_windows.go` file names (Go), `comptime` (Zig), `#ifdef` (C) | Rust, Go, Zig, C | No cost at run time; the code for other systems need not even compile | A new language feature. Pyking compiles once for a target (`python`, `java`, `node`) that then runs on any system, so the operating system is often not known at compile time at all. |
| C | The libraries hide the differences | Python's `pathlib` and `subprocess`, Java's `Files` | Programs need no conditions at all | Only as complete as the libraries |

**Recommendation: C first, then A.** Paths, processes, temporary
directories and line endings are all handled inside the libraries, and
`sys.os()` is there for what is left. B does not fit a language whose
compiled Python or Java runs unchanged on Linux and on Windows. The
one compile-time difference Pyking does have, the target, is already
handled by external modules with one implementation file per target.

**Line endings.** `read_text` gives the file's own line endings, and
`text.lines` accepts both kinds. `write_text` writes exactly what it is
given. There is no newline translation of the kind Python does in text
mode on Windows, so a file means the same bytes everywhere.

### 4.4 Running other programs

Every language has two kinds:

- **Through the shell**: easy, and a command can use pipes and globs.
  Examples are C's `system()` and `popen()`, Python's `os.system` and
  `subprocess.run(cmd, shell=True)`, Perl and Ruby backticks, and PHP's
  `shell_exec`. It is unsafe with input from outside (shell injection:
  a file name `x; rm -rf ~`), and not portable: `/bin/sh` on Unix,
  `cmd.exe` on Windows, with different quoting.
- **A program and a list of arguments, with no shell**: Rust's
  `Command::new("git").arg("status")`, Python's
  `subprocess.run(["git", "status"])`, Java's `ProcessBuilder`, Go's
  `exec.Command`, and node's `spawnSync(file, args)`. Each argument
  reaches the program as it is, with nothing to inject. It is portable,
  except on Windows, where the arguments must be quoted into a single
  command line. That is done by the library (Rust and Python have the
  rules built in), and `.bat` and `.cmd` files need extra care: Rust's
  2024 "BatBadBut" fix was for exactly that.

**Proposed, the easy ones:**

```
sys.shell(command: String) -> Int
    # Runs `command` with /bin/sh -c (cmd.exe /c on Windows). Its output
    # goes to ours; the answer is its exit status. Python's os.system.

sys.shell_output(command: String, default: String = "") -> String
    # The same, answering what it wrote to standard output, or the
    # default if it could not run or its status was not 0. Python's
    # subprocess.check_output(shell=True), or backticks.
```

**Proposed, the safe and portable ones:**

```
struct Output(status: Int, stdout: String, stderr: String)

sys.run(program: String, args: [String],
        input: String = "",         # given to its standard input
        cwd: String = "",           # "" is our current directory
        env: [(String, String)] = [],   # added to our environment
        timeout: Float = 0.0)       # seconds; 0 waits for ever
    -> Output                       # status -1 and the reason in stderr
                                    # if it could not start
sys.run_result(...same...) -> Result(Output, ProcessError)

sys.call(program: String, args: [String], ...) -> Int
    # Output not captured: the program writes to our terminal, as
    # `make` or an editor needs. Python's subprocess.call.

datatype ProcessError:
    NotFound(program: String)
    PermissionDenied(program: String)
    TimedOut(program: String, output: Output)
    Unsupported(what: String)           # the browser
    Other(program: String, message: String)
```

A program that exits with a non-zero status is **not** an error in
`run_result`: it is in `Output.status`, as in Python's `subprocess.run`
without `check`. That status is the program's answer, not a failure to
run it.

**The easy `run`'s default.** `Output` has no natural empty value, so
the easy form answers a fixed one when the program cannot be started:
status −1 (no real program exits with it on Unix, where statuses are 0
to 255) and the reason in `stderr`. A script then needs only one test,
`if out.status != 0:`. The alternative, a `default: Output` parameter,
is allowed too, but rarely worth writing.

**Many settings: named parameters or a struct?**

- A: named parameters with defaults, as above:
  `sys.run("git", ["log"], cwd = "repo")`. Python's style. It reads
  well because Pyking has named arguments.
- B: a struct describing the command, built with Pyking's copy-update
  syntax:

  ```
  base = sys.Command("git", ["log"])
  output = sys.run_command(sys.Command(cwd = "repo", ..base))
  ```

  Rust's builder, without the mutation. It can be stored, changed and
  passed around.

**Recommendation: both.** A for writing a call in place; B
(`sys.Command` and `sys.run_command`) for programs that build commands
up step by step. `run` is defined in terms of `run_command`.

**Output that is not text**: `run_bytes`, with `stdout: [Byte]`,
later `Bytes`.

**Later: running programs while doing other things.** `sys.spawn(cmd)
-> Process`, with `wait`, `kill`, and reading and writing its pipes.
This needs handles (3.4) and probably concurrency (Part 10.1). Not
now.

**Per target:**

| Target | With |
|---|---|
| python | `subprocess.run` (with `shell=True` only for `shell`) |
| node | `child_process.spawnSync(file, args, {shell: false})`, `execSync` for `shell` |
| java | `ProcessBuilder`, reading both pipes on threads so that neither fills up |
| c | `posix_spawnp` with pipes and `poll` (POSIX); `CreateProcessW` (Windows); `system`/`popen` for `shell` |
| ocaml, interpreter | `Unix.create_process_env` and pipes, `Unix.open_process_args_full`; `Sys.command` for `shell` |
| web, iweb, playground | `Unsupported`; the easy forms answer their defaults |

The C version is the most work: reading two pipes without one blocking
the other, a timeout, and Windows argument quoting. Python, Java and
node have all of this built in.

---

## Part 5: The `text` module

### 5.1 Today

`length`, `slice`, `char_at`, `code`, `from_code`, `chars`,
`from_chars`, `find` (−1 when absent), `contains`, `starts_with`,
`ends_with`, `upper`, `lower` (ASCII), `trim`, `replace`, `repeat`,
`split`, `words`, `join` and `lines`.

### 5.2 What other languages have that `text` does not

| Group | Proposed | Python | Rust | Haskell `Data.Text` | Scala, Java |
|---|---|---|---|---|---|
| **Parsing** | the easy forms are the builtins with a default, `int(s, -1)` (a `text.parse_int` beside them was built and removed: it was `int(s, default)` and nothing more), and their twins `int_option(s) -> Option(Int)`, `float_option`, `bool_option` (builtins too); `parse_int_radix(s, base, default = 0)` and `parse_int_radix_option` | `int(s)` raising | `s.parse::<i32>()` | `readMaybe`, `decimal` | `toIntOption` |
| **Finding** | `find_option(s, part) -> Option(Int)`, `rfind`, `find_all(s, part) -> [Int]`, `count(s, part)` | `find`, `rfind`, `count` | `find`, `rfind`, `matches().count()` | `breakOn`, `count` | `indexOf`, `lastIndexOf` |
| **Splitting** | `split_once(s, by) -> Option((String, String))`, `rsplit_once`, `splitn(s, by, n)`, `split_any(s, chars)`, `partition(s, by) -> (String, String, String)` | `partition`, `split(maxsplit)` | `split_once`, `splitn` | `breakOn`, `splitOn` | `split(regex, limit)` |
| **Trimming** | `trim_start`, `trim_end`, `strip_prefix(s, p) -> Option(String)`, `strip_suffix`, `remove_prefix(s, p) -> String` (unchanged if absent) | `lstrip`, `rstrip`, `removeprefix` | `trim_start`, `strip_prefix` | `stripStart`, `stripPrefix` | `stripLeading`, `stripPrefix` |
| **Padding** | `pad_left(s, width, fill = ' ')`, `pad_right`, `center` | `rjust`, `ljust`, `center`, `zfill` | `format!("{:>8}")` | `justifyRight` | `padTo`, `String.format` |
| **Case** | `capitalize`, `title`, `swap_case`, `equal_ignore_case` (ASCII, as `upper` is) | `capitalize`, `title`, `casefold` | `to_ascii_uppercase`, `eq_ignore_ascii_case` | `toTitle` | `capitalize`, `equalsIgnoreCase` |
| **Comparing** | `compare(a, b) -> Int` (−1, 0, 1, by code point), `less(a, b)`, `compare_ignore_case`. These matter because `<` on Strings is refused. | `<` | `cmp` | `compare` | `compareTo` |
| **Characters** | `is_digit(c)`, `is_alpha`, `is_alnum`, `is_space`, `is_upper`, `is_lower`, `is_ascii`, `is_hex_digit`, `digit_value(c) -> Option(Int)`, `char::upper(c)`, `char::lower(c)` (ASCII) | `str.isdigit` and the others | `char::is_ascii_digit`, `to_digit` | `isDigit` (`Data.Char`) | `Character.isDigit` |
| **Whole strings** | `is_blank`, `all_digits`, `reverse`, `char_count(s, c)` | `isspace`, `isdigit` | | `reverse` | `reverse`, `isBlank` |
| **Numbers to text** | `hex(n)`, `oct(n)`, `bin(n)`, `radix(n, base)`, `format_float(x, decimals)`, `format_sci(x, decimals)`, `format_int(n, width, fill = '0')`, `thousands(n, sep = ",")` | `hex`, `format(x, '.2f')`, `f"{x:,}"` | `format!("{:x}")`, `{:.2}` | `printf`, `showHex` | `Integer.toHexString`, `String.format` |
| **Layout** | `wrap(s, width) -> [String]`, `indent(s, prefix)`, `dedent(s)` | `textwrap` | (crates) | | `indent`, `stripIndent` |
| **Quoting** | `quote(s)` (a Pyking/JSON string literal with escapes), `escape_html(s)` | `repr`, `html.escape` | `{:?}`, `escape_default` | `show` | |
| **Encodings** | `to_utf8`, `from_utf8`, `to_utf16`, `from_utf16` (Part 2), `is_ascii` | `encode`, `decode` | `as_bytes`, `from_utf8` | `encodeUtf8` | `getBytes` |
| **Similarity** | `edit_distance(a, b)`, `closest(word, options) -> Option(String)` | `difflib.get_close_matches` | (crates) | | |
| **Building** | `concat(parts)`: a fast join with nothing between, done by the host | `''.join` | `concat` | `concat` | `mkString` |

**Notes:**

- **Unicode-wide case mapping and normalisation** (é and É; NFC/NFD)
  need tables of tens of kilobytes. The library stays ASCII-only, as it
  is now and as it says, so every target agrees. A separate `unicode`
  module can come later if wanted (Part 10.1).
- **A format-string function** (`text.format("{} is {:.2}", ...)`)
  needs arguments of any type, which Pyking cannot type without
  builtin support. String interpolation already covers most uses.
  **Recommendation: number-formatting functions** (`format_float`,
  `pad_left`), which compose with interpolation:
  `"${text.pad_left(name, 10)} ${text.format_float(x, 2)}"`.
- **`find` and its −1**: keep it, add `find_option`. Changing `find`
  would break programs.
- **`edit_distance` and `closest`**: the compiler has this already
  (`Suggest.closest`, used for "did you mean"). Porting it to Pyking
  is easy.
- **Performance**: as for UTF-8, functions should process the whole
  String in one pass on the host, or walk it with `chars`, never with
  `s[i]` in a loop, which is slow on C and OCaml.

**Recommendation:** all of the table except the "Layout" and
"Similarity" rows in a first round. Parsing, comparing, the Char tests,
padding and numbers to text are what programs keep writing by hand.

---

## Part 6: The `regex` module

### 6.1 Its own module, or part of `text`?

- Its own module, `regex`: Python's `re`, Rust's `regex` crate, Go's
  `regexp`, Java's `java.util.regex`. A regex is a real subsystem of a
  few thousand lines, with its own types (`Regex`, `Match`,
  `RegexError`), and most programs do not need it.
- `text.regex`, a submodule: a shorter path, but it suggests it is a
  small part of `text`.
- A builtin syntax: JavaScript's and Perl's `/.../`. It reads well, but
  it needs new syntax and a checker for patterns, and Pyking's raw
  strings, `r"\d+"`, already avoid the backslash problem.

**Recommendation: its own module**, as the request suggests, with
patterns written as raw strings.

### 6.2 Which engine?

| | Engine | Pros | Cons |
|---|---|---|---|
| A | The host's own: Python `re`, JavaScript `RegExp`, Java `java.util.regex`, C POSIX `<regex.h>` or PCRE, OCaml `Str` | Little to write; fast | The answers differ by target, which breaks Pyking's rule that every target agrees. `Str` uses another syntax. POSIX `regex.h` does not exist on Windows. Backtracking engines can take exponential time on some patterns (ReDoS). |
| B | One engine written in Pyking, of the Thompson/Pike-VM kind (RE2, Rust's `regex`, Go's `regexp`) | The same syntax and answers everywhere, including the browser; time linear in the input, so no ReDoS; tested once | No backreferences (`\1`) and no lookaround, as in RE2, Go and Rust; slower than a native engine; a few thousand lines of Pyking to write and test |
| C | A backtracking engine in Pyking (as Python's and Perl's are) | Backreferences and lookaround | Exponential worst case; the same amount of code as B |

**Recommendation: B.** It has the same answers everywhere, it is safe
by construction, and its syntax and missing features match Rust and Go,
which is a well-tested set. Later, a lazily built DFA can make common
patterns fast. Performance matters most in C and OCaml, where the engine
should turn the String into an `Array(Char)` (or its UTF-8 bytes) once
per search, so that it never indexes the String repeatedly.

**Syntax supported** (RE2 and Rust's `regex`): literals, `.`, character
classes `[a-z]` and `[^...]`, `\d \w \s \D \W \S \b \B`, `^ $`,
`* + ? {n} {n,} {n,m}`, the lazy forms `*?` and the others,
alternation `|`, groups `( )`, non-capturing `(?: )`, named
`(?P<name> )` and `(?<name> )`, and the flags `(?i)`, `(?m)`, `(?s)`
and `(?x)`. `\d` and `\w` and case folding are ASCII-only, matching
`text`, with a note that Unicode classes (`\p{L}`) could come later.

### 6.3 API

```
regex.new(pattern: String) -> Regex                     # a bad pattern gives a Regex that matches nothing
regex.new_result(pattern) -> Result(Regex, RegexError)      # RegexError(position: Int, message: String)

struct Match(start: Int, end: Int, text: String,
             groups: [Option(String)],                   # group 1, 2, ...
             named: Map(String, String))

regex.is_match(r, s) -> Bool
regex.find(r, s) -> Option(Match)                        # the first match
regex.find_all(r, s) -> [Match]
regex.find_at(r, s, start) -> Option(Match)
regex.full_match(r, s) -> Option(Match)                  # the whole of s
regex.group(m, k) -> Option(String)
regex.group_named(m, name) -> Option(String)
regex.replace(r, s, with) -> String                      # the first; $1, ${name} and $$ in `with`
regex.replace_all(r, s, with) -> String
regex.replace_all_with(r, s, f: (Match) -> String) -> String
regex.split(r, s) -> [String]
regex.escape(s) -> String                                # a pattern that matches s literally
```

**The easy form's default.** A `Regex` has no natural empty value, so
`regex.new` with a bad pattern answers a `Regex` that matches nothing,
which is what an empty alternation would be. A mistyped pattern then
shows up as "nothing matched", which can be puzzling. Two remedies,
both recommended: `regex.new_result` says where the pattern is wrong, and
since most patterns are literals, a later warning can check
`regex.new("...")` with a literal at compile time, the way the checker
already checks other literals.

Positions count characters, as everything in `text` does, not bytes.
Rust's `regex` counts bytes, and Python's counts code points as
Pyking does.

**Compiling once.** `regex.new` parses the pattern into a `Regex`
value, which holds the compiled program. Python and Java make it
possible to pass a String everywhere (`re.search(pattern, s)`) and
cache the compiled form behind the scenes. Pyking has no hidden global
state to cache in, without mutation in the library. **Recommendation:**
also offer String-taking shortcuts (`regex.matches(pattern, s) ->
Bool`, `regex.replace_text(pattern, s, with)`) that compile each time,
documented as slower in a loop.

---

## Part 7: The `json` module

### 7.1 How other languages represent parsed JSON

| Language | Representation | Getting `user.name` |
|---|---|---|
| JavaScript | Native objects; nothing is checked | `v.user.name` (and `undefined` when it is missing) |
| Python | `dict`, `list`, `str`, `int`/`float`, `bool`, `None` | `v["user"]["name"]` (and `KeyError`) |
| Rust, `serde_json` | `enum Value { Null, Bool(bool), Number(Number), String(String), Array(Vec<Value>), Object(Map<String, Value>) }`; also derive `Deserialize` for structs | `v["user"]["name"].as_str()`, which answers an `Option`; `v["missing"]` is `Null`, not a panic |
| Haskell, Aeson | `data Value = Object Object \| Array Array \| String Text \| Number Scientific \| Bool Bool \| Null`; typed via the `FromJSON` class | `v .: "user" >>= (.: "name")` in a parser monad, or lenses: `v ^? key "user" . key "name" . _String` |
| OCaml, Yojson | Polymorphic variants: `` `Null | `Bool | `Int | `Float | `String | `List | `Assoc of (string * t) list `` | `` v |> member "user" |> member "name" |> to_string `` |
| Elm | No representation is visible: `Decoder a` values are composed | `field "user" (field "name" string)` |
| Scala, circe | `Json` plus cursors and derived codecs | `c.downField("user").downField("name").as[String]` |
| Go | `map[string]any`, or structs with tags | Type assertions, or `json.Unmarshal` into a struct |
| Swift | `Codable` structs only | |

There are two families: a **value tree** that can be walked (Rust's
`Value`, Aeson's `Value`, Yojson, Python), and **decoding straight
into typed structs** (serde's derive, Aeson's `FromJSON`, Elm, Go,
Swift). Real programs use both: the tree for exploring data and quick
scripts, and the typed form for data whose shape is known.

### 7.2 The datatype

```
datatype Json:
    JNull
    JBool(value: Bool)
    JInt(value: Int)
    JFloat(value: Float)
    JString(value: String)
    JList(items: [Json])
    JObject(fields: Map(String, Json))
```

The decisions in it are the constructor names, whether numbers have
one case or two, and what an object is.

#### Constructor names

**What Pyking allows.** Checked with the compiler: `Int`, `String`,
`Bool` and `Float` are refused as constructor names ("expected a
constructor"), so serde's and Aeson's `String(...)` and `Bool(...)`
cannot be copied. `Array`, `Map`, `List`, `Object`, `Null` and `Str`
are accepted, although `Array` and `Map` would read as the builtin
types of those names. From another module, constructors are written
qualified, `json.JString(s)` and `case json.JString(s):`, or brought in
with `from json import JString, ...`.

**What other languages call them:**

| Library | Null | Boolean | Integer | Other number | String | Array | Object |
|---|---|---|---|---|---|---|---|
| Rust, `serde_json` | `Null` | `Bool` | `Number` (one case, holding an i64, u64 or f64) | | `String` | `Array` | `Object` |
| Haskell, `aeson` | `Null` | `Bool` | `Number` (a `Scientific`) | | `String` | `Array` | `Object` |
| Haskell, `json` (the older package) | `JSNull` | `JSBool` | `JSRational` | | `JSString` | `JSArray` | `JSObject` |
| OCaml, Yojson | `` `Null `` | `` `Bool `` | `` `Int `` | `` `Float `` | `` `String `` | `` `List `` | `` `Assoc `` |
| OCaml, Ezjsonm | `` `Null `` | `` `Bool `` | `` `Float `` (only) | | `` `String `` | `` `A `` | `` `O `` |
| Scala, json4s | `JNull` | `JBool` | `JInt`, `JLong` | `JDouble`, `JDecimal` | `JString` | `JArray` | `JObject` |
| Scala, Play JSON | `JsNull` | `JsBoolean` | `JsNumber` | | `JsString` | `JsArray` | `JsObject` |
| Scala, circe | (hidden: `Json.Null`, `Json.fromString`, ...) | | | | | | |
| F#, FSharp.Data | `Null` | `Boolean` | `Number` (decimal) | `Float` | `String` | `Array` | `Record` |
| Java, Jackson | `NullNode` | `BooleanNode` | `IntNode`, `LongNode` | `DoubleNode` | `TextNode` | `ArrayNode` | `ObjectNode` |
| Java, Gson | `JsonNull` | (`JsonPrimitive`) | (`JsonPrimitive`) | (`JsonPrimitive`) | (`JsonPrimitive`) | `JsonArray` | `JsonObject` |
| Elm | (no tree: `Json.Decode.null`, `bool`, `int`, `float`, `string`, `list`, `dict`) | | | | | | |
| Python, JavaScript | `None`/`null` | the language's own types | | | | | |

There are three families: the JSON words used bare (serde, Aeson,
Yojson), a prefix on every case (json4s's `J`, Play's `Js`, the old
Haskell package's `JS`), and a suffix naming the case a node (Jackson,
Gson).

**The candidates for Pyking:**

| | Names | Pros | Cons |
|---|---|---|---|
| A | `JNull`, `JBool`, `JInt`, `JFloat`, `JString`, `JList`, `JObject` (json4s) | Every name is allowed. Each case names the Pyking type it holds (`JInt` holds an `Int`). All seven look alike, so a reader knows at once they are JSON. They never clash with a program's own constructors. | The `J` is noise; `json.JString` says "json" twice |
| B | `Null`, `Boolean`, `Integer`, `Number`, `Text`, `List`, `Object` (whole words) | No prefix; reads like English | `Integer` beside the type `Int`, and `Number` for the non-integers only, are easy to mix up. `Text` versus the JSON word "string". `Null` and `List` are likely to clash with a program's own constructors when imported unqualified. |
| C | `Null`, `Bool`... as in serde | The most familiar | Not possible: `Bool`, `Int`, `Float` and `String` are refused as constructor names |
| D | Yojson-like short names: `Null`, `Boolean`, `Int`... | | The same problem as C for the reserved names; a mixture of styles once those are renamed |
| E | `JsonNull`, `JsonString`... (Gson) | Unambiguous | Long, and twice as noisy as A |
| F | JSON's own vocabulary: `Null`, `True`, `False`, `Number`, `Str`, `Array`, `Object` | Close to the JSON specification; two constant cases instead of `Bool(b)` | `Array` reads as Pyking's `Array` type; `True` and `False` next to `true` and `false`; one case for numbers (see below) |

**Recommendation: A**, the json4s names. The prefix costs one letter,
and it buys names that are all allowed, all alike, and say which
Pyking type each holds. `case JString(s):` in a `match` reads well.
The names that clash with nothing matter because programs will import
the constructors unqualified, and a program's own `Null` or `List`
must not collide with them. B is the runner-up if the `J` is found
ugly. In that case `Integer` and `Number` should become `Int` and
`Float` should the checker ever allow them.

#### One number case, or two?

| | Pros | Cons |
|---|---|---|
| One `JNumber(Float)` (Ezjsonm, Aeson's `Scientific` in spirit) | JSON itself has one number type; one case to match | `42` comes back as `42.0`; integers past 2^53 lose digits; every count needs `int(...)` |
| `JInt(Int)` and `JFloat(Float)` (Yojson, json4s, Jackson) | `42` stays `42`; IDs and counts are integers | Two cases where any number is wanted. The fix is `json.number(v) -> Option(Float)`, which accepts both. |
| `JNumber(String)`, the text as written (serde's `arbitrary_precision`) | Loses nothing | Every use parses it |

**Recommendation: `JInt` and `JFloat`.** A number written without `.`,
`e` or `E`, and inside the 32-bit range, is a `JInt`; any other is a
`JFloat`. Writing a `JFloat` that holds a whole number gives `1.0`, so
it reads back as a `JFloat`.

#### Objects: `Map(String, Json)` or `[(String, Json)]`?

- `Map`: Pyking's Map **keeps insertion order**, so written JSON keeps
  its key order (which Python 3.7 and later also do). Lookup is fast.
  A key written twice keeps its last value, which is what JavaScript
  does and what RFC 8259 calls the common behaviour.
- A list of pairs (Yojson's `Assoc`) keeps duplicates, which is rarely
  wanted, and lookup takes time proportional to the size.

**Recommendation: `Map`.**

### 7.3 Reading and writing

```
json.parse(s: String, default: Json = JNull) -> Json    # the default on bad JSON
json.parse_result(s) -> Result(Json, JsonError)           # JsonError(line, column, message)
json.write(v: Json) -> String                          # compact
json.pretty(v: Json, indent: Int = 2) -> String
json.read_file(path, default = JNull) -> Json          # fs.read_text, then parse
json.write_file(path, v) -> Bool                       # as fs.write_text
```

The names: JavaScript has `parse` and `stringify`, Python `loads` and
`dumps`, serde `from_str` and `to_string`, Yojson `from_string` and
`to_string`. **Recommendation: `parse` and `write`**: `parse` is
universal, `write` pairs with `pretty`, and `to_string` would be
confused with the builtin `string`.

Strictness: RFC 8259 exactly, which means no comments, no trailing
commas, `\u` escapes with surrogate pairs, and a nesting depth limit
(512) so that deep input cannot exhaust the stack. A `json.parse_lenient`
that accepts comments and trailing commas (JSON5-lite, as editors'
settings files use) is a candidate for later.

### 7.4 Walking a value easily

This is where JSON libraries succeed or fail. Pyking has no methods on
datatypes, no `[]` on a datatype, and has Option. The candidates:

**A. Accessors that answer Option, combined with `?` or `and_then`**
(serde's `get` and `as_str`, Yojson's `member`):

```
json.get(v, key) -> Option(Json)            # an object's field
json.at(v, k) -> Option(Json)               # a list's element
json.as_string(v) -> Option(String)         # also as_int, as_float, as_bool, as_list, as_object
json.number(v) -> Option(Float)             # Int or Float

def user_name(v: Json) -> Option(String):
    json.as_string(json.get(json.get(v, "user")?, "name")?)
```

**B. A path in one call** (jq, JSONPath, lodash's `_.get`):

```
json.find(v, "user.name") -> Option(Json)
json.find(v, "items[0].price")
json.string_at(v, "user.name") -> Option(String)      # find, then as_string
json.string_at(v, "user.name", "anonymous")           # overloaded: with a default, answers String
```

**C. Overloading `[]`**: `v["user"]["name"]`, as serde does, with a
missing key giving `Null`. It needs a language mechanism for user
indexing, which Pyking does not have. Consider it if one is added
(Part 10.2).

**D. Typed decoding with combinators** (Elm, Aeson's parsers):

```
user_decoder = json.object2(User, json.field("name", json.string), json.field("age", json.int))
json.decode(user_decoder, v) -> Result(User, String)
```

It is type-safe and gives good error messages ("at user.age: expected
an Int"). It is verbose to write, and Elm users often call it the
hardest part of the language.

**E. Generated encoding and decoding for structs and datatypes**
(serde's derive, Go's tags, Swift's `Codable`):

```
user: User = json.decode(v)?        # the compiler writes User's decoder
json.encode(user) -> Json
```

It is the most convenient, but it needs compiler support: a builtin in
the way `string(x)` and `deepcopy` already work for any type.

**Recommendation: A and B in the first version, then E.**

- A is the foundation, and with `?` (Part 8) it reads like Rust.
- B is what makes scripts short: `json.string_at(config, "server.port")`.
  The path syntax is small: `.name`, `[k]`, and `["key with dots"]`.
- E is the long-term answer, since Pyking already has builtins that
  work for any type (`string`, `copy`, `deepcopy`). `json.encode` and
  `json.decode` would be two more, with the mapping that structs become
  objects with their field names, datatypes become `{"tag": ...,
  "fields": ...}` (serde's "adjacently tagged" form) or a configurable
  one, Option becomes `null` or the value, and lists become arrays.
  The checker knows every type at the call, as it does for `string`.
- D is not recommended as the main way. It may come later as the
  flexible tool for JSON whose shape does not match a struct.

**Building JSON** without writing every constructor:

```
json.object([("name", JString("ann")), ("age", JInt(31))])
json.from(31), json.from("ann"), json.from([1, 2])    # overloaded per type
json.set(v, "age", JInt(32)) -> Json              # a copy with one field changed
```

### 7.5 Pure Pyking

All of `json` is pure Pyking: a recursive-descent parser and a printer
over `Map` and lists. The two host-dependent details are writing a
`Float` and reading one. Writing uses the builtin `string(x)`, which is
already the same on every target (`docs/builtin.md`, "How a Float is
written"); reading uses `float(s)`, which reads the same syntax.
Performance on large documents in C and OCaml needs the parser to walk
`chars(s)` or the UTF-8 bytes once, as for regex.

### 7.6 TOML: its own module, or part of `json`?

TOML is the configuration format of Rust (`Cargo.toml`), Python
(`pyproject.toml`) and many tools. Like JSON it is a tree of tables,
arrays and scalars, so it is natural to ask whether one module should
handle both.

#### How the two formats differ

| | JSON | TOML 1.0 |
|---|---|---|
| Null | `null` | None. A key is either there or missing. |
| Integers | One number type, any size | 64-bit signed integers, in decimal, hexadecimal, octal or binary, with `_` between digits |
| Floats | Part of the one number type | Separate from integers; `inf` and `nan` allowed |
| Dates and times | None (written as strings) | Four types: offset date-time, local date-time, local date, local time |
| Strings | One kind | Four kinds: basic, literal, and the multi-line form of each |
| Objects | `{...}` | Tables: `[server]` headers, dotted keys (`a.b.c = 1`), inline tables, and arrays of tables (`[[item]]`) |
| Comments | None | `#` comments |
| The top level | Any value | Always a table |
| Order and duplicates | Order kept by most parsers, duplicates usually allowed | Defining a key twice is an error |

So TOML's data is not JSON's. It has dates and times, has no null,
needs 64-bit integers, and is always a table at the top. A TOML parser
is also a much larger piece of work than a JSON one, because of the
table headers, dotted keys and four kinds of string.

#### What other languages do

| Language | TOML library | Its value type | Shared with JSON? |
|---|---|---|---|
| Python | `tomllib` (in the standard library since 3.11; it can only read) | Plain `dict`, `list`, `str`, `int`, `float`, `bool`, `datetime` | Yes, in effect: both give the language's own types. A separate module, and writing needs `tomli-w`. |
| Rust | The `toml` crate | `toml::Value`: `String`, `Integer(i64)`, `Float`, `Boolean`, `Datetime`, `Array`, `Table` | No: its own value type. Both crates share serde's derive, so the same struct reads from either format. |
| Go | `BurntSushi/toml`, `pelletier/go-toml` | `map[string]any`, or structs with tags | Separate packages, the same struct tags idea as `encoding/json` |
| Java | Jackson's `jackson-dataformat-toml`; `tomlj` | Jackson: the **same** `JsonNode` tree as JSON | Jackson: one tree for every format (JSON, YAML, TOML, CSV, XML), with one module per format |
| JavaScript | `smol-toml`, `@iarna/toml` | Plain objects, and `Date` | Separate packages, the language's own types |
| Haskell | `toml-parser`, `tomland` | Its own `Value` type | Separate |
| OCaml | `otoml`, `toml` | Its own types | Separate |
| Scala | `toml-scala` | Its own AST | Separate, with codecs like circe's |

Every language has TOML in a module or package of its own. They differ
in whether the parsed value has its own type (Rust, Haskell, OCaml) or
shares one with JSON (Jackson, and Python and JavaScript through their
built-in types).

#### The alternatives for Pyking

| | Layout | Pros | Cons |
|---|---|---|---|
| A | **Inside `json`**: `json.parse_toml(s) -> Json` | One module, one tree type, one set of accessors | Wrong name: TOML is not JSON. `Json` cannot hold dates and times. Its `JNull` can never come from TOML, but a program must still match it. A program that reads only TOML loads a JSON library. No language does this. |
| B | **A separate module `toml` with its own datatype** | The type matches the format exactly: no null, a `TDatetime` case, a table at the top. Each module stays small and is documented on its own. It is what Rust, Haskell and OCaml do. | A second set of accessors and path functions, written like `json`'s. Converting between the two needs a function. |
| C | **A separate module `toml` that answers the `Json` type** (Jackson's shared tree) | All of `json`'s accessors work on TOML data at once; converting to JSON is free | Dates and times have to become strings, and are lost as dates. Writing TOML back from a `Json` fails on `null` and on a top level that is not an object. `toml` depends on `json`. |
| D | **A shared data module**, such as `data.Value`, that `json`, `toml` and later `yaml` all parse into | One tree, one set of accessors, for every format | One type must cover the union of every format: null for JSON, dates for TOML, anchors and tags for YAML. Every program matches cases its format never produces. It is a large design for a gain that typed decoding (7.4 E) gives anyway. |

#### Recommendation: B, a separate module `toml` with its own type

```
datatype Toml:
    TString(value: String)
    TInt(value: Int)
    TFloat(value: Float)
    TBool(value: Bool)
    TDatetime(value: Datetime)
    TList(items: [Toml])
    TTable(fields: Map(String, Toml))

toml.parse(s: String, default: Map(String, Toml) = map()) -> Map(String, Toml)
toml.parse_result(s) -> Result(Map(String, Toml), TomlError)   # TomlError(line, column, message)
toml.read_file(path, default = map()) -> Map(String, Toml)
toml.write(t: Map(String, Toml)) -> String                  # a later step; see below

toml.get(t, key) -> Option(Toml), toml.find(t, "server.port") -> Option(Toml)
toml.string_at(t, "server.host", "localhost") -> String     # as json's (7.4 B)
toml.int_at(t, "server.port", 8080) -> Int

toml.to_json(t) -> Json                                     # dates become strings
toml.from_json(v) -> Result(Map(String, Toml), String)      # fails on null, or a top level that is not an object
```

The reasoning:

- **TOML's data is not JSON's.** It has dates and no null, and a TOML
  document is always a table. A type that says so is easier to use, and
  it can be matched completely.
- **The naming follows `json`** (7.2): a one-letter prefix, `T`, and
  the Pyking type each case holds. A document is a
  `Map(String, Toml)`, not a `Toml`, because the top level is always a
  table, and the type then says so.
- **The accessors follow `json`'s** (`get`, `find`, `string_at`,
  `int_at` and so on), so learning one teaches the other. Their code
  is small; it can share a private helper for paths.
- **`toml.to_json`** covers what C would have given: a program can
  hand TOML data to code written for `Json`.
- **Typed decoding** (7.4 E) is the real shared layer. When
  `json.decode` exists as a builtin, `toml.decode` can work the same
  way, so one struct reads from either format, as serde does for Rust.
  That is better sharing than D, without a union type.

**Details to settle when it is built:**

- **64-bit integers.** TOML promises 64-bit integers, and Pyking's
  `Int` promises 32 bits. Until `Int64` exists (W40), an integer
  outside the 32-bit range is a parse error that says so. `TInt`
  becomes an `Int64` later. The alternative, reading it as a `TFloat`,
  would silently lose digits.
- **Dates and times** need a type. A `struct Datetime(year, month, day,
  hour, minute, second, nanosecond, offset: Option(Int))` (the offset
  in minutes, with `None` for a local date-time) lives in `toml` at
  first. It moves to the extended `time` module (W30) when that exists,
  and `toml` then uses it from there.
- **Reading first, writing later.** Most programs only read TOML,
  which is why Python's standard library has only `tomllib.loads`.
  Writing is a separate step, since it must choose between `[table]`
  headers and inline tables and keep the output readable. Comments are
  not kept when a file is read and written back; that would need a
  different, format-preserving design (Rust's `toml_edit`), which is
  not proposed.
- **Pure Pyking**, like `json`. It is larger than `json` (perhaps two
  or three times the code), mostly in the parser, and it is tested
  against the official `toml-test` suite.

**YAML** is the same question again. It would also be a separate module
with its own type, if it ever comes. It is much larger than TOML
(anchors, tags, many syntaxes for the same value), so it stays low on
the list.

---

## Part 8: The `?` operator

### 8.1 What Rust does

In a function answering `Result<T, E>`, `expr?` means:

```
match expr {
    Ok(v) => v,
    Err(e) => return Err(From::from(e)),
}
```

and in a function answering `Option<T>`, `None` returns `None`. Its
qualities:

- **Postfix**, so it chains: `read(path)?.parse()?`.
- **Converts the error** with the `From` trait, so a function whose
  error type is `MyError` can use `?` on an `io::Error` when
  `From<io::Error> for MyError` exists.
- **Works on Option or Result, but not both in one function**: `?` on
  an Option inside a function answering Result is refused. Use
  `opt.ok_or(err)?`.
- In `main`, `?` works when `main` answers `Result`, and an `Err` ends
  the program, printing it.

### 8.2 What other languages do

| Language | Form | Notes |
|---|---|---|
| Rust | `x?` | As above |
| Swift | `try f()` for its thrown errors; `x?.y` (optional chaining); `x ?? d` | `try` is a prefix form |
| Zig | `try f()` = `f() catch \|e\| return e`; `x orelse d` | Prefix |
| Kotlin | `x?.y`, `x ?: d` (Elvis); `x!!` (unwrap) | For nullable types only |
| C# and TypeScript | `x?.y`, `x ?? d` | For null only |
| Haskell | `do` notation: `x <- e` in a Maybe or Either block | Works for any monad, but needs a block |
| Scala | `for { x <- e1; y <- e2 } yield ...` | The same idea as `do` |
| OCaml (4.08 and later) | `let* x = e in ...`, binding operators defined by a library | A library feature, not syntax |
| F# | Computation expressions: `result { let! x = e ... }` | |
| Gleam | `use x <- result.try(e)` | A general callback syntax |
| Go | `if err != nil { return err }` | Repeated by hand everywhere |

### 8.3 Options for Pyking

| | Syntax | Pros | Cons |
|---|---|---|---|
| A | Postfix `?`: `fs.read_text_result(p)?` | Shortest; chains; familiar from Rust; `?` is unused in Pyking's grammar, so there is no ambiguity | A small symbol that is easy to miss when reading. It is an early `return` hidden inside an expression. |
| B | Prefix `try`: `try fs.read_text_result(p)` | A visible word, as in Zig and Swift | Reads oddly with a function that can fail (`try fs.read_text_result`); does not chain without parentheses; Python programmers read `try` as the start of a `try:` block |
| C | A binding form: `let? x = e` / `x <- e` (OCaml's `let*`, Haskell's `<-`) | Explicit and statement-shaped, which fits Python-style code | Only at a binding, so `f(g(x)?)` needs two lines; new syntax that nothing else uses |
| D | A block: `do:` / `result:` with `<-` inside (Haskell, F#) | Very general | A lot of new syntax, and two styles of code |
| E | Nothing new: `result.and_then` and `match` | No language change | The nesting is what `?` exists to remove |

**Recommendation: A, the postfix `?`.** Pyking already takes its
Option and Result names from Rust (`unwrap_or`, `and_then`, `Error`),
and `?` completes that set. `return` already exists, so the meaning of
`?` is just a `match` and a `return`, which can be explained in one
sentence.

### 8.4 The rules, as proposed

1. **`e?` where `e : Result(T, E)`** is worth the `T` in `Ok`. On an
   `Error(err)`, the enclosing function returns `Error(err)`. The
   enclosing function must answer `Result(U, E)` with **the same
   `E`**; a different `E` is refused with a message naming
   `result.map_error(f, e)?`.
2. **`e?` where `e : Option(T)`**, in a function answering
   `Option(U)`, returns `None` on `None`.
3. **Option and Result are not mixed.** `?` on an Option in a function
   answering Result is refused, with `option.ok_or(o, err)?` named.
   Rust has the same rule.
4. **"The enclosing function"** is the innermost `def`. In a `loop` or
   `for` body a `?` returns from the function, not from the loop. As
   built (phase 1), `?` and `??` are **refused inside a lambda** -- a
   lambda's body is one expression, and the `match` they become needs a
   statement -- and inside a comprehension, a `while` condition, a
   `case` guard and a default, for the same reason. Rust's `?` inside a
   closure returns from the closure; lowering a lambda holding one to a
   local `def` would allow that later.
5. **At the top level of a program**, outside any `def` and any
   lambda, **`?` is refused**: there is no function for it to return
   from. The message names what to write instead:

   ```
   'prog.pyk' 3:23-3:24 Type error: '?' returns from the function
     around it, and this line is in none. At the top level, use the
     easy form (fs.read_text(path)), give a default with '??', or
     'match' the Result
   ```

   This keeps `?` meaning one thing everywhere: an early return. The
   alternatives were to stop the program at the top level (Rust's
   `main` returning `Result`), or to treat the top level as a function
   answering Result. Both make `?` mean two things. A script that wants
   the Rust style can put its body in a `def main() -> Result((), E)`
   and `match main():` at the end.
6. **Unannotated functions.** A function using `?` with no written
   result type has it inferred: `?` on a `Result(_, E)` makes the
   function's result `Result(U, E)`, where `U` comes from what it
   returns. When this does not decide, the message asks for an
   annotation.
7. **Converting errors** (Rust's `From`). Pyking has implicits, so a
   `?` that meets two different error types could look for an
   **implicit** `convert: (E1) -> E2` in scope:

   ```
   implicit def convert(e: fs.FsError) -> AppError: FileProblem(e)
   ```

   This is powerful and Pyking-shaped. But it is a second meaning for
   `?` that is invisible at the call. **Recommendation: not in the
   first version.** Use `result.map_error` explicitly, and add the
   implicit conversion only if programs keep writing the same
   `map_error`.

### 8.5 How it is implemented

**As built** (phase 1), in two halves. The checker types `e?` and
`a ?? b` itself (`check_try`, `check_coalesce` in typesystem.ml), which
is where every message above comes from, and records under each `?` the
function's result type (the resolution `Tried`). A pass of its own,
`src/lower_try.ml`, which `Elaborate.program` runs first, then writes
each as a value-form `match` -- `t = match e: case Ok(v): v; case
Error(x): return Error(x)` -- giving every node it builds its type from
what the checker recorded. That needed a branch of a value-form `match`
to be allowed to end in `return`, which is now part of the language. A
separate stage *before* the checker was the alternative: it cannot know
whether `e` is an Option or a Result, and would have dispatched through
overloaded helpers, with messages about generated code.

The plan as first written:

`?` cannot be a plain function, because it returns from its caller. It
is elaborated into a `match` plus `return`, but the `?` can be deep
inside an expression (`f(a, g(b)?, c)`), and Pyking evaluates left to
right ("Evaluation order"). So the elaboration:

- lifts the expression holding `?` into a sequence of `let` bindings
  in evaluation order (A-normal form): `t1 = a; t2 = g(b); match t2:
  case Error(e): return Error(e); case Ok(v): f(t1, v, c)`. Everything
  to the left of the `?` is evaluated first, as the order requires.
- does not lift a `?` out of a branch that might not run: the right
  operand of `and`/`or`, an arm of `if ... then ... else`, a `match`
  case, a lambda's body. There the lifting happens inside that branch.
- is done once in the front end, so that every backend, the
  interpreter and the debugger see ordinary `match` and `return`. The
  debugger's stepping should show the `?` line, not the generated
  `match`.

The checker needs the enclosing function's result type at each `?`.
It has this for annotated functions, and it can unify for
unannotated ones (rule 6).

**Errors to write and test (`fail_*` cases):** `?` on something that
is neither Option nor Result; `?` on a Result where the function
answers Option, and the other way round; error types that differ; `?`
in a function answering neither; a `?` that the inferred return type
cannot settle.

### 8.6 `??` as well

`o ?? default` is `option.unwrap_or(o, default)`, and the same for
Result. It is found in Swift, C#, TypeScript and JavaScript, and is
Kotlin's `?:`. It covers the other half of what scripts do with Options:

```
port = json.int_at(config, "port") ?? 8080
```

**Recommendation: add it with `?`**. It is cheap: a binary operator
that lazily evaluates its right side. As built, it has Swift's
precedence -- tighter than a comparison, looser than arithmetic, and
right-associative -- so `n ?? 0 > 5` compares the value.
Without it, `?` makes the early-exit case short and leaves the default
case long.

**Optional chaining `x?.y`** (Swift, Kotlin, TypeScript) does not fit
Pyking. There are no methods on datatypes, and a struct field read
through an Option is rare enough for `fmap`.

---

## Part 9: Base64, and where it belongs

### 9.1 What other languages call it, and where they put it

| Language | Encode | Decode | Where it lives | URL-safe form |
|---|---|---|---|---|
| Python | `base64.b64encode(b) -> bytes` | `base64.b64decode(s)` | Its own module `base64`, which also holds Base32 and Base16 | `urlsafe_b64encode` |
| Go | `base64.StdEncoding.EncodeToString(b)` | `DecodeString(s)` | `encoding/base64`, beside `encoding/hex`, `encoding/json`, `encoding/csv` | `base64.URLEncoding`, `RawURLEncoding` (no padding) |
| Java | `Base64.getEncoder().encodeToString(b)` | `Base64.getDecoder().decode(s)` | `java.util.Base64` | `getUrlEncoder()`, and `getMimeEncoder()` for 76-character lines |
| JavaScript (browsers) | `btoa(s)` | `atob(s)` | Global functions, on Latin-1 Strings only, a known trap for UTF-8 | |
| JavaScript (2025 and later) | `bytes.toBase64()` | `Uint8Array.fromBase64(s)` | On the byte type itself, with `toHex` and `fromHex` | `{alphabet: "base64url"}` |
| Node | `Buffer.from(b).toString("base64")` | `Buffer.from(s, "base64")` | On the byte type, `Buffer` | `"base64url"` |
| Rust | `STANDARD.encode(b)` | `STANDARD.decode(s)` | The `base64` crate (not in `std`), with its "engines" | `URL_SAFE`, `URL_SAFE_NO_PAD` |
| C# | `Convert.ToBase64String(b)` | `Convert.FromBase64String(s)` | `System.Convert`, beside the number conversions; `Convert.ToHexString` too | (by hand, or `Base64Url` in .NET 9) |
| Swift | `data.base64EncodedString()` | `Data(base64Encoded: s)` | On the byte type, `Data` | (by hand) |
| Kotlin | `Base64.encode(b)` | `Base64.decode(s)` | `kotlin.io.encoding.Base64` | `Base64.UrlSafe` |
| Ruby | `Base64.strict_encode64(s)` | `Base64.strict_decode64(s)` | Module `Base64` (`encode64` adds line breaks) | `urlsafe_encode64` |
| Elixir | `Base.encode64(b)` | `Base.decode64(s)` | Module `Base`, with `encode16` (hex) and `encode32` | `Base.url_encode64` |
| Dart | `base64Encode(b)` | `base64Decode(s)` | `dart:convert`, beside `utf8`, `json`, `latin1` | `base64Url` |
| Haskell | `Data.ByteString.Base64.encode` | `decode` | The `base64-bytestring` package, on `ByteString` | `Data.ByteString.Base64.URL` |
| OCaml | `Base64.encode_string s` | `Base64.decode s` | The `base64` package (opam) | `Base64.uri_safe_alphabet` |
| PHP | `base64_encode($s)` | `base64_decode($s)` | Global functions | (by hand) |

So there are five places a library can put it:

1. a module of its own (Python, Ruby, Kotlin, Rust's crate);
2. a module of encodings (Go's `encoding/`, Elixir's `Base`, Dart's
   `convert`);
3. functions on the byte type (Swift's `Data`, Node's `Buffer`,
   JavaScript's new `Uint8Array` methods);
4. a general conversion class (C#'s `Convert`);
5. global functions (JavaScript's `btoa`, PHP).

### 9.2 The alternatives for Pyking

| | Place | Calls | Pros | Cons |
|---|---|---|---|---|
| A | `text` | `text.base64_encode(b)` | No new module | Base64 encodes **bytes**, not text. Putting it in `text` blurs that, and invites encoding a String directly, which hides the choice of UTF-8. No major language does it. |
| B | A module `base64` | `base64.encode(b)`, `base64.decode(s)` | Easy to find; Python's and Ruby's choice | A module for a few functions; hex then needs a module of its own too |
| C | A module of encodings, `encoding`, with submodules | `import encoding.base64 as base64`, `base64.encode(b)`; `encoding.hex.encode(b)` | One home for every "bytes as text" scheme, as Go and Elixir have | One more name to learn; two-level names |
| D | **The `bytes` module, next to the `Bytes` type** (0.3) | `bytes.to_base64(b)`, `bytes.from_base64(s)`, `bytes.to_hex(b)`, `bytes.from_hex(s)` | Found where the data already is: a program holding `Bytes` looks in `bytes`. It is Swift's, Node's and now JavaScript's choice, and Python's `bytes.hex()` and `bytes.fromhex()`. The `to_`/`from_` names match `text.to_utf8`. No new module. | Percent-encoding, which acts on Strings, does not fit there |
| E | Under `encoding` *and* on `bytes` | Both | Every reader finds it | Two names for one thing |

**Recommendation: D.** With `Bytes` part of the proposal, the byte
type's own module is the natural home, as Swift, Node and JavaScript
have concluded. URL percent-encoding (`"a b"` → `"a%20b"`) acts on text
and belongs with URLs, in a later `url` module (Part 10.1), as
`url.encode` and `url.decode`. If more byte-to-text encodings arrive
(Base32, Ascii85, quoted-printable), C becomes attractive, and D's
functions can stay as the short way to the common two.

### 9.3 The functions

```
bytes.to_base64(b: Bytes) -> String                  # the standard alphabet, padded
bytes.from_base64(s: String, default = bytes()) -> Bytes
bytes.from_base64_result(s) -> Result(Bytes, String)    # the message names the bad character's position
bytes.to_base64_url(b) -> String                     # the URL-safe alphabet, no padding (RFC 4648 §5)
bytes.from_base64_url(s, default = bytes()) -> Bytes, and its _result twin
bytes.to_hex(b) -> String                            # "89504e47"
bytes.from_hex(s, default = bytes()) -> Bytes, and its _result twin

# Text, which is the common case, is one call more:
bytes.to_base64(text.to_utf8("hello"))               # "aGVsbG8="
text.from_utf8(bytes.from_base64("aGVsbG8="))        # "hello"
```

A shortcut for text (`bytes.text_to_base64(s)`) is tempting but hides
the UTF-8 step. The two-call form says what happens, and it is still
one line.

**Strictness of decoding.** Should whitespace and missing padding be
accepted? Python's `b64decode` throws away characters outside the
alphabet by default, while Rust's `base64` and Ruby's `strict_decode64`
refuse them. **Recommendation: skip whitespace and line breaks (MIME
wraps lines at 76 characters), accept missing padding, and treat any
other character as a failure.** The easy form then answers its default
(an empty `Bytes`), and the `_result` twin answers the position. The
`base64.pyk` example in this repository skips everything outside the
alphabet, which is fine for an example but too lenient for a library.

All of it is pure Pyking. The integer types make it natural: `(a >> 2)
& 0x3F` on a `Byte` replaces the divisions the example uses.

---

## Part 10: Other libraries, and gaps in the current ones

### 10.1 Libraries a standard library usually has

Ordered by how much they would be used, with a recommendation each.

| Library | What it would hold | Seen in | Recommendation |
|---|---|---|---|
| **`set`, and `Set(T)`** | An immutable set with insertion order, like `Map`: `union`, `intersection`, `difference`, `contains`, `insert`, `remove`; and a `MutSet` under `use mutation` | Python's `set`, Rust's `HashSet`/`BTreeSet`, Haskell's `Data.Set` | **Yes, early.** Its absence shows: programs use `Map(T, ())` or lists with `contains_by`. It should be a builtin collection, as `Map` is, so that `len`, `for`, comprehensions and printing work. |
| **`time`, extended** | Durations, date arithmetic (`add_days`), weekdays, parsing ISO 8601, a monotonic clock in milliseconds (`time.ticks()`) for measuring, `time.sleep(seconds)` | Python's `datetime` and `time`, Rust's `std::time` and `chrono` | **Yes.** No program can time itself today, and there is no `sleep`. |
| **`hash`** | `crc32`, `fnv1a`, `sha256`, `sha1`, `md5` over `Bytes`; `hash(x)` for any value | Python's `hashlib`, Go's `hash/*`, Rust's crates | **Yes, after the integer types**, which it needs (`UInt32` arithmetic). Pure Pyking. |
| **`csv`** | `parse(s) -> [[String]]`, `parse_records(s) -> [Map(String, String)]` (a header row), `write(rows)`; RFC 4180 quoting | Python's `csv`, Go's `encoding/csv` | **Yes**: very common in teaching and scripting; small and pure Pyking |
| **`args`** (command-line parsing) | Declare flags and options; get `--help` and errors for free | Python's `argparse`, Rust's `clap`, Go's `flag` | **Yes**: every useful command-line program needs it. Pure Pyking over `sys.args()`. |
| **`test`** | `test.equal(a, b)`, `test.that(cond, message)`, and a `pyk test` command that finds `test_*` functions | Python's `unittest` and `pytest`, Rust's `#[test]`, Go's `testing` | **Yes.** Also an `assert` builtin (refused today, as a Python feature that is missing), which `debug` already shows how to remove in release mode. |
| **`queue` and `heap`** | A double-ended queue (immutable and mutable); a priority queue | Python's `collections.deque` and `heapq`, Rust's `VecDeque` and `BinaryHeap` | **Yes**: needed for breadth-first search and Dijkstra, which are classic teaching examples. Pure Pyking. |
| **`url` and `http`** | Parsing URLs, percent-encoding (`url.encode`, `url.decode`) and query strings; an HTTP client (`http.get(url) -> Result(Response, HttpError)`); later a small server | Python's `urllib` and `http`, Go's `net/http`, JavaScript's `fetch` | **`url` soon** (pure Pyking, small). **`http` later.** The client is host-only (no Pyking-level sockets), different on every target, and asynchronous in the browser. The server could reuse `pyk serve`'s code in the interpreter only. |
| **`log`** | Levels, timestamps, to standard error | Python's `logging`, Rust's `log` | Small. Maybe just `eprint` plus a level. Low priority. |
| **`terminal`** | Colours (ANSI), clearing, cursor position, the terminal's size, reading a key | Python's `curses` and `colorama`, Rust's `crossterm` | Useful for teaching games in the terminal. Medium priority. |
| **`uuid`** | `uuid4()` | Python's `uuid` | With `random`, trivial. Low. |
| **`bigint` and `decimal`** | Integers of any size; exact decimal fractions | Python's `int` and `decimal`, Java's `BigInteger`, Haskell's `Integer` | **Medium.** Pyking's `Int` stops at 32 guaranteed bits, which is limiting in a teaching language (factorials and Fibonacci overflow). A pure-Pyking `BigInt` over lists of `Int` digits works everywhere. |
| **`stats`** | `mean`, `median`, `stdev`, `variance` | Python's `statistics` | Small, pure Pyking. Medium. |
| **`unicode`** | Full case mapping, categories, normalisation (NFC) | Python's `unicodedata`, ICU | Low: large tables. Only if ASCII-only `text` turns out limiting. |
| **`compress`** | `deflate`, `gzip`, `zip` | Python's `zlib` and `zipfile` | Low. Writing DEFLATE in Pyking is a few thousand lines. |
| **Concurrency** | Threads, channels, async | Go, Rust, Python's `asyncio` | **A language design question, not a library.** The targets are too different (JavaScript is single-threaded and asynchronous; C needs pthreads; OCaml 5 has domains). It needs its own design document. |
| **`toml` and `yaml`** | Configuration formats | Python's `tomllib`, Rust's `toml` crate | **`toml`: medium**, as a module of its own with its own type, after `json` (7.6). `yaml`: low. |

### 10.2 Gaps in the language and libraries as they are

| Gap | Where | Proposal |
|---|---|---|
| `fs` errors are undefined | `fs` | Part 3: defaults in the easy forms, and `_result` twins |
| Conversions answer 0 or NaN with no way to tell | `int("x")` | `int_option` and the other conversions answering an Option. PYKING.md's "Conversions" promised this once Option existed, and it now does. |
| `sys.exit` answers `()` | `sys` | It should answer any type, as `panic` does (Part 4) |
| No sets | the collections | `Set(T)` (10.1) |
| `<` on Strings is refused, with nothing to use instead but `list.sort` | `text` | `text.compare` and `text.less` (Part 5) |
| No sub-second clock and no sleep | `time` | 10.1 |
| No `assert` | the builtins | An `assert(cond, message)` builtin, removed in release mode as `debug` is |
| Generic numeric code needs one overload per type | the language | Libraries write `int::`, `float::`, `string::`, `char::` and `bool::` versions of each function by hand (`list.sort`, `math.max`). Six new integer types make that worse. **Options:** (a) generate the overloads with a script (recommended now, 1.8); (b) type classes or constrained generics (`def sum(xs: [a]) -> a where a: Num`), which is a big language change worth its own design document; (c) implicit dictionaries, which Pyking can already express (`implicit add: (a, a) -> a`) but which are verbose to call. |
| No 64-bit integers | the types | `Int64` and `UInt64` (1.2): file sizes, milliseconds, 64-bit hashes. Hard on JavaScript (BigInt) and the playground's interpreter. **Recommendation: a design of its own after the six types are done.** |
| No type aliases | the language | `type Name = T` (1.2). It helps `Byte`, and every program that writes `Map(String, [Int])` twice. Small. |
| No user-defined indexing (`v["key"]`) | the language | It would help `json` (7.4 C), `Bytes` and any container a library defines. It needs an interface-like mechanism; it can come with (b) above. |
| Resources are never closed automatically | the language | Files and processes held open (3.4, 4.4). Use callback-style functions now (`fs.with_writer`), and consider a `with` statement later. |
| Strings indexed by position are slow on C and OCaml | the runtime | Every new library must walk Strings once (`chars`, UTF-8 bytes). A host function `text.to_array(s) -> Array(Char)` would also help programs that do. |
| No standard input as bytes, and no binary output | `io` | `io.read_bytes() -> Bytes`, `io.write_bytes(b)`, needed for programs like `base64` that act as filters |
| No `\u` escape in String and Char literals | the lexer | `'\u{FFFD}'`, `"\u{1F451}"`, as Rust, JavaScript and Swift write them (2.2) |
| `Int` division by zero is undefined | the language | A runtime error everywhere, as proposed for the new types (1.9) |
| Only one global random generator | `random` | A generator value (`random.Generator`, seeded) for reproducible simulations next to the global one. Low. |

---

## Decisions taken

| Question | Decision | Where |
|---|---|---|
| Does `text` have a plain `parse_int(s, default)` beside `int(s, default)`? | No: it would only call the builtin. The builtin conversion with a default is the easy form, and `int_option` its twin. | 0.1, Part 5 |
| `uint16(c)` for a Char | Its UTF-16 code unit; 0 when the character needs two. `Int8`, `UInt8` and `Int16` stay ASCII. | 1.5 |
| The name of the safe form | The suffixes `_option` (an Option) and `_result` (a Result), spelled as the types are (`_opt` was chosen briefly, then lengthened for symmetry); `try_` was built first and renamed before a release | 0.2 |
| Which functions get the suffix | Only a twin of a plain function; a function with no plain form keeps its plain name (`list.first`) | 0.2 |
| `int_option` and the rest: builtins or `text` functions? | Builtins, beside the conversions they are twins of; `text.try_parse_*` removed | 0.2, Part 5 |
| What the easy form does on failure | Answers a default, given as the last parameter `default`; actions answer a `Bool` | 0.1 |
| `?` at the top level | Refused | 8.4, rule 5 |
| Division by zero | Discussed in a section of its own; recommended: a runtime error for the new types, `MIN / -1` wraps | 1.9 |
| JSON constructor names | Compared with other languages; recommended: `JNull`, `JBool`, `JInt`, `JFloat`, `JString`, `JList`, `JObject` | 7.2 |
| Where Base64 lives | Compared with other languages; recommended: the `bytes` module | Part 9 |
| `[Byte]` or `Bytes` | Both, with conversions | 0.3 |
| When files come | High priority: right after phase 1, as phase 1b, before the integer types; only the binary functions (W16f) wait for `Bytes`, in phase 2 | 3.9 |

## Questions still open

1. **Division by zero** on the new types: a runtime error (recommended
   in 1.9), or answering 0, as Gleam and Pony do, which would match
   Pyking's default-value convention?
2. **JSON names**: the `J` prefix (recommended), or whole words
   (`Null`, `Boolean`, `Integer`, `Number`, `Text`, `List`, `Object`)?
3. **Base64**: in `bytes` (recommended), or a module of encodings
   (`encoding.base64`, as Go has)?
4. **Easy actions answering `Bool`** (0.1): built so in phase 1
   (`fs.write_text`). The alternative, answering `()` and ignoring the
   failure, is still open to choose instead.
5. **The builtin conversions with a default argument** (`int(s, -1)`,
   0.1): built in phase 1. Leaving the builtins alone and putting
   defaults in the library only is still open to choose instead.
6. **Library functions take `Bytes` only**, with `bytes(xs)` to convert
   (0.3), or overloads for `[Byte]` everywhere?
7. **Reading a piece at a time** (3.4): functions handed a reader or a
   writer, which close it when they return (recommended), or free
   handles with `open` and `close` now, before the language has a way
   to close resources (W43)?
8. **`fs.path` as a submodule of `fs`** (recommended in 3.7), or a
   module `path` of its own?
