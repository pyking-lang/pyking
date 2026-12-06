# Changelog

All notable changes to Pyking are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).


## [Unreleased]

### Added

- The website has a page "Working with files" (Documentation): a
  tutorial on `sys` and `fs`, a task at a time -- arguments, the
  environment and the exit code, whole files, failures and `?`, paths,
  directories, big files a line at a time, links, a complete program,
  and the Python each function replaces.
- `fs` is a whole library for files and directories, on every target
  but the browser, where each function fails with `Unsupported`:
  - whole files: `read_lines`, `write_lines`, `append_text` and
    `create_new`, which makes a file only where nothing is there;
  - what is at a path: `is_file`, `is_dir`, `is_symlink`, `metadata`
    (a `Metadata` struct), `size`, `modified`, `set_readonly`,
    `canonical`, `symlink` and `read_link`;
  - directories: `list_dir` and `list_paths`, sorted on every target,
    `walk`, `glob` (`*`, `?`, `[a-z]`, `**`), `create_dir`,
    `create_dir_all`, `remove_file`, `remove_dir`, `remove_dir_all`,
    `remove`, `rename`, `move` (copying across filesystems),
    `copy_file`, `copy_dir_all`, `temp_dir`, `make_temp_dir` and
    `make_temp_file`;
  - a line at a time: `fold_lines`, `for_lines` and `count_lines`, and
    `with_reader`, `with_writer` and `with_appender`, which hand a
    function a `Reader` or a `Writer` (`read_line`, `read_line_option`,
    `read_chars`, `read_rest`, `is_eof`, `write`, `write_line`, `flush`)
    and close the file when it returns. A reader used after that fails
    with the new `FsError` case `Closed`;
  - the submodule `fs.path`: `join`, `join_all`, `parent`, `file_name`,
    `stem`, `extension`, `with_extension`, `is_absolute`, `normalize`,
    `components`, `relative_to`, `native` and `separator`, which never
    touch the disk and so work in a browser too. Paths are written with
    `/`; on Windows `\` and `C:\` are read as well.

  Each function that can fail has a `_result` twin, as `read_text` has.
  Among the C targets, what answers a list, and `walk`, `glob`,
  `copy_dir_all`, `remove_dir_all` and `move`, which are built on one,
  need `c23-gc`. The C host has a Windows branch, with UTF-16 paths.
- `sys.os()` -- `"linux"`, `"macos"`, `"windows"`, `"freebsd"`,
  `"browser"` or `"unknown"` -- and `sys.current_dir()`,
  `sys.set_current_dir(path)` and `sys.set_current_dir_result(path)`.
  They reach plain C and Java too. A JVM cannot change its directory,
  so on Java `fs` resolves relative paths against the one the program
  set.
- `?` and `??`, for Options and Results. `e?` is an Option's or a
  Result's value, or the function it is in returns the `None` or the
  `Error` at once, as Rust's `?` does: `h = half(n)?`. `a ?? b` is the
  value, or `b` -- worked out only then -- where there is none:
  `first(xs) ?? 0`. The checker types both, with messages that name the
  way out where they do not fit (`result.ok_or(o, problem)?` for an
  Option in a function returning a Result, `result.map_error(f, r)?`
  for a different error type), and `src/lower_try.ml` makes each a
  `match`, so every target supports them. `?` is refused outside a
  function; both are refused inside a lambda, a comprehension, a
  `while` condition, a `case` guard and a default. A function whose
  `?` and whose other results disagree -- `int_option(s)? + 100` as the
  value it ends in, not `Some(...)` -- is refused with a message that
  says what the `?` returns, names the other path by its code, and
  offers both fixes: wrap that value, or use `??` with a default. An
  Option used as its value (`int_option(s) + 1`) is told the same ways
  to take the value out.
- A branch of a value-form `if` or `match` may end in `return`, which
  leaves the function instead of giving the binding a value:
  `head = match xs: case [x, ..rest]: x; case []: return 0`.
- The conversions take a default: `int(s, -1)` is -1 where `s` is no
  number, and so for `float`, `bool` and `char`. A real 0, NaN, false
  or `'\0'` is still the answer, so `int("0", -1)` is 0.
- `int_option`, `float_option`, `bool_option` and `char_option`: the conversions
  answering an Option, `None` where there is no answer -- `int_option("0")`
  is `Some(0)`, `int_option("zero")` is `None`. A program's own definition
  of one of the names still means itself.
- `text.find_option`, `find` answering an Option rather than -1.
- `fs.read_text_result` and `fs.write_text_result` answer a Result whose
  `Error` is an `fs.FsError` -- `NotFound`, `PermissionDenied`,
  `IsADirectory`, `InvalidUtf8`, `Unsupported` and the rest -- and
  `fs.message` says one in words.
- The library convention, in docs/libraries.md: a function that can
  fail answers a default, which its last parameter can change; its twin
  named `..._option` answers an Option, and `..._result` a Result. A
  function with no plain form has no suffix (`list.first`).
- The language reference has a page on error handling: no exceptions,
  `Option`, `Result`, `?` and `??`, defaults and the `_option` and
  `_result` twins, and
  `panic`. Option, Result and the operators moved there from
  "Datatypes, structs and pattern matching". "Pyking in 20 minutes"
  shows `?` and `??`.
- `tests/test_script.py --only a.pyk,b.pyk` runs just those programs.

### Changed

- `fs.read_text` answers `""` -- or the default given -- where the file
  cannot be read, and `fs.write_text` answers whether it wrote, where
  both were undefined. Every target reads a file as UTF-8 strictly, so
  one that is not UTF-8 fails alike everywhere, and keeps its line
  endings: Python's target used to turn `\r\n` into `\n`. `fs.exists`
  of a directory is false on the C targets too.
- `fs`'s functions call the path they take `name` rather than `path`,
  and so do the cases of `FsError` (`NotFound(name)`): `path` is now
  the submodule `fs.path`, and a submodule's name is taken in the whole
  of its module. Only a call written with the argument's name, or a
  field read by its name, changes. `fs.message` says "not a directory"
  for `NotADirectory`. `fs` imports `list`, `text` and `sys`.
- `sys.exit` answers whatever type is wanted where it stands, as
  `panic` does: `n = if ok then 5 else sys.exit(1)`.
- A `return` gives the statement it ends no value, as `break` does,
  rather than the value it returns: a branch that returns sits beside
  any other.
- A `norun` Pyking block in a notebook, and on the website where a
  stdout block follows it, is shown as a cell -- highlighted, with its
  stdout in it -- but with no Run button and not editable. It used to
  be a plain block, without highlighting on the website.

### Fixed

- On the C targets, a polymorphic function used at the unit type --
  `sys.exit(1)` as a statement, or `def same(x: a) -> a` called with
  `()` -- compiles: its instance was written to answer `int` where its
  calls expected `void`, and the C compiler refused the program
  ("conflicting types for 'sys_exit_mu'").
- The debugger no longer stops on a statement the compiler wrote in
  rather than one in a file -- the `import option` put in front of a
  library module that uses `Option`. A program that imports `sys` and
  is launched with "stop on entry" stopped first at line 0 of
  `<option>` rather than at its own first line.
- A plain `loop` that never breaks gives no value, so a function ending
  in one returns what its `return`s give. Every tail-recursive function
  printed with `-t pyking` was refused when checked again ("'f' returns
  Int, but its body ends in a value of type (Int, Int)"), since the
  loop the tail-call pass makes was taken to be worth what it carries.
- `-t pyking` prints a call to `fmap`, a fold or another prelude
  builtin, and every import of a qualified name, with its `::` --
  `list::fmap(...)` -- instead of the plain name the compiler makes of
  it (`list__fmap`), which no module exports: the printed program was
  refused when checked again.
- The Java target compiled a list of one `()`, `[()]`, to
  `Arrays.asList(null)`, which fails at run time with a
  NullPointerException; the element is now cast.
- The C targets refused a program handing objects to `fmap`, a fold,
  `filter`, `any` or `all` ("the datatype Shape is not one this module
  can see"): the prelude, asked for an instance at another module's
  class, took it for a datatype.
- The C targets wrote a datatype's constructor function with a
  parameter of each field's name beside its own local `v`, so a field
  named `v` -- `mutable struct Box(v: Int)` -- did not compile.
- A `def` that writes a type variable on a parameter but not its result
  type -- `def idf(x: a): x` -- was refused at every call ("argument 1
  has type Int, but a was expected"): the written variables were left
  out of its quantifier. They are now quantified, as a fully annotated
  definition's are, but for one an inner `def` shares with the
  definition it is inside.
- The Java target could not compile a lambda handed to a generic
  function whose result is called at once, `twice(lam n. n * 3)(2)`:
  Java took the lambda's parameter for an Object. Such a lambda is now
  cast to the type it has at the call.
- A tail call whose named arguments are out of parameter order --
  `count(n - 1, acc = acc + 1, step = step)` -- was not made a loop, so
  the function recursed and ran out of stack on a long run: the
  tail-call pass did not look inside the `let` that keeps such
  arguments in the order they are written.
- The OCaml target took a `return` inside a branch of a value-form `if`
  or `match` as that branch's value: `x = if c: (if n < 0: return -1)
  ...` bound `x` to -1 and went on.
- The OCaml target let a `return` (or a `?`) in a `def` nested in
  another leave the outer `def` where both left early from a loop: the
  program was refused by OCaml, or returned from the wrong function.
- The Java target compared two Floats, or two Ints past 127, bound from
  `let` expressions as objects, so a value was unequal to itself.


## [0.1.14] - 2026-11-23

### Added

- Pyking for coding assistants. `PYKING-LLM.md` is a short guide to
  writing Pyking, about 5,000 tokens, for a language model that knows
  Python -- small enough for a model running on your own machine: what
  differs from Python, with an example of every construct, each run by
  the tests. `pyk ai init` puts it in a project with an `AGENTS.md`
  (read by opencode, Codex, Cursor and others) and a `CLAUDE.md` (read
  by Claude Code), which tell the assistant to read the guide, check
  every change and look libraries up. `pyk ai guide` prints the guide,
  `pyk ai lib` the standard library as plain text -- every library,
  one library's signatures, or one export in full with its example
  (`pyk ai lib tinyweb.circle`) -- and `pyk ai ref WORDS` the sections
  of the language reference whose titles hold the words.
- `pyk check prog.pyk` checks a program and the modules it imports and
  runs nothing: its errors and warnings, or `no errors`, and exit
  status 0 or 1. It checks a tinyweb program too, which running would
  leave serving its page.
- The website publishes the same for tools that read documentation
  from the web: `/llms.txt`, `/llms-small.txt` (the guide),
  `/llms-full.txt` (the language reference) and `/llms/` (each library,
  short and in full), and has a new page, "AI-assisted programming".

### Changed

- The website's Documentation section starts with the Language
  reference, followed by "Pyking vs. other languages" and the Grammar,
  then the tools and tinyweb.

## [0.1.13] - 2026-11-22

### Added

- A tuple's part is taken with `a[k]`, where `k` is a number written in
  the program: `record[0]`, `size[1]`, `nested[1][0]`, and `a[-1]` for
  the last part, each at its own type. Before, indexing a tuple was
  refused. Because a tuple's parts may differ in type, the index must
  be an integer literal: `a[i]` is refused with what to write instead,
  and an index outside the tuple is refused when the program is
  checked, so taking a part never fails at run time. A tuple is not
  sliced nor written with `:=`, each with its own message, and a tuple
  given to a parameter with no type that its function indexes is
  refused with the annotation to write. Every target compiles it as
  taking the tuple apart, and `-t pyking` prints it as `a[k]`.
- A struct's or a datatype's field may have a class or an interface
  for its type: `struct Holder(s: Shape)`, `datatype Slot: Empty,
  Full(s: Shape)`, `mutable struct Cursor(at: Shape)`. Before, it was
  refused with "unknown type 'Shape'", though the interface was
  declared. Such a field takes an object of any class below its type,
  in the constructor call and in each `:=` to a mutable struct's field;
  it is read, matched, printed and copied like any field, across
  modules too, and a class may hold the struct that holds it. `==` on
  such a struct is refused, as on an object. On the OCaml target the
  classes of such a program are object types in the datatypes'
  recursive group. An unknown type's message now says a type may be a
  class or an interface too, and offers the nearest known name, and a
  struct and a class of one name are refused with one message
  whichever comes first.
- A `var` may have its type written, as an `=` binding may: `var best:
  [Int] = []`, `var found: Option(String) = None`, and `var count: Int
  := 0`. The type is checked against the starting value and kept by
  every `:=` after; before, it was refused with "a 'var' takes no type
  annotation" and a binding to start from. A `var` of a class or
  interface, or of a list of one, takes objects below it -- `var s:
  Shape = Dot(1)` -- and so does each `:=` to such a variable, `s :=
  Line(2)`, a list or comprehension given to one upcast element by
  element. `-t pyking` prints the written type back, the language
  server's quick fix for a wrong annotation offers the value's type for
  a `var` too, and a `var` written with a type but no value is refused
  at the type.
- A `return` with nothing after it on its line returns `()`, as
  `return ()` does: `if n < 0:` then `return` on the next line leaves a
  function that gives nothing. Before, it was a parsing error blamed on
  the line after it. In a function that returns a value, it is refused
  at the `return` ("a 'return' with nothing after it gives (), but this
  function returns Int"), and where a function's result is inferred,
  the error names the bare `return`'s line. A value indented under a
  `return` is still its value, and `-t pyking` prints a bare `return`
  back as written.
- A block on its header's own line may be a `return` (with a value or
  bare), a `break` or `continue` (with a value or not), or an update:
  `x := e`, `x += e`, `(a, b) := (b, a)`, `xs[i] := e`, `p.x := e` and
  `*p := e`, as in `case Leaf: return 0` and `if i % 2 == 0: continue`.
  Before, only an expression was. A binding there is still refused,
  now with its own reason (its name would be gone with the line), as
  is a header that opens a block of its own and a `return match` or
  `return if` statement, which spans lines.
- A statement `for` may take each element apart, as an `=` binding
  does: `for (n, s) in pairs:`, `for n, s in pairs:`, nested tuples
  and `_`, in a plain loop and in one carrying an accumulator. Before,
  only a name was accepted ("expected `for <name> in <expression>`").
  A pattern that may not match, such as `Some(x)` or `0`, is refused
  with a pointer to `match` and to a comprehension, which skips what
  does not match; elements of the wrong shape are a type error ("this
  'for' takes each element apart into 2 values, but the elements have
  type Int"). The language server hovers, finds and renames the names,
  the debugger shows them, and `-t pyking` prints the loop as written.
  An uppercase loop variable is now reported at the name rather than
  at the `for`.

### Fixed

- A `tinyweb` page inside a notebook cell, the playground or another
  page keeps the arrow keys and the space bar while it has the focus:
  they go to the program's `on_key` and no longer scroll the notebook
  as well. Every target's page and the web target behave the same.
- A notebook shows plainly which page has the keyboard: a bold amber
  ring, instead of a faint blue one.
- A list or tuple written as a function's or method's result takes
  objects below the declared type, as PYKING.md says: a method declared
  to return `[Shape]` may end in `[self]`, or `return [self]`, and
  `-> (Shape, Int)` may end in `(Dot(1), 2)`. Before, only an annotated
  binding, an argument and an `if` did, and a body ending in the list
  was refused with "its body ends in a value of type [Dot]". The value
  is pushed down through a tail `if` or `match` and into nested lists,
  tuples and constructors (`Ok([self])`). An element that is not a
  `Shape` is named in the error, and giving back a `[Dot]` made earlier
  says why lists do not take subtypes.
- A list comprehension written where a list of a supertype is wanted
  takes objects below it: `xs: [Shape] = [Dot(k) for k in range(3)]`,
  a function or method ending in or returning one, and one passed as an
  argument. What each turn gives is upcast on its own, so
  `[if k % 2 == 0 then Dot(k) else Line(k) for k in range(n)]` is a
  `[Shape]` too. Before, it was refused with a hint to "annotate the
  list where it is made", which a comprehension written there already
  was; the hint now says to write the list or comprehension where the
  `[Shape]` is wanted, or annotate it where it is made.

## [0.1.12] - 2026-11-15

### Added

- String interpolation: every String may hold `${expression}` or
  `$name`, shown as `print` shows it -- `"Hello, $name! ${n + 1}"`. A
  name ends at the first character that cannot be part of one, and
  `${a, b}` holds the tuple `(a, b)`. The parser rewrites each into `+`
  and `string(...)` before the program is checked, so every target and
  the interpreter run it unchanged, and `-t pyking` prints no `$` left
  to interpolate. Errors name the interpolation and point into the
  String. `\$` writes a dollar sign, and `r"..."` is a raw String, with
  no escapes and no interpolation. The highlighter, the playground's
  editors and the VS Code grammar colour what a String interpolates as
  code.
- `printsl`, `eprint` and `eprintsl`: `print` on the same line (no
  newline), to standard error, and both. Unlike `debug`, `eprint` and
  `eprintsl` stay in a release build.
- `copy(x)` and `deepcopy(x)`: a shallow and a deep copy of any value,
  as Python's `copy.copy` and `copy.deepcopy`, built in. `copy` makes a
  new array, DynArray, MutMap, view, mutable struct or object holding the
  same parts; `deepcopy` one sharing nothing writable with the original,
  keeping what it shares and its cycles. An object copies as the class
  it is, private fields included. Functions are shared; `deepcopy`
  refuses a pointer, at compile time where it can see one and at run
  time where a class of another module holds one. Both need the type to
  be known at the call (PYKING.md, "Copying").
- Classes across modules: `public class`, `public abstract class` and
  `public interface` export a class or an interface, which another
  module may use, implement and extend -- constructors and methods with
  defaults and named arguments, `super`, overrides, class patterns,
  `eq`, `show` and copies, on every target. A public class builds on
  public classes and interfaces only, and its members that are not
  `private` name public types (PYKING.md, "Classes across modules").
- An object stands where its supertype is written inside a datatype's
  constructor too: a function returning `Result(Shape, String)` may end
  in `Ok(Square(2))` or `return` it, and an argument or a binding
  written as such a type takes one (PYKING.md, "Where an object is seen
  as a supertype").
- The language server's signature help covers a class's constructor,
  outside the class without its `private` parameters.

### Changed

- A header field written `private` is a constructor parameter only the
  class's own methods give: everywhere else -- other functions, other
  modules, a class below it and its `extends` -- it takes its default,
  which it therefore has, and it comes after the header's other fields.
  A class can then keep a promise about what it holds, every object
  being made by its own methods (design/immutable_classes.md, §7). A
  class pattern outside the class writes `_` for a private field, and
  printing an object writes one as `_` -- `Account("ada", _)`; the REPL's
  echo and the debugger still show every field.
- A method or a field of a class, or a field of a struct or a datatype,
  named as Python names its special ones (`__del__`, `__init__`,
  `__eq__`) is refused: on Python alone it took Python's meaning --
  `__del__` ran when the object was collected, and a field `__init__`
  replaced the constructor.
- A class's header parameter named as a field it inherits is refused
  where its `extends` does not pass it on as it is: `class B(m: Int, n:
  Int) extends A(5)` silently dropped the `n` it was given.

- The website's documentation is reorganized (design/website.md).
  Getting started is three pages: "Pyking in 20 minutes", a tour of the
  language, its three modes (`use mutation`, `use objects`) and its
  tools; "Setting up Pyking", installing and editor support; and
  "Debugging", `debug`, the playground's Debug tab and `pyk dap`.
  Documentation lists the tools (Editors, and new pages for the
  Playground, Notebooks, the command line, the REPL and the compiler
  targets, and Code on slides), then the language (the Language
  reference, a new "Pyking vs. other languages" comparing Pyking with
  Python, JavaScript, C, Java and OCaml and showing what the compiler
  writes for each, and the Grammar), then tinyweb. The old Getting
  started pages redirect to their new places.
- The website's left menu has two levels and no more: main pages in
  bold, and a main page's own pages (the Language reference's pages,
  tinyweb's other languages) smaller under it. A sub-page's headings
  are no longer listed in the menu.
- PYKING.md is reorganized into the parts the Language reference shows
  as pages -- Overview, Programs, modes and `use`, Values, Operators and
  expressions, Names, Mutable state, Functions, Control flow,
  Collections, Datatypes, Objects, Types, Overloading and implicits,
  Modules, Builtins and I/O, Warnings -- each opening with when it is
  available and how it compares with Python, and the Grammar a part of
  its own, with the lexical structure, the syntax each `use` allows and
  a comparison with Python's. No section's text was dropped. It is
  still the one source of the language's documentation:
  `tools/help/help.py` splits it into the pages.

### Fixed

- The grammar's `use` line names `pointers` as well as `mutation` and
  `objects`.
- A class of the same name in two modules was one class to the
  interpreter: each module's code now makes and calls its own.
- A method override's call leaving out an argument is given the default
  written where the method is first declared, rather than refused.
- C: a datatype and a mutable struct holding each other (`Link` and
  `Node` of a linked list) compiled to struct definitions in the wrong
  order when the datatype was used first.
- OCaml: `same` on two objects seen at related types (a `Square` and a
  `Shape`) and a class member named after an OCaml keyword (`begin`)
  compiled to code OCaml refused.
- OCaml: a `match` inside the arm of a class pattern that binds a field
  took the outer match's later arms as its own, which OCaml refused or
  ran wrongly.
- The language server's hover on a construction whose default is filled
  in named the def holding the default rather than the value made.

## [0.1.11] - 2026-11-14

### Added

- tinyweb: `bitmap.load_bitmap(name, on_load)` reads a picture's pixels
  into a new bitmap, which `on_load` is handed once they have arrived,
  and `bitmap.size(b)` is a bitmap's width and height. The page decodes
  the picture, so any format the browser shows will do -- PNG, JPG, GIF,
  WebP -- with no decoder in any host, on every target
  (docs/libraries.md, "Bitmaps").

### Changed

- An empty array, DynArray, MutMap or `mutable struct` whose element
  type nothing decides is no longer refused: `x = array([])` followed
  by `print(x)` is a whole program, and `x` is `Array(a)`, as `xs = []`
  is `[a]`. It is still one store of one type, so the first use that
  decides the type decides it everywhere. Every backend compiles it: C,
  Java and OCaml, which have to name the type, are given `Int`, which
  no program can tell apart (PYKING.md, "Arrays").
- `var count := 0` declares a variable as `var count = 0` does: `:=` is
  what every later write uses, and it is an easy slip to make here too.
- The Editors page, and the VS Code extension's README, say how to put
  the `code` command (and Cursor's `cursor`) on the command line on
  macOS, Windows and Linux, and when an install leaves it off.

### Fixed

- `v.push(x)` on a DynArray -- or `a.len` on an array, `m.has(k)` on a
  MutMap, any `.name` on a value with no fields -- stopped the compiler
  with `Fatal error: exception Not_found` before the program ran. It is
  a type error now, at the `.name`, giving the call to write instead:
  `DynArray(Int) has no methods or fields, so '.push' means nothing
  here: 'push' is a function, and the value is its first argument, as
  in 'push(x1, y)'`.
- A binding annotated with a type variable no enclosing `def` holds was
  refused against a value that fits it, with a message naming the same
  type twice: `xs: [a] = []`, `n: Option(a) = None` and `f: (a) -> a =
  lam x. x` were "annotated all a. [a], but its value has type [a]". So
  was the output of `-t pyking` for any program with an `xs = []`
  nothing decided, which it writes back as `xs: [a] = []`. Such a
  variable now says the value does not decide that type: a value that
  does, `x: a = 5`, is refused, naming the annotation as written.
- `xs = []` at the top level, never given an element type, compiled to
  Java that did not compile (a type variable `A` with nothing declaring
  it), as `array([])` inside a `def` did.
- A `var` written wrongly -- `var count: Int = 0`, `var count`, `var
  (a, b) = ...`, `var a, b = ...`, `var count += 1`, `var count == 0`,
  `var 3 = 4` -- was "unexpected token in expression" at `var`. Each now
  says what is wrong at the token that is, and how the declaration is
  written. A `var` with its name on the next line is refused rather
  than read as one declaration.
- A lambda whose body starts with a submodule reached through an
  import's alias, `lam k. bitmap.size(k)` after `import tinyweb.bitmap
  as bitmap`, was refused as naming no module: the dot ending the
  binders was read as part of the path.

## [0.1.10] - 2026-11-10

### Added

- Notebooks: an ```` ```example task_name = name ```` block shows what a
  named task's solution does with the block's text as stdin, and
  `args = "..."` as its arguments: the args and stdin, then what it
  printed (`output = stdout`, the default), what it drew with tinyweb
  (`output = image`), or both (`output = stdout,image`), each with a
  copy button. Test mode checks the solution runs on it; `--to-json`
  writes it as an `example` block (docs/notebook.md, "Examples").

