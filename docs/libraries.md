# The standard library

What is under `lib/`, how `pyk` finds it, and why each library reaches
the targets it does. For the module system itself see
[modules.md](modules.md); for what may cross an external boundary see
that page's "What may cross the boundary".

## One folder per library

A library is a folder under `lib/` named after the module a program
imports. A module is up to two files and a library shows both shapes:

```
lib/fs/     fs.pyk  fs_external.pyk     fs_external.{py,c,ml}  FsExternal.java
lib/io/     io.pyk  io_external.pyk     io_external.{py,c,ml}  IoExternal.java
lib/math/   math.pyk  math_external.pyk  math_external.{py,c,ml}  MathExternal.java
lib/sys/    sys.pyk  sys_external.pyk   sys_external.{py,c,ml} SysExternal.java
lib/text/   text.pyk  text_external.pyk  text_external.{py,c,ml}  TextExternal.java
lib/time/   time.pyk  time_external.pyk  time_external.{py,ml}
lib/tinyweb/ tinyweb.pyk  tinyweb_external.pyk  tinyweb_external.{py,c,ml}  TinywebExternal.java
```

`array`, `random` and `dynarray` are one file each, `<name>.pyk`, written in
Pyking alone.

and every one of them `<name>_external_node.js` and
`<name>_external_browser.js`, the two JavaScript environments (see
"In the browser" below). tinyweb has more: its page
(`tinyweb_page.js` and `tinyweb_page.html`), its samples
(`tinyweb_assets/`), the implementation the interpreter uses in a
browser (`tinyweb_external_interpreter.js`) and the file joining its
OCaml implementation to the interpreter (`tinyweb_external_plugin.ml`).

`fs`, `io`, `math`, `sys`, `text` and `time` have both halves -- what the
host provides, and what is written in Pyking against it -- and a
program importing one says `import sys` and reaches everything under
that one name. `fs`'s Pyking half is its `FsError`, the two forms of
each function (see "Failure, where the language has none" below), every
check that makes the targets fail alike, sorting, walking and copying
trees, `glob`, and the whole submodule `fs.path`, which never touches
the disk; the host reads, writes, lists one entry at a time, keeps a
table of open files by number, and says what went wrong. `fs` imports
`list`, `text` and `sys`. See [modules.md](modules.md), "A module in two
halves".

## What goes in which half

The rule is what the host has to answer and nothing more. A declaration
is a call into the target's own source, so it belongs there when only
the host can know the answer: the arguments the process was given, the
contents of a file, what the clock says. Everything a *reader* sees is
written in Pyking, so that every target agrees about it.

`time` is the clearest case. `now` is declared, because only the host
has a clock and a calendar; `format` is written in Pyking, so a date
prints the same characters whichever target compiled it. And the six
decomposers behind `of_instant` are declared **private** -- they are how
`of_instant` is written, not something a program should call:

```pyking
# time_external.pyk
public def now() -> (Int, Int, Int, Int, Int, Int)

def year_of(seconds: Int) -> Int
```

```pyking
# time.pyk -- `year_of` is in scope here and nowhere else
public def of_instant(t:Int) -> (Int, Int, Int, Int, Int, Int):
    return (year_of(t), month_of(t), day_of(t), hour_of(t), minute_of(t), second_of(t))
```

`sys` is the same shape the other way up: `args`, `env`, `prog_name`,
`prog_path` and `exit` are the host's and are declared directly, at the
types a caller wants -- a `[String]`, a `[(String, String)]`. `env_get`
and `env_has` are written in Pyking over `env()`, so every host answers
them the same way rather than each reimplementing the same scan.
`exit(code)` ends the program at once with that status, after writing
out what was printed; a program that ends without it ends with 0.

`io` is standard input and standard output. `write`, `write_line`,
`read` and `is_eof` are declared; `read_line(prompt = "")` is written in
Pyking over the private `prompt_line`, because a declaration cannot carry
a default. A line is read without its line ending, and at the end of the
input every read is `""` -- which an empty line also is, so `is_eof` is
what tells the two apart. Every read writes out what has been written so
far first, so a prompt is on screen before the program waits. `print`
writes to the same standard output, so the two interleave in the order
they ran.

`math` is numbers. Its declaration half is the host's floating-point
functions, all private and all in radians (`host_sin`, `host_floor`,
...); everything a program calls is written in `math.pyk` over them, so
every host answers alike:

- **Angles are in radians**, as the host's own functions take them;
  `to_radians` and `to_degrees` convert.
- **`floor`, `ceil`, `trunc` and `round` answer an Int**, 0 where `int`
  would; `round` takes a tie away from zero, which no host's own
  rounding agrees on.
- **`abs`, `min`, `max`, `clamp`, `sign` and `mod` are overloaded** over
  Int and Float (`int::abs`, `float::abs`; [overloading.md](overloading.md)),
  which a declaration half cannot hold. `mod` is floored: its answer has
  the divisor's sign, and Pyking has no `%`.
- `cbrt` is exact for a perfect cube, which glibc's is not.

The rest is the host's own answer, which may differ between hosts in the
last bit; the tests print those to six decimals
(`tests/lib_math_approx.pyk`).

`text` is what is inside a String. A position or a length counts
**code points** on every host: OCaml and C walk the UTF-8 bytes, and
JavaScript and Java, whose strings are UTF-16, count a surrogate pair as
one -- as the builtins `len` and `s[i]` do. Its declaration half is
seven private primitives (`host_length`, `host_slice`, `host_find`,
`host_code`, `host_replace`, `host_upper`, `host_lower`), each called
only with positions inside the string, so no host has to agree with the
others about one outside it:

- **Positions are clamped in `text.pyk`**: `slice` holds both ends to
  the string, and `char_at` answers `'\0'` outside it.
- **A character is a `Char`**, so `char_at`, `code`, `from_code`,
  `chars` and `from_chars` are written in Pyking over `s[i]`, `int(c)`,
  `char(n)` and `for c in s`, and need no primitive: `from_code`
  answers `'\0'` for what is no character (a negative number, a
  surrogate, past U+10FFFF), as `char` does.
- **`upper`, `lower`, `trim` and `words` know ASCII only**, since the
  hosts' own case tables differ.
- **`split`, `words`, `join`, `lines`, `chars` and `from_chars` take
  or answer a list**, so
  they are written in Pyking over the primitives and do not reach C;
  everything else does. `words` and `lines` replace the line endings
  first and then `split`, so a string is walked with `host_find` rather
  than one code point at a time, which costs a walk from the start on
  OCaml and C. `repeat` doubles, and `join` joins in chunks, so neither
  copies the whole string once per piece.
- There is no `to_int` or `to_float`: the builtins `int` and `float`
  read a String.