### Changed

- A struct whose fields are written in place is declared `mutable
  struct`, not `var struct` (PYKING.md, "Mutable structs"). `mutable` is
  a new keyword, so it is no longer a name a program may bind. The old
  spelling is refused with a hint to write `mutable struct`, as is
  `mutable` before anything but `struct`; a `mutable datatype` is
  refused as `var datatype` was.

## [0.1.9] - 2026-11-09

### Added

- Notebooks: a copy to clipboard button on every code cell, static code
  block, stdin field and stdin/stdout box, in its top right corner
  (docs/notebook.md).

- One way to make and convert every collection, `fmap` and the folds,
  an immutable `Map`, and `Result` (PYKING.md, "Making and converting
  collections", "fmap and the folds", "Maps", "Result";
  design/plan_collections.md). `list(xs)`, `list(n, v)` and `list_init`
  join `array`/`array_init`, as do `dynarray(n, v)`, `dynarray_init`,
  `map_init` and `mutmap_init`, and each constructor of one argument
  converts another collection: `list(array(3, "a"))`, `array("abc")`,
  `mutmap(m)`. `fmap`, `filter`, `foldl`, `foldr`, `any` and `all` take a
  list, an array, a DynArray, a view, a Map or a MutMap (its values), an
  Option or a Result, function first, and answer a new collection of
  the kind given; they are written in Pyking in the new lib/prelude,
  imported into a module that calls one, so a module's own `map` or
  `filter` still means itself. `Map(K, V)` keeps its keys' order, is
  made by `map(...)` with no `use mutation`, is read as a MutMap is and
  compared by its entries with `==`; lib/map's `insert`, `remove`,
  `insert_with`, `alter`, `union`, ... answer a new Map. `Result(t, e)`
  is `Ok(value)` or `Error(error)`, builtin from lib/result as Option is
  from lib/option, with Rust's functions (`and_then`, `map_error`,
  `unwrap_or`, `all_ok`, ...). New libraries lib/list (`take`, `zip`,
  `chunks`, `find`, `partition`, `unique`, `group`, `sum`, `maximum`,
  `sort`, `sort_by`, `sort_on`, ... with Haskell's names), lib/map and
  lib/mutmap; lib/option gains Rust's `unwrap_or`, `and_then`,
  `or_else`, `zip`, `flatten`, `unwrap`, `expect`, `all_some` and
  `values`; lib/array and lib/dynarray gain lib/list's searching and
  counting functions, `sort_by`, `sort_on`, `map_in_place`, `sorted`
  and `reversed`, and lib/dynarray `truncate`, `retain` and `append`.
  The builtin `panic(message)` stops a program with a runtime error.
  A lambda argument is checked after a call's other arguments, so
  `fmap(lam p. p.name, people)` knows `p` from the list, and a lambda's
  body may settle which overloaded definition a call means; a binding's
  annotation inside a generic body may name the body's type variables.
  The language server, VS Code and Emacs know the new names.
- Classes and interfaces, under `use objects` (PYKING.md, "Classes and
  interfaces"; design/plan-objects.md). A `class` declares its fields
  in its header -- its constructor's parameters -- and in its body,
  methods with an explicit `self` and their types written, `private`
  members, and `eq` and `show`, which `==` and printing use. An
  `interface` declares signatures and defaults; a class `extends` one
  parent (its constructor's arguments in the header) and `implements`
  any number of interfaces, `override` is written, `super.m()` calls the
  inherited body, and an `abstract class` has `abstract def`s. Objects
  are shared and dispatch is dynamic. An object is seen as a supertype
  where a type is written -- an annotation, a parameter, a result, a
  field, a list or `if` there -- and nowhere else; `case Square(side):`
  and `case c: Circle:` test an object's class. Every target compiles
  them: Python and JavaScript classes, Java nested classes and
  interfaces, OCaml class types and immediate objects, C structs with a
  method table, and the interpreter, the REPL and the debugger run
  them. The language server outlines a class's fields and methods and
  completes them after `obj.`; VS Code and Emacs colour the new words
  (`implements`, `override`, `abstract`, `private` are reserved now).
  A generic class is not compiled to C, and a class is used in the
  module declaring it (`public class` is refused for now).
- The playground's Copy for slides works in the compiled code's editor
  too: on its key (Alt+Shift+C, Option+Shift+C on a Mac) and in its
  right-click menu, beside Copy, it copies the selection or all of the
  generated code, coloured as the editor colours it -- by Monaco's
  tokenizer for the target's language, or by the compiler's lexer for
  the `pyking` view. The button copies from the editor last used. The
  browser's compiler gains `pykHighlightSpans`
  (`runtime.highlightSpans`), which colours code already cut into
  spans as `pykHighlight` colours Pyking.

- The website moves an open tab onto a new release by itself. Each
  build has an id, and the runtime and the site's scripts are served
  under `v/<build>/`, so a release gives them new URLs that no cache can
  hold back; `version.json` names the build. The page re-reads it when
  opened, shown or focused and every five minutes, and reloads onto a
  newer build silently, when nothing would be lost: when the tab is
  hidden, or when no program runs or is debugged, no REPL session has
  defined names, and the reader has left it alone for two minutes. Every
  section comes back where it was, and the playground with its program,
  cursor and keyboard, and edited cells with their edits. Hovering the
  playground's version shows the build: "built from 3a4f2c1,
  2026-11-03". `make website-release` keeps the previous build for tabs
  still on it, and waits for `version.json` to name the new one.

### Changed

- Notebooks: a task with `method = git` shows its code and visible stdin
  and runs with ▶ as any task does; only its Submit button gives way to
  "Please submit via your git account".

- `option.or_else(o, f)` takes a function answering an Option, as Rust's
  does; the default value itself is `option.unwrap_or(o, value)`, and an
  old call is refused with that named.
- A key error for a MutMap made by a call is reported at the call, not
  at the binding.

### Fixed

- A comprehension's `if` whose condition's type was still open -- what
  an unannotated parameter's call gives -- was refused; it is unified
  with Bool, as an `if` statement's condition is.
- The interpreter built a comprehension's list in time quadratic in its
  length (a 100000-element one took minutes, and longer in the browser);
  it is linear now.
- Nodes elaborate.ml built in an imported module could share a symbol
  with the importing module's, which made the interpreter run the wrong
  node; they are numbered past every module's now.

- A parameter with no annotation that a body indexes (`xs[i]`), writes
  by index, slices or walks with `for` takes its kind -- a list, an
  array, a DynArray, a view or a String -- from the function's first
  call, rather than being decided a list (or, written, an array) by the
  body. `vec_add(array(...), array(...))` now checks. The element type
  stays generic, so one definition still serves `[Int]` and `[String]`;
  a later call of another kind is refused with the call that fixed it:
  "first's parameter xs was fixed to an array by its first call, at line
  18". Until a call decides it, such a parameter shows as `Indexed(a)`.
- Java: a generic function handed on as a value and called with an
  array (`take = second; take(array([8, 9]))`), and a generic function
  in a list literal (`[ident]`), compile; javac refused both.
- Building the website twice from the same commit makes the same site:
  tinyweb's downloads were zips dated when they were made.
- Stop in a page's cells now also ends a tinyweb page still showing
  under another cell, whose program the restarted worker had already
  ended.
- The playground's Copy for slides pasted into Keynote as a
  black-and-white table for some code, such as a `match` whose `case`
  lines have as many words as each other: Keynote made the table from
  the plain text copied beside the coloured HTML. Copy for slides now
  copies the HTML alone; the plain Copy is there for plain text.


## [0.1.8] - 2026-11-05

### Added

- `make test STOP_AT_ERROR=true` stops at the first failure: the rest
  of that failure's report is printed, the suite is interrupted, no
  later suite runs, and the summary says where it stopped.
  `make test LOG=myfile.log` prints as usual and also writes everything,
  the clean build and every suite, into `myfile.log`. Both work for
  `make stest` and `make quicktest` too, and `make help` lists them.
- Compound assignment under `use mutation` (mutation design, step 1):
  `count += 1` is `count := count + 1`, for `+=`, `-=`, `*=`, `/=`,
  `%=`, `^=`, `&=`, `|=`, `<<=`, `>>=` and `xor=`. It is typed as the
  `:=` it means, so the result must be the variable's own type, and it
  is a statement: `print(count += 1)` is refused. `+=` on a String or a
  list joins and builds a new value. `-t pyking` prints it as written,
  and the playground, `pyk highlight` and VS Code colour it as an
  operator.
- Tuple `:=` under `use mutation` (mutation design, step 2):
  `a, b := b, a` writes several `var`s from one tuple, nested to match
  its shape. The value is worked out once and the names are written
  after it, left to right, so it swaps; each name is a `var`, named
  once. It is how a function updates several variables: return the new
  values and store them with one `:=`.
- A new target, `c23-gc` (alias `c-gc`): C23 linking the
  Boehm–Demers–Weiser garbage collector, bdwgc (mutation design, step
  3). Every String, array and `var struct` it makes, and every String
  the `io`, `fs` and `text` libraries answer, is freed once nothing
  holds it, and every index and array size is checked, as on the other
  targets. bdwgc is a system library (`brew install bdw-gc`, `apt
  install libgc-dev`); `pyk compile --run` finds it with pkg-config or
  in the usual prefixes and builds with `-DPYKING_GC`, which the
  libraries' C files read, and says how to install it where it is
  missing. `make test` and `make quicktest` stop at once when it is
  missing and a suite would build `c23-gc` programs. The Homebrew cask
  depends on it, the `full` Docker image and the Nix package carry it,
  and `tests/gc_strings.pyk` runs a `c23-gc` build that drops over fifty
  MB of Strings within 32 MB. The plain C targets, `c89`, `c99` and
  `c23`, stay without a collector: they allocate with malloc and never
  free, and check no index -- C as a course writes it.
- Arrays under `use mutation` (mutation design, step 4): `Array(T)`, a
  fixed-size store written in place and shared by every name holding
  it. `array(xs)` and `array(n, v)` make one from a list or of one
  value, and `array_init(n, f)` (element i is f(i)) and
  `array_init(n, seed, f)` (unfolding an accumulator) generate one --
  each name is a builtin overload set (`list::array` and `fill::array`;
  `init::array_init` and `unfold::array_init`) whose forms take
  different numbers of arguments. `a[i]` reads, `a[i] := v`, `a[i] += v`
  and `a[i] xor= v` write (array and index first, the index checked
  before the value runs), every index is checked on every target but
  plain C, `len`, `for` and
  comprehensions take arrays, `same(a, b)` is identity, `==` is refused
  with what to write instead, and an array prints as `array([1, 2])`.
  An array binding whose element type nothing decides is refused. The
  new library `lib/array` has `copy`, `to_list`, `fill`, `swap`,
  `reverse`, `concat`, `resize`, `equal` and a stable `sort` with the
  same orderings on every target (Floats with NaN last, Strings by code
  point). A new warning, `shared-fill` (on by default), reports
  `array(n, v)` filling with one array. Every target, the interpreter,
  the REPL, the debugger, the language server's hover and completion,
  `pyk highlight`, the playground and the editors know them.
- Pointers under `use mutation, pointers` (mutation design, step 9):
  `&x` is a `Ptr(T)` to a `var`, an array's or a view's element, a
  `var struct`'s field, or what a pointer points at; `*p` reads it and
  `*p := v` and the compound forms write it. There is no null, no
  arithmetic and no freeing: a pointer that may point nowhere is an
  `Option(Ptr(T))`. `p == q` asks whether two name one place, a pointer
  prints as `Ptr(<what it points at>)`, and a `var` whose address is
  taken lives as long as a pointer to it -- except on plain C, which
  refuses a pointer to a local that would outlive its function, and
  writes every other pointer as C's own. A line starting with `*` or
  `&` starts a statement. `use pointers` without `use mutation` is
  refused, and `use` suggests the feature a misspelled one was meant
  to be. docs/pointers.md is a new guide to them, with their internals.
- `Option(a)`, `Some(value)` and `None` are builtin, from the new
  library lib/option (with `is_some`, `is_none` and `or_else`): a module
  that uses them and declares none of its own has them, as if it began
  `from option import Option`. A program declaring its own Option keeps
  it.
- Slices and views (mutation design, step 8): `s[i:j]` copies elements
  i up to j of a list, a String (by character), an array or a DynArray into a
  new value of its kind, either bound left out for the start or the
  end, and checked (`0 <= i <= j <= len(s)`) on every target but plain
  C. Under `use mutation`, `view(a, i, j)` is a `Slice(T)` sharing
  elements i up to j of an array: reading and writing it reads and
  writes the array, `len`, `for`, comprehensions and `same` take it,
  and it prints as `view([...])`. `copy_into(dst, src)` copies an
  array's or a view's elements over another's, as `memmove` does.
- Structural `==` and `!=` (mutation design, step 7): two lists,
  tuples, structs or datatype values are equal when they are built the
  same way from equal parts, Floats inside by IEEE's rule (`[nan] ==
  [nan]` is false). `==` on a value holding a function, an array, a
  DynArray, a MutMap or a `var struct`, or on a type variable, is refused,
  naming what it holds.
- MutMaps under `use mutation` (mutation design, step 7): `MutMap(K, V)`, a
  map that keeps the order its keys were put in. `mutmap()` and
  `mutmap(pairs)` make one; `d[k]` reads (a missing key is a runtime
  error), `d[k] := v` and the compound forms write; `get`, `has`,
  `remove`, `discard`, `keys`, `values`, `items`, `clear`, `len` and
  `same` are builtins, and a module's own definition or import of one
  of those names wins there. `for k in d` walks the keys in order, and
  adding or removing a key during the walk is a runtime error. A key's
  type is one whose values never change and equal themselves -- no
  Float, function or mutable value -- which the checker says when it is
  not. A MutMap prints as `mutmap([(k, v), ...])`.
- DynArrays under `use mutation` (mutation design, step 6): `DynArray(T)`, an
  array that grows, for building a collection in linear time. `dynarray()`
  and `dynarray(xs)` make one; the builtins `push`, `pop`, `insert`,
  `remove` and `clear` change it; `v[i]`, `v[i] := x`, the compound
  writes, `len`, `same` and comprehensions are an array's; a `for` walks
  it while its index is below the length the DynArray has at that turn. An
  index outside one and `pop` of an empty one are runtime errors on
  every target but plain C. A module's own definition or import named
  `push`, `pop`, `insert`, `remove`, `clear` or `same` means itself
  there, so existing programs and libraries (tinyweb's `push`) keep
  their names. The new library `lib/dynarray` has `copy`, `to_list`,
  `to_array`, `from_array`, `extend`, `reverse`, `equal` and `sort`.
- Mutable structs under `use mutation` (mutation design, step 5): `var
  struct Point(x: Int, y: Int = 0)` declares a struct whose fields are
  written in place, `p.x := 1`, `ps[i].x += 2`, `get().n -= 1` and every
  compound form, the owner worked out once and before the value. Its
  values are shared by every name, parameter, element and field holding
  one, and whether a field may be written is its type's question, not
  the name's: `p = Point(1, 2)` and then `p.x := 3` writes. `same(p, q)`
  asks whether two are one; `==` is refused, with what to write instead.
  A `..` update makes a new struct, a pattern reads the fields as they
  are, and a `var struct` may hold its own type through a datatype,
  which builds linked lists and graphs. Printing is cycle-safe on every
  target: a struct or array met again inside itself prints `...`, a
  shared one prints in full each time. Writing a plain struct's field is
  refused with how to build a changed copy; a `var struct` with no
  fields, one in a block and `var datatype` are refused; making a `var
  struct` needs `use mutation` wherever it was declared, and one whose
  type parameter nothing decides is refused at its binding. Every
  target, the interpreter, the REPL, the debugger and the language
  server know them. docs/mutation.md is a new guide to all of the
  mutation features, with their internals.

- Warnings: what a program that checks may still have wrong, reported
  without stopping it. An `=` binding nothing in its scope uses
  (`Unused binding 'x', bound on line 3: it is never used in its
  scope.`), a `def` never called or passed on (`Function 'helper' is
  defined but never used.`, also when it only calls itself or a group
  only call one another), and a `var` never read. An `=` inside a block
  that shadows a name bound outside it, and is then never used, gets
  the hint an update written without `var` deserves: `Did you try to
  update x as a variable? Name x is bound on line 1, but is not defined
  as a mutable variable. The declaration on line 3 is shadowing x, and
  then never used in the scope.` Unused pattern variables, parameters
  and loop variables are reported under their own flags, off by
  default. A name starting with `_` and a module's public names are
  never reported, nor is a library's module. Flags as GCC has them,
  applied in order: `-W<name>` and `-Wno-<name>` for `unused-binding`,
  `unused-function`, `unused-var`, `shadowed-update`,
  `unused-pattern-var`, `unused-parameter` and `unused-loop-var`;
  `-Wall`; `-w`; `-Werror`, which makes every warning an error and
  stops the program before it runs; `-Werror=<name>` and
  `-Wno-error=<name>`. `pyk --help` lists them. For `pyk <file>`, `pyk
  compile`, the REPL (an entry's top-level names excepted), `pyk lsp`
  (warning diagnostics with the flag as the code, faded names, a quick
  fix adding `_`, and a `warnings` setting), `pyk dap` (on the debug
  console, and a `warnings` launch argument), the playground (a new
  Warnings settings tab naming each flag and what it means, with
  warnings in the output, the REPL tab, the Debug tab and under the
  source), the notebook (`pyk notebook -Wall`) and the VS Code
  extension (`pyking.warnings`). A new suite, `tests/test_warnings.py`.
- `break x` and `continue x`: a jump may carry the accumulator it
  leaves with. `break x` ends the loop worth `x`, and `continue x`
  starts the next turn with `x` (and, on the last turn of a
  `for`/`while`, leaves the loop worth `x`). The value has the
  accumulator's type (`this loop carries Int, but this 'break' gives it
  String`) and is written like the header's initializer, so a tuple
  needs no parentheses (`break n, acc`). A loop carrying nothing --
  `loop:`, or a plain `for`/`while` -- takes no value (`this loop
  carries nothing, so 'break' takes no value`). A bare `break` and
  `continue` work as before. On every target, in the REPL, the language
  server and the debugger.
- `pyk highlight FILE`: Pyking code coloured as the playground colours
  it, for slides that keep their colours and stay text a reader can
  copy out of the exported PDF. HTML with every style inline (the
  default), RTF (`--rtf`) or plain text (`--text`), with `--theme
  light|dark`, `--font` (default Menlo), `--size PT`, `--background
  none|theme|#rrggbb`, `--spaces indent|all|none` and `-o FILE`.
  Indentation is written as non-breaking spaces by default, so code
  copied out of a PDF keeps its blocks. The colours come from the
  compiler's own lexer, a line at a time, so a fragment highlights too.
  A notebook (`.md` or `.json`) gives every pyking block, numbered from
  1: `--notebook split` (the default) writes one file per block, `page`
  every block in one, and `whole` the notebook with its prose rendered
  as the notebook page renders it (HTML needs node); `--block N` picks
  one, and `--output-dir DIR` says where split writes. The browser
  runtime has the same as `runtime.highlight(source, options)`.
- Pyking reads a non-breaking space (U+00A0) as a space wherever a space
  may stand, indentation included, where it counts as one; inside a
  string or a comment it is kept as written. So is it in the REPL and
  the language server.
- Playground: **Copy for slides** copies the editor's selection, or the
  whole program, as coloured HTML and plain text, to paste into
  Keynote, PowerPoint or Google Slides. It is in the editor's
  right-click menu and on Alt+Shift+C (Option+Shift+C on a Mac); a
  button above the editor can be switched on in the settings. Its
  options -- light or dark colours, font, size, background, and spaces
  (non-breaking for indentation by default, every space, or none) --
  are in the settings, with a live preview.
- Playground: every key the playground adds can be changed in the
  settings: Run, Copy for slides, the debugger's seven actions, and the
  REPL's submit, new line, previous, next and complete, each with a
  reset, and all at once. Debugger keys saved before are carried over.
- Playground: the settings are in five tabs: Appearance, Running,
  Debugger, Copy for slides and Keys.
- A new test suite, `highlight`, which also checks that its colours are
  the playground's.
- Notebook tasks take an ```` ```ignore-chars chars = " ," ```` block:
  on each line, of the answer's output or the solution's, that one of
  its patterns matches (`*` for any text), every character in `chars`
  is removed before the lines are compared, and before the other rules
  see them. Several blocks may apply to one line. In the page,
  `--to-json` and nbverify (its `ignore_chars` param), and the result
  diff shows lines that differ only in those characters in yellow.
- A notebook solution takes `run_on_submit = true`, which makes Submit
  run the answer in its cell first, for the reader to see and hear,
  before checking it. Without it (`false`, the default) Submit only
  checks the answer quietly, where before it always ran it in its cell
  first. In `pyk notebook --to-json` and its schema too.
- Notebook tasks take a ```` ```compare-until events = N ```` block,
  for a program that never ends, such as a beat played forever. Its
  lines are patterns of tinyweb's log (`sdelay*`), and every run that
  checks the task -- Submit's run in the cell, the quiet runs of the
  answer and the solution, test mode and nbverify -- stops right after
  the log has had N lines matching any of them. What it printed, drew
  and wrote up to there is compared, as a run that ended with status
  0. In `pyk notebook --to-json` and its schema (`compare_until`), and
  in nbverify (`run --until N --until-match PATTERN`).
- Notebook tasks take an ```` ```optional-last ```` block, whose lines
  may end the answer's output or the solution's though the other does
  not end with them (before the `splash` that ends a tinyweb log), each
  line at most once, and
  an ```` ```any-order ```` block, whose `ANY:` lines may come in any
  order between the lines its `BETWEEN:` lines match. Their patterns are written as the output writes a line, with
  `*` for any text: `sdelay*`, `play "kick*`. Like diff-allowed, they
  apply to what is printed, what `debug` writes and tinyweb's log, in
  the page, `--to-json` and nbverify, and the result diff shows what
  they excuse in yellow.

- Error messages say what was most likely meant. An unbound name close
  to one in scope or to a keyword names it (`unbound name 'nmae': did
  you mean 'name'?`, `did you mean the keyword 'break'?`), and so does
  an unknown constructor (`True`: `Did you mean the keyword 'true'?`).
  A misspelled keyword before an expression (`returns name + "!"`) is
  no longer only "each statement must start on a new line": it says
  `'returns' is not a keyword: did you mean 'return'?`, and a lone name
  before an expression is told how to call it (`prnt "hi"`: `Did you
  mean 'print'? To call it, write print("hi")`). `=` in an `if`,
  `else if` or `while` condition asks `did you mean '=='?`. A loop
  carrying a value whose body ends in an `if` with no `else` points at
  that `if` and says the body can reach its end without a `continue` or
  a `break`, rather than that the body ends in `()`. One edit-distance
  rule, `src/suggest.ml`, decides what is close for the parser, the
  checker and the language server's quick fix.

- Completion after `import` and `from` offers only modules -- the
  standard library's, those in the library directories and the files
  beside the program -- in the editor, the playground and the REPL,
  rather than every keyword and name containing what was typed.

### Changed

- An `if` or a `match` whose value nothing uses no longer needs its
  branches to have one type: one with a statement after it, or ending a
  loop that carries nothing, a branch of such an `if`, or the program.
  `if c: tw.rect(...) else: loop ...` before a `continue` was refused
  with "the branches of this 'if' have different types: Int and ()".
  Where the value is used -- bound, or ending a function or a loop body
  that carries a value -- the branches must still agree, and the error
  now says why.

- Notebook: a cell's stdin field is as tall as its input, one line for
  each line up to eight, and scrolls beyond that; before, it was always
  two lines. It follows what the reader types.

- A notebook cell no longer echoes the line `io.read_line` reads after
  a prompt; only what the program writes is shown under it.

### Fixed

- Notebook: a task's diff-allowed (and optional-last, any-order and
  ignore-chars) blocks now apply when test mode and teacher mode check
  a solution against its stdout and stderr blocks, so those blocks may
  give numbers rounded (`area = 12.57` for `12.56636` under
  `area = [+/-0.23]`); before, they were compared exactly. A task without
  a solution may now have these blocks too, loosening how an answer is
  compared with its stdout block. A `[+/-N]` may write N with no digit
  before the point (`[+/-.3]`), as well as `[+/-2]`, `[+/-1.3]` and
  `[+/-0.3]`, in the notebook and in nbverify. tests/notebook/tolerance.md
  covers whole numbers and decimals.

- In the playground, hovering over an error showed its message twice,
  with a line between: Run marked the error the language server had
  already marked. Run's marker now steps aside where the language
  server has one.
- The website threw away whatever a section was in the middle of when
  another section was opened: the playground's program, compiled code,
  page, REPL session and debugger, and the library page being read and
  where it was scrolled to. Every section -- the start page, Install,
  Getting started, Documentation, Libraries, the Playground -- is now
  kept open as it was left, and its tab in the header shows it again
  exactly so (`tools/site/public/site/shell.js`); the address bar, the
  title, Back and the theme follow. A tinyweb program's page in a
  hidden section holds its frames, clock and sound until it is shown
  again. A page opened with `?noshell` is a page on its own.
- The playground also keeps what can be written down -- the program,
  where the cursor was, the example, target and tab chosen, the output,
  the last run's input and the REPL's history -- for as long as the
  browser tab lives, and finds it again after a reload, on the website
  and in `pyk playground`. A `#code=` link's program still opens in its
  place.
- JavaScript (node, web): a loop with both a `while` clause and a
  function written in its body failed with "is not defined", since the
  test read the accumulator before the turn had declared it. The test
  is now asked inside the turn.
- A notebook cell run right after the page opened, or right after its
  code changed, got no standard input or arguments, since the page
  had not yet found out that the program reads them. A run now waits
  for that.
- A tinyweb page closed while its sound was starting or resuming (a
  new run, Stop, or leaving the page) no longer leaves an uncaught
  "AudioContext closed before a pending resume() could complete" error
  in the browser.

## [0.1.7] - 2026-10-28

### Added

- A `Char` type: `'a'` is one character -- one Unicode code point --
  with the escapes a String has, `'\0'` among them. `s[i]` is a
  String's character at position `i`, `for c in s` and comprehensions
  walk a String's characters, `==` and `<` compare Chars by code point,
  and `case 'a':` matches one. `string`, `int`, `float` and `bool` take
  a Char, and the new builtin `char(x)` makes one from an Int code
  point, a String or a Char. On every target, the REPL, the debugger,
  the language server and the editor grammars.
- `text.chars(s)` and `text.from_chars(cs)`.

### Removed

- The tutorial notebook, and with it `make notebook`; packages no
  longer ship it.

### Changed

- **A String is written in double quotes only.** `'hello'` is now an
  error saying so; every program, notebook and document in the
  repository was rewritten.
- A String inside a list, a tuple or a datatype's value prints in double
  quotes (`["hi"]`), and a Char there in single quotes (`['a']`).
- `len` of a String counts characters (code points) on every target;
  JavaScript, Java, OCaml, C and the interpreter counted UTF-8 bytes.
- `text.char_at` answers a Char (`'\0'` outside the string),
  `text.code` takes a Char, and `text.from_code` answers one.
- In a notebook cell on a Mac, Control+Enter runs the cell and stays in
  it, as Command+Enter does, the same as in the playground.
- A notebook's Submit first runs the answer in its cell, as Run does,
  and checks it once that run has finished; a Stop meanwhile calls the
  submission off without using an attempt.
- A notebook answer that runs but does something else now says "Not
  completely correct. Please look at the result diff to see what was
  expected and what your program did.", with **See result diff** in the
  red box under it, instead of the expected and got output.
- The result diff shows the pictures only where either program drew
  something, tinyweb's commands only where either sent any, and
  standard output only where either printed any.

### Fixed

- A string pattern with a non-ASCII prefix or suffix (`case "å" + rest:`)
  cut the wrong number of characters off on Python, JavaScript and Java.
- A notebook answer or solution that calls `tinyweb.sdelay` no longer
  times out when it is checked: the check run does not wait, and its
  tinyweb log says where each `sdelay` would have ended.
- A notebook's "See result diff" no longer plays the sounds of the
  programs it compares: their pages there are silent pictures.

## [0.1.6] - 2026-10-26

### Added

- `use` lines, which turn a part of the language on for one module
  (design/steps.md, step 1): `use mutation` turns on `var` and `:=`, and
  `use objects` is reserved. A construct of a feature the module has not
  turned on is parsed as usual and refused as a syntax error naming the
  `use` line; importing a module never turns a feature on. A `use` typed
  in the REPL holds for the session, and `pyk repl --use mutation`
  starts one with it on. `-t pyking` writes the `use` lines back.
- Operators (design/steps.md, step 2): `and`, `or` and `not`, also
  spelled `&&`, `||` and `!`, on Bools and short-circuiting; `!=`; `%`,
  the remainder, truncating as `/` does; `^`, the power; the bitwise
  operators `&`, `|`, `xor`, `~`, `<<` and `>>`, with `and`, `or` and
  `not` bitwise on two Ints; `xor` on two Bools is true where exactly
  one of them is. Python's precedence, and comparisons do not
  chain.
- List indexing, `xs[i]`.
- The language server offers a quick fix for each new refusal: `+` for
  `++`, `^` for `**`, `and` for `&` on Bools and the like, and the
  `use mutation` line a `var` needs.
- `tinyweb.sdelay(time)`: the program waits until the page's audio
  clock is `time` after the last `sdelay` ended (after now, for the
  first), so a loop of them keeps in time with the sound and does not
  drift; one that fell behind goes on at once and counts from then. A
  sound started after it with no `at` starts exactly at its end, what is
  drawn after it shows then, and the page's events -- a click, a frame
  -- still arrive while the program waits. Works on every native
  target, the interpreter, the REPL, iweb, the playground (the debugger
  included) and notebooks; the compiler refuses it for `web`, which
  cannot wait. A library's browser implementation can now mark a
  function `// unavailable NAME: WHY`, which the web target refuses
  where it is called.
- Hover in the language server, inside a function nothing calls, says
  that its types are not inferred until it is called; while the program
  has a type error, it says that instead of showing nothing.
- `use`, `lam`, `and`, `or`, `not` and `xor` are keywords, and `class`,
  `interface`, `extends`, `self` and `super` are reserved.

- Notebooks: `max_calls = (N,name)` on a task, several as `(2,rect)
  (1,circle)`: an answer may write `name` at most N times, outside
  comments and strings, or Submit refuses it before running it. Test
  mode checks the solution against it, and nbverify grades it too
  (`max_calls` param; `nbverify.py run` adds the program's source to its
  trailer).
- Notebooks: ```` ```pyking practice ````, a task that gives no points,
  titled "Practice".

### Changed

- `var` and `:=` need `use mutation` at the top of the module.
- `+` joins two Strings or two lists, as it adds two numbers, every
  operand of one type; `++` is refused with a message saying so. A `+`
  whose operands nothing has decided waits for the use that decides it,
  and adds two Ints where nothing does.
- Lambdas are written `lam x. x + 1` and `lam (x, y). x + y`; `=>` is
  refused with a message saying so.
- `**` is refused, with `^` named as the power.
- tinyweb on node serves its page from a worker thread, so the page is
  answered while the program waits in `sdelay`; the address is printed
  as `web_init` returns, before what the program prints after it.
- The language server no longer writes inferred types into the text
  (inlay hints), and the `inlayHints` setting is gone; hover shows the
  types.

- Notebooks: ```` ```pyking exercise ```` is now ```` ```pyking task ````
  (or `practice`), and the old word is refused; the page, test mode,
  the JSON (`"type": "task"`, `"practice"`), nbverify (`kind = "task"`,
  `task-N`, `practice-N`) and the docs say "task". Whether a task is
  titled "Practice" no longer depends on its points.

- tinyweb: drawing a picture that is still loading waits for it. The
  page holds that `image` and everything after it until the picture has
  loaded, so a program can load and draw a picture at its top level, and
  draw over it, without `on_frame`.


## [0.1.5] - 2026-10-24

### Added

- `nbverify.py try FILE`: runs and verifies an answer on the test file
  read on standard input, so `nbverify.py paramdata BOOK --name N --case
  1 | nbverify.py try FILE` grades one test without the autograder;
  `try --json` prints the run the verifier reads instead.
  nbverify's list params are written as JSON in a string, never a TOML
  list.
- Notebooks as JSON: `pyk notebook book.md --to-json` writes the
  notebook as structured JSON, `pyk notebook book.json --to-markdown`
  writes it back as the same Markdown, byte for byte, and `pyk notebook
  --json-schema` writes the JSON Schema it follows (`-o` names the file,
  `-o -` prints it). `pyk notebook book.json` serves and tests a
  notebook's JSON as the Markdown it stands for. See docs/notebook.md.
- `name = "..."` on a notebook exercise or quiz, and an ```` ```events ````
  block in a test: tinyweb events delivered once the program's top level
  has ended, by Submit, test mode and nbverify alike.
- `tools/nbverify/nbverify.py`: grades a notebook's exercises and
  quizzes as an ID2202 autograder verifier, with `paramschema`,
  `paramdata` (each test's options, from the notebook and a run of its
  solution) and `run` (a test's command). A quiz is answered by a program
  printing the alternatives chosen, `print([1, 3])`.
- docs/notebook.md: everything a notebook can hold, with examples.
- Test suites `nbjson` and `nbverify`, over the notebooks in
  tests/nbjson/ and the student solutions in tests/nbverify/.

- Notebook exercises: `method = git` for an exercise answered elsewhere
  (a note in place of the code box, not graded in the page);
  `lines_per_multi_input = N` on a stdin block, a test for every N
  lines; `save_canvas` and `file` on a solution, whose tinyweb canvas is
  made into a PNG when the page opens, shown wherever the text names
  the file and saved beside the notebook by `pyk notebook`; and, after
  a failed Submit, "See result diff": the first test that did not match,
  its input, both pictures and a side-by-side diff of what each printed
  and drew. Submit now compares what tinyweb draws as well. A
  `diff-allowed` block under an exercise lets numbers differ: each line
  is a pattern whose `[+/-N]` stands for a number allowed to be N, a
  whole number or a decimal, from the solution's.
- Structs: `struct Point(x: Int, y = 78)` declares a datatype of one
  constructor named as the type is, its fields on the line or on
  indented lines under `struct Point:`, with type parameters written
  `struct Pair(a, b):` or taken from the fields' type variables.
  `struct` is now a keyword.
- Updates: `Point(x = 5, ..p)` builds a value of a datatype of one
  constructor taking every field not written from `p`.
- A field's default may be any expression without its type written:
  the field takes the default's type.
- The library `text`: length, slicing, characters and code points,
  find, replace, upper and lower case, trim, repeat, split, words,
  join and lines, with positions counted in code points on every
  target.

- Targets `python12`, `node22`, `web2020`, `iweb2020` and `ocaml4.14`.
  A web or iweb target's version is the ECMAScript edition its page is
  written in; node22 writes ES2020 and node24 ES2024.
- `pyk --help` explains what a version counts in each family; `pyk`
  alone lists the unversioned names only.
- Notebook quizzes may hold their question, written before the first
  alternative and shown inside the quiz's box.
- `one_point_correct = true` on a checkbox quiz gives one point for
  each right answer chosen, and none when more are chosen than there
  are right answers; its `points` must be the number of right answers,
  and it is submitted once unless `attempts` says otherwise, without
  showing the attempts left.
- `pyk notebook` reloads the page when its file changes, scrolled where
  it was.
- In teacher mode the notebook runs what `--mode test` checks and shows,
  under the rules, each exercise, each quiz and each cell, that it has
  no problems (green) or what they are (red), with a line at the top.
- `pyk dap`, a debugger for editors over the Debug Adapter Protocol:
  breakpoints with conditions, hit counts and log messages, stepping
  over, into and out, pausing, the calls in progress and their
  variables, expressions evaluated where the program stopped, a `var`
  given a new value, a stop on a runtime error, and tinyweb's callbacks.
  The VS Code extension adds a `pyking` debugger, and the website's
  Editors page sets it up in every editor it covers.
- The playground has a Debug tab: breakpoints in the editor's margin,
  Environment (every name the frame sees, in one list), Watch, Call
  stack, Breakpoints and a Console, with Alt+D to start and Alt+S to
  stop, and F8/F10/F11/Shift+F11 and Alt+C/O/I/T for continue and the
  steps, all but stop acting from any tab, each action's keys
  changeable in the settings. Debug with no breakpoint stops at the
  first statement, and loading an example removes the breakpoints.
- The language server answers signature help, references, document
  highlights, rename, inlay hints with the inferred types, folding
  ranges, semantic tokens, and quick fixes for `+`/`++`, a misspelt
  name and an annotation that disagrees with its value; the playground's
  editor shows them all.
- The `dap` test suite, the tenth of `make test`.
- tinyweb sound and music (step 3 of design/plan-tinyweb.md), in the
  submodule `tinyweb.sound`: voices (`start`, `stop`, `fade`,
  `stop_all`) with the settings of a `sound.Voice`, `master_volume`,
  tones, notes by name (`note`, `rate_of`), a beat scheduled ahead
  (`tempo`, `swing`, `on_beat`, `beat`, `latency`), `pause` and
  `resume`, channels with volume, pan, echo, reverb and a low-pass
  filter (`channel_style`), listening (`listen`, `level`, `band`,
  `bands`, `wave`) and rendering into a WAV file (`render_wav`); `play`
  takes a pan and a voice, and a reversed sample.
- tinyweb timers (`after`, `every`, `cancel`), changing the page
  (`set_text`, `show`, `hide`, `enable`, `disable`, `remove`,
  `value_of`), `layout.text_area`, files (`net.save_canvas`,
  `net.download`, `net.file_button`, `net.file_text`) and
  `game.cursor`.
- Three tinyweb examples: a drum pad, a step sequencer and a piano.
- Hexadecimal and binary Int literals, `0xff8800` and `0b0101`, with
  `_` between digits.
- The language server completes a submodule's members after `m.sub.`,
  and offers a module's submodules after `m.`.

### Changed

- Homebrew installs Pyking as a cask instead of a formula, so it needs
  no Command Line Tools: a formula was refused on a macOS newer than the
  installed Command Line Tools ("does not support macOS 27"). The cask
  takes the tree out of quarantine. A formula installed from 0.1.4 or
  earlier is replaced with `brew uninstall pyking && brew install
  pyking-lang/tap/pyking`.
- Nix builds Pyking from source: `tools/packaging/nix/` holds a
  `default.nix` for nixpkgs' `callPackage` and a flake, run at a
  release's tag as `nix run
  'github:pyking-lang/pyking/release-<version>?dir=tools/packaging/nix'`.
  The flake that installed the release's binaries from
  `pyking-lang/pyking-releases` is gone.
- The Docker images run `pyk` through `CMD ["pyk", "repl"]` and have no
  ENTRYPOINT, so a command names `pyk` (`docker run ...
  ghcr.io/pyking-lang/pyking pyk hello.pyk`) and `docker run -it ...
  bash` opens a shell.
- A notebook exercise's `method = code_box` is now `method = inline`;
  `code_box` is refused by test mode.
- tinyweb is divided into submodules: `tinyweb.color`, `tinyweb.sound`,
  `tinyweb.bitmap`, `tinyweb.layout`, `tinyweb.net`, `tinyweb.game` and
  `tinyweb.smooth`, with the page, drawing, widgets, the mouse and the
  keyboard in `tinyweb` itself.
- tinyweb's colours are `color.Color` values (`color.red`,
  `color.hex(0xff8800)`, `color.rgb`, `color.hsl`, ...) everywhere a
  colour was a string, and its gradients the datatype `color.Paint`,
  passed as `paint`; a shape's colours are `fill` and `stroke`, its
  outline's width `width`, and a `tw.Style` given as `style` supplies
  every argument left at its default. Angles are in radians. A point is
  a `tw.Point` (`smooth.Point` between pixels). The mouse functions call
  back with `x` and `y`, `on_mouse` is `on_click`, and `tw.mouse(c)`
  answers a `tw.Pointer`; `set_label` is `set_text`, `set_colors` is
  `set_style`, and a style's `color` is `foreground`, its `border` a
  colour with `border_width`.
- tinyweb's host functions for what step 3 added are generic --
  `command`, `watch` and the reports an event carries -- and
  `play_sample` is gone.
- A notebook exercise's solution is shown to a student (Show a
  solution) only where it says `available = true`; the default is now
  `false`.
- `bitmap.bitmap(width, height, background)`: a bitmap starts as
  `background`, white unless given, where it started black. The host
  function under it is `make_bitmap`, with the background, in every
  implementation.
- `math`'s trigonometry is in radians: `sin`, `cos` and `tan` take an
  angle in radians and `asin`, `acos`, `atan` and `atan2` answer one.
  `to_radians` and `to_degrees` convert, in place of `radians` and
  `degrees`, and the `_rad` twins are gone.
- A notebook quiz's button is Submit, and the rule under its question
  is dark grey at the question's size.
- An unversioned target name now means its family's default rather than
  its latest: `python` is `python12` (also the default target), `node`
  `node22`, `web` `web2020`, `iweb` `iweb2020`, `c` `c99`, `java`
  `java21`, `ocaml` `ocaml4.14`.
- `web24` and `iweb24` are now `web2024` and `iweb2024`; the old names
  are refused.
- Python output declares a datatype as frozen dataclasses with a `type`
  alias, and needs Python 3.12.
- A default that is a literal is written at each call that leaves it
  out, rather than generated as a def.
- C compiles a datatype of one constructor as a plain struct, Java as
  its record (or class) alone, and OCaml reads one's field with `let`.

### Fixed

- `tw.label("")` no longer gets the page's own identifier.
- In the browser, a module implemented in JavaScript may answer a whole
  number too wide for a 32-bit Int where a Float is declared, and a
  whole JavaScript number (`-0` too) where an Int is.
- `save_canvas`, `download`, `render_wav`, `pause` and `resume` at a
  served program's top level reach the page, which connects after it.
- JavaScript: `string(f())` is the call's value as text, where it was
  the value itself.
- A program that plays only through `sound.start` or `sound.tone` gets
  tinyweb's splash screen, as one calling `play` does.
- A function whose type is worked out from a call above its `def` sees
  the top-level names bound above that call, where it saw none.
- A datatype named `Effect` compiles on the OCaml targets (`effect` is a
  keyword from OCaml 5.3).
- Java: an `if ... then ... else` statement calling a function in a
  branch may read a `var` the function changes.
- A public struct of a submodule may share its name with one of the
  module's own (`smooth.Point` beside `Point`).
- A page running the compiler (the playground, the notebook, the
  website) no longer loads an older compiler from the browser's cache
  after a new one is published: the manifest is always fetched afresh,
  and the bundle is fetched under its stamp.


## [0.1.4] - 2026-10-18

### Added

- Let expressions: `let x = 78 in x + 1` binds a name, or takes a tuple
  apart (`let (a, b) = pair in a + b`), for its body alone, with an
  optional annotation. `let` is now a keyword.
- Tab completes in the REPL, `pyk repl` and the playground's REPL tab
  alike: one name that fits is completed, several as far as they agree,
  and otherwise they are listed with their types -- what the session
  has bound, the modules it imported (`math.` offers what `math`
  exports), the builtins, the keywords, and the meta-commands after a
  `:`. Tab at the start of a line still indents.
- `pyk <file> -t <target>` compiles the program for that target, builds
  it in `build/` and runs it from there.
- A datatype's constructors may share a line, separated by commas, and
  the first of them may follow the datatype's `:`: `datatype Color:
  Red, Green, Blue`.
- `tinyweb.web_init()`: the port defaults to 0, any free one.
- The playground's Compiled code tab has a Download button: the compiled
  files, each library's implementation and the assets the program names,
  with a Makefile (`make`, `make run`, `make clean`), as one .zip.
- `pyk serve <file>` serves the file's directory and prints a link to
  the file itself.

- A `math` library, on every target: `sin`, `cos`, `tan`, `asin`,
  `acos`, `atan` and `atan2` in degrees, each with a `_rad` twin in
  radians, and `radians`/`degrees`; `sinh`, `cosh`, `tanh`, `exp`,
  `log`, `log2`, `log10`, `sqrt`, `cbrt`, `pow`, `hypot` and
  `distance`; `floor`, `ceil`, `trunc` and `round` answering an Int;
  `abs`, `min`, `max`, `clamp`, `sign` and a floored `mod` for Ints and
  Floats alike; `gcd`, `lcm`, `lerp` and `map_range`; and `pi`, `tau`,
  `e`, `inf`, `nan`, `is_nan` and `is_finite`.
- Algebraic data types: `datatype Tree(a):` with one constructor per
  line, fields that are positional, named or defaulted, constructors
  applied with a call's rules, and `x.field` to read a named field.
  Datatypes cross modules with `public datatype`. Supported on every
  target; C refuses one that holds itself.
- Patterns: constructor patterns with fields by position or by name,
  or-patterns (`case 1 | 2:`), `as` patterns, and guards
  (`case n if n > 0:`).
- design/plan-bootstrap.md: what Pyking still lacks for the compiler to
  be written in it.
- Every target but C compiles everything the type checker accepts.
  Java does it in three shapes -- plain classes for java8, records and
  `instanceof` patterns for java17, records and a pattern `switch` for
  java21 -- with generics, `java.util.List`, closures and a
  `PykRuntime.java` written beside every program. C compiles everything
  that needs no garbage collector: tuples, datatypes that do not hold
  themselves, polymorphic functions (once per type, across modules
  too), nested functions, lambdas and function values handed down, and
  `for x in range(...)`; a list, a datatype holding itself and a closure
  that would outlive its stack frame are refused with the reason.
  JavaScript gains `range`, `len` and `x = if ...`/`x = match ...`;
  OCaml takes a polymorphic parameter, as a record with a polymorphic
  field.
- `sys` on Java answers `args`, `env`, `prog_name` and `prog_path`;
  `time` has Java and C implementations.
- The playground compiles a program that imports, the standard library
  included, showing every module's file.
- `make test` runs every test program on every target. A case leaves a
  target out only through `excluded`, with the reason, and the summary
  lists them; a page's `exited with status N` is read as its exit
  status.
- tinyweb shows a splash screen, `Click to Start` over the dimmed page,
  before the first sound on a page opened from a link: the page a
  program serves, and a `web24` or `iweb24` page. The page waits there
  until the reader clicks or presses a key, and the sound plays then.
  `tinyweb.splash()` shows it, `tinyweb.set_splash(message)` changes what
  it says (`""` turns it off), and a program that can play a sound calls
  `splash()` at the end of its top level without writing it. The
  playground and the notebook never show it.
- tinyweb draws more (step 1 of the plan): `ellipse`, `arc`, `polygon`,
  `path` and `curve`; an outline, its width and transparency on every
  shape, and rounded corners on `rect`; text with a font, an alignment
  and bold; `translate`, `rotate`, `scale`, `push`, `pop` and `reset`;
  pictures with `load_image` and `image` (`ball.png`, `star.png` and
  `tile.png` ship with it); `shadow` and `blend`. Colors come from the
  submodule `tinyweb.colors`: `rgb`, `rgba`, `hsl` and `palette`.
- tinyweb widgets: `checkbox`, `radio`, `choice` (a dropdown),
  `text_input` and `number_input`, with `set_checked` and `set_value`.
- tinyweb draws between pixels: the submodule `tinyweb.smooth` holds the
  shapes with Float coordinates and widths, and `smooth.lines` and
  `smooth.circles` draw thousands in one command.
- tinyweb: `lines`, `bezier`, `erase`, `line_style` (ends, corners and
  dashes), `clip_rect`, `clip_circle` and `clip_polygon`; text with a
  baseline and an outline, and `measure_text`; gradients,
  `colors.linear_gradient`, `colors.radial_gradient` and
  `colors.conic_gradient`, with `colors.stop`.
- tinyweb's mouse and keyboard: `on_press`, `on_release`, `on_move`,
  `on_drag`, `mouse_x`, `mouse_y`, `mouse_down`, `on_key_up` and
  `key_down`.
- tinyweb bitmaps: `bitmap`, `set_pixel`, `get_pixel`, `fill_bitmap`,
  `show_bitmap`, `pixel_color`, `red`, `green` and `blue`.
- tinyweb layout: `row`, `column`, `inside` and `outside`;
  `page_style(align = ...)`, `set_style(weight = ..., height = ...)`,
  and `set_label` changing a button's title.
- `time.local_now()`: the date and the time of day where the program
  runs.
- A `random` library, written in Pyking: `random`, `randint`, `uniform`,
  `choice`, `shuffle` and `seed`, the same numbers on every target for a
  seed.
- Submodules: a definition with a dotted name, `public def
  mymod.foo(x: Int) -> Int`, is `foo` in the submodule `mymod` of its
  file -- deeper ones too, `mymod.another.foo` -- for a `def`, an `=`
  binding, a datatype (its constructors written `shapes.Circle`) and a
  declaration. Another module reaches it as `hello.mymod.foo`, or with
  `from hello import mymod`, `import hello.mymod [as m]` or `from
  hello.mymod import foo`.
- `pyk --tinyweb-log` (and `pyk repl --tinyweb-log`) prints what a
  program sends its tinyweb page, and what the page answers, on stderr
  while the page runs; the playground's Web output tab has the same as a
  "tinyweb log" switch.
- `make quicktest`: a random sample of `make test` (`PERCENT=`, 5 by
  default; `SEED=` repeats a run). Both print a per-target summary at the
  end.

### Changed

- What `make` writes beside `pyk` -- the compiler as JavaScript, the
  plugin interface and the help -- is in `share/` (was `build/`), so a
  program compiled at the root of a checkout no longer replaces it.
  A `build/` that `pyk compile` did not make is refused with the error
  alone, without the usage text.
- `pyk <file> -t web` and `--run` on a page serve it with `pyk serve`
  and no `--port`: the first free port from 8000, or any free port when
  8000..8019 are all taken (was: refused when 8000 was in use).
- Named arguments may be written in any order: `box(depth = 6, width =
  4)`. They are evaluated in the order written, then the defaults of the
  parameters left out.
- `pyk compile` writes everything it generates into `build/`, with a
  Makefile (`make`, `make run`, `make clean`), builds it with the
  target's own tools, and puts only the executable beside `build/` --
  the binary for C and OCaml, a launcher script for Python, Node and
  Java, nothing for a page. `--output` names the executable. A `build/`
  an earlier compile made is replaced, and any other refused.
  `--no-build` writes `build/` and builds nothing. `-t pyking` writes
  its one file as before.
- `--run` on `web24` and `iweb24` prints a link straight to the page.
- The install instructions run `brew update` before `brew install
  pyking-lang/tap/pyking`.

- Every name a program binds -- with `=`, `var` or `def`, a parameter, a
  loop variable, a pattern or an import alias -- starts with a lowercase
  letter or `_`; an uppercase name is always a type or a constructor, so
  `PI = 3.14` is now refused and written `pi = 3.14`.
- The time library's format constants are `time.iso8601_format`,
  `time.date_format`, `time.time_format`, `time.datetime_format` and
  `time.compact_format` (were `ISO8601`, `DATE`, `TIME`, `DATETIME` and
  `COMPACT`).
- A `var` may hold a value of any type -- a String, a tuple, a list, a
  datatype's value or a function -- not only an Int, a Float or a Bool.
- tinyweb names a canvas, button, label, slider and sample by a String
  rather than an Int: its text -- a button's title, a label's text, a
  sample's file name -- or "canvas" or "slider", with a number added
  where the name is taken. The log and `.events` files quote them.
- The playground's Web output tab is empty whenever no program runs.
- A page a program serves plays the sounds the top level played when it
  connects, rather than leaving them out.

- Every `match` must match every value, whether its value is taken or
  not, and every case must be reachable. A refusal names a value no
  case matches. A statement `match` with nothing to do for the rest
  needs `case _: ()`.
- A Python reserved word used as a name is renamed `word_` rather than
  `word2`, so that a public one is imported under the same name.
- `tests/test_cases.toml` has no `targets` lists: a case runs on every
  target unless `excluded` names one with the reason, and `also` adds
  the targets that turn a pass off.

### Fixed

- `-t pyking` prints a call whose named arguments were written out of
  order with `let`s binding them in the order written, `let my2__arg =
  f2() in let my1__arg = f1() in foo(78, my1__arg, my2__arg)`; it
  printed `foo(78, f1(), f2())`, which evaluates them in the wrong
  order. A new test target, `pyking_rerun`, runs the printed program and
  compares its output.
- On a phone, the website's header shows the five sections as a second
  row; before, they were hidden and only the current section's pages
  were reachable.
- In the playground, compiling a program that imports `math` for
  `node24` or `web24` exported its overloaded names unrenamed
  (`int::abs`), and an `iweb24` page of a program importing anything
  but `io` printed nothing.

- In the browser, a NaN or an infinity answered by a module implemented
  in JavaScript reached the interpreter as `()`, and -0.0 as 0.0.
- A C program is linked with `-lm` by `pyk compile --run`.
- The library pages list an overloaded export (`int::abs`).
- The type checker recorded some types inside a polymorphic definition
  at another definition's types -- `[]` in `collect` read `[Int]` --
  since its re-check's metavariables were later solved under the same
  numbers; and a polymorphic def nested in another kept the enclosing
  one's variables unsolved. Both now read back in the definition's own
  variables, and a printed nested type still shows `?` where Pyking
  cannot write one.
- On `ocaml5.5`, a tuple binding with two `_`, `(_, x, _) = t`, compiled
  to OCaml binding `__` twice, which OCaml refuses.
- On `ocaml5.5`, a `return` inside an `if` that was itself inside an
  `if` with no `else`, with statements after it, did not leave the
  function; and a public `def` with a parameter it did not read made a
  warning.
- On `node24` and `web24`, a Float whose shortest digits end exactly
  halfway printed its last digit one higher (`168799237148104.63` for
  `168799237148104.62`), and formatting a Float was slow.
- In the browser -- iweb24, the playground, the notebook -- text with a
  character beyond the first 256, an em dash say, was garbled on its
  way into the interpreter and out of it.
- tinyweb's log rounds a Float that is exactly halfway the same way on
  every host.
- On the C targets, clang (by default on a Mac) fused a multiply and an
  add into one rounding, so a Float could differ from every other
  target in its last digit; generated C now turns that off.
- On `ocaml5.5`, a program using tinyweb failed to build in a directory
  where a program importing `sys` had been compiled before: tinyweb's
  implementation now names OCaml's own `Stdlib.Sys`.
- A submodule's import is found by its row, so a qualified name after
  a comma (`f(a, colors.rgb(...))`) is rewritten too, and the rewrite
  no longer overflows the browser's stack on a long module.

## [0.1.3] - 2026-10-16

### Added

- tinyweb pages have a look of their own, the same in the playground,
  the notebook, the help and on every target: the light look the
  playground's Web output window had. `tw.theme(name)` switches the
  whole page to `"light"`, `"dark"`, `"plain"`, `"paper"` or `"retro"`;
  `page_style`, `button_style`, `label_style`, `slider_style` and
  `canvas_style` change every element of a kind; `set_style` and
  `set_colors` change one element. A new page, Getting started ›
  Styling tinyweb, shows each of them with examples to run.
- Pyking as a Docker image, for x86_64 and arm64:
  `docker run --rm -it -v "$PWD:/work" ghcr.io/pyking-lang/pyking
  hello.pyk`. `ghcr.io/pyking-lang/pyking:full` also holds Python, node,
  gcc, a JDK and OCaml, so `pyk compile --run` runs every target. The
  playground, the notebook and the help can be opened from outside the
  container with `-p 8000:8000 ... playground --port 8000`.
- Pyking as a Nix flake, on Linux and macOS: `nix run
  github:pyking-lang/pyking-releases`, or `nix profile install
  github:pyking-lang/pyking-releases`.
- `make website-release` publishes the website at https://pyking.org/,
  from the GitHub Pages repository `pyking-lang/pyking-lang.github.io`.
- The website's start page has a picture at its top, a python wearing a
  crown, and its example beside the title, dark in both themes, with a
  "Try in playground" button in its corner.
- A playground link may hold a program: `…/playground/#code=…` opens the
  playground with that program in the editor, without running it, and
  **Copy code as link** makes one from what is in the editor.
- `PYKING_WEB_HOST` names the address `pyk notebook`, `pyk playground`,
  `pyk pykhelp` and `pyk serve` listen on, 127.0.0.1 without it;
  `0.0.0.0` listens on every interface.

## [0.1.2] - 2026-10-12

### Added

- `pyk pykhelp` serves the help -- getting started, the language reference
  and the library reference -- with every example runnable, and `make
  pykhelp` opens it (`make help` lists the make targets, as before). The
  playground has it as a fifth tab, Help, with a button copying an
  example into the editor. The website, the Help tab
  and `pyk pykhelp` show the same pages, which `make` generates.
- A function implemented in a target language may be declared with its
  parameters named, `def write(text: String) -> ()`, in place of `def
  write : (String) -> ()`; the standard library now is.
- A REPL in the playground: `pyk repl`'s own session, with its commands
  (`:help`, `:ls`, `:type`, `:edit`, `:ast`, `:tokens`, `:reset`), the
  standard library, a Stop button, Copy from editor (the text marked in
  the editor into the prompt), and the environment as a table below,
  updated after every entry.
- The playground has a light and a dark theme, following the system's
  by default, with a switch in the header and a choice in the settings.
  On the website it follows the site's own switch.
- `pyk example` lists example programs, one per line, and `pyk example
  NAME` saves one in the current directory. The playground's menu,
  now called Examples, offers the same ones, in a checkout and an
  install alike.
- A language server, `pyk lsp`, for every editor that speaks LSP: errors
  as you type, the inferred type on hover, go to definition (into
  imported modules and the standard library), an outline and
  completion. It is part of `pyk`, so nothing else is installed.
  Options `--stdio`, `-L`, `--log FILE`; settings `libPath` and
  `diagnostics` (`change` or `save`).
- A VS Code and Cursor extension, `pyking-<version>.vsix`, attached to
  every release, and setup for Neovim, Vim, Emacs, Sublime Text,
  PyCharm and Helix on the website's Editors page. The Emacs mode
  registers the server with eglot and ships in every package.
- `pyk serve [--port N] [DIR]` serves a directory's files, such as a
  page compiled for `web24` or `iweb24`, and lists a directory with no
  `index.html`.

### Changed

- `make test SUITE=tinyweb` runs one test suite, `SUITE=repl,lsp`
  several; `make help` says so.
- The playground's right side is five tabs: Run output, Compiled code
  (the target list and Compile are there now), Web output (a tinyweb
  page, in a browser-window frame with a Refresh button), REPL and Help.
- The playground's header shows the version of the `pyk` serving it.
- The website: the sections are on the left of the header and the
  search on the right; the menu on the left lists only the section being
  read, with the page's headings under it, and there is no menu on the
  right. A new section, Documentation, holds the language reference,
  Editors (from Getting started) and tinyweb without Pyking (from
  Libraries). The playground fills the window under the header. The
  logo is a python wearing a crown.
- The library reference shows each function in a box, with its full
  signature, its parameters, what it returns and a runnable example,
  for every function of the standard library.
- `:reset` in `pyk repl` keeps the library path (`-L`) the session was
  started with.
- The playground's editor is Monaco, in the source pane and in every
  output pane, and the source pane is a client of the Pyking language
  server: errors are underlined as you type, and it has hover, go to
  definition, an outline and completion. `make vendor` downloads Monaco.
  The notebook keeps Ace.
- `pyk notebook` and `pyk playground` are served by `pyk` itself, so
  Python is no longer needed to use them, and no package ships or
  recommends it. Only `pyk notebook --mode test` needs node.
- `pyk compile --run` serves a `web24` or `iweb24` page with `pyk serve`
  rather than `python3 -m http.server`.

### Fixed

- A tinyweb program's sounds play in the website's playground and cells:
  the samples were not copied into the site.
- A page with many cells no longer freezes the browser while it loads:
  the language reference made 124 editors at once, and a click on the
  menu went unanswered for half a minute. A cell's editor is now made
  when the cell comes near the screen.
- The Help tab shows the end of a long page, keeps a cell's run button in
  view at every width, and lines its menu -- the sections on the left,
  the page's headings on the right -- and its title up with the text.
  `pyk pykhelp` has one scroll bar and a light/dark switch.
- An example's stdout shown under it is replaced by its own output when
  it is run, rather than a second box appearing, and stands in line with
  its code.
- An example that does not run in a browser (`sys.prog_name`,
  `sys.prog_path`) follows the website's dark theme instead of showing
  white.
- `pyk` given a file that does not exist says so as a usage error rather
  than ending with an uncaught exception.
- A tinyweb page that listens for keys (`on_key`) takes the keyboard
  when the program starts, in the playground, the notebook and the help,
  unless an editor has it. Before, a key press went to the Run button.
  In the playground the whole Web output window takes the keyboard when
  clicked anywhere, its buttons included, keeps it until something
  outside is clicked, and outlines its frame while it has it.
- In the playground, the Web output window's three buttons are grey
  while it does not have the keyboard, as on a Mac. Running a tinyweb
  program with Run or its keys gives the window the keyboard, and Stop
  gives it back to the editor.
- In the playground, Ctrl+Enter (Cmd+Enter on a Mac) runs the program,
  as Shift+Enter does, and both stop a program that is running;
  compiling no longer has a key.
- In the playground, a run while you type no longer asks for the
  program's standard input or arguments: it uses the last ones given.
- tinyweb's `play` documentation says that `at` is a time on the page's
  clock, not a delay: two seconds from now is `tw.time() + 2.0`.
- `make website-dev` no longer warns about the grammar's `ebnf` blocks
  or a missing `i18n` collection.
- The Homebrew package ships the digest beside each library plugin, so
  a program importing `sys`, `tinyweb` or any other library implemented
  in OCaml runs without OCaml installed. 0.1.1 tried to compile the
  plugin and failed.

## [0.1.1] - 2026-10-11

### Added

- The `io` library: `write`, `write_line`, `read_line` (with an optional
  prompt), `read` and `is_eof`, on every target.
- `sys.exit`, ending a program with a status, on every target.
- The builtin `debug`, which prints like `print` but to standard error.
  `pyk compile --release` removes every call to it.
- The `tinyweb` library: a web page a program draws on and listens to,
  with canvases, buttons, labels, sliders, sound, and the mouse and keys.
  - It runs on every target. `tinyweb.web_init(port)` makes a program
    serve its own page and print its address (port 0 picks a free one).
  - The playground and the notebook show the page under the program.
  - The REPL keeps serving the page while it waits at the prompt.
  - `PYKING_TINYWEB_LOG` and `PYKING_TINYWEB_EVENTS` run a program
    without a page, logging what it would show and replaying events.
  - Each language's implementation is also a library of its own, usable
    with no Pyking: `tinyweb.py`, `tinyweb.js`, `tinyweb.ml`, `tinyweb.c`
    and `Tinyweb.java`, documented on the website with examples.
- The C and Java targets: what the top level binds is visible inside
  functions, and a top-level function can be passed as a value, such as a
  callback to a library.
- The website, built with `make website`: getting started, the library
  reference, and the playground, with runnable examples on every page.
- Notebook exercises and quizzes.
  - A notebook can hold rules with a maximum and a passing score,
    exercises checked against a solution or expected output, and
    single- and multiple-choice quizzes, with attempts, points and
    penalties.
  - `pyk notebook --mode student` (the default) hides solutions and
    answers, `--mode teacher` shows them, and `--mode test` checks a
    notebook instead of serving it.
  - Progress is kept in the browser, and `results()` reports it to a page
    embedding the notebook.
  - Exercises and quizzes also work on the website.
- A cell's standard input and arguments can be written on its header:
  ```` ```pyking stdin = "…" args = "…" ````.
- Programs in the playground and the notebook can read standard input and
  their arguments, which the page asks for, and can end with `sys.exit`.
- `CHANGELOG.md`, shipped in every package and shown on each release.

### Changed

- An external module's files are named `<module>_external.pyk` (was
  `<module>.external.pyk`), and its JavaScript implementation is split
  into `<module>_external_node.js` and `<module>_external_browser.js`.
- A runtime error raised by a library implemented in OCaml is reported
  where the program called it.
- `make test` needs node 22.7 or later (was 24).

### Fixed

- Building a library's interpreter plugin no longer fails when the
  current directory holds a compiled OCaml module of the same name.
- The playground's editor shows an unterminated string correctly.

## [0.1.0] - 2026-09-27

### Added

- The initial packaged release of Pyking: the `pyk` compiler and
  interpreter, the REPL, the standard library (`fs`, `sys`, `time`), the
  notebook and the playground, as a Homebrew package for macOS and as
  tarballs and `.deb` packages for Linux and WSL.

[0.1.1]: https://github.com/pyking-lang/pyking-releases/releases/tag/v0.1.1
[0.1.0]: https://github.com/pyking-lang/pyking-releases/releases/tag/v0.1.0