`now` is one call, which is what makes a reading atomic: six separate
clock calls could straddle a second and report a date that never
happened.

Decomposition is **UTC** on every host. A local one would depend on the
host's own zone database, which the targets disagree about, and a
library that formatted differently per target would be no use. The one
exception is `local_now`, which asks for the zone on purpose: a clock
on a page shows the time where the reader is (graphics5's), and a
program that wants that has no other way to it.

A declared type has to be one the target can carry. A list is refused
on C, which does not compile lists yet ([modules.md](modules.md),
"What may cross the boundary"), which is why most of `sys` does not
reach it -- the shape a caller wants is worth more than one target that
could not carry it. C and Java compile only what a program uses of a library
([modules.md](modules.md), "What a program uses"), so `sys.exit` reaches
them while `sys.args` does not.

## Failure, where the language has none

Pyking has no exceptions. Where the caller broke its promise --
`result.unwrap` of an `Error`, `list.chunks` of a size of 0 -- a library
calls `panic`, which stops the program with a runtime error on every
target. Where a failure is part of the answer -- a file that is not
there, text that is no number -- a function comes **twice**, a plain
one and a twin whose suffix says what it answers instead:

- **The plain name answers a default.** `fs.read_text(path)` is `""`
  where the file cannot be read. The default is the function's last
  parameter, named `default`, so a call can choose its own:
  `fs.read_text(path, "(none)")`. It is the empty value of the answer's
  type -- `""`, 0, `false`, `[]` -- or what the builtin conversion of
  the same kind answers. An action, which has no value to answer,
  answers a `Bool` instead: `fs.write_text` is `true` where it wrote. A
  program may leave it unused.
- **The `..._result` twin answers why.** `fs.read_text_result(path)` is
  a `Result` whose `Error` says what went wrong (`fs.FsError`).
- **The `..._option` twin answers an Option**, where the only failure is
  "there is none": `text.find_option(s, part)` beside `text.find`, which
  answers -1. The builtin conversions are the same pair for reading a
  number: `int(s)` is 0 where `s` is no number, `int(s, -1)` is -1, and
  `int_option(s)` is `None` (PYKING.md, "Conversions"). So `text` has no
  `parse_int` of its own.

The twin is the real implementation, and the plain one is written over
it with a `match`. The plain form keeps a script short, and is how a
program says that the failure does not matter to it; the twin is for a
program that must know, and pairs with `?` (PYKING.md, "The `?` and
`??` operators"). The suffixes are OCaml's `_opt` and Haskell's
`readMaybe`/`readEither`, spelled as the types are; the comparison with other languages'
conventions is design/ints_and_libraries.md, 0.2.

**The suffix marks a twin, and nothing else.** A function whose failure
is its whole answer, with no plain form, answers an `Option`
(`list.first`, `map.lookup`) or a `Result` under its plain name. Decide
the pair when a function is first written: giving a Result-only
function a plain twin later means renaming it, which breaks its
callers. Give both where a default makes sense -- reading a file,
parsing text -- and the Option or Result alone where none does.

A host whose library cannot do something at all -- a browser has no
filesystem -- fails the same way: `fs.read_text_result` there is
`Error(Unsupported("read_text"))`, and `fs.read_text` its default.

`fs.exists(name)` and `sys.env_has(name)` still let a program ask before
it acts.

`sys.env_get` answers `""` for a variable that is not set, which is why
`env_has` is separate: it is the only way to tell an empty variable from
a missing one.

## The search path

A module name is looked for in four places, in this order, and the first
level that has it wins:

1. the importing file's own directory, flat — `<dir>/<name>_external.pyk`
   then `<dir>/<name>.pyk`
2. each `-L` / `--lib-path`, in the order written, as
   `<entry>/<name>/<name>_external.pyk` then `<entry>/<name>/<name>.pyk`
3. each entry of `PYKING_LIB_PATH`, same shape — separated by `:` on
   Linux and macOS and `;` on Windows, the platform's own
4. `lib/` beside the `pyk` executable

`-L` takes both shapes people type it in: `-Lpath`, `-L path`,
`--lib-path path` and `--lib-path=path`. It is repeated rather than
given a separated list, since the separator is the thing that differs
between platforms; the environment variable has no such choice and
takes the platform's.

Level 4 is what makes the standard library work with no flag set and no
variable exported, and being last means anything a caller says overrides
it. Level 1 is what makes a library's own internal imports work, and
what lets a program shadow a library with a file of its own.

A level holding *both* a `.pyk` and a `_external.pyk` for one name holds
one module in two halves, and both come from that level: a library
cannot be half shadowed. A name ending in `_external` cannot be imported
at all -- `io_external.pyk` is the external half of `io`, imported as
`io`.

A name no level has names every path it looked in, in order, with where
each came from — a search path that will not say where it looked is the
hardest kind to fix:

```
Module error: cannot read module 'mylib': looked for
  '/here/mylib_external.pyk' (local), '/here/mylib.pyk' (local),
  '/libs/mylib/mylib_external.pyk' (-L), '/libs/mylib/mylib.pyk' (-L),
  '/opt/pyk/lib/mylib/mylib_external.pyk' (built-in), … A module is
  beside the file that imports it, or in a library folder on the search
  path (-L, PYKING_LIB_PATH)
```

Reading `PYKING_LIB_PATH`, and asking where the executable is, are both
done in `src/pyk.ml`: `src/module.ml` is compiled into the browser build
too and may do neither, so the assembled list is handed to
`Module.load` as a parameter. See [build.md](build.md).

## Running one with the interpreter

An external module has no Pyking body, so the interpreter reaches it the
way the `ocaml` target does: through its OCaml implementation,
`<name>_external.ml`. `pyk` loads it as a **plugin**, a `.cmxs` compiled
from that file with Dynlink, so every library -- and a program's own
external module -- runs under `pyk prog.pyk`, `pyk repl` and every
library test's `interpret` without `pyk` being rebuilt.

### How the interpreter reaches an OCaml implementation

A plugin is two files compiled together: the implementation, and a
registration file `src/plugin_host.ml` generates from the module's
declarations, which records each declared name in `Pyk_plugin` (the one
module of `pyk` a plugin names, `src/plugin/`) when Dynlink loads it. A
value crosses by its declared type, since nothing else says whether an
immediate OCaml value is an Int, a Bool or unit.

A plugin is found in one of two places, and is used only when it was
built from what it would be built from now -- the implementation, the
registration file, the OCaml and pyk versions and `pyk_plugin.cmi`,
recorded as one digest in `<name>_external.digest` beside it:

1. **Beside the implementation**, as `<name>_external.cmxs`. `make libs`
   (which plain `make` runs) writes the standard library's there with
   `pyk plugins lib`, and every package ships them, so the standard
   library needs no OCaml installed.
2. **In the cache**, `$XDG_CACHE_HOME/pyking/plugins/<digest>.cmxs`
   (`~/.cache/pyking/plugins/` by default), compiled on demand with
   `$OCAMLOPT` or `ocamlopt`. That compiler must be the version `pyk` was
   built by -- a plugin loads only into an executable its own compiler
   built -- and `pyk` refuses with the version it needs otherwise.

A plugin may use `Stdlib` and `unix`, since `pyk` links both whole
(`-linkall`); a library outside those is not there to be linked against.

An implementation refuses a call by raising `Failure`: under the
interpreter that is a Pyking runtime error, reported at the call with
the implementation's own words, so the REPL's session goes on. A
compiled program has no such error to raise, so the implementation
decides how to stop there -- tinyweb's says why and exits with status 1.

**One more file, for the interpreter alone.** A library may put
`<name>_external_plugin.ml` beside its implementation. It is compiled
into the plugin after the implementation and may name `Pyk_plugin`,
which a compiled program does not have; the `ocaml` target never
copies it. It is where the implementation is joined to the interpreter:

- `Pyk_plugin.after_program f` runs `f` once the top level has ended,
  where a runtime error in a callback is reported like any other;
- `Pyk_plugin.on_idle descriptors handle` hands the plugin the REPL's
  idle time: while the prompt waits for a key it also waits on the
  descriptors, and calls `handle` when one is ready;
- `Pyk_plugin.directory name` is the directory the module's
  implementation was found in, which is how a library finds files
  beside itself.

`tinyweb_external_plugin.ml` is the one there is. tinyweb's
implementation is otherwise one file for both: a compiled OCaml program
runs the same `after_program` from `at_exit`.

`pyk` sets `Sys.argv` to the program's file and its own arguments before
it runs, so `sys_external.ml` reads the arguments where a compiled
program has them.

The REPL loads plugins the same way when an entry imports a module. Its
standard input is the session's own, so a program reading it at a piped
prompt reads the next entries' lines.

`plugin_host.ml` lives in the executable, not the library, because it
starts a process and loads code, and nothing in the library half may.

## In the browser

JavaScript runs in two environments, so every library has two
implementations: `<name>_external_node.js` for `node` and
`<name>_external_browser.js` for `web` and `iweb`. A library may
have a third, `<name>_external_interpreter.js`, for wherever the
interpreter runs the program in a browser -- `iweb`, the playground
and the notebook -- which then take it in place of the browser one;
tinyweb is the library that does. A browser has a
console and nothing else, so each browser implementation writes standard
output to `console.log` a line at a time, and every function a page
cannot provide -- reading standard input, the filesystem, the arguments,
the environment -- says on the console that it is not supported and
answers as the empty or missing thing would. `sys.exit` stops the
program, and the page reports a status other than 0.

`print` writes through `io`'s browser implementation on both browser
targets, so the page ships `io_external.js` whether or not the program
imports `io` ([target_js.md](target_js.md), "Standard output in a
browser").

The playground and the notebook run programs with the interpreter in a
worker, and supply `io` and `sys` themselves: standard output is the
output pane, standard input and the arguments are what the page asked
for before the run -- only when the program reads them -- and
`sys.exit` ends the run. Every other library is its browser
implementation, fetched from `lib/` with the library's Pyking sources.
See tools/webrun/README.md.

## tinyweb

`lib/tinyweb` is graphics, widgets and sound on a web page, kept in time
by one clock. Its two halves are `tinyweb_external.pyk`, which declares
what the host does, and `tinyweb.pyk`, which wraps the declarations that
need a default argument. A program builds a page by calling it: a
canvas, button, label or slider goes below the ones before it, and every
one is named by the `String` its function answers. A sample is a
`String` as well, from `load_sample`. The name is the element's own text
-- a button's title, a label's first text, a sample's file name -- or
`"canvas"` or `"slider"`, with the first number from 1 added where
something on the page has that name already: `"canvas"`, `"canvas1"`,
`"Play kick1"`. It is the same in the commands, on the page
(`data-tinyweb-id`) and in the log, which is what makes a log readable.

**Commands and events.** Every function but `web_init` sends the page
one *command*, a plain object such as `{op: "label", id, text}`, and
the page answers with *events*, such as `{ev: "click", id}`, which call
the functions the program handed over. A program that
handed over a function keeps running after its top level ends, as long
as the page does. Each event carries the page's clock (`t`) and whether
audio has started, which is what `time()` answers from between events.

**Drawing (step 1 of design/plan-tinyweb.md).** Every shape is one
command, `{op: "shape", c, kind, numbers, color, outline, width,
alpha}`: `kind` is rect, circle, ellipse, arc, line, lines, curve,
bezier, polygon, path, erase or circles, and `numbers` its numbers --
as words, which `tinyweb.pyk` writes, so one host function,
`draw_shape`, serves every shape, or as an array, which `draw_pairs`,
`draw_triples` and `draw_quads` send for a list of points, circles or
segments. The array crosses the boundary as the list it is, so a flow
field's 4000 segments are not written as words and read back; C cannot
be handed a list and has none of the three. `width` is a Float. The
log writes each number of an array, and every Float, with three places,
rounded half to even on every host. `text` carries its position as
Floats, a font, an alignment, a baseline, bold, an outline and alpha.
`{op: "state", c, kind, value, numbers}` is translate, rotate, scale,
push, pop, reset, shadow, blend, line_style (ends, corners and dashes)
or clip (a shape the drawing is kept inside). A color may be a gradient,
`"linear-gradient(x1 y1 x2 y2); 0.0 red; 1.0 blue"` and its radial and
conic kin, which only the page reads: `paint` makes the gradient, and
keeps the last 64 a canvas used. `measure` asks the page how wide a text
is, and the page answers with a `measured` event once the code that
asked has finished. `image_load` and `image` load and draw a picture,
found as a sample is (beside the page, then in `tinyweb_assets/`, which
ships `ball.png`, `star.png` and `tile.png`). An `image` naming a
picture still loading holds itself and everything after it --
commands, frames, events and the clock, as the splash screen does --
until the picture has loaded or failed (`waitFor`, `release`), so a
program may draw a picture at its top level and draw over it; a picture
that fails is not drawn. The held commands are carried out even if the
page was frozen in the meantime, since a top level that only draws
ends before its pictures load. `clear` starts its canvas
afresh: every `push` closed, no transformation, shadow, blending,
clipping or dashes, so what a late page is sent before a clear can be
dropped. The drawing itself is the style block's `drawShape`,
`drawText`, `canvasState`, `freshState`, `paint` and `loadPicture`, so
the web page and the command page draw alike; a shape sets the alpha
it draws at and puts it back, rather than saving and restoring the
whole context. A colour is a `color.Color`, a struct of the submodule
`tinyweb.color`; `rgb`, `rgba`, `hsl`, `hex`, `palette` and the
gradients (the datatype `color.Paint`) are Pyking with no command, and
the Pyking half writes a colour into a command as CSS (`color.css`). A
submodule's name is taken in its whole file, so a shape's colours are
the parameters `fill` and `stroke`. Every angle is in radians. The
submodule `tinyweb.smooth` holds the shapes again with Float
coordinates and widths, for drawing between pixels, and `smooth.lines`
and `smooth.circles` draw many in one command.

**Widgets and input (part of step 2).** `checkbox`, `radio` (one call
per button, grouped by name), `choice` (a dropdown, its options one per
line in one string), `text_input` and `number_input` are a command
each, built by the style block's `choiceRow`, `choiceElement`,
`textInputElement` and `numberElement`; `set_checked` and `set_value`
change one, and `set_text` a button's title as well as a label's text.
A key typed into a text or number field is not reported as a key
(`typedInField`). `on_press`, `on_release`, `on_move` and `on_drag` are
one host function, `watch_pointer`, which sends `on_pointer` once per
canvas; the page then reports `press`, `release` and `move` events,
and each host calls a `drag` watcher for a move while the button is
down and keeps where the pointer was last seen, which `mouse` reads
(`pointer`). `on_key_up` and
`key_down` are the other half of the keyboard: the page reports
`key_up`, and lets go of every key held when it loses the focus; each
host keeps the keys held from the `key` and `key_up` events it
delivers.

**Bitmaps (part of step 5).** A bitmap is the program's own: each host
keeps its pixels, four bytes each, and the rectangle that changed since
it was last shown, so `set_pixel`, `get_pixel` and `fill_bitmap` send
nothing. `show_bitmap` sends `{op: "bitmap", c, id, width, height, x,
y, scale, rect, data}`: the changed rectangle's bytes, base64 from a
host on the other side of a socket and the bytes themselves from one in
the page. The page keeps each bitmap as a canvas of its own and draws
it scaled, sharp above 1.0 and smooth below. The log writes the
rectangle and an FNV-1a digest of its bytes. The functions are the
submodule `tinyweb.bitmap`; a pixel crosses the boundary as one Int,
`0xRRGGBB`, which `color.hex` and `color.to_hex` turn into a `Color` and
back.

A picture's pixels reach the program the other way. The host's
`read_bitmap(name, on_load)`, behind `bitmap.load_bitmap`, is written
over the generic commands: it sends `load_bitmap` with a fresh bitmap
identifier and the file's name, and watches that identifier for
`loaded`. The page loads the picture as `image` does (beside the page,
then `tinyweb_assets/`), draws it on a canvas of its own, and answers
`{ev: "cb", id, kind: "loaded"}` reporting `pixels.<id>` as `"width
height base64"`, four bytes a pixel. The host makes the bitmap under
that identifier, opaque, and calls `on_load` with it. The watching is
the host's, not tinyweb.pyk's, because C and Java cannot be handed a
function that captures the identifier. The command is kept for a page
connecting later, which reads the picture again; the host makes no
bitmap under an identifier that is one already, so `on_load` runs
once. Decoding
is the browser's, so any format it shows will do, and no host decodes
a picture itself. A picture that cannot be loaded is said on the
console, and nothing is reported. `bitmap_width` and `bitmap_height`
answer `bitmap.size`. An events file gives a picture as
`report_text "pixels.bitmap" "2 1 <base64>"` followed by `cb "bitmap"
"loaded"`.

**Layout (part of step 5).** The submodule `tinyweb.layout`: `row` and
`column` add a box,
`{op: "row", id}` or `{op: "column", id}`, and `inside` and `outside`
say where the elements made next go -- the page keeps the box it is
adding to. `page_style(align = ...)` sets where the page's elements
stand across it, and `set_style` takes a `weight` and a `height`.

**Commands of one shape (step 3).** What came with step 3 -- sound,
timers, changing the page, files -- needs no host function of its own.
`fresh_id(name)` answers a new element's identifier, and
`command(kind, id, text, numbers, mode)` sends `{op: "cmd", kind, id,
text, numbers, mode}`, logged as `kind "id" "text" numbers` (the text
and the numbers left out where empty). `mode` says what a page that
connects later is sent again: 0 the command, 1 only the last of its
kind and id (a channel's settings, a label's text), 2 what sound, a
download or a rendering is (dropped once an event has been delivered,
so the top level's still reach a page that connects after it), 3
nothing.
The page answers with `{ev: "cb", id, kind}`, which calls every
function `watch(id, kind, f)` handed over, in order, and any event may
carry `reports`, values by name merged into what the host keeps before
the event is handled: `report_number`, `report_text` and `report_count`
read them. `watch_text`, `watch_step` and `watch_pair` call their
function with the text reported under a name, or the first two numbers
under the kind -- what a text area, a beat and a rendering hand over,
since C and Java cannot be handed a function that captures one. Every
event reports `clock` (where the beat is, the output latency, whether
sound runs), every frame the analyser's `level`, `band` and `wave` once
`sound.listen` asked, and each input its value as `value.<id>`, which
`value_of` reads. An events file says `cb "id" "kind"`, `report "name"
n ...` and `report_text "name" "text"`.

**Sound (step 3).** The page's sound is one engine, `makeEngine` in the
style block, so `web` and the command page play alike. Every sound goes
through a channel -- a gain, a stereo panner, a low-pass filter, an echo
(a delay feeding itself) and a reverb (a convolver over an impulse made
once, the same on every page) -- into the master gain and the analyser
`listen` reads. `play` and `start` take `at volume rate pan channel
reverse` (and `loop` for `start`, whose voice `stop` and `fade` find by
its identifier); a reversed sample is reversed once and kept. `tone` is
an oscillator with a short attack and release. The beat is scheduled
ahead: every 25 ms the engine reports each step that falls within the
next 0.15 seconds, with its exact time, so a sample played `at` it
lands on it however far away the program runs; a change of tempo goes
on from where the beat is, and `swing` delays every odd step. Timers
(`after`, `every`) run on the same tick and the page's clock. `pause`
suspends the audio and freezes the clock, timers and the beat with it,
and `resume` thaws them. `render_wav` collects the sound commands
between its `render` and `render_end`, plays them into an
`OfflineAudioContext` with the same channels, offers the result as a
WAV file and reports `rendered` with how long that took and the loudest
sample. `save_canvas`, `download`, `file_button`, `load_bitmap` and `cursor`
are commands of the same shape; a file picked is reported as `file` and,
unless it is a sample, its text as `file.text`.

**Where the page is.** A program starts with `web_init(port)` -- `port`
defaults to 0, so `web_init()` will do -- and what that does depends on
where it runs. `web_init` is written in tinyweb's Pyking half, to give
`port` its default, and calls the host's private `web_start`; the
standalone libraries publish `web_start` as `web_init`
(`tools/site/tinywebdoc.py`, `PUBLISHED`).

| where the program runs | the page | `web_init(port)` |
|---|---|---|
| a `web` page | the page itself, drawn on directly by `tinyweb_external_browser.js` | nothing |
| an `iweb` page | the page itself, drawn on by `tinyweb_page.js`, which `tinyweb_external_interpreter.js` hands each command | nothing |
| the playground, a notebook | beside the program, drawn on by `tinyweb_page.js`; the interpreter runs on a worker, and the commands and events cross as messages | nothing |
| anything else: `pyk program.pyk`, the REPL, and `python`, `node`, `c89`-`c23`, `java8`-`java21`, `ocaml` | served by the program itself | serves the page on `port` (0 picks a free one) and prints `tinyweb: http://127.0.0.1:N/` |

A program on a target of the last row that calls anything before
`web_init` is told so on standard error and ends with status 1 -- unless
`PYKING_TINYWEB_LOG` is set, in which case there is no page at all and
`web_init` does nothing (below, "Testing a page"). Under the
interpreter that is a runtime error, so the REPL goes on.

**`tinyweb_page.js` is the one page.** It carries out commands and
reports events, and it is what every place that talks to its page in
commands mounts: the `iweb` page, the playground and the notebook
(`tools/webrun/assets/pages.js`), and the page a program serves. That
page is `tinyweb_page.html`, which mounts `tinyweb_page.js`, reads the
commands from `GET /commands` -- server-sent events, each a batch as a
JSON array -- and posts each event to `POST /events` as JSON, one at a
time and in order. Every native implementation carries both files as
string literals, so a compiled program needs nothing beside itself to
show its page; `tools/tinyweb/embed_page.py` writes them in, and
`tests/test_tinyweb.py` fails when a copy is stale. The same script
copies the page's style block into `tinyweb_external_browser.js`.

**Stopping after enough events.** A notebook task's
```` ```compare-until ```` block (docs/notebook.md) stops every run that
checks it once tinyweb's log has had a number of lines matching its
patterns. Where the interpreter runs in a browser, the worker hands
`tinyweb_external_interpreter.js` the limit as `pykTinywebUntil`; under
`pyk`, `tinyweb_external.ml` reads it from the file
`PYKING_TINYWEB_UNTIL` names, beside `PYKING_TINYWEB_LOG`: the number on
its first line, a pattern (`*` for any text) on each line after. Both
end the program with status 0 right after the line that makes the
count, as `sys.exit(0)` would, and send nothing more. Only the
interpreter's two implementations read it, since only the interpreter
checks a notebook's answers.

**A page out of sight is held.** `mountPage` answers `{receive,
setHidden, freeze, close}`. `setHidden(true)` holds the page as the
splash screen does -- the commands, the frames, the events and the
clock -- and suspends its sound; `setHidden(false)` lets the clock go on
from where it stopped, resumes the sound unless the program paused it
with `sound.pause`, and carries out what was held. `pages.js` calls it
when its window hears a `pyking:visibility` event, which the website
sends a section it hides (`tools/site/README.md`, "Every section kept
open"), so a program in the playground waits for the reader to come
back rather than playing to no one.

**The server.** Every native implementation serves the same thing:

| request | answer |
|---|---|
| `GET /` | `tinyweb_page.html` |
| `GET /tinyweb_page.js` | `tinyweb_page.js` |
| `GET /commands` | the stream of command batches |
| `POST /events` | 204; the event is queued |
| `GET /<file>` | that file beside where the program runs, and a sample from `tinyweb_assets/` beside the library, else 404 |

It listens on 127.0.0.1 only. The events are delivered once the top
level has ended, or while `sdelay` waits (see "Waiting for the page"),
in the order they came, each followed by an
`event_done` command once what it caused has been sent -- which is how
the test below knows an event is finished. A page that connects late,
or is reloaded, is sent everything so far first, less what it no longer
needs: sound a callback played, a canvas's drawing before the canvas was
cleared, and a label's text before it was set again. The top level's
sound is kept, since a page a program serves always connects after the
top level has run. How each host serves:

| implementation | server | where callbacks run |
|---|---|---|
| `tinyweb_external.py` | `http.server` on a thread | the main thread, from `atexit` |
| `tinyweb_external_node.js` | node's `http`, on a worker thread (this same file run there) | node's event loop |
| `tinyweb_external.ml` (`ocaml`, the interpreter) | one `select` loop | from `at_exit`, or the interpreter after the top level; the REPL runs the loop while it waits for a key |
| `tinyweb_external.c` | one `select` loop, POSIX sockets | from `atexit` |
| `TinywebExternal.java` | the JDK's `com.sun.net.httpserver` | a thread that waits for `main` to return |

On the native targets `time()` is what the page last reported, which is
the frame's own time inside an `on_frame` callback. In a browser it is
the page's clock itself.

**Keeping sound and pictures in time.** The page's clock is the audio
clock once sound has started, and before that the seconds since the
page was mounted, joined so it never goes back. A frame callback is
given the time the frame is for, and `play(sample, at = t)` schedules a
sample on the audio clock, so a sound starts exactly when the picture
says it does whatever the delay between the program and the page. A
browser starts audio only after a gesture, so every click and key press
on the page starts it. The page asks for the next frame only once the
last one's commands have arrived (`frame_done`), so a slow program drops
frames rather than queueing them.

**The page's look.** tinyweb styles its own page, so it looks the same
in every host. Every styling function sends one command, `{op: "style",
id, kind, prop, value}`, through the one declaration `apply_style`:
`kind` is `theme` (`value` a theme's name), `page`, `button`, `label`,
`slider` or `canvas` (`prop` of every element of that kind), or
`element` (`prop` of the element `id`). `prop` is one of `background`,
`color`, `border`, `radius`, `font`, `size`, `padding`, `gap`, `accent`
and `width`, and `value` is CSS; the Pyking half turns a pixel count
into `"Npx"` and a `Color` into CSS, and leaves out what the call did
not name (`color.theme`, or a negative number). The renderer
keeps a stylesheet of the page's own, scoped to the element the page is
mounted in by a `data-tinyweb-page` attribute written three times over,
so the host page's rules for a button or a body do not outweigh it: a
theme and a kind's style are rules of that stylesheet, and one
element's style is set on the element. The themes, and how each
property becomes CSS, are the block of `tinyweb_page.js` marked `BEGIN
tinyweb style`; `embed_page.py` copies that block into
`tinyweb_external_browser.js`, which draws without the page script.

**Samples.** `load_sample(name)` fetches `name` beside the page, and
then from `tinyweb_assets/` beside the implementation, which holds four
CC0 samples from freesound.org. `pyk compile` copies a library's
`<name>_assets/` directory beside the program on every target, so the
same relative URL works from `lib/`, from a compiled page and from the
page a compiled program serves.

**Using it from another language.** Each implementation is also a
library in its own right, for a program written in Python, JavaScript,
OCaml, C or Java with no Pyking at all: `make website` copies them, as
`tinyweb.py`, `tinyweb.js`, `tinyweb.ml` with `tinyweb.mli`, `tinyweb.c`
with `tinyweb.h` and `Tinyweb.java`, onto the site's tinyweb pages, with
an example in each language and the code Pyking generates for the
tests. See `tools/site/README.md`.

### The splash screen

A browser plays no sound before the reader has clicked or pressed a key
on the page. In the playground and a notebook the reader has: the
program was started with Run, or a key. A page opened from a link has
not -- the page a program serves, a `web` or an `iweb` page -- and
there tinyweb shows a *splash screen* before the first sound: the whole
window dimmed, and `Click to Start` in white in its middle. A click or
any key dismisses it, sound starts, and the page looks as it did.

**When it is shown.** Two commands, `{op: "splash"}` and `{op:
"splash_text", text}`, sent by `splash()` and `set_splash(message)`, and
one rule on the page: the splash screen is shown at most once, and only
where sound has not started, the page was not mounted `activated`, the
browser does not report the reader active
(`navigator.userActivation.hasBeenActive`) and the message is not empty.
Where that holds it is shown by a `splash` command, and by the first
`play` -- which is how a sound the top level plays waits for the click.
`tools/webrun/assets/pages.js` mounts every page `activated`, so the
playground and a notebook never show it.

**The compiler calls it.** A sound a callback plays comes after the
reader clicked something, but the callback may be a frame's, which no
click starts. So a program any of whose modules can call `play`,
`play_file`, `sound.start` or `sound.tone` ends its own top level with `tinyweb.splash()`: `splash.ml`
adds the call, and an import of tinyweb where the program's own module
has none, inside `module.load`, so every target and the interpreter run
it. Where the top level played a sound the splash screen has already
been shown, and the call does nothing. The REPL has no end of a top
level and adds nothing; its first `play` still shows it. A program
written in another language calls `splash()` itself.

**While it is shown the page holds.** Every command after the one that
showed it waits, the page asks for no frame and reports no event, and
the clock stops; dismissing it starts audio inside the reader's gesture,
moves the clock's start on by the time it was shown, and carries out
what waited. A `play(sample, at = t)` the top level sent therefore
sounds `t` seconds into the page's clock as if the splash screen had
not been there. `tinyweb_external_browser.js` draws without commands,
and holds the same way: each function's effect on the page goes through
`act`, which runs it now or keeps it until the splash screen goes. The
splash screen itself, `splashScreen`, is in the page script's style
block, so the two draw the same one.

### Waiting for the page: `sdelay`

`sdelay(time)` pauses the program until the page's clock -- the audio
clock once sound has started -- reaches where it ends: `time` after the
last one ended, or after now for the first. Counting from the last end
rather than from the call is what keeps a loop of them from drifting;
where that end has passed already (the program fell behind), it ends
now, and the next counts from then. A negative `time` is 0.

**On the page.** The program sends `{op: "sdelay", id, seconds}` and
waits. The page (`sdelay`, `pace` in `tinyweb_page.js`) works out the
end when it reaches the command, in the program's order, and answers
`{ev: "sdelay", id}` `SDELAY_LEAD` (0.05 s) before it, looking at the
clock every 5 ms and on every frame. From the answer until the end,
what arrives is paced: a `play`, `start` or `tone` with no `at` of its
own is started at exactly the end (`timed`), and every other command
is held until the end has come and then carried out in order. The
clock goes on meanwhile; the splash screen and a picture loading still
hold everything, the clock included, as they do anyway. Events -- a
click, a frame -- are reported as ever; a frame's `frame_done` waits
with the rest, so at most one frame's drawing is held. A page connecting
late is sent an `sdelay` the program still waits on, and none it has
answered; and the sound a program plays after its first `sdelay` is
not sent to it, as a callback's is not, since a loop of them would
otherwise be replayed whole.

**In the program.** The native implementations block: each sends the
command, then takes the page's events one at a time until the answer
with its number, delivering every other one as it comes (each with its
`event_done`), so a button's function, a frame or a key runs while the
program waits. Python waits on its queue, Java on its `BlockingQueue`,
OCaml and C run their `select` loop -- so a page can connect while a
program waits, though their server answers only then and after the top
level. Node cannot block while its own server runs on the same thread,
so its server is on a worker thread: commands go to it with
`postMessage`, events come back on a `MessageChannel` with a counter in
a `SharedArrayBuffer` that the main thread waits on with `Atomics.wait`
and reads with `receiveMessageOnPort`. With no page yet, a program
waits for one. With a log (`PYKING_TINYWEB_LOG`) nothing waits: the
command is logged as `sdelay <seconds>` and the clock moves to the end.

Where the interpreter runs in a browser (iweb, the playground, a
notebook), `sdelay` answers a promise, which the page's event settles.
A promise from an external module is a wait: `src/web/stub.js` keeps it
under a number in `pykWaits` and answers `{"pyk_wait": n}`, which
`pyking_web.ml` raises as `Interpreter.Wait n`; the machine stops in a
waiting state, the run answers `{"ok": true, "waiting": n}`, and
`pykSettle` waits for the promise and hands what it settled with to
`pykResume`, which runs the machine on (docs/interpreter.md, "Waiting
for the host"). A function the page calls back that waits answers a
promise of its end, which `pykDeliver` already waits for before the
next. The worker's event loop runs while a program waits, so the page's
events arrive. Under the debugger the session's state is `waiting`, and
the worker hands the answer over with `pykDebugAnswer`.

A program compiled for `web` cannot wait, so the compiler refuses
`sdelay` there, where it is called: `tinyweb_external_browser.js` marks
it with a line `// unavailable sdelay: <why>`, which
`Module.check_available` reads (docs/modules.md, "A function a target
cannot provide").

## What each library reaches

| | python | node | web | iweb | c89/99/23 (plain C) | c23-gc | java8/17/21 | ocaml | interpret |
|---|---|---|---|---|---|---|---|---|---|
| `array` | yes | yes | yes | yes | yes, but not `to_list`, which answers a list | yes | yes | yes | yes |
| `fs` | yes | yes | `fs.path` only; every other function fails with `Unsupported` | `fs.path` only; every other function fails with `Unsupported` | yes, but not the functions that answer a list, or `walk`, `glob`, `copy_dir_all`, `remove_dir_all` and `move`, which are built on one | yes | yes | yes | yes |
| `io` | yes | yes | output only | output only | yes | yes | yes | yes | yes |
| `math` | yes | yes | yes | yes | yes | yes | yes | yes | yes |
| `random` | yes | yes | yes | yes | yes, but `choice` and `shuffle` take a list | yes | yes | yes | yes |
| `sys` | yes | yes | `exit` and `os` (`"browser"`) only | `exit` and `os` (`"browser"`) only | `exit`, `os`, `current_dir` and `set_current_dir` | yes | yes | yes | yes |
| `text` | yes | yes | yes | yes | yes, but not `split`, `words`, `join` or `lines` | yes | yes | yes | yes |
| `time` | yes | yes | yes | yes | yes | yes | yes | yes | yes |
| `tinyweb` | yes | yes | yes | yes | yes | yes | yes | yes | yes |
| `dynarray` | yes | yes | yes | yes | yes, but not `to_list` or `extend`, which take or answer a list | yes | yes | yes | yes |
| `prelude` | yes | yes | yes | yes | no: every function takes or answers a list, a Map or an Option | yes | yes | yes | yes |
| `list` | yes | yes | yes | yes | no: a list needs a heap that is freed | yes | yes | yes | yes |
| `map`, `mutmap` | yes | yes | yes | yes | no: their functions answer lists | yes | yes | yes | yes |
| `option`, `result` | yes | yes | yes | yes | yes, but not the functions that take or answer a list | yes | yes | yes | yes |

"Not supported" and "output only" are the browser implementations above:
the import compiles and a function the page cannot provide says so.

`array` is written in Pyking alone too, over the builtin arrays, so
`sort` is one merge sort with the same comparisons everywhere. So is
`dynarray`, over the builtin DynArrays and `array`, whose `sort` it uses.
Both reach lib/list for what they share with it (`find`, `count`,
`maximum`, ...), which reaches lib/prelude.

`prelude` holds the collection builtins written in Pyking -- `fmap`,
`filter`, `foldl`, `foldr`, `any`, `all` and the function-calling
constructors -- and is never imported by name: the parser imports it
into a module that calls one of them (docs/builtin.md). `list`, `map`,
`mutmap`, `option` and `result` are written in Pyking alone; `map`
changes a Map by making a MutMap of it and a Map of that again.

`random` is written in Pyking alone, a Park--Miller generator kept in
32 bits, so a seed gives the same numbers on every target; without one it
starts from `time.instant()`.

`tinyweb` draws and plays on a page, which every target has one way or
another (above, "Where the page is"). It hands the page callbacks, which
C carries as function pointers and Java as java.util.function
interfaces ([target_c.md](target_c.md) and
[target_java.md](target_java.md), "Functions as values").

On C, `sys` offers `exit` alone. `args` and `env` answer a list, which
C cannot carry, and `prog_name` and `prog_path` need the program's own
`argv`, which an implementation file cannot see -- so `sys_external.c`
defines `exit` only. `SysExternal.java` defines all five: a Java
program's generated `main` leaves its arguments and its class in the
system properties `pyking.args` and `pyking.main`. `time` answers a
tuple, which C carries as the struct the compiler writes for it, so
`time_external.c` declares that struct the same way, and
`TimeExternal.java` answers the runtime's `PykRuntime.T6`.

`math` is named the way a host's own library is, which three targets
have to step around. Python loads it by path, as it loads `sys` and
`time` (below), and `math_external.py` finds the standard library's
`math` everywhere on the path but the program's own directory. Java
compiles it to a class `Math` in the program's package, so
`MathExternal.java` and the generated code write `java.lang.Math` in
full. C compiles it to a `math.h` of its own, which `math_external.c`
steps around by including the system's with angle brackets; a C program
is linked with `-lm`, after its files ([target_c.md](target_c.md)).

`io`, `sys` and `time` reach `ocaml`, and `sys` and `time` need it
linked with `unix`: nothing in OCaml's `Stdlib` enumerates the
environment or reads the clock as a calendar, so `sys_external.ml` and
`time_external.ml` need it. See [target_ocaml.md](target_ocaml.md),
"Linking unix".

Two gaps that used to be here were compiler defects rather than
properties of the libraries, and both reproduced with an ordinary user
module and no library at all. Both are fixed:

- **A module named for a CPython builtin could never be imported on
  `python`**, because `import time` resolves to the interpreter-frozen
  `time` before any sibling `time.py`. Such a module is now loaded by
  path, through a prelude helper emitted only where one is imported —
  see [target_python.md](target_python.md), "Module names Python has
  already taken". `io` is one of them: Python imports its own at
  startup.
- **A module exporting a JavaScript reserved word emitted invalid
  JavaScript**: `public def arguments()` became `export { arguments };`,
  a name nothing declared. The body already renamed it, so the export
  clause now says which — `export { arguments2 as arguments }` — see
  [target_js.md](target_js.md), "Names that are keywords in
  JavaScript".

## Testing a library

A case names the libraries it needs under `libs`. Each expands to the
files that library contributes, implementation first -- a module is up
to two files and the generated half calls into the other:

```toml
[[cases]]
file = "lib_fs_roundtrip.pyk"
libs = ["option", "result", "prelude", "list", "text", "sys", "fs"]
excluded = { web = "a browser page has no file system", iweb = "a browser page has no file system" }
```

`libs` is separate from `modules` because a library is not a file in
`tests/`: the compiler finds it on its own search path, and the
harness's "listed but does not exist" check would otherwise complain.
The libraries come first in the order the linking targets are given
their files, since a library never imports a module from `tests/`.
`libs` lists what the program reaches *through* a library too: `fs`
answers Results, `result` uses Options, `fs` imports `list`, `text`
and `sys`, and `list` reaches `prelude`, so a case using `fs` lists all
seven, each after what it uses. `sys` answers a Result
(`set_current_dir_result`), so a case using it lists `option` and
`result` before it. A program that writes `?` or `??` lists both `option` and
`result`, since the parser cannot yet tell which of the two each takes
apart and brings in both (PYKING.md, "The `?` and `??` operators").
`pyk compile` finds all of this itself; only the harness is told.

Three things make a library testable at all:

- **The runners run each program in its own workdir**, so a program that
  writes a file writes it there and not into the repository.
- **The harness sets `PYKING_TEST_ENV=hello`** for every run, so a case
  reading the environment has one variable pinned to compare against.
  The environment as a whole differs per machine and can never be an
  expected output.
- **Nothing host-specific is compared as a value.** `sys.prog_name()` and
  `sys.prog_path()` are what the host was asked to run and where it
  sits, so only that each says *something* is checked,
  and `time` is rendered from a fixed instant rather than from the
  clock.
- **A case may read standard input**, from a sibling `.in` file, and
  **end with a status**, which an `exit_code` key expects -- 0 where it
  says nothing. `tests/lib_io_read.pyk` and `tests/lib_sys_exit.pyk` are
  those cases.
- **A case may pass the program arguments**, with an `arguments` key,
  which is the only place a run's arguments can be written down. Each
  target gets them its own way -- after `--` for the interpreter, and
  through the host's own argv for a compiled one -- so one `.out` holds
  for all of them. `tests/lib_sys_arguments_passed.pyk` is that case,
  and one of its arguments holds a space, which is what checks the whole
  thing arrives as one argument rather than two. Without a key a case
  passes none, so `sys.args()` is `[]` -- the same answer on every
  host.

`tests/test_libpath.py` is a third suite, beside `test_script.py` and
`test_repl.py` (all four sequenced by `test_all.py`, which is what
`make test` calls), because the search path is a property of the
*invocation* rather than of a program: the order of `-L` flags, an
environment variable, a name resolving in two places at once, and the
wording of a failure are things no (program, target) pair can express.
Each case builds a throwaway tree of tiny libraries, each exporting a
`tag()` naming itself, and runs the program — so what is printed says
which library was actually found.

## Testing a page

A program using `tinyweb` is tested by what it sends its page, not by
pixels. Two files beside it say so:

- `<name>.events` -- what the page delivers once the top level has
  ended, one event per line: `click "ID"`, `slide "ID" VALUE` (a
  slider or a number field), `check "ID" true|false`, `pick "ID"` (a
  radio button), `choose "ID" POSITION` (a dropdown), `enter "ID"
  "TEXT"` (Enter in a text field), `frame T`, `mouse "CANVAS" X Y` and
  `key NAME`, each element named by its identifier as a JSON string.
- `<name>.page` -- every command the program sent, one per line, with
  each delivered event as a `> ` line where it happened. An identifier
  is a JSON string, and an element's text follows it only where the two
  differ:

```
canvas "canvas" 400 800
circle "canvas" 1 50 30 #ff0000
button "Play kick"
button "Play kick1" "Play kick"
> click "Play kick"
play "kick1.wav" 0.000 1.000 1.000
```

Two environment variables, each a file path, are how: where
`PYKING_TINYWEB_LOG` is set, every implementation but the web one
shows no page, writes each command to that file as one line, and
delivers the events `PYKING_TINYWEB_EVENTS` lists once the top level has
ended; `web_init` then does nothing. The harness copies the `.events`
file into each run's workdir, points both variables there, and compares
the log with the `.page` file on every target the case lists. Every
implementation writes the same lines -- strings as JSON, times and
every other Float to three decimals, a number exactly halfway rounded to
the even one -- so one `.page` file holds for all of them.
`tests/lib_tinyweb_*.pyk` are the cases.

**The same log while the page runs.** `pyk --tinyweb-log <file>` (and
`pyk repl --tinyweb-log`) serves the page as usual and prints the log on
standard error as it goes: each command's line, and each event the page
sends as `> ` and its line, frames included. `pyk.ml` sets
`PYKING_TINYWEB_TRACE`, which `tinyweb_external.ml` reads when the
interpreter loads its plugin. In the playground the Web output tab's
"tinyweb log" switch does the same: the worker sets `pykTinywebLog`,
which `tinyweb_external_interpreter.js` calls with each line, and the
page shows it as `debug` output.

What the log cannot reach is `tests/test_tinyweb.py`'s, a suite of its
own:

- **refused**: on each native target, a program that calls anything
  before `web_init`, and one asking for port 70000, ends with status 1
  and says why.
- **served**: each case, run on each native target with no log set,
  serves its page; the suite reads `/`, `/tinyweb_page.js` and a
  sample, posts the `.events` one at a time to `/events`, waits for each
  `event_done`, and compares what arrived on `/commands` with the
  `.page` file -- the top level's part compacted the way a late page's
  is.
- **browser**: the web implementation draws directly and has no log,
  so each case is built for web twice -- once as it is, once with
  `tinyweb_external_interpreter.js` and `tinyweb_page.js` in its place
  -- and both are run under node against a small page,
  `tests/tinyweb/dom.mjs`, that records every drawing call, every sound
  started and the page's elements after each event. The two recordings
  must be the same. A splash screen the page shows is clicked away
  before the next event is delivered, as a reader would, and the record
  says what it said.
- **Chromium**: where a Chromium is found -- `$PYKING_CHROME`, one on
  the `PATH`, or one Playwright downloaded -- the same is done in a real
  browser, driven over the DevTools protocol (`tests/tinyweb/chrome.mjs`
  and `chrome_page.js`): the web page drawing directly, the web page
  through commands, and the iweb page, where the interpreter runs the
  program, must record the same; so must the page a program serves
  itself, opened beside the web one, for the two kinds of server
  (`python`, a thread; the interpreter, a `select` loop). The clock,
  animation frames and sound are stood in for so that runs repeat;
  the DOM, the canvas, events and fetching the samples are the
  browser's. Without a Chromium these are reported as skipped.

`make -C tools/playground e2e` reads a page's canvas back pixel by pixel
in the playground itself.

## Adding a library

1. `lib/<name>/`, with `<name>_external.pyk` if the host provides it
   directly, or `<name>.pyk` plus `<name>_external.pyk` if anything
   list- or tuple-shaped is involved.
2. One implementation per target the library claims, named as
   [modules.md](modules.md) says (`<name>_external.py`,
   `<name>_external_node.js`, `<name>_external_browser.js` (and
   `<name>_external_interpreter.js` where the interpreter in a browser
   needs another; see "In the browser"),
   `<name>_external.c`, `<Name>External.java`, `<name>_external.ml`).
   The OCaml one is what the interpreter loads, so it is not optional.
3. At least two cases in `tests/`, with `libs` naming its modules in
   dependency order, and `interpret` among the targets.
4. A row in the table above, with the reason for every target it does
   *not* claim.
5. `##` doc comments: one block opening one of its two files, saying what
   the module is for, and one directly above every `public` line, with
   its parameters, what it returns, and an example with the output it
   prints. They are the library's page on the website and in the help
   (`tools/help/libdoc.py`), and `tests/test_site.py` fails on a public
   name documented otherwise, and on an example that prints anything
   else. A declaration in its `_external.pyk` names its parameters,
   `def write(text: String) -> ()`. A plain `#` comment is for
   maintainers and is not published. See `tools/help/README.md`,
   "Documenting a library".
