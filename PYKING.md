# Pyking language reference

Pyking is a small, lexically-scoped, Python-like language. Its syntax and
core expression/statement forms are borrowed directly from Python
(literals, arithmetic and comparison operators, function definitions,
`for`/`while`/`if` control flow, indentation-based blocks). Its
deliberate departures are around binding and scope: plain `=` only
introduces an *immutable* binding for a name, never a mutation; a
variable that changes over time must be introduced with `var` and updated
with `:=`, which a module turns on with `use mutation`; and every block is
a scope, so a name bound inside one is gone after it.

A module is **functional and immutable** unless it says otherwise. Parts
of the language beyond that core are turned on per module by a `use`
line at its top -- `use mutation` and `use objects` -- and every module
is read by the same parser: a construct of a
feature the module has not turned on is parsed as usual and refused as a
syntax error naming the `use` line that would allow it. See "Programs,
modes and `use`".

This document is the language reference: what Pyking programs mean, and
what the bootstrap implementation in `src/` currently accepts. It is the
one source of the language's documentation: the website shows each `##`
part below as a page of its own -- "Overview" through "Warnings" as the
Language reference, and "Grammar", the syntax on its own, as the Grammar
page (`tools/help/help.py` splits it). It says nothing about the
compiler itself: what targets a program can be compiled to and what each
supports is in [docs/targets.md](docs/targets.md), and how the compiler
is put together is in [docs/architecture.md](docs/architecture.md).

Examples are marked `python` where they are also valid Python, and
`pyking` where they use something Python has no spelling for.

## Overview

Pyking reads like Python, and most of what a Python programmer writes
first means what they expect. Where it differs, it differs on purpose:
every block is a scope, `=` never changes a name, every program is
type-checked before it runs, and data is described by datatypes and
taken apart by `match`. The pages of this reference say what each
construct means; the syntax on its own is the Grammar page, and how
Pyking lines up with the languages it compiles to is "Pyking vs. other
languages".

### How to read this reference

Each page starts with a line saying when its constructs are available
and how they compare with Python:

> **Available:** in every module · **Compared with Python:** the same

*Available* names the `use` line a construct needs, if any (see
"Programs, modes and `use`"). *Compared with Python* is one of "the
same", "differs" (and how) or "new in Pyking".

Examples marked `pyking` are whole programs. On the website each is a
cell that runs in the page -- edit it and run it again. An example the
compiler refuses is shown with the error it gives.

### New in Pyking (not in Python)

A quick reference for readers already familiar with Python: everything
else in this document is either borrowed directly from Python or a
restriction of it, but these are genuinely new.

- **Full lexical scoping, with every block a scope**: Python scopes only
  at function boundaries, so a name bound inside an `if`/`for`/`while`
  body outlives it. In Pyking every block is a scope — an `if`/`else`
  branch, a loop body, a `case` arm, a value-form branch — so a binding
  made inside one is gone after it, and using a name that no enclosing
  scope binds is a compile-time error rather than a `NameError` at run
  time. Any binding may shadow a name already in scope (parameters,
  `for` variables, pattern variables, `def`s, `=` bindings), with one
  exception: a mutable variable may not be shadowed while it is in
  scope, which is what keeps `:=` pointing at exactly one variable.
  All of it is checked at compile time. See "Names and scoping" for the
  details.
- **Immutable-by-default bindings**: plain `=` never mutates — it's
  always a fresh binding. A name must first be declared with `var`
  before it can be updated, and only then with `:=`: `var n = 0` then
  `n := n + 1` (a plain `n = n + 1` would just re-bind `n`, not update it
  in place). Both belong to `use mutation`.
- **Features turned on with `use`**: `use mutation` at the top of a
  module turns on `var` and `:=` for that module and no other; without
  it they are a syntax error. Importing a module that uses mutation does
  not turn it on in the importer. See "Features turned on with `use`".
- **`+` joins as well as adds**: `"con" + "cat"` and `[1] + [2]` join,
  `1 + 2` adds, and every operand of a `+` is of one type -- all
  strings, all lists of one element type, or all numbers of one type.
  Nothing converts: `"n = " + 5` is a type error, where Python raises
  and JavaScript writes `"n = 5"`.
- **Boolean operators in two spellings**: `and`, `or` and `not`, as in
  Python, or `&&`, `||` and `!`, as in C, Java and JavaScript. They take
  Bools only -- there is no truthiness -- and on two Ints the words
  `and`, `or` and `not` are the bitwise operators instead. See "Boolean
  operators".
- **`^` is power, and `xor` exclusive or**: `2 ^ 10` is 1024, as in
  mathematics; Python's `**` is refused, and its `^` is spelled `xor`.
  See "Remainder and power" and "Bitwise operators".
- **`lam x. e` lambdas**: a lambda is written as in the lambda calculus,
  `lam x. x + 1` or `lam (x, y). x + y`, rather than Python's
  `lambda x: x + 1`. See "Lambdas".
- **A block on its header's own line**: any header ending in `:` may
  carry its block on that same line instead of indenting it, as long as
  what it carries is one line's worth: an **expression**, a `return`,
  `break` or `continue`, or an update with `:=` — `def add(a, b): a + b`,
  `if n < 0: print("negative")`, `case 0: "zero"`,
  `case Leaf: return 0`, `if x < 0: continue`,
  `for x in xs: print(x)`. Python allows something similar but wider:
  any *simple* statement, and `;` to write several. Pyking refuses a
  binding there, whose name would be gone again at the end of the line,
  and anything that opens a block of its own; and the line ends there,
  which is why an `else` starts the next one. The two layouts are the same program:
  `def add(a, b): a + b` is `def add(a, b):` followed by `a + b` on its
  own indented line, down to the AST, so nothing after the parser can
  tell which was written. That is what makes a definition short enough
  to read at a glance stay on one line, and lets several such
  definitions follow one another with nothing in between.
- **Modules that export nothing by default**: a file is a module, and a
  name in it is private until `public` is written in front of it —
  the opposite of Python, where every top-level name of an imported
  module is reachable. The import forms look like Python's
  (`import m`, `import m as n`, `from m import a, b as c`), with no
  `import *`: every name a module reaches is written down. Circular
  imports are a compile-time error rather than a run-time surprise, so
  the modules of a program run in one order, each after everything it
  imports. See "Modules".
- **Submodules by dotted names**: `def mymod.foo(...)` defines `foo` in
  the submodule `mymod` of its file, reached as `hello.mymod.foo`, or
  with `from hello import mymod` or `from hello.mymod import foo`; there
  are no package folders or `__init__` files. `import hello.mymod` binds
  `mymod` rather than `hello`. See "Submodules".
- **String interpolation without an `f`**: every String may hold
  `${expr}` or `$name` -- `"Hello, $name, ${n + 1}"` -- where Python
  needs an f-string; `r"..."` turns it off, and `\$` writes a `$`. The
  parser rewrites each into `+` and `string(...)` (see "String
  interpolation").
- **`printsl`, `eprint` and `eprintsl`**: `print` on the same line, to
  standard error, or both -- what Python writes with `end=""` and
  `file=sys.stderr` (see "Printing").
- **A `Char` type, and Strings in double quotes only**: `'a'` is a
  `Char` -- one Unicode code point -- and a String is always written
  `"..."`; `'abc'` is refused. `s[i]` is a String's i-th character, and
  `for c in s` walks them. Python has no character type: its `s[i]` is a
  String of one, and either quote writes a String. See "Char literals".
- **Lowercase `true`/`false` boolean literals**: Python spells its two
  boolean values `True`/`False`; Pyking spells them lowercase, `true` and
  `false`, matching most other languages' convention rather than
  Python's. They are genuinely new *keywords* (not existing identifiers
  given a meaning), so, like `then` below, neither `true` nor `false` can
  be used as an identifier anywhere. `1 == 1` and `true` are
  interchangeable Pyking values — the only difference is that one is
  computed and the other is written directly — and every backend prints
  either one the same way; see "Booleans" below.
- **`if ... then ... else ...` expressions**: Python writes a conditional
  expression with the condition in the middle (`e1 if cond else e2`);
  Pyking puts it first, behind a new `then` keyword —
  `if cond then e1 else e2`. Semantically the two are identical (only the
  taken branch is evaluated, and `else` is mandatory), and Pyking's form
  matches Python's exactly. This is a genuinely new *keyword*, so
  `then` is reserved everywhere and can no longer be used as an
  identifier.
- **`let` expressions**: `let x = 78 in x + 1` binds a name — or takes a
  tuple apart — for one expression, its body, and is worth the body.
  Python has no counterpart (its nearest is the `:=` operator, which
  binds in the enclosing scope instead). `let` is a new keyword, so it
  is reserved everywhere. See "Let expressions".
- **`else if` instead of `elif`**: Pyking has no `elif` keyword — an
  `if` statement chains with the two ordinary keywords `else if`, e.g.
  `else if n == 0:` on its own line. It means exactly what Python's
  `elif` does, so it is neither more nor less than
  sugar for an `else:` block containing a single nested `if` statement.
- **`if`/`match` statements as bound values**: the right-hand side of an
  `=` binding may be a block-form `if` or `match` instead of an
  expression — `x = if cond:` / `x = match e:`, written over as many
  lines as the branches need. They stay *statements*; binding one just
  requires that it produce a value, which is the last expression of
  whichever branch runs, and a bound `if` must therefore have an `else`.
  Python has no statement that evaluates to a value (its `if`/`match`
  yield nothing, and its conditional *expression* holds no statements),
  so no backend can express it as one. Any bound value may also
  start on the line after its `=`, indented — a layout Python has no
  need for, since its right-hand sides are always expressions.
- **`loop`, an accumulator loop with `break` and `continue`**: Python
  has no loop that *carries a value*. `loop x = 5:` binds `x` for the
  first turn, and what the body ends in is the `x` the next turn gets,
  so a loop needs no mutable variable to add something up. A loop is
  *worth* the accumulator it stopped with -- which makes it usable as a
  bound value -- or unit where it carries none. `break` ends it and
  `continue` starts the next turn early. Python's take no operand;
  Pyking's may take one, the accumulator they leave with: `break x`
  makes the loop worth `x`, and `continue x` starts the next turn with
  `x`. See "`loop` loops" below.
- **`..`/`..name` list-pattern rest markers**: Python spells "match the
  rest of a list" as `*_`/`*name`; Pyking spells it `..`/`..name`, and it
  may appear anywhere in the pattern — start, middle, or end — not just
  once in a fixed position, e.g. `case [first, ..rest]:` or
  `case [a, b, ..middle, z]:`.
- **Datatypes**: `datatype Tree(a):` declares an algebraic data type,
  its constructors on indented lines or after its `:`, several to a
  line separated by commas, each with its fields -- positional, named,
  defaulted -- and a value is built by calling a constructor with the
  rules a call to a `def` follows (`Leaf(7, age = 100)`). Python's
  nearest is a class per constructor; a datatype is one type, its
  constructors are its only values, and `match` takes them apart. See
  "Datatypes".
- **Structs**: `struct Point(x: Int, y = 78)` is a datatype of one
  constructor, and `Point(x = 5, ..p)` builds a copy of `p` with `x`
  changed. Python's nearest is a frozen dataclass and
  `dataclasses.replace`. See "Structs". Under `use mutation`, a `mutable
  struct` is one whose fields are written in place (`p.x := 1`), shared
  by every name that holds it, as a Python object is. See "Mutable
  structs".
- **Classes and interfaces**: under `use objects`, `class Rect(width:
  Float, height: Float) implements Shape:` declares a class whose header
  is its constructor's parameters and its fields, with methods taking an
  explicit `self` and saying their types; an `interface` declares
  signatures and defaults, and a class `extends` one parent and
  `implements` any number of interfaces. Java's semantics in Python's
  spelling: objects are shared, dispatch is dynamic, `override` is
  written, and `==` calls a class's `eq`. A `public class` is another
  module's to use, implement and extend. See "Classes and interfaces"
  and "Classes across modules".
- **`copy` and `deepcopy`**: a shallow and a deep copy of any value, as
  Python's `copy.copy` and `copy.deepcopy`, built in. A deep copy keeps
  what the original shares and its cycles, copies an object as the class
  it is, and is checked at compile time. See "Copying".
- **Uppercase is for types and constructors**: every name a program
  binds starts with a lowercase letter or `_`, so a constant is
  `pi = 3.14` rather than Python's `PI = 3.14`, and an uppercase name is
  always a type or a constructor.
- **Every `match` matches every value**: a `match` that some value
  reaches no case of is refused at compile time, naming a value it
  misses, and so is a case no value can reach. Python's `match` quietly
  does nothing for a subject no case takes. See "Exhaustiveness".
- **Warnings**: a name bound and never used is reported before the
  program runs, and so is an `=` in a block that shadows a name from
  outside it and is never used -- an update written as a new binding,
  which the warning asks about. GCC's flags say which
  are reported and which stop the program: `-Wall`, `-Werror`,
  `-Wno-unused-function`. See "Warnings".
- **Arbitrary, refutable patterns in list comprehensions**:
  `[expr for pattern in seq]` accepts any Pyking pattern, not just a
  plain name or Python's simple destructuring targets. When the pattern
  is *refutable* — a literal, or a list pattern — an element that doesn't
  match is silently filtered out rather than raising an error, e.g.
  `[1 for 0 in readings]` (keeps only the elements equal to `0`) or
  `[a + b for [a, b] in rows]` (skips any row that isn't a 2-element
  list). Irrefutable patterns (names and tuple destructuring like
  `[label for (_, label) in pairs]`) simply bind, exactly as in Python.
  A statement `for` takes only those: `for (_, label) in pairs:` is
  accepted, `for 0 in readings:` is refused (see "`for`/`in` loops").

### Modes at a glance

| Mode | Turned on by | Adds |
|---|---|---|
| functional, immutable | nothing: every module starts here | `=` bindings, functions, lambdas, lists, tuples, Maps, datatypes, structs, `match`, `loop`, `for`, `while`, Option, Result, modules |
| mutation | `use mutation` | `var` and `:=`, compound assignment, Arrays, DynArrays, MutMaps, views, `mutable struct` |
| pointers | `use mutation, pointers` | `&x`, `*p`, `*p := v`, `Ptr(T)` |
| objects | `use objects` | classes, abstract classes and interfaces |

### Feature summary

Expressions:

- Comments
- Integer literals (decimal, hexadecimal `0xff`, binary `0b101`) and
  string literals (with backslash escapes), String interpolation
  (`"${e}"`, `"$name"`) and raw Strings (`r"..."`)
- Float literals (`1.0`, `0.5`, `1e9`, `1.5e-3`) — IEEE 754 binary64,
  with a digit required on each side of the point
- Boolean literals (`true`, `false`) — Pyking extension; spelled
  lowercase, unlike Python's `True`/`False`
- Char literals (`'a'`, `'\n'`, `'👑'`): one Unicode code point, of type
  `Char`; a String is written in double quotes only — Pyking extension
  (see "Char literals")
- Variables (identifier references)
- Arithmetic operators (`+`, `-`, `*`, `/`, the remainder `%` and the
  power `^`), overloaded over `Int` and `Float`, unary minus (`-x`, and
  negative literals like `-5`), and parenthesized expressions. Nothing
  is converted implicitly: `float(n)` and `int(x)` are how the two
  numeric types meet
- Conversions `string(x)`, `int(x)`, `float(x)`, `bool(x)` and
  `char(x)` between `Int`, `Float`, `String`, `Char` and `Bool`, each
  answering a default (0, NaN, false, `'\0'`) where there is no right
  answer, or the one given as a second argument: `int(s, -1)`; and
  `int_option(x)`, `float_option(x)`, `bool_option(x)` and `char_option(x)`,
  answering an Option, `None` where there is no answer (see
  "Conversions")
- Concatenation with `+` of two strings or two lists of one type, every
  operand of a `+` being of one type (see "Concatenation")
- Comparison operators (`<`, `<=`, `>`, `>=`, `==`, `!=`), which do not
  chain
- Boolean operators `and`, `or` and `not`, also spelled `&&`, `||` and
  `!`, short-circuiting and on Bools only (see "Boolean operators")
- Bitwise operators on Ints: `&`, `|`, `xor`, `~`, `<<` and `>>`, and
  the words `and`, `or` and `not` on two Ints; `xor` on two Bools too
  (see "Bitwise operators")
- List and String indexing (`xs[i]`, `s[i]`), counting from 0; a
  String's element is a `Char` (see "Indexing")
- Type variables (`def id(x:a) -> a`) and `all` quantifiers, including
  first-class polymorphism — Pyking extension; a `def`'s type may also
  be written on a line of its own (`def id : (a) -> a`)
- Function calls, whose arguments may be **named** after the parameters
  they fill (`box(width = 4, depth = 6)`) where the callee is a `def`
  this module can see — Pyking extension (see "Named arguments")
- Qualified names (`m.f`) — Pyking extension; a public name of an
  imported module, reached through the name that module was imported
  under (see "Modules")
- List literals (`[e1, e2, ...]`)
- List comprehensions (`[expr for pattern in seq if cond ...]`), with
  Python-like support for multiple/nested `for`s and `if`s — but unlike
  Python, `pattern` can be *any* Pyking pattern (not just a plain name or
  simple destructuring target), and an element the pattern doesn't match
  is filtered out rather than raising an error
- Tuple literals (`(e1, e2, ...)`, the singleton `(e,)`, and the empty
  tuple `()`), constructible with or without the enclosing parentheses
  (`e1, e2, ...` — Python-like implicit tuples)
- If expressions (`if cond then e1 else e2`) — Pyking extension; note the
  keyword order differs from Python's `e1 if cond else e2`
- **Lambdas** (`lam x. x + 1`, `lam (x, y). x + y`) — Pyking extension;
  an expression that is a function, whose body is one expression. A lambda
  is monomorphic; `def` is how a polymorphic function is written (see
  "Lambdas")
- **Let expressions** (`let x = 78 in x + 1`, `let (a, b) = pair in a + b`)
  — Pyking extension; one binding, seen by the body alone (see "Let
  expressions")
- **Static overloading** (`def int::leq(...)`, `def float::leq(...)`) —
  Pyking extension; a qualifier makes two definitions of one base name
  distinct, and a call written without it is resolved by its arguments
  (see "Static overloading")

Statements:

- Immutable bindings (`=`), with an optional type annotation on the
  name (`x: Int = 1`), which may destructure a tuple value into
  several names at once (e.g. `a, b = 1, 2` or `(a, (b, c)) = pair`),
  and whose right-hand side may be an `if`/`match` *statement* in value
  form (`x = if cond:` / `x = match e:`) — Pyking extension
- Mutable variables (`var` and `:=`), and compound assignment
  (`count += 1`, `bits <<= 2`, `flag xor= true`), turned on with
  `use mutation` — Pyking extension
- Features turned on per module with `use` (`use mutation`) — Pyking
  extension (see "Features turned on with `use`")
- **Default parameters** (`def greet(who: String = "world"):`), used
  when a call leaves that argument out; the default is an expression
  evaluated in the scope the `def` is written in, at each call that
  omits it — Pyking extension (see "Default parameters")
- **Implicit parameters** (`def foo(x: a, implicit bar: (a) -> b)`),
  filled from the calling context by name and by type where a call
  leaves them out; `implicit` in front of a `def` or an `=` binding is
  what makes one findable — Pyking extension (see "Implicits")
- Function definitions (`def`), with optional parameter and return type
  annotations (`Int`, `Float`, `String`, `Char`, `Bool`, list types `[T]`, tuple types
  `(T1, T2, ...)` including the singleton `(T,)` and the unit type `()`,
  function types
  `(T1, T2, ...) -> T`, and nesting of any of these) — annotations are
  pretty-printed in Pyking's own syntax but erased when compiling
- `return` statements, whose operand may be an ordinary expression or
  an `if`/`match` *statement* in value form (`return if cond:` /
  `return match e:`) — Pyking extension
- **Tail position**: a function body's last statement supplies the
  function's value with no `return` written, recursively through
  `if` branches and `case` arms — Pyking extension
- `for`/`in` loops
- `while` loops
- `loop` loops, which carry an accumulator from turn to turn and are
  worth it when they stop, with `break` and `continue`, each of which
  may give the accumulator it leaves with (`break x`, `continue x`) --
  Pyking extension
- `if`/`else` statements, chained with `else if` — spelled as two
  keywords; Pyking has no `elif`
- `match`/`case` pattern matching, including tuple patterns
  (`case (a, b):`), list patterns (`case [a, ..rest]:`, or the same
  written `[a] + rest`; `"get " + rest` splits a string) and
  constructor patterns (`case Leaf(v, age = n):`) that destructure a
  tuple, a list or a datatype's value
- **Datatypes** (`datatype Shape: Circle(radius: Float) / Square(Float)`),
  with type parameters (`datatype Tree(a):`), fields that are
  positional, named or defaulted, and constructors applied with a
  call's rules; a named field is read with `.` (`p.x`) — Pyking
  extension (see "Datatypes")
- **Structs** (`struct Point(x: Int, y = 78)`), datatypes of one
  constructor, and updates (`Point(x = 5, ..p)`) — Pyking extension (see
  "Structs")
- **DynArrays** (`DynArray(T)`), arrays that grow by `push`, `pop`, `insert`,
  `remove` and `clear` — Pyking extension (see "DynArrays")
- **MutMaps** (`MutMap(K, V)`), maps that keep their keys' order, read with
  `d[k]` and written with `d[k] := v` — Pyking extension (see "MutMaps")
- **Maps** (`Map(K, V)`), immutable maps that keep their keys' order,
  made by `map(...)`; lib/map's changes answer a new one — Pyking
  extension (see "Maps")
- **One way to make and convert every collection**: `list(...)`,
  `array(...)`, `dynarray(...)`, `map(...)` and `mutmap(...)` of a list,
  of one value repeated, or of another collection, and `list_init`,
  `array_init`, `dynarray_init`, `map_init` and `mutmap_init` calling a
  function — Pyking extension (see "Making and converting collections")
- **`fmap`, `filter`, `foldl`, `foldr`, `any` and `all`** on every
  collection, an Option and a Result — Pyking extension (see "fmap and
  the folds")
- **Slices** (`xs[i:j]`, a copy) and **views** (`view(a, i, j)`, sharing
  an array's elements) — Pyking extension (see "Slices and views")
- **Option** (`Some(x)`, `None`), builtin from lib/option — Pyking
  extension (see "Option")
- **Result** (`Ok(x)`, `Error(e)`), builtin from lib/result, as Rust's
  with `Error` for `Err` — Pyking extension (see "Result")
- **`?` and `??`**: `e?` is an Option's or a Result's value, or the
  function returns its `None` or `Error`, as Rust's `?` does; `a ?? b`
  is the value or a default — Pyking extension (see "The `?` and `??`
  operators")
- **Pointers** (`&x`, `*p`, `*p := v`, `Ptr(T)`) under `use mutation,
  pointers` — Pyking extension (see "Pointers")
- **Mutable structs** (`mutable struct Point(x: Int, y: Int)`), whose fields
  are written with `:=` and the compound operators and whose values are
  shared; `same(p, q)` asks whether two are one — Pyking extension (see
  "Mutable structs")
- **Classes and interfaces** under `use objects`: `class`, `abstract
  class` and `interface`, header and body fields (`var` ones with `use
  mutation`), methods with `self`, `private`, `extends`, `implements`,
  `override`, `super`, `eq` and `show`, upcasts where a type is written,
  and class patterns (`case Square(side):`, `case c: Circle:`), and
  `public` ones used, implemented and extended from other modules —
  Pyking extension (see "Classes and interfaces", "Classes across
  modules")
- Shallow and deep copies of any value, `copy(x)` and `deepcopy(x)`
  (see "Copying")
- Patterns of every kind may be combined with `|` (`case 1 | 2:`), bind
  the whole value as well with `as` (`case Node(l, r) as whole:`), and
  carry a guard (`case n if n > 0:`); every `match` matches every
  value, and every case is reachable (see "Exhaustiveness")
- Expression statements
- Output with `print`, and diagnostic output with `debug` — Pyking
  extension; `debug` writes the way `print` does, where diagnostics go,
  and a program built in release mode has none of it (see "Builtins and I/O")
- A block written on its header's own line (`def f(x): x * x`,
  `if c: print(1)`, `case 0: "zero"`, `case A: return 0`) — one
  expression, `return`, `break`, `continue` or `:=` update, meaning
  exactly what the indented form means
- Imports (`import m`, `import m as n`, `from m import a, b as c`) and
  exports (`public` in front of a `def`, a `def` signature line, a
  `datatype`, a `struct`, or an `=` binding) — Pyking extension; both belong to a module's top level,
  and there is no `import *` (see "Modules")

Structure:

- Left-to-right evaluation: an operator's operands and a call's
  arguments run in the order they are written -- named arguments
  included, whatever order the parameters are in -- and all of a call's
  arguments before the call (see "Evaluation order")
- Indentation-based blocks, with a line continued while a bracket is
  open (see "Lines and continuation")
- Lexical scoping, with every block a scope, free shadowing of immutable
  names, and no shadowing of a mutable one — checked statically by
  (see "Names and scoping")
- Lexical scoping with `def` *names* visible throughout their block, so
  functions may be recursive, mutually recursive, or called before they
  are written — while what a body *captures* is what is bound where the
  body stands; every other binding stays sequential, and a `def` may not
  share its name with another binding of the same block (see "Names and
  scoping")
- Statically typed: every program is type-checked, whatever is then done
  with it, and a type error stops the compile (see "Types and type inference")
- Warnings for names bound and never used, and for an `=` shadowing a
  name it was probably meant to update, with GCC's `-W` flags (see
  "Warnings")
- One file is one module, exporting only what it marks `public`, and a
  program is the acyclic graph of the modules its main file reaches —
  each running its own top level before anything that imports it (see
  "Modules")

## Programs, modes and `use`

> **Available:** in every module · **Compared with Python:** new in Pyking

A program is one file, its main module, together with every module it
imports (see "Modules"). How much of the language a module may use is
chosen by the module itself, with `use` lines at its top. Without one, a
module is functional: names are bound once and data is not changed in
place.

### Features turned on with `use` — Pyking extension

A module is functional and immutable unless it turns more of the
language on, with `use` lines at its top -- before any import or
statement, though comments may come first:

```pyking
# A counter, kept in a mutable variable.
use mutation

var count = 0
count := count + 1
print(count)
```

| Feature | Turns on |
|---|---|
| `mutation` | `var`, `:=` and compound assignment such as `+=` (see "Mutable variables"), making and writing arrays (see "Arrays"), DynArrays (see "DynArrays"), MutMaps (see "MutMaps") and views (see "Slices and views"), and declaring, making and writing `mutable struct`s (see "Mutable structs") |
| `pointers` | `&`, `*` and `*p := v` (see "Pointers"); needs `mutation` too |
| `objects` | declaring classes, abstract classes and interfaces (see "Classes and interfaces") |

Several are written on one line, `use mutation, objects`, or on lines
of their own.

**One parser reads every module.** A `use` changes nothing about how
the module is read: `var` is parsed in every module, and refused in one
that has not turned mutation on, as a syntax error that names the line
that would allow it:

```
'prog.pyk' 1:0-1:3 Parsing error: 'var' declares a mutable variable,
  which needs 'use mutation' at the top of this module
'prog.pyk' 2:0-2:6 Parsing error: ':=' changes the mutable variable
  'count', which needs 'use mutation' at the top of this module
```

**A feature belongs to its module.** Importing a module that uses
mutation does not turn mutation on in the importer, and nothing turns
it on for a module but its own `use` line. A library may use mutation
inside itself, and a module implemented in a target's own language
(tinyweb's host half, for one) does whatever its host does: neither
makes the program that imports it mutable. Submodules share their
file's `use` lines.

Without `use mutation`, `for` and `while` still work -- a `for` prints
each element, and `while not io.is_eof():` reads to the end of the input
-- and a `loop`'s accumulator is a fresh binding each turn, not a
mutation. That is how a functional module adds something up:

```pyking
total = loop sum = 0 for x in [1, 2, 3]:
    sum + x
print(total)
```

In the REPL, a `use` line typed at the prompt holds for the rest of the
session, and `pyk repl --use mutation` starts one with it on. In a
notebook, every cell is a program of its own and writes its own `use`.

## Values and basic types

> **Available:** in every module · **Compared with Python:** differs --
> `true`/`false` are lowercase, `'a'` is a `Char`, and nothing converts
> implicitly

Pyking has five basic types: `Int`, `Float`, `String`, `Char` and
`Bool`, and the unit value `()`, which is what a statement that answers
nothing answers. Values of one type become another only through the
conversions `int`, `float`, `string`, `bool` and `char` (see "Builtins
and I/O").

### Integer and string literals

Integers are sequences of digits, or hexadecimal or binary ones: `0x`
or `0X` before hexadecimal digits (either case), `0b` or `0B` before
binary ones. In those two, `_` may stand between two digits to make a
long number readable, and means nothing: `0b0001_0101` is `0b00010101`
is 21. It may not come first, last, twice in a row, or right after the
`0x` or `0b`. Each is an ordinary `Int`.

```pyking
orange = 0xff8800
print(orange, 0b0001_0101, 0x7fff_ffff)
```

Strings are delimited by double quotes, and support backslash escapes:
`\n`, `\t`, `\r`, `\0`, `\\`, `\'`, `\"` (so a string can contain
a double quote, once escaped) and `\$` (a dollar sign that does not
start an interpolation: see "String interpolation" below). Single
quotes write a `Char` instead, one character: see "Char literals"
below. A String is counted in
characters -- Unicode code points -- so `len("åäö")` is 3 and
`len("👑")` is 1 on every target. A String ends on the line it starts
on: a line break inside one is written `\n`, and a quote left unclosed
is refused where its line ends rather than taking the lines below as
text.

An `Int` holds **at least the signed 32-bit range**, −2 147 483 648 to
2 147 483 647. Every implementation carries that much; several carry
more, and none is made to pretend otherwise.

**Past that range the result is undefined.** `2147483647 + 1` may be
2 147 483 648, or −2 147 483 648, or anything else the host arrives at —
the language does not say, and two implementations may answer
differently without either being wrong. There is no overflow error to
handle, and nothing is inserted into generated code to force one answer:
what a target computes is what its own arithmetic computes.

A program that stays inside the 32-bit range therefore means the same
thing everywhere, and that is the range to write programs for. One that
leaves it is relying on a width the language does not promise.

**What a program may write down stops at 32 bits, whatever the host.** A
literal outside the range is a lexical error on every target, so the
front end refuses the same programs wherever it runs:

```pyking error
biggest = 2147483647      # fine
too_big = 2147483648      # Lexing error: integer literal is too large
also = 0x8000_0000        # Lexing error, as is the same number in binary
```

The lower end is one short of the range for a reason worth knowing: a
negative literal is unary minus applied to a positive one, so
`-2147483648` asks for the literal `2147483648`, which is refused.
Write `-2147483647` — or, if the exact value is needed,
`-2147483647 - 1`, which computes it without writing it.

`docs/targets.md` shows what each target does past the range, and why
nothing is inserted to hide the difference.

```python
count = 42
message = "hello, pyking"
quoted = "it's a test with a \"quoted\" word\nand a second line"
print(count, message)
print(quoted)
```

### String interpolation

A String may hold values to show inside it. `${e}` holds any expression,
and `$name` a name -- the name ends at the first character that cannot
be part of one, so `"$a,$b"` is `a`, then `","`, then `b`. Each is shown
the way `print` shows it.

```pyking
name = "Ada"
a = 1
b = 2.5
print("Hello, ${name}! ${a + 1} is more than $a.")
print("List{$a,$b}")
print("${[1, 2]} and ${(a, "one")} and ${a, b}")
```

`${a, b}` holds the tuple `(a, b)`, as `${(a, b)}` does. An
interpolation is not a new kind of value: the parser rewrites it, before
anything is checked, into the `+` and `string(...)` it stands for, so
`"List{$a,$b}"` is `"List{" + string(a) + "," + string(b) + "}"`, and a
program compiled to Pyking (`-t pyking`) has no `$` left in its
Strings. What `string` refuses an interpolation refuses too -- a
function, say -- and an error in the expression is an error at its place
in the String:

```pyking error
def f(x: Int) -> Int:
    x + 1

print("f is ${f}")    # Type error: an interpolation cannot show (Int) -> Int
```

A `$` that is followed by neither `{` nor a letter or `_` is a dollar
sign, so `"$5"` needs no escape; `\$` writes one anywhere, and `$` before
a keyword (`"$if"`) is refused. An interpolation shows its value with the
builtin `string`, so a program that defines a `string` of its own cannot
interpolate where that definition is in scope. A pattern is matched and
never evaluated, so a String in a pattern cannot interpolate.

A **raw String**, `r"..."`, is every character between its quotes as
written: no escapes and no interpolation. It cannot hold a `"`.

```pyking
print(r"C:\new\table has ${no} $interpolation")
print("costs \$5, or $5")
```

### Float literals

A `Float` is **IEEE 754 binary64**, double precision, and it means
exactly that on every implementation. Unlike an `Int`, whose width the
language leaves open past 32 bits, a Float is the same 64 bits
everywhere, so a Float program means one thing wherever it runs.

A literal is a digit run with a point that has **digits on both sides**,
an exponent, or both:

```pyking
half = 0.5
one = 1.0
billion = 1e9
tiny = 1.5e-3
huge = 2E+10
```

Neither `1.` nor `.5` is a literal — a point needs a digit after it,
which is what keeps `1.` and a name written after a value unambiguous.
Write `1.0` and `0.5`.

There is no bound on the magnitude the way there is on an integer
literal. A literal past what a double holds is an **infinity**, which is
IEEE's own answer and the same on every host:

```pyking
print(1e400)              # inf
```

**The infinities and NaN are ordinary values.** Division never fails:

```pyking
zero = 0.0
print(1.0 / zero)         # inf
print(-1.0 / zero)        # -inf
print(zero / zero)        # nan
```

NaN brings IEEE's one surprise with it, and Pyking does not hide it:
**a NaN is equal to nothing, itself included**, and every ordering
against one is false.

```pyking
nan = 0.0 / 0.0
print(nan == nan)         # false
print(nan < 1.0)          # false
print(nan >= 1.0)         # false
```

The two zeros are different values that compare equal, and print
differently:

```pyking
print(0.0)                # 0.0
print(-0.0)               # -0.0
print(0.0 == -0.0)        # true
```

**How a Float is written** is part of the language, since one program
prints the same characters wherever it runs: the shortest decimal that
reads back as the same double, always with a point or an exponent, so a
Float is always visibly one.

```pyking
print(1.0)                # 1.0, not 1
print(0.1)                # 0.1, not the exact binary value
print(100.0)              # 100.0, not 1e2
print(1e16)               # 1e16
print(1.0 / 3.0)          # 0.3333333333333333
```

### Boolean literals

`true` and `false` are literals for the two `Bool` values — Pyking
extension, with no Python equivalent, so (unlike every other example in
this section so far) the following is Pyking source, not valid Python:
Python spells the same two values `True`/`False`, capitalised, which
Pyking has no binding for at all (see the notes on the Grammar). They are
ordinary values, usable anywhere an expression is: bound with `=`,
declared with `var` and updated with `:=`, passed as arguments, returned,
compared with `==`, and so on.

```pyking
use mutation

done = false
var flag = true

flag := false

print(done, flag)
```

A boolean literal and a comparison that happens to agree with it are
completely interchangeable — `true` is not a different kind of value from
what `1 == 1` produces, just a shorter way to write the same one:

```pyking
print(true == (1 == 1), false == (2 == 3))
```

`true`/`false` may also appear as a `match`/`case` pattern, matching only
that exact value — see ["`match`/`case` pattern
matching"](#matchcase-pattern-matching) below.

### Char literals

A `Char` is one character -- one Unicode code point -- written between
single quotes: `'a'`, `'å'`, `'👑'`, or one of the escapes a String has,
`'\n'`, `'\t'`, `'\r'`, `'\0'`, `'\\'`, `'\''` and `'\"'`. `''` and
`'ab'` are lexical errors, and the second says that a String is written
in double quotes. A String's characters are Chars: `s[i]` is the one at
position `i`, `for c in s` walks them, and `text.chars(s)` lists them.

```pyking
word = "Håll 👑"
first = word[0]                     # 'H', a Char
print(first, word[5], len(word))    # H 👑 6
print(int('A'), char(66), 'a' < 'b', string('é') + "!")   # 65 B true é!
print([c for c in "ok"], ("ab", 'c'))   # ['o', 'k'] ("ab", 'c')
```

- **Comparisons** `==`, `!=`, `<`, `<=`, `>` and `>=` compare two Chars by
  code point; a Char is compared with nothing else.
- **Conversions**: `string(c)` is the one-character String, `int(c)` and
  `float(c)` its code point, and `bool(c)` is false for `'\0'` alone.
  `char(x)` goes the other way: from an Int code point, from a String
  (its first character), or from a Char; where there is none -- a
  negative Int, a surrogate, past 1114111, an empty String -- it is
  `'\0'` (see "Conversions").
- **No joining**: `+` joins two Strings, and a Char is not one, so
  `"a" + c` is a type error that says to write `"a" + string(c)`.
- **Printing**: a Char on its own prints as its character. Inside a list,
  a tuple or a datatype's value it prints in single quotes, as a String
  there prints in double quotes, so the two are told apart.
- **Patterns**: `case 'a':` matches that Char, and a `match` on a Char
  needs a `case _`, since no list of literals covers every one.

## Operators and expressions

> **Available:** in every module · **Compared with Python:** mostly the
> same; differs for `^` (power), non-chaining comparisons, `if … then …
> else` expressions and lambdas (`lam`)

An expression computes a value. Operands are evaluated left to right,
operators are overloaded over `Int` and `Float` but never mix them, and
three expression forms are Pyking's own: the `if … then … else`
expression, `lam` lambdas and `let … in`.

### Variables (identifier references)

An identifier is a name starting with a letter or underscore, followed by
any number of letters, digits, or underscores. Using a name in an
expression looks it up as a variable reference. A name a program binds
starts with a lowercase letter or an underscore: one starting with an
uppercase letter is a type or a constructor (see "Datatypes").

```python
x = 10
y = x
print(x, y)
```

### Arithmetic operators and parenthesized expressions

`+`, `-`, `*`, and `/` are left-associative binary operators with the usual
precedence (`*`/`/` bind tighter than `+`/`-`). Parentheses override the
default precedence.

**All four are overloaded over `Int` and `Float`**: each takes two
operands of one type and answers that same type. There is no third
possibility — an `Int` beside a `Float` is refused, not widened, and
`float(n)` and `int(x)` are what a program writes instead. See "Numbers,
and what the checker defaults to" under "Types and type inference".

On two Ints, `/` is **integer division, truncating toward zero**.
Truncation is toward zero rather than downward, so `-7 / 2` is `-3` and
not `-4`:

```pyking
print(7 / 2, (0 - 7) / 2)     # 3 -3
print(7 / (0 - 2))            # -3
print((0 - 7) / (0 - 2))      # 3
```

Dividing an Int by zero is left to whatever the target does with it, and
the targets differ — see `docs/targets.md`.

On two Floats, `/` is **IEEE division**: not truncated, and never a
failure. Dividing by zero answers an infinity or a NaN, the same way on
every target (see "Float literals" above).

```pyking
print(7.0 / 2.0)              # 3.5
print(-7.0 / 2.0)             # -3.5
print(1.0 / 0.0)              # inf
```

```python
a = 2 + 3 * 4
b = (2 + 3) * 4
c = 10 - 4 / 2
print(a, b, c)
```

A `-` written where an expression is expected is instead unary minus,
which negates what follows it, an `Int` or a `Float` alike. That covers
negative literals (`-5`, `-2.5`) and negation of anything else — a
variable, a call's result, a parenthesized expression — and it may be
repeated (`- -x`).

```python
x = 5
low = -12

print(-x, -low, - -5)
print(-(x + 1), -x + 1)
print(10 - -3, -x * 2)
```

It binds tighter than `*` and `/` and looser than a call, so `-x * y`
means `(-x) * y` and `-f(x)` negates the result of `f(x)` rather than
`f`. It reaches only over the operand it precedes, which is why `-x + 1`
is `(-x) + 1` and the parentheses in `-(x + 1)` are doing real work.
Since a binary `-` can only follow a completed expression and a unary
one can only start a new one, spacing never changes the reading: `10 - -3`
and `10 - - 3` are the same.

A `case` pattern may use a negative integer literal too — `case -1:` —
matching Python. That is a literal only: patterns are matched, not
evaluated, so `case -x:` is not a negation of anything.

**A Float is not a pattern.** `case 1.5:` is refused, because matching
on one means comparing a double for equality, and IEEE equality is not
the relation a reader of a `match` expects — a NaN matches no case, its
own spelling included. A program that wants that comparison writes `==`
and says so.

### Concatenation (`+`)

`+` joins two strings, or two lists, into one, as it adds two numbers.
It is left-associative and sits at the same precedence as `-`, so a
chain of them needs no parentheses and `*`/`/` still bind tighter.

```python
print("con" + "cat")
print("a" + "b" + "c" + "d")
print([1, 2] + [3, 4])
```

**Every operand of a `+` is of one type**: all numbers of one type, all
strings, or all lists of one element type. Which of the three a `+` is
the type checker decides from its operands, and nothing is converted on
the way -- unlike JavaScript, where `"n = " + 5` is `"n = 5"`, and like
Python, which raises:

```pyking error
print("n = " + 5)
# Type error: `+` cannot be applied to String and Int; it accepts Int +
#   Int or Float + Float or String + String or two lists of one type.
#   `+` joins two Strings and converts nothing: write string(n)
```

So `"2" + "3"` is `"23"` and `2 + 3` is `5`, and the two never meet in
one `+`. A chain is the same rule applied at each step, so `a + b + c`
is all strings or all lists or all numbers, never a mixture.

```python
print(2 + 3)        # 5
print("2" + "3")    # 23
print([1] + [] + [2, 3])
```

Where nothing has decided the operands' type yet -- two parameters with
no annotation, say -- a `+` waits for the use that decides it, as the
`++` Pyking used to have did: `def join(a, b): a + b` called with two
Strings joins them. One that nothing decides by the end of the module
adds two Ints, which is the arithmetic operators' default (see "Numbers,
and what the checker defaults to").

`++`, Pyking's old spelling of a join, is refused where it stands:

```
'prog.pyk' 1:10-1:12 Parsing error: '++' is now written '+': 'a + b'
  joins two strings or two lists
```

### Comparison operators

`<`, `<=`, `>`, `>=`, `==` and `!=` compare two expressions and produce
a single comparison expression. Comparisons do not chain: `1 < 2 < 3`
is refused, and the message says to write `1 < 2 and 2 < 3`.

```python
print(1 < 2, 2 <= 2, 3 > 4, 3 >= 3, 2 == 2, 2 != 3)
```

All six take two operands of one type, as the arithmetic operators do:
two `Int`s or two `Float`s, and `==` and `!=` additionally two
`String`s or two `Bool`s. On Floats the comparison is IEEE's, which is
where NaN's behaviour comes from (see "Float literals" above): `nan ==
nan` is false and `nan != nan` true.

```pyking
print(1.5 < 2.5, 1.5 == 1.5, "a" != "b")
```

**`==` and `!=` on compound values** compare them part by part: two
lists of the same elements in the same order, two tuples of equal
parts, two values of a struct or a datatype built by the same
constructor from equal fields. A Float inside compares by IEEE's rule
still, so `[nan] == [nan]` is false.

```pyking
struct Point(x: Int, y: Int)

datatype Shape:
    Circle(r: Float)
    Rect(w: Float, h: Float)

print([1, 2] == [1, 2], (1, "a") != (1, "b"), Point(1, 2) == Point(1, 2), Circle(1.0) == Rect(1.0, 1.0))
# true true true false
```

A value compared this way holds only what `==` compares: a function
has no equality, and an array, a DynArray, a MutMap and a `mutable struct` have
an identity instead, which `same(a, b)` asks about -- so `==` on a list
of functions or a tuple holding an array is refused, naming what it
holds. So is `==` on a type variable, `def f(x: a, y: a)`, which could
stand for a function. `<`, `<=`, `>` and `>=` stay the scalars'.

### Remainder and power

`%` is the remainder and `^` the power, both over `Int` and `Float`
with two operands of one type, as the other arithmetic operators are.

```pyking
print(7 % 3, -7 % 2, 7.5 % 2.0)     # 1 -1 1.5
print(2 ^ 10, 2 ^ 3 ^ 2, -2 ^ 2)    # 1024 512 -4
print(2.0 ^ 0.5)                     # 1.4142135623730951
```

- **`%` truncates toward zero**, as `/` does, so `a == (a / b) * b + a % b`
  for any two Ints and the remainder takes the sign of `a`: `-7 % 2` is
  `-1`, where Python's is `1`. `math.int::mod` is the remainder that is
  never negative. On two Floats `%` is IEEE's `fmod`. An Int `%` by zero
  is what `/` by zero is (see `docs/targets.md`).
- **`^` is the power**, as in mathematics -- Python's `**` is refused
  with a message saying so. It associates to the right, so `2 ^ 3 ^ 2`
  is `2 ^ 9`, and binds tighter than unary minus, so `-2 ^ 2` is
  `-(2 ^ 2)`, as `-2²` is. Its right operand may be negated:
  `2.0 ^ -1.0` is `0.5`. An Int raised to an Int is an Int, so the
  exponent is at least 0; a negative one is a runtime error in the
  interpreter and undefined elsewhere. A Float power is IEEE's `pow`.
- `%` binds as `*` and `/` do; `^` binds tighter than every other
  operator, and looser than a call.

### Boolean operators

`and`, `or` and `not` combine Bools, as in Python, and may also be
written `&&`, `||` and `!`, as in C, Java and JavaScript. The two
spellings are one operator: the same types, the same short-circuit.

```pyking
x = 5
done = false
if x > 0 and not done: print("words")
if x > 0 && !done: print("symbols")
print(true or false, false || true, not true, !false)
```

- **Short-circuit**: `a and b` evaluates `b` only when `a` is true, and
  `a or b` only when `a` is false, on every target.
- **No truthiness**: both operands are Bools. `if xs:` and `1 and 2` as
  a condition are refused rather than read as "not empty" or "not zero"
  -- there is no conversion to Bool but `bool(x)`.
- **Precedence**: both spellings of `or` bind looser than both of
  `and`, which bind looser than `not`, which binds looser than a
  comparison -- Python's order, so `x > 0 and not done` needs no
  parentheses. `!` is the exception: it binds as tightly as unary minus,
  as in C, so `!a == b` is `(!a) == b` while `not a == b` is
  `not (a == b)`.
- The spelling written is kept: `pyk compile -t pyking` prints a program
  back with `&&` where `&&` was written.

On two Ints the words `and`, `or` and `not` are the bitwise operators
instead (see "Bitwise operators"); the symbols `&&`, `||` and `!` are
Bool's alone, because in C and JavaScript `5 && 2` is `1` and `!5` is
`0`, and a different answer with no error would be a trap:

```
'prog.pyk' 1:6-1:12 Type error: `&&` cannot be applied to Int and Int;
  it accepts Bool && Bool. On Ints, write 'and' or '&'
```

### Bitwise operators

On two Ints, `&` is bitwise and, `|` bitwise or, `xor` exclusive or,
`~` bitwise not, and `<<` and `>>` shift left and right. The words
`and`, `or` and `not` are bitwise on Ints too, as they are logic on
Bools, and so is `xor`: on two Bools it is true where exactly one of
them is, as `!=` is.

```pyking
flags = 0b0101
print(flags & 0b0100, flags | 0b0010, flags xor 0b1111, ~flags)   # 4 7 10 -6
print(12 and 10, 12 or 10, not 0)                                  # 8 14 -1
print(1 << 4, 256 >> 2, -8 >> 1)                                   # 16 64 -4
print(true xor false, true xor true)                               # true false
```

- **Ints only, but for `xor`**: `&` and `|` on two Bools are refused
  with "On Bools, write 'and' (or '&&')". `xor` takes two Bools or two
  Ints. The words on Ints have no short-circuit: `0 and f()` still calls
  `f()`, and neither does `xor`, which needs both sides.
- **Precedence is Python's**: tighter than a comparison, so
  `flags & 4 == 4` is `(flags & 4) == 4`; among themselves `|` is
  loosest, then `xor`, then `&`, then the shifts, all looser than `+`.
  The words `and` and `or` keep their own, looser, level on Ints as
  well, so a mask test with them is parenthesized:
  `(flags and 4) == 4`.
- **`>>` keeps the sign** on every target: `-8 >> 1` is `-4`. `~n` is
  `-n - 1`.
- A shift by a negative count, or by 32 or more, is undefined, as Int
  overflow is (see "Integer and string literals"); every target agrees
  inside the signed 32-bit range.
- `^` is the power, not exclusive or as in Python and C: exclusive or is
  the word `xor`.

### Indexing

`xs[i]` is element `i` of the list `xs`, counting from 0. The index is
an `Int`, and an expression of any list type may be indexed -- a name,
a call's result, another index:

```pyking
xs = [10, 20, 30]
rows = [[1, 2], [3, 4]]
print(xs[0], xs[2], xs[len(xs) - 1], rows[1][0])   # 10 30 30 3
```

- An index binds as tightly as a call and a field, and the `[` is on
  the row the list ends on: a `[` starting the next line starts a list
  literal there, as a `(` there starts a new statement.
- A list is never changed: there is no `xs[i] := v`. An array's
  element is written that way (see "Arrays").
- An array is indexed the same way, and an index outside it is a
  runtime error on every target.
- An index outside the list -- negative included -- is a runtime error
  in the interpreter (`the index 5 is outside a list of 2 elements`) and
  whatever the host does with it in compiled code.
- A String is indexed too: `s[i]` is its character at position `i`,
  counting code points, and is a `Char` (see "Char literals"). An index
  outside the String is a runtime error in the interpreter (`the index 9
  is outside a String of 3 characters`).
- A tuple's part is taken with a number written in the program,
  `a[2]` (see "Tuple literals"); a variable index is refused, since
  the parts may differ in type. A tuple is also taken apart by a
  pattern or a `let`.

### Function calls

A call is a callee expression followed by `(`, a comma-separated list of
argument expressions, and `)`. Calls may be nested and may appear anywhere
an expression is expected.

```python
def add(a, b):
    return a + b


print(add(2, 3), add(add(1, 1), 5))
```

### Evaluation order

The pieces of an expression are evaluated **left to right**: an
operator's left operand before its right, a call's arguments in the
order they are written, and all of a call's arguments before the call
itself. The whole of the left operand runs before any of the right one
begins, so nesting does not change the rule.

This only matters when more than one piece has an effect — today, when
more than one of them *prints*.

```python
def step(label: String, value: Int) -> Int:
    print("step", label)
    value


sum = step("a", 1) + step("b", 2)
print("sum", sum)
```

```
step a
step b
sum 3
```

A condition is an expression like any other, so a `while` orders its
condition's pieces the same way on every turn. The branches of an
`if`/`then`/`else` expression are the exception that follows from what
`if` means rather than a special case: only the chosen branch runs at
all, and its own pieces then run left to right.

### `if`/`then`/`else` expressions

`if cond then e1 else e2` is an *expression*: it evaluates `cond`, then
yields `e1` or `e2`, whichever the condition selects — only the chosen
branch is evaluated. Python writes the same thing with the condition in
the middle, so (unlike most examples in this document) the following is
Pyking source, not valid Python; it compiles to Python's conditional
expression `e1 if cond else e2`.

Unlike the `if` *statement*, the `else` is mandatory — an expression must
always produce a value. The branches reach as far right as they can, so
parenthesize when mixing with operators, and an `else` branch that is
itself an if expression chains flat, reading like an `elif` ladder.

```pyking
def sign(x): if x < 0 then "negative" else if x == 0 then "zero" else "positive"


def clamp(x, lo, hi):
    y = if x < lo then lo else x
    return if y > hi then hi else y


print(sign(-5), sign(0), sign(7))
print(clamp(42, 1, 10))

# The `+ 1` belongs to the else branch; parenthesize to apply it to the
# whole expression instead.
print(if 1 < 2 then 100 else 200 + 1)
print((if 1 < 2 then 100 else 200) + 1)

# Parentheses are required around an if expression used as a
# comprehension filter (see the notes on the Grammar).
print([x for x in [1, 2, 3, 4] if (if x < 3 then true else false)])
```

### Lambdas — Pyking extension

`lam x. x + 1` is an expression that is a function, written as in the
lambda calculus (`λx. x + 1`): the keyword `lam`, the parameters, a `.`
and the body. One parameter with no type needs no parentheses, so
`lam x. x + 1` and `lam (x). x + 1` are the same thing; several need
them, and so does a parameter with a type -- `lam (n: Int). n - 1` --
since a type may hold a `.` of its own (`geo.Point`, `all a. a`), and in
parentheses it ends at the `)`. No parameters is `lam (). e`. The body
is **one expression** — there is no block form.

The body takes everything to its right that one expression can hold, so
a lambda binds looser than every operator and associates to the right:
`lam x. lam y. x + y` is curried. A comma ends it, since `lam x. a, b`
is a pair whose first element is the lambda.

`x => x + 1`, the spelling Pyking had before `lam`, is refused with
`a lambda is now written 'lam x. x + 1'`; `lam x, y. e` and
`lam x: Int. e` are refused too, each with the parenthesized form to
write.

```pyking
double = lam x. x * 2
add = lam (x, y). x + y
typed = lam (n: Int). n - 1
nothing = lam (). 7

print(double(21), add(3, 4), typed(10), nothing())

# A lambda answering with a lambda; a lambda associates to the right, so
# no parentheses are needed.
adder = lam x. lam y. x + y
print(adder(6)(7))

# An `if` expression is one expression, so it is a body like any other.
sign = lam n. if n < 0 then 0 - 1 else 1
print(sign(-5), sign(5))
```

A lambda captures what is bound where it is written, exactly as a `def`
body does, and a later binding of a name is a new binding rather than a
write to the old one — so what a lambda captured does not change under
it (see "Names and scoping").

```pyking
base = 100
shift = lam n. n + base
base = 200
print(shift(1))     # 101: the binding `shift` captured
```

**A lambda is monomorphic.** Its parameters are one type, settled
between its body and its uses, and never generalised; a `def` with the
same body is polymorphic and serves every type at once. That is
Hindley-Milner's own distinction between a `let`-bound definition and a
lambda-bound one, and it is the whole of the difference here:

```pyking
def named(x): x
print(named(1), named("a"))     # fine: `named` is polymorphic

id = lam x. x
print(id(1))
# print(id("a"))                -- error: `id` is Int -> Int by now
```

Two more rules follow from a lambda being an expression rather than a
definition. A lambda parameter may not have a default value, since a
default belongs to the scope a definition is written in. And a lambda
parameter is a binding like any other, so it may not shadow a `var`.

**A lambda argument is checked last.** In a call, every other argument
is checked first, and a lambda's parameters with no type written take
the ones its parameter has by then: in `apply(lam p. p.x, points)` the
list says `p` is a Point, although the lambda is written first. Only the
checking waits; the arguments still run in the order written (see
"Evaluation order").

### Let expressions — Pyking extension

`let target = value in body` is an expression: `value` is evaluated
once, bound to `target`, and the whole is worth `body`. The target is
what an `=` binding takes — a name, or a tuple taken apart — with an
optional annotation, checked as a binding's is. What it binds is seen by
the body and nowhere else, not even by `value`.

```pyking
foo = let x = 78 in x + 1
print(foo)                                  # 79

# One binding per `let`; a later one sees the earlier.
print(let a = 2 in let b = a * 3 in a + b)  # 8

pair = (1, (2, 3))
print(let (x, (y, z)) = pair in x + y * z)  # 7
print(let t: (Int, String) = (4, "four") in t)
```

Like a lambda, the body takes everything to its right that one
expression can hold, so parentheses end it: `1 + (let x = 10 in x) * 2`
is 21. A name a `let` binds starts with a lowercase letter, may not
shadow a `var`, and may not be bound twice in one target.

## Names, bindings and scope

> **Available:** in every module · **Compared with Python:** differs --
> every block is a scope, and `=` makes a new binding, never an update

A name is bound by `=`, by a `def`, by a parameter, by a `for` loop or by
a pattern. Every block is a scope, so a name bound inside an `if` or a
loop body is gone after it, and every use of a name is checked at
compile time.

### Immutable bindings (`=`) and tuple destructuring

`name = expr` binds `name` to the value of `expr`. Per the Pyking design,
this is a binding, not a mutation — it is not meant to update an existing
variable in place (the bootstrap parser accepts the syntax as shown; there
is no evaluator yet to enforce the distinction at runtime).

```python
x = 1
x = x + 1
print(x)
```

The left-hand side of `=` may also *destructure* a tuple value into
several names at once, either with or without parentheses, and nesting
freely — this is the only place in Pyking where the two forms interact:
the right-hand side is parsed with `tuple_or_expr` (so it may itself be a
bare tuple), while the left-hand side is a `target`, always resolved
independently of what the right-hand side turns out to be (there is no
type checker to confirm the two shapes actually match — a mismatched
tuple arity is only caught when the program runs).

```python
a, b = 1, 2
(c, d) = (10, 20)
(e, (f, g)) = (1, (2, 3))
(h,) = (99,)

print(a, b, c, d, e, f, g, h)
```

### Names and scoping

Pyking is **lexically scoped**: every use of a name refers to the
innermost enclosing binding of that name, decided entirely by where the
code is written. A scope is a function body or any indented block — the
body of an `if`/`else` branch, a `for`, `while` or `loop` body, a `case`
arm, a value-form branch — plus a list comprehension and the file's top
level.
Names bound inside a scope are not visible outside it:

```pyking
total = 0

if 1 < 2:
    inner = total + 1
    print(inner)

# `inner` is not in scope here -- using it is a compile-time error.
```

**What binds a name.** An `=` binding, a `var` declaration, a `def` (its
own name, visible throughout the block it is written in — see "Bindings
are sequential — except `def`" below), a parameter, a `for` variable, a
`loop` accumulator, a pattern variable in a `case` arm or
comprehension. All of them behave
the same way with respect to *scope*; they differ only in when within
that scope the name becomes visible.

**Shadowing.** Any of those may reuse a name that is already in scope;
the inner binding wins until its scope ends, and the outer one is
untouched and visible again afterwards. Two `=` bindings of the same name
in one scope are the same thing — the second shadows the first, which is
why a binding may change what a name means (and even its type) without
ever being an update:

```pyking
n = "outer"


def describe(n):
    "param " + string(n)


print(describe(1), n)
```

**A `def`'s name is the exception to that.** Within one block, a
function name means exactly one thing: two `def`s of the same name are
an error, and so is any *other* binding of a name a `def` in that block
uses — in either order, and whatever the binding form:

```pyking
# Each of these is a compile-time error:
#   f = 1              def f(n): n * 2       (a binding and a function)
#   def f(n): n * 2    f = 1                 (the same, written the other way)
#   var f = 1          def f(n): n * 2       (a variable and a function)
#   def f(n): n        def f(n): n * 2       (two functions)
```

This is what makes the next rule safe. A function's name is visible
*throughout* its block, so if the name could also mean something else
there, a use of it would have two candidates and no reason to prefer
either — is `use()` below returning the number or the function?

```pyking error
f = 1

def apply(): f          # rejected: which `f`?

def f(n): n * 2
```

Nothing forbids the *name*; it forbids sharing a **block**. A nested
block may shadow a function freely, because there the answer is never in
doubt:

```pyking
f = 1


def apply():
    def f(): 5        # a different block: this shadows the binding
    return f()


print(apply())           # 5
```

**The other restriction:** a `var` may not be shadowed. While a mutable
variable is in scope, no binding of any kind may reuse its name — not an
`=` binding, parameter, `for` variable, pattern variable, `def`, or
another `var`:

```pyking
use mutation

var count = 0

# Each of these is a compile-time error while `count` is in scope:
#   count = 1                  (binding shadows the variable)
#   def f(count): ...          (parameter shadows it)
#   for count in range(3): ... (loop variable shadows it)
```

This is what makes `:=` unambiguous. `count := 1` updates the mutable
variable `count` denotes; if an inner scope could rebind that name to
something immutable, a reader would have to search every enclosing scope
to know whether a given `:=` updates the variable, is an error, or
reaches a *different* variable of the same name. With shadowing
forbidden, the answer is always the nearest `var` — and correspondingly
`:=` requires one: applying it to a binding, parameter, or pattern
variable is an error, not a silent conversion.

A `var` may itself shadow any *immutable* name, and two sibling scopes
may each declare their own `var` of one name, since neither is in scope
where the other is:

```pyking
use mutation

count = 100


def tally(items):
    var count = 0
    for item in items:
        count := count + item
    return count


print(tally([1, 2, 3]), count)
```

**Bindings are sequential — except `def`.** A scope's names come into
being in the order they are written, so a name must already be bound
where it is used:

```pyking
# total = later + 1     -- error: `later` is not bound yet
later = 41
total = later + 1
```

**Functions are the exception**: every `def` in a block is in scope
throughout that block, from its first line, not from the `def` onward.
That is what makes a function usable before it is written — its own
recursive calls, two functions that call each other, a helper defined at
the bottom of the file — and it is safe to do for a `def` and not for an
`=` binding, because a `def` says what its name means on the `def`
itself, while a binding's meaning is whatever its right-hand side works
out to.

```pyking
def is_even(n):
    if n == 0:
        true
    else:
        is_odd(n - 1)        # written below; in scope anyway


def is_odd(n):
    if n == 0:
        false
    else:
        is_even(n - 1)       # and its own name, so plain recursion too


print(is_even(10), is_odd(10))
```

It applies per block, so a `def` inside a function body — or inside one
branch of an `if` — is in scope for that body or that branch, and
nowhere else. Nested functions may be mutually recursive on exactly the
same terms.

**Only the *names* are visible ahead — not the values.** A function
body sees whatever is bound *where the body is written*. Rebinding a
name afterwards makes a new binding; it does not reach back into a
function that already captured the old one:

```pyking
x = 1


def show() -> Int:
    return x


x = "two"
print(x, show())        # two 1
```

`show` was written where `x` was `1`, so that is the `x` it returns —
even though the name means something else, of another type, by the time
`show` is called. This follows from `=` being a binding rather than an
assignment, and it is what lets the type checker say anything reliable
about a function at all.

The two rules meet like this: the *name* of a `def` written below is
already usable, but the *bindings* it captures are the ones above it:

```pyking
x = 1


def f():
    return g()          # `g` is written below -- fine, it is a function


x = 2


def g():
    return x            # the `x` visible here: the second binding


print(f(), g())         # 2 2
```

A `var` is the deliberate other half: `:=` updates the one binding
rather than making a new one, so a function reading a `var` sees the
updates. That is what a `var` is for.

```pyking
use mutation

var counter = 0


def read(): counter


counter := 42
print(read())           # 42
```

A loop binds afresh on every turn — its variable and everything in its
body — so a `def` written inside one keeps the turn it was written on,
not the last. Functions written in the same turn that call each other
find each other's copy from that turn, wherever in the body they are
written:

```pyking
fns =
loop made = [] for i in range(3):
    def show(): i
    made + [show]

for f in fns:
    print(f())          # 0, then 1, then 2
```

The design behind these rules, the alternatives, and how other languages
answer the same question are in
[docs/defshadow.md](docs/defshadow.md).

Being *in scope* is not the same as having *run*, though. A function
value comes into being when its `def` is reached, so a call that
executes before that fails at run time, exactly as the same program
would in Python:

```pyking
def top(n):
    helper(n)          # fine: `top` is called below, after both defs


def helper(n):
    n + 1


print(top(1))

# print(later(1))     -- compiles, but fails at run time: `later` has
# def later(n):          not been reached yet
#     n
```

**Checking.** All of this is checked statically, before any code is
generated, and reported as a `Name error` against the offending source
position. A handful of names are predefined and count as bound
everywhere — `print`, `debug`, `range`, `string`, `len`, `int`, `float`
and `bool` — since no
Pyking program
declares them; every other unbound name is an error. They are host
*operations*, not values: each may be called, and using one as a value
(`f = print`) is an error. `range(n)` yields a list of `Int`, which is
what the language has — there is no lazy-sequence type — though
iterating one with `for` need not build it. `print` produces no
value: it yields unit, `()`, so it is meaningful as a statement and not
as something to bind or return. Unit prints as `()` — the same in every
backend, whatever the host language calls its own absence of a value.

**Compiling preserves this.** A backend whose own scoping is coarser than
Pyking's has to work to keep these rules; how each one does is a compiler
concern rather than a language one, described in
[docs/targets.md](docs/targets.md).

## Mutable state

> **Available:** with `use mutation` (pointers with `use mutation,
> pointers`) · **Compared with Python:** differs -- a variable is
> declared with `var` and changed with `:=`

State that changes over time is written explicitly. A `var` is the one
kind of name that may change, `:=` is the one way to change it, and a
`mutable struct` is the one kind of record whose fields may be written.

### Mutable variables (`var` and `:=`) — Pyking extension

`var name = expr` declares a new mutable variable, initialized to the
value of `expr`. Once declared, it is updated with `name := expr`, not
`=`. Both need `use mutation` at the top of the module (see "Features
turned on with `use`"). Since `:=` is what every later write uses,
`var name := expr` is accepted too, and means the same declaration;
`-t pyking` writes it back with `=`. A `var` declares one name, and a
declaration that is not `var name = expr` or `var name: Type = expr` is
refused at the token that goes wrong, with the form it should take.

A `var`'s type is its starting value's, or the type written after its
name, as on an `=` binding: `var best: [Int] = []` says what the empty
list holds, and `var found: Option(String) = None` what the `None`
does. The written type is checked against the starting value, and
every `:=` after must give a value of it. A `var` of a class or
interface takes an object of a class below it, when declared and with
each `:=` (see "Where an object is seen as a supertype").

```pyking
use mutation

var total = 0
total := total + 1
var best: [Int] = []
best := best + [total]
print(total, best)   # 1 [1]
```

**A mutable variable may hold a value of any type**: a number, a
String, a tuple, a list, a datatype's value or a function. What changes
is which value the name holds; a list held by a `var` is still never
changed in place, so updating one builds the new list and stores it:

```pyking
use mutation

var balls = [(10, 20), (30, 40)]
balls := [(x + 1, y) for (x, y) in balls]
balls := balls + [(0, 0)]
print(balls)
```

Its type is its initializer's, decided once, and every `:=` must give
that same type — a mutation is not a rebinding, so it cannot change what
the name holds. Nothing else marks the name as mutable: reading one
yields an ordinary value of that type, usable anywhere an immutable one
is, which is why `total` above is added to, compared and printed like
any binding. (There are no references or pointers yet; when there are,
that reading step becomes something a program can talk about.)

A mutable variable is also the one name that may not be shadowed, and
`:=` only ever accepts one — both checked at compile time, and neither
of them a question about types; see "Names and scoping" below.

**Compound assignment.** `name op= expr` is `name := name op expr`, for
every arithmetic and bitwise operator: `+=`, `-=`, `*=`, `/=`, `%=`,
`^=`, `&=`, `|=`, `<<=`, `>>=` and `xor=`. It is checked exactly as the
`:=` it means is, so it needs `use mutation` and a `var`, and the
operator's result must be the variable's own type: `ratio /= 2` on a
Float is refused, since Pyking mixes no numbers, and `ratio /= 2.0` is
what works. The right-hand side is one whole expression, so
`n *= 1 + 2` is `n := n * (1 + 2)`:

```pyking
use mutation

var count = 10
count += 5          # 15
count *= 1 + 2      # 45
var greeting = "hello"
greeting += ", world"
var bits = 12
bits <<= 2          # 48
print(count, greeting, bits)
```

**Several at once.** `a, b := e` writes several mutable variables from
one tuple, and the names may nest to match its shape:
`(x, (y, z)) := (1, (2, 3))`. The value is worked out once, in full,
and only then is each name written, left to right — so `a, b := b, a`
swaps them, where two `:=` in a row would not. Each name must be a `var`
of the part's type, and is named once. This is how a function updates
several variables: it returns their new values, and one `:=` stores
them (there are no reference parameters):

```pyking
use mutation

def divmod(n: Int, d: Int) -> (Int, Int):
    (n / d, n % d)

var q = 0
var r = 0
q, r := divmod(17, 5)
var a = 1
var b = 2
a, b := b, a
print(q, r, a, b)       # 3 2 2 1
```

`+=` on a String or a list joins, as `+` does, and builds a new value:
a list held by a `var` is still never changed in place, so a binding
that held the old list keeps it. Like `:=`, a compound assignment is a
statement with no value of its own: `print(count += 1)` is refused.
There is no `++`, and no `and=`/`or=`. `-t pyking` prints one back as
it was written.

### Mutable structs (`mutable struct`) — Pyking extension

A **`mutable struct`** is a struct whose fields are written in place. Its
values are *shared*: every name, parameter, element and field holding
one holds the same struct, so a write through any of them is seen
through all -- Java's objects and Python's class instances work this
way. A plain `struct` stays a value that never changes. Declaring,
making and writing a `mutable struct` need `use mutation`; reading, passing,
returning and holding one do not.

```pyking
use mutation

mutable struct Point(x: Int, y: Int = 0)

p = Point(5)
p.x := 10
p.y += 1
q = p
q.x *= 3
print(p, same(p, q))        # Point(30, 1) true
```

**Declaring one.** `mutable` goes in front of `struct`, and makes every
field writable. `mutable` is a keyword, and the old spelling, `var
struct`, is refused with a hint; the rest is as "Structs" says -- fields in parentheses
or on indented lines, defaults, type parameters, `public`. A `mutable
struct` has at least one field, since one with none has nothing to
write. Only a struct is written in place: `mutable datatype` is refused, and
a datatype's or a plain struct's field is never written.

**Writing a field.** `p.x := e` writes the field `x` of the struct `p`
holds, and the compound forms (`p.x += 1`, every one "Mutable variables"
lists) read it and write it back. The left side is any expression
giving a `mutable struct`, followed by a field: `points[i].x := 0`,
`player().score += 1`, `box.inner.y := 8` -- the last needs `inner` to
be a `mutable struct` too.

- **`var` is for rebinding, not for writing.** `p = Point(1, 2)` binds
  `p` once, and `p.x := 3` still writes the struct: whether a field may
  be written is its type's question, as an array's element is. A
  function's parameter, never a `var`, writes the struct it was given.
  `var p = ...` is what lets `p := Point(0, 0)` make `p` name another
  struct.
- **A write runs in a fixed order.** `p.x := e` works out `p`, then
  `e`, and writes into the struct `p` was, even if `e` made `p` name
  another one. A compound form reads the field between the two.
- **`=` does not write.** `p.x = 1` is refused with "did you mean `p.x
  := v`?". Writing a plain struct's field is refused with how to build a
  changed copy, `Point(x = ..., ..old)`, or to declare it `mutable struct`.

**Making one.** A `mutable struct`'s constructor is called as any struct's,
with defaults and named arguments, and makes a new, separate struct
each time. `Point(x = 1, ..p)` makes a new struct too: `p` is not
changed, and a mutable field the two would hold -- an array, another
`mutable struct` -- is shared by both. Making one needs `use mutation` in
the module that makes it, wherever it was declared; a module without it
may still hold, read and pass on one another module made.

**Reading one.** `p.x` reads the field as it is now, and a pattern
`case Point(x, y):` reads every field it names as the struct is when it
is matched; a guard that writes a field is seen by the cases after it.

**Identity.** `same(p, q)` asks whether two names hold one struct, as it
does for arrays. `==` compares no structs: whether two hold the same
fields is a function the program writes. A new struct holding the same
fields is `copy(p)`, and one sharing nothing writable with `p` is
`deepcopy(p)` (see "Copying").

```pyking
use mutation

mutable struct Counter(n: Int)

def bump(c: Counter) -> ():
    c.n += 1

a = Counter(0)
b = a
bump(b)
print(a.n, same(a, b), same(a, Counter(1)))     # 1 true false
```

**Linked structures.** A `mutable struct` may hold a value of its own type,
through a datatype that can also hold nothing -- there is no null --
which is how linked lists, trees and graphs are built, cycles and all:

```pyking
use mutation

datatype Link:
    End
    Next(node: Node)

mutable struct Node(value: Int, next: Link)

a = Node(1, End)
b = Node(2, Next(a))
a.next := Next(b)
print(a)        # Node(1, Next(Node(2, Next(...))))
```

**Printing** is as for a struct, `Point(30, 1)`. A struct -- or an
array -- met again *inside itself*, a cycle, prints `...` where it
repeats, so printing always ends; one that is only shared, the same
struct twice in an array, prints in full each time. `string(p)`, the
REPL and the debugger show the same text. `print(p, f(p))` works out
every argument before it writes any, so a change `f` makes to `p` is
printed.

**Types.** A `mutable struct` with a type parameter, `mutable struct Cell(value:
a)`, is one type once made: the first use that decides its parameter
decides it everywhere. One that nothing decides, `c = Cell([])`, is
`Cell([a])`, as an empty array is `Array(a)`.

**Targets.** Every target compiles them: a class with fields that can be
written on Python and JavaScript, a final class on Java, a record with
`mutable` fields on OCaml, and on C a pointer to a struct, which plain C
mallocs and never frees and `c23-gc` takes from the collector.

### Copying (`copy` and `deepcopy`)

An array, a DynArray, a MutMap, a view, a `mutable struct` and an
object are *shared*: `b = a` and passing `a` to a function hand over
the same one, so a change through either name is seen through both
(see "Mutable structs" and "Classes and interfaces"). Two builtins make
a separate one instead. Both work on a value of any type, in every
module, with no `use` line:

- **`copy(x)`** makes a *shallow* copy: a new outermost array,
  DynArray, MutMap, `mutable struct` or object, holding the same
  elements, entries or fields as `x`. What those hold is shared by the
  original and the copy.
- **`deepcopy(x)`** makes a *deep* copy: a value equal to `x` that
  shares nothing writable with it. Every array, DynArray, MutMap, view,
  `mutable struct` and object reachable from `x` is copied.

```pyking
use mutation

mutable struct Point(x: Int, y: Int)

points = array([Point(1, 1), Point(2, 2)])
shallow = copy(points)
deep = deepcopy(points)

shallow[0] := Point(9, 9)    # changes only the shallow copy's array
deep[1].x := 20              # changes only the deep copy's point
shallow[1].x := 30           # changes the point both arrays share

print(points)                # array([Point(1, 1), Point(30, 2)])
print(shallow)               # array([Point(9, 9), Point(30, 2)])
print(deep)                  # array([Point(1, 1), Point(20, 2)])
print(same(points[1], shallow[1]), same(points[1], deep[1]))   # true false
```

What each gives, by the value copied:

| The value | `copy(x)` | `deepcopy(x)` |
|---|---|---|
| Int, Float, String, Char, Bool, `()` | `x` itself | `x` itself |
| a list, tuple, Map, plain `struct`, datatype | `x` itself: it never changes, so a copy could not be told from it | a new one whose parts are deep-copied |
| an Array, a DynArray | a new one holding the same elements | a new one, each element deep-copied |
| a MutMap | a new one holding the same entries, in the same order | a new one, the same keys, each value deep-copied |
| a view | a view with the same bounds, of a copy of the whole array behind it | the same, the array deep-copied |
| a `mutable struct` | a new struct holding the same fields | a new struct, each field deep-copied |
| an object | a new object of the class it *is* (a `Shape` holding a `Square` copies to a `Square`), holding the same fields, private and inherited ones included | a new object of that class, each field deep-copied |
| a function | `x` itself | `x` itself: a function is shared, as in Python's `copy.deepcopy` |
| a pointer | `x` itself | refused (below) |

**Sharing and cycles are kept.** A deep copy copies each array, struct
and object once. If one is reached twice in `x`, the copy reaches its
copy twice. A cycle (`a.next` leading back to `a`) gives a copy with the
same cycle, and copying it always ends. A view and the array behind it,
both inside `x`, give a view of the new array:

```pyking
use mutation

mutable struct Cell(value: Int)

shared = Cell(0)
pair = array([shared, shared])
copied = deepcopy(pair)
copied[0].value := 5
print(copied, same(copied[0], copied[1]), same(copied[0], shared))
# array([Cell(5), Cell(5)]) true false
```

**A deep copy copies everything reachable.** An object that holds a
reference to a large structure -- a `Player` holding the whole `Game` it
is in -- drags a copy of all of it along. Where only the outermost value
should be new, `copy` is the one to use, and a struct's own fields can
be copied by hand with `Point(..p)`.

**Where each is refused.** Both are made for the type at the call, so
the type must be known there: `def f(x: a) -> a: copy(x)` is refused,
since a type variable says nothing about what to copy. A definition
with no annotations is not generalised over a type it copies; its first
use decides that type, as for `+`. `deepcopy` also refuses a pointer
anywhere in the type, since the place a pointer points at is not part
of the value. `copy` takes one, and the copy holds the same pointer.

```pyking error
use mutation, pointers

mutable struct Node(value: Int, at: Ptr(Int))

var x = 1
n = deepcopy(Node(1, &x))
```

```
'node.pyk' 6:13-6:24 Type error: 'deepcopy' cannot be applied to Node;
  a pointer cannot be deep-copied, since the place it points at is not
  part of the value, and the field 'at' of Node is a Ptr(Int);
  copy(x) copies only the outermost value, sharing what it holds
```

A class below an interface may hold a pointer that the module copying
the interface cannot see: a class of another module (see "Classes across
modules"). A deep copy that meets one stops the program with `deepcopy
met a pointer, which cannot be deep-copied`.

**Identity and equality.** A copy of a shared value is a new one, so
`same(copy(a), a)` is `false`. Where `==` compares the type, it answers
`true` for a copy of a value that has not been changed since.

**Targets.** Every target makes both copies:

- Python, JavaScript and Java by walking the value at run time, with a
  table of what has been copied.
- C by a copy function written for each type, and each class's
  descriptor holding the function that copies one of its objects.
- OCaml makes `copy` for the type at the call, and `deepcopy` by walking
  the value's own blocks.

### Pointers — Pyking extension

`use pointers` adds C's pointers -- without null, arithmetic or freeing
-- for teaching how memory is addressed. It needs `use mutation` in the
same module: a pointer is a way to write to a variable.

```pyking
use mutation, pointers

def swap(a: Ptr(Int), b: Ptr(Int)) -> ():
    t = *a
    *a := *b
    *b := t

var x = 1
var y = 2
swap(&x, &y)
print(x, y)            # 2 1
```

- **`&place`** is a pointer to a place something may write: a `var`, an
  element of an array or of a view (`&a[i]`, which is the array's), a
  field of a `mutable struct` (`&p.x`), or what a pointer points at (`&*p`
  is `p`). Its type is `Ptr(T)`. An `=` binding, a list's or a DynArray's
  element, a plain struct's field, a call's result and a literal have
  no address, and `&` of one is refused with the reason.
- **`*p`** reads what `p` points at, now; **`*p := v`** and the compound
  forms (`*p += 1`) write it, the pointer worked out before the value.
  A field through a pointer is written `(*pp).x`, as in C; there is no
  `->` and no automatic dereferencing.
- **`&` and `*` are prefix** where an operand starts, and bitwise and
  and times between two operands, as `-` is negation or subtraction. A
  line starting with `*` or `&` is a statement of its own: `*p := 5`.
- **Equality.** `p == q` is true when both name one place. A pointer is
  never a MutMap's key.
- **Printing** writes what a pointer points at, `Ptr(12)`, never an
  address, so every target prints the same.
- **Lifetime.** A `var` whose address is taken lives as long as a
  pointer to it, even after its function returns -- except on plain C,
  which refuses a pointer to a local that would outlive its function
  (C would leave it dangling); `c23-gc` keeps such a variable on its
  collected heap.
- **None.** A pointer that may point nowhere is `Option(Ptr(T))`:
  `None`, or `Some(&x)`, matched before it is used.

docs/pointers.md has the whole story, with each target's
representation.

## Functions

> **Available:** in every module · **Compared with Python:** mostly the
> same; a body's last statement is its value, and default and named
> arguments are checked at compile time

A function is defined with `def`. Annotations are optional: where they
are left out, the checker infers the most general type. A function body
answers the value of its last statement, so `return` is needed only to
leave early.

### Function definitions (`def`)

`def name(params):` introduces a function with a comma-separated parameter
list, followed by an indented block of statements as its body.

```python
def average(a, b):
    return (a + b) / 2


print(average(4, 8))
```

A body that is one expression may be written on the header's own line,
after the `:` (see "A block on its header's own line" in the Grammar). It is the
same body: one statement, in tail position, so it supplies the
function's value exactly as an indented one does. A body that binds a
name or branches as a statement goes under the header, where it is
plain.

```pyking
def average(a, b): (a + b) / 2
def swap(a, b): b, a

print(average(4, 8))
print(swap(1, 2))
```

Annotations are unaffected — the `:` that opens the block is the one
that was always there:

```pyking
def average(a:Int, b:Int) -> Int: (a + b) / 2
```

When the body stops fitting beside the header, indent it under the
header instead. Nothing else changes:

```pyking
def scaled(a, b):
    (a + b) * 2


def sign(n: Int) -> String:
    if n < 0 then "negative" else "positive"


print(scaled(1, 2), sign(-3))
```

### Default parameters

A parameter may be given a **default**: an expression used when a call
leaves that argument out.

```pyking
def greet(who: String = "world", times: Int = 1) -> Int:
    print("hello, " + who)
    return times


print(greet())               # hello, world
print(greet("pyking"))       # hello, pyking
print(greet("a", 3))         # hello, a
```

Every parameter after the first one with a default has one too, so a
positional call is never ambiguous about which parameter it filled:

```pyking error
def f(a: Int = 1, b: Int) -> Int: a + b     # refused
```

A default is an ordinary expression, and it is evaluated **in the scope
the `def` is written in, at each call that omits the argument**. Both
halves matter. Rebinding a name after the definition does not change
what the default is worth:

```pyking
size = 10


def scaled(x: Int = size) -> Int:
    return x * 2


size = 20

print(scaled())              # 20 -- the first `size`, not the second
```

and a default that has an effect has it once per call that omits it,
not once when the `def` is reached:

```pyking
use mutation

var counter = 0


def tick(from_: Int = counter) -> Int:
    return from_ + 1


print(tick())                # 1
counter := 40
print(tick())                # 41
```

A default may name anything in scope where the definition stands,
including a function written further down — a `def` name is visible
throughout its block, so a default may call one:

```pyking
def padded(amount: Int = width()) -> Int:
    return amount + 1


def width() -> Int:
    return 7
```

**A default is not part of a function's type.** `greet` above has type
`(String, Int) -> Int`, exactly as it would without the defaults, and
nothing that holds the function as a value carries them:

```pyking norun
g = greet
print(g())                   # refused: `g` is a binding, not a definition
```

The same rule settles where the sugar is available at all: a call may
leave an argument out only where the callee is a `def` this module can
see the parameters of — written directly by name, or reached as
`module.name` through an imported Pyking module. A builtin has no
parameter names, and an external module's function is written in another
language, so neither takes one.

An **exported** function's defaulted parameter must carry a type
annotation:

```pyking error
public def greet(who: String = "world") -> String: "hi " + who
public def greet(who = "world") -> String: "hi " + who     # refused
```

An exported function carries its complete type in the source, and a
parameter's type is part of that whether or not it also has a default
(see "What a module may export").

A default may be written on a parameter of a nested `def`, in a loop
body, or anywhere else a definition may stand; what it captures is what
is bound where the definition is written, as any body is.

### Named arguments

An argument may be written `name = expr`, naming the parameter it fills:

```pyking
def box(width: Int = 1, height: Int = 2, depth: Int = 3) -> Int:
    return (width * 100) + (height * 10) + depth


print(box(height = 9))          # 193 -- width and depth default
print(box(4, depth = 6))        # 426
print(box(width = 4, depth = 6))
```

Three rules:

- **Every positional argument comes first.** A positional argument after
  a named one has no position left to mean.
- **Names may be written in any order.** `box(depth = 6, width = 4)`
  is `box(4, 2, 6)`. The arguments still run in the order they are
  written (see "Evaluation order"): the depth's before the width's.
- **A parameter is filled once.** Naming one that a positional argument
  already filled is refused, as is naming the same one twice.

A name may be given to a parameter that has no default — it is a way of
saying at the call site what an argument is for:

```pyking
def join(left: String, right: String) -> String: left + "-" + right

print(join("a", right = "c"))
```

but a name does not make a parameter optional: every parameter without a
default still has to be given something.

Named arguments are available exactly where defaults are — the callee
must be a `def` this module can see the parameters of, since neither is
part of a function's type.

An omitted argument is worth its default **in its own position**, so a
default with an effect has that effect between the supplied arguments
around it rather than before or after all of them -- where the names
are written in the parameters' order. Where they are not, every
argument written runs first, in the order written, and then the
defaults of the parameters left out, in the parameters' order:

```pyking
def note(label: String, n: Int) -> Int:
    print(label)
    n

def box(width: Int, height: Int = note("height", 1), depth: Int = 2) -> Int:
    width * 100 + height * 10 + depth

print(box(depth = note("depth", 6), width = note("width", 4)))
```

```
depth
width
height
416
```

### Type annotations

An immutable binding may be annotated on its name, `x: Int = 1`:

```pyking
count: Int = 42
name: String = "pyking"
total: Int = count + 1
```

Parameters and the return value may optionally be annotated with a type:
`Int`, `Float`, `String`, `Char`, `Bool`, a list type `[T]`, a tuple type `(T1, T2, ...)`
or `(T,)`, or a function type `(T1, T2, ...) -> T` (all nesting freely,
e.g. `[(Int, Bool)]` or `[(Int) -> Bool]`). `()`, the zero-element tuple
type, is the Unit type, and `(T)` with no comma is grouping rather than
a tuple. Annotations are entirely optional and independent per
parameter/return value — a function can mix annotated and unannotated
parameters freely.

```pyking
use mutation

def add(a:Int, b:Int) -> Int:
    return a + b


def sum_list(xs:[Int]) -> Int:
    var total = 0
    for x in xs:
        total := total + x
    return total


def scale(x, factor:Int) -> Int:
    return x * factor


print(add(2, 3))
print(sum_list([1, 2, 3, 4]))
print(scale(3, 4))
```

**Function types.** `(T1, T2, ...) -> T` is the type of a function, and
may be written wherever a type may. The parentheses are the parameter
*list*'s, not a tuple's, so the count of parameters is what they show: a
function of two parameters is `(Int, Bool) -> Int`, and one of a single
parameter that happens to be a pair is `((Int, Bool)) -> Int`. Without an
arrow after it, the same parenthesized list is an ordinary tuple type.
The result is a type in its turn, so `->` groups to the right and a
function returning a function needs no parentheses of its own.

```python
def inc(n:Int) -> Int:
    return n + 1


def apply(f:(Int) -> Int, x:Int) -> Int:
    return f(x)


# Returning a function: the return type is `(Int) -> Int`.
def stepper(up:Bool) -> (Int) -> Int:
    return inc


# Nested: a list of them, a pair holding one, one taken by another.
def each(fs:[(Int) -> Int], first:((Int) -> Int, Int)) -> Int:
    return apply(inc, 0)


def under(f:((Int) -> Int) -> Int) -> Int:
    return 0


step:(Int) -> Int = inc

print(apply(inc, 1), apply(step, 1), apply(stepper(true), 1))
```

Annotations are parsed and stored in the AST (see `Param`,
`SFunctionDef.return_type` and `SLet.type` in `src/syntax.ml`) and
pretty-printed back out in Pyking's own syntax. Compiling erases every
one of them: no generated code carries type syntax at all.

Nothing verifies an annotation in an ordinary compile. There *is* a type
checker, opt-in and covering only part of the language so far; what it
accepts, what it refuses, and which annotations it treats as declarations
rather than as decoration are in "Types and type inference". How the pass itself is built is a compiler matter, described
in [docs/architecture.md](docs/architecture.md).

### `return` statements

`return expr` evaluates `expr` and returns it as the function's result.

```python
def first(x, y):
    return x


print(first(1, 2))
```

A `return` with nothing after it on its line returns `()`, exactly as
`return ()` does, so it leaves a function that gives nothing — one
declared `-> ()`, or one whose result is inferred and that gives `()` on
every path:

```pyking
def report(n: Int) -> ():
    if n < 0:
        return
    print("got", n)


report(3)
report(-3)
```

In a function that returns a value it is refused at the `return`,
which has no value of its own to blame:

```pyking error
def half(n: Int) -> Int:
    if n < 0:
        return
    n / 2
```

The value of a `return` starts on its own line, or is indented under
it as after `=` (see "`if`/`match` statements as bound values"); a
`return` followed by a line that is not indented under it is a bare
one.

### Tail position

A function body's **last statement is in tail position**, and whatever
value it produces is the function's result — there is no need to write
`return` for it. The rule is recursive, so it reaches through branches
rather than only the outermost statement:

| last statement | the function's value |
|---|---|
| an expression | that expression |
| an `if`/`else` | each branch's own tail, recursively |
| a `match` | each `case` arm's own tail, recursively |
| a `loop` | the accumulator it stopped with |
| an explicit `return` | what it returns |
| anything else (`for`, `while`, `=`, `var`, `:=`) | unit, `()` |

```pyking
def add(x, y):
    x + y


def pick(x, y, z):
    if z > 5:
        x + y
    else:
        2 * x


def name_of(n):
    match n:
        case 0: "zero"
        case _:
            "many"


print(add(1, 2), pick(2, 3, 9), name_of(0))
```

Because the rule recurses, an `if` nested inside a `match` nested inside
an `if` needs nothing special: every branch of every level is itself in
tail position. An `else if` ladder works for the same reason — a ladder
*is* a nested `if` in the else branch (see "`if`/`else` statements").

Only the **last** statement is in tail position. An `if` with something
after it is an ordinary statement run for its effect -- its branches
need not even agree on a type (see "Types and type inference") -- and the trailing
expression is the value:

```pyking
use mutation

def not_last(n):
    var acc = 0
    if n > 0:
        acc := 1
    else:
        acc := 2
    acc + 10


print(not_last(1))
```

A branch that produces no value simply does not return one, and the
function yields unit for that path — an `if` with no `else`, or a body
ending in a `for` or `while` that carries no accumulator:

```pyking
def only_then(n):
    if n > 0:
        "positive"


print(only_then(1), only_then(-1))
```

### `return` with an `if`/`match`

`return` also accepts a value-form `if`/`match` directly, so each
branch's tail expression becomes the returned value. This says
explicitly what tail position says implicitly — and, unlike the implicit
rule, it works *before* the end of a body:

```pyking
def sign(x):
    return if x < 0:
        "negative"
    else:
        "not negative"


def classify(n):
    return match n:
        case 0: "zero"
        case _: "many"


print(sign(-2), classify(0))
```

The same two rules a value-form binding obeys apply here: a `return if`
must have its `else`, and every branch must end in an expression (or a
`return` of its own) — there would otherwise be a path with nothing to
return.

### Tail calls

A call in tail position is one nothing is waiting for: its answer is the
answer. So a function that calls *itself* in tail position is a loop
written as a recursion, and Pyking runs it as one -- the compiler
rewrites it into a `loop` carrying the parameters. A tail-recursive
function therefore runs in constant space on every target and in the
interpreter, however deep it goes:

```pyking
def climb(x):
    if x >= 20000:
        1000 + x
    else:
        climb(x + 1)       # a tail call: nothing waits for it


print(climb(0))            # 21000, in one frame
```

Functions that tail-call *each other* get the same treatment: the group
becomes one loop they share, as wide as its widest member. Nothing about
this changes what a program means -- only how much room it needs to
run -- and `pyk --no-tail-call-opt` turns it off, which is worth doing
only to read a program back as it was written.

The rewrite applies to programs the **type checker accepts**: what a
group can share, and what a slot one member has no argument for is
entered with, are questions about types. A program outside that fragment
(see "Types and type inference") is compiled as written and recurses as any other
language would. What counts as a tail call, what is left alone and why,
are in [docs/optimization.md](docs/optimization.md).

A call that is *not* in tail position is an ordinary recursion and stays
one: in `n * factorial(n - 1)` the multiplication is still waiting, so
there is nothing to turn into a loop.

### `if`/`match` statements as bound values

An `=` binding may take a block-form `if` or `match` on its right-hand
side instead of an expression. The construct stays a statement — it is
written and indented exactly as it would be on its own — but the branch
that runs supplies the bound value, which is its **last expression**.
Python has no statement that evaluates to a value, so the examples in
this section are Pyking source, not valid Python.

```pyking
y = 3
my = 2

x = if 7 > my:
    78 + y
else:
    tt = 5 + y
    tt + 8

print(x)
```

Only the *last* statement of a branch is its value; everything before it
is an ordinary statement run for its effect, as `tt = 5 + y` is above. A
branch may equally print, or update an enclosing `var` — nothing is
hidden inside a new scope, because the compiled Python is the very same
`if` statement with each branch's final expression assigned to `x`:

```python
if 7 > my:
    x = 78 + y
else:
    tt = 5 + y
    x = tt + 8
```

A bound `if` must have an `else` (there would otherwise be no value to
bind when no condition holds), including at the end of an `else if`
ladder. Every branch must end in an expression, or in a `return`; the
parser rejects both mistakes rather than binding something undefined.

**A branch that ends in `return` leaves the function** instead of giving
the binding a value, so the binding is reached only through the other
branches — Rust's `let x = match ... { ... => return ... }`. This is the
way to take a value apart and give up early in one place:

```pyking
def doubled_head(xs: [Int]) -> Int:
    head = match xs:
        case [x, ..rest]: x
        case []: return 0
    head * 2


print(doubled_head([4, 5]), doubled_head([]))    # 8 0
```

A `return` anywhere inside a branch does the same: it leaves the
function, and is never the branch's value.

`match` works the same way, with either style of `case` arm — `-> expr`
gives the value directly, and a block arm gives its last expression:

```pyking
def describe(point):
    text = match point:
        case (0, 0): "origin"
        case (0, y):
            side = if y > 0 then "up" else "down"
            "on the y axis, " + side
        case (x, y): "at " + string(x) + "," + string(y)
    return text


print(describe((0, 0)), describe((0, 5)), describe((3, 4)))
```

The last statement of a branch may itself be a bound-value `if`/`match`
rather than a plain expression, in which case *its* branches supply the
value — this is also what lets an `else if` ladder be bound, a ladder
being a nested `if` statement in the `else` branch:

```pyking
n = 7

k = if n > 5:
    match n:
        case 7: "seven"
        case _: "big"
else if n > 0:
    "small"
else:
    "none"

print(k)
```

The value form belongs to `=` alone: `var name = ...` and `name := ...`
still take an ordinary expression (use `=` for the value form, or an
`if ... then ... else ...` expression). A tuple `target` destructures the
bound value exactly as it does in a plain binding.

Finally, the bound value may begin on the line *after* the `=`, indented
one level — which reads better when a `match` subject or `if` condition
would otherwise crowd the binding, and is the only way to keep a long
header off the `=` line. The indented block holds exactly one value:

```pyking
y = 2

z =
    match y:
        case 2: "hi"
        case xx: string(xx)

print(z)
```

This is just a layout choice, not a different construct: it applies to
any bound value (an ordinary expression, and `var`/`:=` too), and both
pretty-printers print it back on the `=` line, since the two spellings
produce the identical AST.

### Expression statements

Any expression, most commonly a function call, may be used directly as a
statement. Its value is discarded — *unless* the statement is in **tail
position**, where it becomes the enclosing function's return value (see
"Tail position").

```python
print("hello, pyking")
```

## Control flow

> **Available:** in every module · **Compared with Python:** mostly the
> same; `else if` instead of `elif`, no `while … else`, and the `loop`
> loop is new

`if`, `for` and `while` are Python's. `loop` is Pyking's own: a loop
that carries an accumulator from one turn to the next and answers its
final value, which is how a functional module adds things up.

### `if`/`else` statements

`if cond:` runs its indented body when `cond` holds. An optional
`else:` with its own indented body runs otherwise.

```python
def classify(x):
    if x >= 10:
        return 1
    else:
        return 0


print(classify(12), classify(3))
```

Further conditions chain with `else if` — two ordinary keywords, since
Pyking has no `elif`. Each `else if` takes its own condition and
indented body, and the first branch whose condition holds is the only
one that runs. The trailing `else:` stays optional: without it, a value
matching none of the conditions runs no branch at all. The example below
is therefore Pyking source, not valid Python — it compiles to Python's
`elif`.

```pyking
def grade(score):
    if score >= 90:
        return "A"
    else if score >= 80:
        return "B"
    else if score >= 70:
        return "C"
    else:
        return "F"


print(grade(95), grade(85), grade(75), grade(65))
```

Because `else if` is just an `else` block holding one nested `if`
statement (see the notes on the Grammar), the two forms below mean
exactly the same thing; the flat one is preferred, and is the form the
Pyking pretty-printer produces for either.

```pyking norun
if a:
    print(1)
else if b:
    print(2)

if a:
    print(1)
else:
    if b:
        print(2)
```

### `for`/`in` loops

`for name in iterable:` binds `name` to each successive element produced
by `iterable`, running the indented body once per element. The iterable
is a list, or a String, whose elements are its characters, each a
`Char`; a comprehension walks a String the same way.

```python
for i in range(3):
    print(i)
for c in "ok":
    print(c)
```

Where each element is a tuple, the loop may take it apart, as an `=`
binding does: `for (n, s) in pairs:` binds `n` and `s` to each
element's parts, with or without the parentheses, and parts may be
taken apart in turn or skipped with `_`.

```pyking
pairs = [(1, "one"), (2, "two")]
for (n, word) in pairs:
    print(n, word)
for _, (x, y) in [("p", (1.5, 'c'))]:
    print(x, y)
```

Only names, `_` and tuples of them may stand there: patterns that match
every element. A pattern that may not match, such as `Some(x)` or a
literal, is refused, since a statement loop that skipped the elements it
did not match would skip them silently. Write a `match` in the body
instead, or a comprehension, which accepts any pattern and skips what
does not match (see "List comprehensions"):

```pyking error
for Some(x) in [Some(1), None]:
    print(x)
```

### `while` loops

`while cond:` runs its indented body repeatedly for as long as `cond`
holds.

```pyking
use mutation

var i = 0
while i < 3:
    print(i)
    i := i + 1
```

### `loop` loops -- Pyking extension

`loop` is a loop whose state is a *binding* rather than a mutable
variable, and which is worth something when it stops. Python has no
equivalent, so everything in this section is Pyking source rather than
valid Python.

`loop x = 5:` evaluates `5` once and binds `x` to it for the first turn.
What the body ends in is the next turn's `x`, and `break` ends the loop,
which is then worth the `x` the turn it stopped on started with:

```pyking
counted = loop x = 5:
    if x <= 10:
        x + 1
    else:
        break

print(counted)          # 11
```

The body's last statement is the accumulator, recursively through the
branches of a trailing `if` or `match` -- the same tail-position rule a
function body follows. A path ending in `break`, `continue` or `return`
says nothing, since none of them reaches the end of the body.

**What a loop carries is what it is worth.** The accumulator is the
state -- the initializer's type, and what the body must end in -- and it
is the loop's value when it stops, whichever way it stops. So a loop
answers with what it carries, and a loop that carries two things answers
with the pair:

```pyking
def factorial(n, acc) -> Int:
    (left, product) = loop n, acc = n, acc:   # carries (Int, Int)
        if n == 0:
            break                             # and is worth (Int, Int)
        else:
            (n - 1, n * acc)
    return product


print(factorial(10, 1))        # 3628800
```

`continue` says "go round again" from wherever it is written, skipping
the rest of the body; the next turn starts with the accumulator this one
started with, so it is a way to leave the accumulator alone for a turn:

```pyking
def total_positive(xs:[Int]) -> Int:
    return loop acc = 0 for x in xs:
        if x < 0:
            continue        # this element adds nothing
        acc + x


print(total_positive([1, 0 - 5, 2]))    # 3
```

**A jump may carry the accumulator.** `break x` stops the loop worth
`x`, and `continue x` goes round with `x` as the next turn's
accumulator -- so a loop can stop with something other than what the
turn started with, or go round early with a new value, without arranging
for the body to end in it. The value is written the way the header's
initializer is, a tuple with or without its parentheses:

```pyking
def first_over(xs:[Int], limit:Int) -> Int:
    return loop found = 0 - 1 for x in xs:
        if x > limit:
            break x         # the loop is worth this element
        found


def saturating_sum(xs:[Int]) -> Int:
    return loop acc = 0 for x in xs:
        if acc + x > 10:
            continue 10     # the next turn starts from 10
        acc + x


steps, last = loop steps, n = 0, 6:
    if n == 1:
        break steps, n
    else if n % 2 == 0:
        continue steps + 1, n / 2
    steps + 1, 3 * n + 1


print(first_over([1, 5, 9, 12], 6))      # 9
print(saturating_sum([3, 4, 5, 6]))      # 10
print(steps, last)                       # 8 1
```

The value must have the accumulator's type (`this loop carries Int,
but this 'break' gives it String`), and a loop that carries nothing --
`loop:`, or a plain `for`/`while` -- takes none.

**A loop is worth its accumulator**, so it stands wherever a value-form
`if`/`match` does -- bound with `=`, returned with `return`, or left as
a function's last statement:

```pyking
def doubled_over(limit) -> Int:
    loop n = 1:
        if n > limit:
            break
        else:
            n * 2


print(doubled_over(50))   # 64
```

**Several values are one tuple.** The accumulator is a single value, so
a loop carrying two things carries a pair: the header takes it apart on
every turn, and what the body ends in has to give the whole tuple back.

```pyking
foo, bar = loop x, y = 0, true:
    if x <= 10:
        (x + 1, y)
    else:
        break


print(foo, bar)         # 11 true
```

**`loop:` carries nothing.** Written with no accumulator its body may
end in anything -- there is no accumulator to say, so nothing is asked
of its last statement -- and the loop is worth `()`. The only way out
is `break`.

```pyking norun
loop:
    print("forever")
```

That program is perfectly valid and never finishes, which is the point:
nothing about a loop requires it to end.

**Where `break` and `continue` belong.** Each belongs to the innermost
`loop` it is written in, and may not reach out of a `for`, a `while` or
a `def` to find one -- both checked at compile time (see the notes on the
Grammar). `for` and `while` have no exit of their own, so a `break`
written inside one is an error rather than that loop's exit.

**Scope.** The accumulator is bound in the loop's own body and nowhere
else: it is gone after the loop, and a name it shadows means what it
meant again. Every turn binds it afresh, as a `for` variable is bound
afresh, so a `def` written inside a loop body keeps the turn it was
written on (see "Names and scoping").

```pyking
x = "outer"

shadowed = loop x = 1:
    if x > 2:
        break
    else:
        x + 1

print(shadowed, x)      # 3 outer
```

### One loop, three halves — Pyking extension

`for`, `while` and `loop` are the same construct with different halves
written: an **accumulator** and an **iteration clause**, either of which
may be left out. So they combine, and `break` and `continue` mean the
same thing in every combination.

```pyking
def total(xs:[Int]) -> Int:
    return loop acc = 0 for x in xs:
        acc + x


def countdown(from_:Int) -> Int:
    return loop i = from_ while i > 0:
        i - 1
```

A `for`/`while` is a loop, so a `break` in one belongs to *it* — there
is no crossing out of a loop any more. A `def` is the one thing a
`break` still may not reach out of.

**Going round.** A loop that carries an accumulator carries what its
body *ends in*: the body's last statement is the next turn's
accumulator, recursively through the branches of a trailing `if` or
`match`, exactly as tail position works everywhere else. A path that
`break`s, `continue`s or `return`s says nothing, since none of them
reaches the end of the body.

```pyking
def total(xs:[Int]) -> Int:
    return loop acc = 0 for x in xs:
        acc + x                 # the next turn's `acc`
```

A loop carrying nothing asks nothing of its body: there is no next
accumulator for it to give, so it may end in any type at all.

**Leaving a loop.** `break` ends the loop. Written bare, the loop is
worth the accumulator the turn it stopped on started with. `continue`
is the other way round -- it starts the next turn at once, with that
same accumulator unchanged.

Either may instead say what the accumulator is from then on: `break x`
ends the loop worth `x`, and `continue x` starts the next turn with
`x`, just as a body ending in `x` would. `x` is held to the
accumulator's type, as what the body ends in is. A loop that carries
nothing has no accumulator for a value to be, so there both are written
bare.

**What a loop is worth.** One rule:

> the accumulator it stopped with, if one is written; else `()`.

A `break x` stops it with `x`; a `continue x` on the last turn of a
`for`/`while` leaves it with `x` too, since that is what the next turn
would have started with.

However it stops -- on a `break`, or by a `for`/`while` running out of
turns -- the answer is the same, so a loop that can stop both ways
still has one value rather than two. A plain `loop:` that never breaks
never stops, and nothing ever asks: such a loop gives no value, as a
`return` gives none to the statement it ends, so a function that ends
in one returns what its `return`s give, whatever the loop carries. That
is the loop the tail-call pass makes of a tail-recursive function, and
`-t pyking` prints:

```pyking
def first_over(limit: Int) -> String:
    loop x = 1:                  # carries an Int, and never breaks
        if x * x > limit:
            return "first square over $limit: ${x * x}"
        x + 1

print(first_over(50))
```

## Collections

> **Available:** lists, tuples and Maps in every module; Arrays,
> DynArrays, MutMaps and views with `use mutation` · **Compared with
> Python:** differs -- lists are immutable, and each collection has one
> element type

| Collection | Changes in place | Needs |
|---|---|---|
| list `[T]` | no | nothing |
| tuple `(A, B, …)` | no | nothing |
| `Map(K, V)` | no | nothing |
| `Array(T)` | its elements | `use mutation` |
| `DynArray(T)` | its elements and its length | `use mutation` |
| `MutMap(K, V)` | its entries | `use mutation` |
| view `Slice(T)` | the elements it shares | `use mutation` |

Every collection is made and converted the same way (`list(...)`,
`array(...)`, ...), and `fmap`, `filter`, `foldl`, `foldr`, `any` and
`all` work on all of them.

### List literals

`[e1, e2, ...]` builds a list from a comma-separated list of expressions,
using the same syntax as call arguments.

```pyking
use mutation

values = [1, 2, 3]
var total = 0
for v in values:
    total := total + v
print(values, total)
```

### List comprehensions

`[expr for pattern in seq if cond ...]` builds a list by running `expr`
once for every element of `seq` that matches `pattern` (with any `if`
conditions also holding), in order. Multiple `for`/`if` clauses can be
mixed freely, just like Python's own comprehensions, including nested
`for`s over multiple sequences and a comprehension nested inside another
(the `expr`, a sequence, or a condition can itself be a comprehension).

```python
values = [1, 2, 3, 4, 5]
doubled = [x * 2 for x in values if x > 2]
print(doubled)

rows = [1, 2, 3]
cols = [10, 20]
products = [r * c for r in rows for c in cols]
print(products)

table = [[r * c for c in cols] for r in rows]
print(table)
```

Unlike Python, `pattern` is a full Pyking pattern, not just a plain name
or a simple destructuring target — it can be a literal, `_`, a tuple
pattern, or a list pattern (see "list patterns" below), and nests
arbitrarily.

A *refutable* pattern — a literal, or a list pattern — may reject a value,
and an element it doesn't match is filtered out of the result rather than
raising an error:

```python
readings = [0, 5, 0, 8, 3]
only_zero = [1 for 0 in readings]
print(only_zero)

rows = [[1, 2], [3], [4, 5], []]
pair_sums = [a + b for [a, b] in rows]
print(pair_sums)
```

`0 in readings` above only produces one `1` per element that literally
equals `0` (filtering out everything else); `[a, b] in rows` only matches
sub-lists of exactly two elements, filtering out `[3]` and `[]`.

An *irrefutable* pattern — a plain name, `_`, or a tuple destructuring
built from those — always binds and never filters, matching how the same
target behaves in a Python comprehension. A tuple pattern is a fixed-arity
destructuring (like its tuple type `(T1, ..., Tn)`), so a wrong-arity
value is a shape error that surfaces at runtime the same way Python's own
unpacking would, rather than being silently skipped:

```python
pairs = [(1, "a"), (2, "b"), (3, "c")]
labels = [label for (_, label) in pairs]
print(labels)
```

A refutable pattern therefore does two things at once — it *filters* and
it *binds* — while an irrefutable one only binds. That is a statement
about the language; how a backend achieves it is its own business, and
the Python target's encoding is described in
[docs/target_python.md](docs/target_python.md).

`tests/list_comprehension_pattern_helper.pyk` exercises every refutable
case; the other `list_comprehension_*` tests use irrefutable patterns.

### Tuple literals

`(e1, e2, ...)` builds a tuple, corresponding directly to a Python tuple.
Three shapes need explicit parentheses: `()` is the empty tuple (also
called Unit), `(e,)` is a singleton (the trailing comma is required — a
plain `(e)` is just a parenthesized `e`, not a tuple), and any 2+-element
tuple may optionally end in a trailing comma, `(e1, e2,)`. A 2+-element
tuple can *also* be written without the enclosing parentheses at all,
Python-style: `e1, e2, ...` — but this bare form requires at least two
elements and never allows a trailing comma (see the notes on the Grammar
for why). Tuples nest arbitrarily, with list literals or with themselves.

```python
unit = ()
single = (1,)
pair = (1, 2)
bare_pair = 1, 2
nested = (1, (2, 3), [4, 5])

print(unit, single, pair, bare_pair, nested)
```

**Taking a part — Pyking extension.** `a[k]` is the part at position
`k` of a tuple, counting from 0, where `k` is a number written in the
program; a negative one counts from the end, so `a[-1]` is the last
part. Each part keeps its own type:

```pyking
record = (7, "seven", true)
print(record[0] + 1, record[1] + "!", record[-1])

def area(size: (Int, Int)) -> Int:
    size[0] * size[1]

print(area((3, 4)), ((1, 2), "n")[0][1])
```

Because the parts may differ in type, which one is taken must be known
when the program is checked. So, unlike Python:

- The index is an integer literal, written as it is: `a[i]` and
  `a[1 + 0]` are refused ("a tuple's part is chosen by a number written
  in the program"). To choose by a value, use a list, or take the tuple
  apart with a pattern.
- An index outside the tuple is refused when the program is checked
  (`this tuple has 3 parts, so its index is 0 to 2, or -1 to -3 from
  the end, not 3`), so taking a part never fails at run time.
- The value's type must be known to be a tuple where it is indexed. A
  parameter with no type that its function indexes is taken for a list,
  an array or a String, as everywhere, and a tuple given to it is
  refused with what to write, as in `t: (Int, Int)`.
- A tuple is not sliced, and its parts are never written with `:=`: a
  tuple never changes.

```pyking error
a = (1, "x", true)
i = 1
print(a[i])
```

### Maps (`Map(K, V)`) — Pyking extension

A **Map** maps keys to values as a MutMap does, and remembers the order
its keys were put in, but it is a value that never changes, like a list:
making one needs no `use mutation`, and a change answers a new Map,
leaving the old one as it was. Its type is `Map(K, V)`.

```pyking
import map

ages = map([("ann", 31), ("bo", 5)])
older = map.insert(ages, "cy", 40)
print(ages, older["cy"], get(ages, "zed", 0), len(older))
# map([("ann", 31), ("bo", 5)]) 40 0 3
```

**Making one.** `map()` makes one with no entries, whose types its use
or an annotation decides, `map(pairs)` one from a list of `(key,
value)` pairs -- a key written twice keeps its first place and its last
value -- and `map(d)` one holding a MutMap's entries as they are now
(see "Making and converting collections").

**Reading** is a MutMap's: `m[k]` (a runtime error, `the Map has no key
"zed"`, where there is none), `get(m, k, default)`, `has(m, k)`,
`keys(m)`, `values(m)`, `items(m)` and `len(m)`, and `for k in m` and a
comprehension walk the keys in order. A Map is never written: `m[k] :=
v`, `remove`, `discard` and `clear` are refused, each saying what makes
a new Map instead.

**Changing one** is lib/map's: `map.insert(m, k, v)`, `map.remove(m, k)`,
`map.insert_with(f, m, k, v)`, `map.adjust(f, m, k)` and `map.alter(f,
m, k)`, and `union`, `intersection`, `difference`, `map_with_key`,
`filter_with_key`, `partition`, `lookup` and `fold_with_key`. A new key
goes at the end, a key already there keeps its place, and one taken out
and put back goes to the end, as in a MutMap. Each change copies the
Map, so it takes time in proportion to its size: a Map built one entry
at a time is better built as a list of pairs, or as a MutMap, and made
a Map at the end.

**Keys** are a MutMap's: Int, Char, String, Bool, (), and tuples, lists,
structs and datatypes of those -- not a Float, a function, anything that
changes, or a Map.

**Equality and printing.** `==` and `!=` compare two Maps by their
entries, in whatever order: the same keys, each with an equal value,
which is Python's rule for a dict. A Map prints as what makes one,
`map([("ann", 31)])`, in its order -- so two equal Maps may print
differently. A Map has no identity for `same` to ask about, and no
order for `<`.

### Arrays (`Array(T)`) — Pyking extension

An **array** is a fixed number of elements of one type, written in
place and shared by every name that holds it. Its type is `Array(T)`,
apart from the list type `[T]`: a list is a value that is never
changed, an array is a store that is. Making one and writing to one
need `use mutation`; reading, passing, returning and holding one do
not.

**Making one.** An array is made by `array(...)` or `array_init(...)`
alone -- `var` before a list still makes a `var` holding a list. Each is
a builtin overload set (see "Static overloading") of two forms, told
apart by how many arguments they take:

| call | form | makes |
|---|---|---|
| `array(xs)` | `list::array` | the elements of the list `xs` |
| `array(c)` | `dynarray::array`, ... | the elements of another collection: an array, a DynArray, a view, a String's Chars, a Map's or a MutMap's (key, value) pairs (see "Making and converting collections") |
| `array(n, v)` | `fill::array` | `n` elements, each the one value `v`, worked out once |
| `array_init(n, f)`, `f: (Int) -> T` | `init::array_init` | element `i` is `f(i)` |
| `array_init(n, seed, f)`, `f: (S) -> (T, S)` | `unfold::array_init` | each element and the next `seed` from `f` |

```pyking
use mutation

primes = array([2, 3, 5])
zeros = array(4, 0)
squares = array_init(5, lam i. i * i)
fibs = array_init(8, (0, 1), lam p. let (a, b) = p in (a, (b, a + b)))
print(primes, zeros, squares, fibs)
# array([2, 3, 5]) array([0, 0, 0, 0]) array([0, 1, 4, 9, 16]) array([0, 1, 1, 2, 3, 5, 8, 13])
```

- **`array` fills, `array_init` generates.** `array(3, f)` with a
  function `f` is an array of three copies of `f`; `array_init(3, f)`
  calls it for each element. Since the two names take different
  arguments, no call is ever ambiguous, whatever is known of its
  arguments' types.
- **`array_init` calls `f` in index order**, once per element, and
  never when `n` is 0; the unfolding form drops the last `seed`. A
  negative `n` is a runtime error (`an array's size is never negative`)
  on `c23-gc` and every target but plain C, and a size is checked before
  anything is allocated.
- **An empty array's element type is decided by its use**, or
  written, `empty: Array(Int) = array([])`. One whose element type
  nothing decides has the type `Array(a)`, as `xs = []` has `[a]`:
  `empty = array([])` followed by `print(empty)` is a whole program, and
  a hover or the REPL shows `Array(a)`. Writing that type is allowed
  too, `empty: Array(a) = array([])`: a type variable no enclosing
  `def` holds says the value does not decide that type, so `x: a = 5`,
  whose value does, is refused. An array is still one type: the first
  use that decides it decides it everywhere, and a second use at
  another type is refused. A backend that has to name the element type
  (C, Java, OCaml) is given `Int`, which no program can tell apart,
  since an array of no decided type holds no element to read.

**Reading and writing.** `a[i]` reads element `i`, counting from 0, and
`a[i] := v` writes it; the compound forms (`a[i] += 1`) work on an
element as on a `var`. `len(a)` is the number of elements, fixed when it
was made: an array never grows or shrinks.

```pyking
use mutation

a = array([5, 1, 2])
a[0] := a[1] + a[2]
a[2] *= 10
print(a, len(a))        # array([3, 1, 20]) 3
```

- **Every index is checked, on every target but plain C.** One outside
  the array -- a negative one too, since nothing counts from the end --
  is a runtime error, `the index 5 is outside an array of 2 elements`,
  where C, Java and Python would each do something different. Plain C
  (`c89`, `c99`, `c23`) is the exception, kept as plain C for teaching:
  `a[i]` is C's own `a.items[i]`, checked by nothing, and an index
  outside the array is undefined there, as it is in C. `c23-gc` checks
  every index, as the other targets do.
- **An element write runs in a fixed order.** `a[i] := e` works out `a`,
  then `i`, then checks `i` -- an index outside the array fails before
  `e` runs -- then works out `e`, and writes into the array `a` was. A
  compound form reads the element between the check and `e`. So if `e`
  writes `a[i]` itself, `a[i] += e` adds to what was there before `e`
  ran, and if `e` makes `a` name another array, the write still goes to
  the first one.
- **`=` does not write.** `a[i] = v` is refused with "did you mean
  `a[i] := v`?", and a list's or a String's element cannot be written at
  all.
- **The costs.** Reading, writing and `len` take constant time; making,
  copying and filling one take time in proportion to its length. Growing
  a list with `xs := xs + [x]` copies it each time, so a loop doing that
  is quadratic: an array made by `array_init(n, f)`, or a comprehension,
  is linear.

**Sharing.** `b = a` makes `b` a second name for the same array, and a
call `f(a)` gives `f` the same array, so a write through either is seen
through both -- Java's and Python's rule. `same(a, b)` asks whether two
names hold one array. `==` compares no arrays: whether two hold the
same elements is `array.equal(a, b)` from `lib/array`, which says so
when `==` is tried.

```pyking
use mutation

def zero_first(xs: Array(Int)) -> ():
    xs[0] := 0

a = array([5, 6])
b = a
zero_first(b)
print(a, same(a, b), same(a, array([0, 6])))   # array([0, 6]) true false
```

**Arrays of arrays** are a matrix, indexed `m[r][c]`. `array(n, v)` with
an array `v` stores one row `n` times -- the classic trap -- and the
`shared-fill` warning says so (see "Warnings"); `array_init` makes a
new row each time:

```pyking
use mutation

grid = array_init(3, lam _. array(3, 0))
grid[0][0] := 1
print(grid)      # array([array([1, 0, 0]), array([0, 0, 0]), array([0, 0, 0])])
```

**Walking one.** `for x in a` runs `len(a)` turns and reads each
element as its turn is reached, so a write ahead of the loop is seen. A
comprehension over an array makes a list, and a `loop` may carry an
array as its accumulator. There are no array patterns: a `match` takes
an array as a whole, with a name or `_`.

**Printing.** An array prints as what makes one, `array([1, 2])`, so it
is told from the list `[1, 2]`, and nested arrays print nested.
`string(a)` is the same text.

**Types.** `Array(T)` is a type like any datatype's, and it is
*invariant*: an `Array(Int)` is never an `Array(a)` of some other `a`.
Only `def`s are polymorphic, so `def first(xs: Array(a)) -> a` serves
every element type, while a binding's array has one.

The rest -- copying, filling, comparing, sorting, joining -- is the
library `lib/array` (see "Modules", and its help page): `copy`,
`to_list`, `fill`, `swap`, `reverse`, `concat`, `resize`, `equal` and
`sort`, which is stable and orders Floats with NaN last and Strings by
code point, alike on every target; `sort_by`, `sort_on` and
`map_in_place`, which change the array too; and lib/list's searching
and counting functions over an array (`first`, `find`, `count`,
`contains`, `maximum`, `sum`, `sorted`, `reversed`, ...).

### DynArrays (`DynArray(T)`) — Pyking extension

A **DynArray** is an array that grows: its elements are read and written by
index as an array's are, and it is shared by every name that holds it,
but `push`, `pop`, `insert`, `remove` and `clear` change how many it
has. It is how a collection is built one element at a time in linear
time. Its type is `DynArray(T)`. Making and changing one need `use
mutation`; reading, passing, returning and holding one do not.

```pyking
use mutation

squares: DynArray(Int) = dynarray()
for i in range(5):
    push(squares, i * i)
print(squares, len(squares), squares[4])      # dynarray([0, 1, 4, 9, 16]) 5 16
```

**Making one.** `dynarray()` makes one with no elements, whose element type
its use or an annotation decides, `dynarray(xs)` one holding a list's
elements -- or another collection's (see "Making and converting
collections") -- and `dynarray(n, v)` one of `n` copies of `v`;
`dynarray_init(n, f)` and `dynarray_init(n, seed, f)` generate one as
`array_init` does.

**Growing and shrinking.** Five builtins change a DynArray:

| call | does | answers |
|---|---|---|
| `push(v, x)` | adds `x` at the end | `()` |
| `pop(v)` | takes the last element out | it |
| `insert(v, i, x)` | puts `x` before index `i`, moving the elements from `i` on up; `0 <= i <= len(v)` | `()` |
| `remove(v, i)` | takes the element at `i` out, moving the ones after it down | it |
| `clear(v)` | removes every element | `()` |

These are functions, called with the DynArray as the first argument:
`push(v, x)`, not `v.push(x)`. A DynArray, like an array, a MutMap, a
list or a String, has no methods or fields, and `v.push(x)` is refused
with the call to write instead.

`pop` of an empty DynArray, and an index outside one, are runtime errors on
every target but plain C. `push` and `pop` take constant time on
average, `insert` and `remove` time in proportion to the elements they
move.

**Reading and writing** are an array's: `v[i]`, `v[i] := x`, `v[i] += 1`,
`len(v)`, the index checked against the length the DynArray has *now*. A
`for` over a DynArray reads each element as it is reached and goes on while
the index is below the DynArray's length at that turn, so what the loop
pushes is walked too and what it removes ends it sooner; a
comprehension over a DynArray makes a list of its elements as they are.

```pyking
use mutation

v = dynarray([1, 2, 3])
v[0] := 10
insert(v, 1, 5)
print(pop(v), remove(v, 0), v)                 # 3 10 dynarray([5, 2])
```

**Sharing and identity** are as for arrays: `w = v` and `f(v)` hand
over the one DynArray, `same(v, w)` asks whether two are one, and `==`
compares none -- `dynarray.equal(v, w)` from `lib/dynarray` compares elements. A
DynArray prints as what makes one, `dynarray([1, 2])`.

**The names are yours to take.** `push`, `pop`, `insert`, `remove` and
`clear` are builtins, but a module's own definition or import of one of
those names wins there: a module defining `insert` for a tree, or
importing tinyweb's `push`, means its own.

The rest is the library `lib/dynarray`: `copy`, `to_list`, `to_array`,
`from_array`, `extend`, `reverse`, `equal` and `sort` (lib/array's, the
same on every target), `truncate`, `retain` and `append`, and the
functions lib/array has too.

### MutMaps (`MutMap(K, V)`) — Pyking extension

A **MutMap** maps keys to values, and remembers the order its keys were
put in. It is written in place and shared by every name that holds one.
Its type is `MutMap(K, V)`. Making and changing one need `use mutation`;
reading, passing, returning and holding one do not.

```pyking
use mutation

counts: MutMap(String, Int) = mutmap()
for word in ["the", "cat", "the", "hat"]:
    counts[word] := get(counts, word, 0) + 1
print(counts, counts["the"], len(counts))
# mutmap([("the", 2), ("cat", 1), ("hat", 1)]) 2 3
```

**Making one.** `mutmap()` makes one with no entries, whose types its use
or an annotation decides, and `mutmap(pairs)` one from a list of `(key,
value)` pairs; a key written twice keeps its first place and its last
value. `mutmap(m)` copies a Map or another MutMap, and
`mutmap_init(keys, f)` maps each key to `f(key)` (see "Making and
converting collections"). There is no literal syntax.

**Reading and writing.** `d[k]` reads the value of the key `k` -- one
the MutMap has no entry for is a runtime error, `the MutMap has no key
"zed"` -- and `d[k] := v` writes one: an entry for a new key goes at the
end, and a key already there keeps its place and gets the new value.
The compound forms read and write it back, `d[k] += 1`.

| call | answers |
|---|---|
| `get(d, k, default)` | the value of `k`, or `default` where there is none (`default` is worked out either way) |
| `has(d, k)` | whether `d` has an entry for `k` |
| `remove(d, k)` | the value of `k`, its entry taken out -- a runtime error where there is none |
| `discard(d, k)` | `()`, its entry taken out where there is one |
| `keys(d)`, `values(d)`, `items(d)` | lists, in the MutMap's order; `items` gives `(key, value)` pairs |
| `clear(d)` | `()`, every entry taken out |
| `len(d)`, `same(d, e)` | the number of entries; whether two are one MutMap |

A key taken out and put back goes to the end.

**Walking one.** `for k in d` walks the keys in order. Putting a new
key in or taking one out while the walk is on is a runtime error, `the
MutMap changed while a for loop was reading it`, at the next step of the
walk; replacing a value is not a change. A comprehension over a MutMap
makes a list of its keys.

**Keys.** A key is compared and hashed, so its type is one whose values
never change and always equal themselves: Int, Char, String, Bool, (),
and tuples, lists, structs and datatypes of those. A Float is not a key
-- NaN equals nothing, itself included -- nor is a function, nor an
array, a DynArray, a MutMap or a `mutable struct`, nor anything holding one; the
checker says which part of the key type is not.

```pyking
use mutation

struct Pos(row: Int, col: Int)

board = mutmap([(Pos(0, 0), 'x')])
board[Pos(1, 1)] := 'o'
print(board[Pos(1, 1)], has(board, Pos(2, 2)), keys(board))
# o false [Pos(0, 0), Pos(1, 1)]
```

**Sharing and printing** are as for arrays and DynArrays: `same(d, e)` asks
whether two names hold one MutMap, `==` compares none, and a MutMap prints
as what makes one, `mutmap([(1, "a")])`.

**Names.** `get`, `has`, `keys`, `values`, `items`, `discard`, `remove`
and `clear` are builtins, but a module's own definition or import of
one of those names wins there.

The rest is the library `lib/mutmap`: `update`, `insert_with` (for a
count), `extend` and `retain`, which change the MutMap, and `lookup`,
`fold_with_key`, `find_key`, `is_empty`, `equal_by` and `copy`.

### Slices and views — Pyking extension

**A slice copies.** `s[i:j]` is a new value holding elements `i` up to
`j` of a list, a String (by character), an array or a DynArray -- of the
same kind -- with either bound left out for the start or the end. The
bounds satisfy `0 <= i <= j <= len(s)`; anything else is a runtime
error, `the slice 2:4 is outside an array of 3 elements`, on every
target but plain C. There are no negative bounds and no step. A copy is
shallow: an element that is itself an array or a `mutable struct` is shared
by both.

```pyking
xs = [1, 2, 3, 4, 5]
print(xs[1:3], xs[:2], xs[3:], "héllo"[1:4])     # [2, 3] [1, 2] [4, 5] éll
```

**A view shares.** Under `use mutation`, `view(a, i, j)` is a
`Slice(T)` of elements `i` up to `j` of the array `a` -- or of another
view, which reaches the same array. It holds no elements of its own:
`w[k]` reads `a[i + k]` and `w[k] := x` writes it, `len(w)` is `j - i`,
`for` and comprehensions walk it, and `same` asks whether two are one
view. A view prints as its elements are now, `view([2, 3])`, and a
slice of a view, `w[1:]`, is a new array.

```pyking
use mutation

a = array([10, 20, 30, 40])
w = view(a, 1, 3)
w[0] := 21
print(w, a)          # view([21, 30]) array([10, 21, 30, 40])
```

**`copy_into(dst, src)`** writes the elements of an array or a view
`src` over the first ones of `dst`, as C's `memmove` does: right even
where the two share elements. `src` is no longer than `dst`.

```pyking
use mutation

b = array([1, 2, 3, 4, 5, 6])
copy_into(view(b, 2, 6), view(b, 0, 4))
print(b)             # array([1, 2, 1, 2, 3, 4])
```

### Making and converting collections — Pyking extension

Every collection is made the same way: by a call named for its kind of
a list, of one value repeated, or of another collection, and by a call
named with `_init` that calls a function for each element.

| collection | of a list | of one value | of another collection | calling a function |
|---|---|---|---|---|
| list | `list(xs)` (itself) | `list(n, v)` | `list(c)` | `list_init(n, f)`, `list_init(n, seed, f)` |
| array | `array(xs)` | `array(n, v)` | `array(c)` | `array_init(n, f)`, `array_init(n, seed, f)` |
| DynArray | `dynarray(xs)` | `dynarray(n, v)` | `dynarray(c)` | `dynarray_init(n, f)`, `dynarray_init(n, seed, f)` |
| Map | `map(pairs)` | -- | `map(m)`, `map(d)` | `map_init(keys, f)`, `map_init(n, seed, f)` |
| MutMap | `mutmap(pairs)` | -- | `mutmap(m)`, `mutmap(d)` | `mutmap_init(keys, f)`, `mutmap_init(n, seed, f)` |

```pyking
use mutation

print(list(3, 'a'), list_init(4, lam i. i * i), dynarray(2, 0))
print(list(array(3, "x")), array("abc"), map_init(["ann", "bo"], lam name. len(name)))
# ['a', 'a', 'a'] [0, 1, 4, 9] dynarray([0, 0])
# ["x", "x", "x"] array(['a', 'b', 'c']) map([("ann", 3), ("bo", 2)])
```

- **Converting copies.** `list(c)`, `array(c)` and `dynarray(c)` take the
  elements of a list, an array, a DynArray or a view, a String's Chars,
  or a Map's or a MutMap's `(key, value)` pairs in order, and `list` an
  Option's value, if any; `map(c)` and `mutmap(c)` take a Map or a
  MutMap. What comes back shares nothing with what went in, so `array(a)`
  is a new array.
- **Making a store needs `use mutation`**: an array, a DynArray or a
  MutMap, by any of these calls. A list and a Map need none.
- **`_init` calls `f` in order**, once per element, and the unfolding
  form drops the last seed; `map_init(keys, f)` maps each key to `f(key)`
  in the order of `keys`. The one-value forms work `v` out once, so
  `list(3, f())` calls `f` once and `list_init(3, lam i. f())` three
  times. A negative `n` is a runtime error.
- **The kind of collection is the argument's type**, which has to be
  known where the call is, written or worked out: `list(c)` of a
  parameter nothing has said anything about is refused with the
  annotation to write.

### fmap and the folds — Pyking extension

Six builtins work on every collection, an Option and a Result, each by
one name -- Haskell's for the first four:

| call | gives |
|---|---|
| `fmap(f, c)` | a new collection of the same kind, `f(x)` for each element `x` |
| `filter(p, c)` | a new collection of the same kind, of the elements `p` is true of |
| `foldl(f, init, c)` | `f(...f(f(init, x1), x2)..., xn)`, from the first element |
| `foldr(f, init, c)` | `f(x1, f(x2, ...f(xn, init)))`, from the last |
| `any(p, c)` | whether `p` is true of some element |
| `all(p, c)` | whether `p` is true of every element |

```pyking
struct Person(name: String, age: Int)

people = [Person("ann", 31), Person("bo", 5)]
print(fmap(lam p. p.name, people), filter(lam p. p.age > 18, people))
print(foldl(lam (total, p). total + p.age, 0, people), any(lam p. p.age < 10, people))
print(fmap(lam n. n * 2, Some(21)), foldr(lam (x, acc). acc + string(x), "", [1, 2, 3]))
# ["ann", "bo"] [Person("ann", 31)]
# 36 true
# Some(42) 321
```

- **Each answers a new collection of the kind it was given**: a list
  for a list, an array for an array or a view, a DynArray for a
  DynArray, a Map or a MutMap for one. Making an array, a DynArray or a
  MutMap this way needs `use mutation`, as every making of one does.
- **A Map's and a MutMap's elements are its values.** `fmap` keeps the
  keys, in their order, and `filter` keeps the entries whose value
  passes; `for k in m` walks the keys, as Python's does. lib/map's
  `map_with_key`, `filter_with_key` and `fold_with_key` see the keys too.
- **An Option and a Result hold none or one value.** `fmap(f, Some(x))`
  is `Some(f(x))` and `fmap(f, Ok(x))` is `Ok(f(x))`, an `Error` staying
  as it is. A Result has no `filter`: where the test is false there is
  no error to give.
- **A String is not one of them**: `fmap` and the folds refuse it, and
  `list(s)` makes its Chars a list they take.
- **The calls run in order.** `f` and `p` are called once per element,
  from the first -- `foldr` from the last -- and `any` and `all` stop at
  the first element that decides. `foldr` walks the elements without
  recursing, so a long list does not overflow the stack.
- **The function comes first, the collection last**, and the collection
  says what the function's parameters are: in `fmap(lam p. p.name,
  people)` the list says `p` is a Person. A lambda argument is checked
  after the other arguments of any call for this reason -- the arguments
  still run in the order written.
- **The kind of collection is known where the call is.** A parameter
  nothing has said anything about is refused with the annotation to
  write (`'c: [Int]'`): one definition serves one kind of collection,
  of any element type.
- **The names are yours to take.** These builtins are written in Pyking,
  in lib/prelude, and a module calling one of them, and binding none of
  them itself, has them all, as Option arrives. A module that defines
  its own `map`, `filter` or `list` means its own.

lib/list is the rest of what a list is asked -- `first`, `nth`, `take`,
`drop`, `zip`, `enumerate`, `chunks`, `find`, `count`, `partition`,
`unique`, `group`, `sum`, `maximum`, `sort`, `sort_by`, `sort_on`, ... --
named as Haskell names them where Haskell, OCaml and Rust differ, with a
function first and the list last. A function comparing elements is
written once per scalar type and once more as `..._by`, taking the
comparison.

## Datatypes, structs and pattern matching

> **Available:** in every module (`mutable struct` with `use mutation`) ·
> **Compared with Python:** `match` is Python's; datatypes and structs are
> new in Pyking

A datatype lists the shapes a value may have, each a constructor with
fields; a struct is a datatype with one constructor. `match` takes a
value apart by its shape, and the checker makes sure every shape is
handled. `Option` and `Result` are datatypes of the standard library,
used where Python would use `None` or an exception; they have a page of
their own, "Error handling".

### Datatypes — Pyking extension

`datatype` declares a type of its own: a name, the type variables it is
written over, and its **constructors**, one per indented line. A value
of the datatype is built by a constructor, and is one of them and
nothing else:

```pyking
datatype Shape:
    Circle(radius: Float)
    Rect(width: Float, height: Float)
    Dot


def area(s: Shape) -> Float:
    match s:
        case Circle(r): 3.0 * r * r
        case Rect(w, h): w * h
        case Dot: 0.0


print(area(Circle(1.0)), area(Rect(2.0, 3.0)), area(Dot))
print(Rect(2.0, 3.0), Dot)
```

The name of a datatype and of each constructor starts with an
uppercase letter, which is what tells a constructor from a name in a
pattern: `case Dot:` matches the constructor, and `case dot:` binds
whatever arrives. A constructor with no fields is written bare, `Dot`,
in a pattern and as a value. A datatype is declared at the top level of
a module, and every datatype of the module is in scope throughout it,
so datatypes may name each other in any order, and one may name
itself.

Constructors may share a line, separated by commas, and the first line
of them may follow the datatype's `:` directly; each further line of
them is indented under it:

```pyking
datatype Color: Red, Green, Blue
    Gray(level: Int), Black

datatype Bit: Zero, One

print(Gray(3), One)
```

A value prints as the constructor applied to its fields, every field by
position, a string among them quoted: `Rect(2.0, 3.0)`.

**A field** is a type alone, which makes it positional, or a name and a
type, which may also be given by name. A named field may carry a
default, any expression, and may leave its type to it:

```pyking
def opening() -> Int:
    return 100


datatype Account:
    Account(String, balance = opening(), currency = "SEK")


print(Account("ada"))
print(Account("grace", 10))
print(Account("don", currency = "EUR"))
```

A field with no type written has its default's type, and that default
has to decide one: `items = []` is refused, since an empty list says
nothing about what it holds. An exported datatype writes its fields'
types down, a literal default's apart (see "What a module may
export").

A constructor is called with exactly the rules a `def` is (see "Default
parameters" and "Named arguments"): positional arguments first, named
ones in any order, every field without a default
given something, and a default evaluated at each construction that
leaves it out, in the scope the datatype is declared in. The unnamed
fields come first, and every field after one with a default has one
too.

**A datatype may have parameters**, written as type variables after its
name, and applied to types where it is named -- `Tree(Int)`,
`Option(String)`. A polymorphic function over one is written and
inferred like any other:

```pyking
datatype Option(a):
    Nothing
    Just(a)


def default(o: Option(a), d: a) -> a:
    match o:
        case Just(x): x
        case Nothing: d


print(default(Just(3), 0), default(Nothing, "none"))
```

A field's type may name only the datatype's own parameters.

**A constructor pattern** takes a value apart by the same rules a call
puts one together: positional patterns first, then `field = pattern`,
here in any order, and a field the pattern does not mention matches
anything:

```pyking
datatype Person:
    Person(name: String, age: Int, admin: Bool = false)


def role(p: Person) -> String:
    match p:
        case Person(admin = true): "admin"
        case Person(n, age = a) if a < 18: n + " is young"
        case Person(name = n): n


print(role(Person("ada", 36)), role(Person("tim", 12)), role(Person("root", 1, true)))
```

**A named field is read with `.`**, `p.name`, where every constructor of
the datatype has a field of that name at one type -- so a datatype of one
constructor is a record:

```pyking
datatype Point:
    Point(x: Int, y: Int)


p = Point(3, 4)
print(p.x * p.x + p.y * p.y)
```

A constructor is not a value of its own: one with fields is always
applied to them, and `Point` alone is refused.

**Across modules**, `public datatype` exports the datatype and every
constructor. A constructor is reached through the module as any public
name is -- `shapes.Circle(1.0)`, `case shapes.Circle(r):` -- and a
datatype named on a `from` line brings its constructors with it:
`from shapes import Shape` makes `Circle` a constructor here. A public
definition whose type names a datatype that is not public is refused,
since a module holding such a value could not say its type.

### Structs — Pyking extension

`struct` declares a datatype of one constructor, named as the type is.
It means exactly the `datatype` it stands for, which is why everything
"Datatypes" says of fields, defaults, construction, patterns and
modules holds of it:

```pyking
struct Point(x: Int, y = 78)

# the same as
#   datatype Point:
#       Point(x: Int, y: Int = 78)

p = Point(7, 10)
print(p, Point(1), p.x + p.y)
```

Its fields are in parentheses after its name, or on indented lines under
its `:`, a line holding one or more separated by commas. With neither,
it has no fields:

```pyking
struct Size:
    width: Int, height: Int
    unit = "px"


struct Pair(Int, Int)


struct Empty


print(Size(4, 5), Pair(1, 2), Empty)
```

**Type parameters** are written in parentheses before the `:` of the
indented form. On one line, every type variable a field names is a
parameter, in the order they first appear:

```pyking
struct Pair(a, b):
    first: a
    second: b


struct Box(value: a, label = "box")


print(Pair(1, "one"), Box(true).label)
```

**A field of a class or an interface type** holds an object, under `use
objects`. Like an argument, it takes an object of any class below the
type it is written with, and it is read and matched like any field. The
same holds for a datatype's constructor, a `mutable struct`'s field,
which `:=` writes with an object of another class, and a class that
holds the struct holding it in turn:

```pyking
use objects

interface Shape:
    def name(self) -> String

class Dot(r: Int) implements Shape:
    override def name(self) -> String:
        "dot " + string(self.r)

struct Holder(s: Shape, label: String)

datatype Slot: Empty, Full(s: Shape)

h = Holder(Dot(1), "first")
print(h.s.name(), h.label, h)
match Full(Dot(2)):
    case Full(s): print(s.name())
    case Empty: print("empty")
```

`==` does not compare such a struct, since it does not compare objects
(see "Comparison operators"); `copy` and `deepcopy` copy it as any
other (see "Copying").

A struct's value never changes: there is no assignment to its field. A
changed copy is built instead, with `..` below. A struct whose fields
are written in place is a `mutable struct` (see "Mutable structs").

**`..base`** as the last argument of a constructor gives every field
not written before it from `base`, a value of the same datatype, by
name:

```pyking
struct Point(x: Int, y: Int, z: Int = 0)


p = Point(7, 10)
print(Point(x = 5, ..p))          # Point(5, 10, 0)
print(Point(1, ..p))              # Point(1, 10, 0)
```

`Point(x = 5, ..p)` means `Point(x = 5, y = p.y, z = p.z)`: what is
written before the `..` is evaluated first, in the order written, and
`base` after it, once. Defaults play no part, since every field left
out comes from `base`. A field an update can fill is one with a
name, so an unnamed field is given before the `..`. `..` is written for
any datatype of one constructor -- one of several might not be the
constructor `base` was built by -- and is refused where it fills no
field, and in a call to a `def`, which has no fields to fill. Where the
datatype has parameters, the fields written may change them:
`Pair(first = true, ..Pair(1, "one"))` is a `Pair(Bool, String)`.

### `match`/`case` pattern matching

`match expr:` is followed by one or more indented `case pattern:` clauses;
the body of the first case whose pattern matches runs. A pattern is an
integer literal, a string literal, a boolean literal, `_` (always
matches, discards the value), a plain identifier (always matches, binds
the value to that name), or a tuple pattern that destructures a tuple
value element by element (with or without parentheses, nesting
arbitrarily, and sub-patterns can themselves be literals, `_`,
identifiers, or further tuple patterns) — see the notes on the Grammar,
and the sections below for constructor patterns, or-patterns, `as` and
guards. A `match` matches every value of its subject's type, which is
why `describe` ends in a case that binds a name (see "Exhaustiveness").

```python
def describe(n):
    match n:
        case 0:
            return "zero"
        case 1:
            return "one"
        case value:
            return "many: " + string(value)


for i in [0, 1, 5]:
    print(describe(i))
```

A boolean pattern matches only that exact value, the same way an integer
or string literal pattern does:

```pyking
def describe(flag):
    match flag:
        case true: "yes"
        case false: "no"


print(describe(1 < 2), describe(3 < 2))
```

```python
def classify_point(p):
    match p:
        case (0, 0):
            return "origin"
        case (x, 0):
            return "on the x axis"
        case (0, y):
            return "on the y axis"
        case (x, y):
            return "elsewhere"


print(classify_point((0, 0)))
print(classify_point((3, 0)))
print(classify_point((0, 3)))
print(classify_point((3, 4)))
```

A list pattern destructures a list value, and — unlike a tuple pattern —
may include **one** `..`/`..name` "rest" marker anywhere among its
elements, matching a run of zero or more elements there: `..` matches and
discards them, `..name` matches and binds them (as a list) to `name`.
Patterns before the marker are a required prefix, patterns after it are
a required suffix, and with no marker at all the list pattern matches
only a list of exactly that length. A plain `_` still matches (and
discards) a single element, exactly as in a tuple pattern.

```python
def describe(xs):
    match xs:
        case []:
            return "empty"
        case [x]:
            return "exactly one: " + string(x)
        case [a, b, c]:
            return "exactly three"
        case [first, ..rest]:
            return "prefix + rest, first=" + string(first)


print(describe([]))
print(describe([1]))
print(describe([1, 2, 3]))
```

A case that no value can reach -- every value it matches is taken by a
case above it -- is refused, so after `[first, ..rest]`, which takes
every list of one element or more, nothing more may be written. The
other forms, `[..init, last]`, `[p, q, ..mid, r]`, `[u, v, ..]` and
`[_, ..w]`, are each shown in a function of their own in
`tests/list_pattern_match.pyk`.

**Splitting with `+`.** A pattern may be written as pieces joined with
`+`, the concatenation operator read backwards: a pattern says how the
value was put together. Every piece but one has a fixed length, and the
one name in the middle takes whatever is left:

```pyking norun
[x] + xs               is  [x, ..xs]
first + [x, y, z]      is  [..first, x, y, z]
[x, y] + m + [k1, k2]  is  [x, y, ..m, k1, k2]
```

For a list the two spellings are the same pattern, and the printed
program uses the `..` one whichever was written. For a **string** this is the only
spelling, and the only way to match a string by anything but equality:

```pyking
def command(line:String) -> String:
    match line:
        case "get " + rest:
            return "GET(" + rest + ")"
        case "<" + body + ">":
            return body
        case other:
            return "?" + other
```

Only *literal* text can be stripped this way. `_ + rest` leaves two
parts open and is refused, and so is a chain mixing a list with a
string, or one whose pieces are not all of fixed length (`[x, ..r] + ys`
would need two rest markers).

A `case` clause opens a block like any other header, so an arm whose
body is one expression can be written on the clause's own line (see "A
block on its header's own line" in the Grammar). The arm then supplies its value
the way any branch tail does: it is the function's value directly inside
a function, and the bound value when the whole `match` is bound with `=`
(see "`if`/`match` statements as bound values"). Arms written each
way mix freely within one `match`.

```pyking
def describe(n):
    match n:
        case 0: "zero"
        case 1: "one"
        case _: "many"


for i in [0, 1, 5]:
    print(describe(i))
```

### Or-patterns, `as` and guards

`p1 | p2` matches what either alternative matches. The alternatives
bind the same names, at the same types, so the arm after it sees one set
of bindings whichever matched:

```pyking
def on_axis(p: (Int, Int)) -> String:
    match p:
        case (0, 0): "origin"
        case (x, 0) | (0, x): "on an axis at " + string(x)
        case _: "elsewhere"


print(on_axis((3, 0)), on_axis((0, -4)), on_axis((1, 1)))
```

`pattern as name` binds the whole value the pattern matched, beside
what the pattern takes apart:

```pyking
match (1, (2, 3)):
    case (x, (y, z) as inner):
        print(x, y, z, inner)
```

A **guard**, `case pattern if condition:`, is asked once the pattern has
matched, with what the pattern bound in scope. A guard that is false
goes on to the next case, as a pattern that does not match does. The
guard is a `Bool`:

```pyking
def sign(n: Int) -> String:
    match n:
        case 0: "zero"
        case m if m > 0: "positive"
        case _: "negative"


print(sign(5), sign(0), sign(-5))
```

Guards are asked in order, and only as far as the first that holds, so
one that calls a function calls it only when every case above it was
passed over.

## Error handling

> **Available:** in every module · **Compared with Python:** differs --
> there are no exceptions; `Option`, `Result`, `?` and `??` are new in
> Pyking

Pyking has no exceptions: no `try`, `except` or `raise`. A function that
can fail says so in its type, and its caller sees that before the
program runs. There are four ways a failure is met, from the plainest
to the most careful:

| Where | Use | It looks like |
|---|---|---|
| Any answer will do | **a default** | `int(s, 0)`, `fs.read_text(path, "")`, `opt ?? 0` |
| "There is none" is all there is to say | **`Option(T)`** | `Some(42)` or `None` |
| The caller needs to know why | **`Result(T, E)`** | `Ok(42)` or `Error(NotFound("a.txt"))` |
| It is a bug, and the program cannot go on | **`panic`** | `panic("the list is empty")` |

`e?` passes a `None` or an `Error` on to the caller, and `a ?? b`
supplies a default (see "The `?` and `??` operators"). A function that
can fail often comes twice: a plain one answering a default, and a twin
named `..._option` answering an Option or `..._result` answering a Result
-- `int(s, 0)` and `int_option(s)`, `fs.read_text(path)` and
`fs.read_text_result(path)` (see "Defaults, `_option` and `_result`").

### No exceptions

Where Python raises, Pyking answers. A Python function that raises
`ValueError` for bad input is, in Pyking, a function returning a
`Result`, and its caller must take the answer apart before using the
value -- the checker will not let an `Ok(n)` pass for an `n`:

```pyking
def parse_age(s: String) -> Result(Int, String):
    match int_option(s):
        case Some(n): if n >= 0 then Ok(n) else Error("negative: " + s)
        case None: Error("not a number: " + s)

match parse_age("x"):
    case Ok(age): print("age", age)
    case Error(why): print("no age:", why)     # no age: not a number: x
```

The reasons are Rust's and Haskell's: every way a call can end is
written in its type, a failure cannot be forgotten silently, and every
target -- C and the browser included -- runs the same program the same
way. What would be an *uncaught* exception in Python -- an index
outside a list, a missing key, `result.unwrap` of an `Error` -- is a
**runtime error**: the program stops with a message, as `panic` stops
it, and nothing can catch it.

### Option — Pyking extension

`Option(a)` is a value or none: `Some(value)` or `None`. It is builtin
in the way a library is: a module that uses `Option`, `Some` or `None`,
and declares and imports none of them, has lib/option's -- as if it
began `from option import Option` -- and `import option` reaches its
functions, named as Rust's are: `is_some`, `is_none`, `unwrap_or`,
`unwrap_or_else`, `and_then`, `or_else`, `zip`, `flatten`, `unwrap`,
`expect`, `all_some` and `values`. `fmap`, `filter`, the folds and
`list(o)` take an Option too (see "fmap and the folds").

```pyking
import option

def first_even(xs: [Int]) -> Option(Int):
    match xs:
        case []: None
        case [x, ..rest]: if x % 2 == 0 then Some(x) else first_even(rest)

print(first_even([1, 4, 5]), first_even([1]), option.unwrap_or(first_even([3]), 0))
# Some(4) None 0
```

A module declaring a datatype `Option`, or one with a constructor `Some`
or `None`, means its own, as programs written before Option was builtin
do. A pointer that may point nowhere is an `Option(Ptr(T))` (see
"Pointers"): Pyking has no null.

`option.or_else(o, f)` takes a function answering an Option, as Rust's
does; until November 2026 it took the default value, which is now
`option.unwrap_or(o, value)`, and an old call is refused with that
named.

### Result — Pyking extension

`Result(t, e)` is a value or the error that stopped it: `Ok(value)` or
`Error(error)`, as Rust's is, with `Error` for Rust's `Err`. It is
builtin as Option is: a module that uses `Result`, `Ok` or `Error`, and
declares and imports none of them, has lib/result's, and `import
result` reaches its functions.

```pyking
import result

def parse_age(s: String) -> Result(Int, String):
    n = int(s)
    if string(n) == s and n >= 0 then Ok(n) else Error("not an age: " + s)

print(parse_age("31"), parse_age("x"), fmap(lam n. n + 1, parse_age("31")))
print(result.unwrap_or(parse_age("x"), 0), result.and_then(parse_age("31"), lam n. if n < 150 then Ok(n) else Error("too old")))
# Ok(31) Error("not an age: x") Ok(32)
# 0 Ok(31)
```

lib/result has `is_ok`, `is_error`, `ok`, `error`, `unwrap_or`,
`unwrap_or_else`, `and_then` (the next step, which stops at the first
error), `or_else`, `map_error`, `unwrap`, `expect`, `unwrap_error`,
`flatten`, `all_ok`, `partition_results`, and `ok_or`, which makes an
Option a Result. `unwrap` of an `Error` stops the program with a runtime
error, as `panic` does. A module declaring its own `Result`, `Ok` or
`Error` means its own.

### The `?` and `??` operators — Pyking extension

`e?` takes an Option or a Result apart. Where it holds a value -- `Some(v)`
or `Ok(v)` -- `e?` is that value. Where it holds none, the function `e?`
is written in **returns at once**, with the `None` or the `Error(err)`
that `e` held. It is Rust's `?`, and it replaces the `match` that would
otherwise be written at each step:

```pyking
def half(n: Int) -> Result(Int, String):
    if n % 2 == 0 then Ok(n / 2) else Error("odd: " + string(n))

def quarter(n: Int) -> Result(Int, String):
    h = half(n)?                  # 8 -> 4; an Error is returned at once
    Ok(half(h)?)

print(quarter(8), quarter(6))     # Ok(2) Error("odd: 3")
```

`a ?? b` is `a`'s value, or `b` where it has none -- `b` is worked out
only then:

```pyking
def first(xs: [Int]) -> Option(Int):
    match xs:
        case []: None
        case [x, ..rest]: Some(x)

print(first([5]) ?? 0, first([]) ?? 0)                # 5 0
print(first([]) ?? first([2]) ?? 9)                    # 2
```

The rules:

- **`?` needs a function to return from**, whose result can hold what it
  returns: an Option where `e` is an Option, a Result with **the same
  error type** where `e` is a Result. Anything else is refused at the
  `?`, with the way out named: `result.ok_or(o, problem)?` gives an
  Option's `None` an error, `result.ok(r)?` drops a Result's error, and
  `result.map_error(f, r)?` converts one error type into another. A
  function whose result is not written gets it from the `?`: Rust's
  rules, with Option and Result never mixed.
- **Every other way out of that function gives the same Option or
  Result.** Once a `?` makes a function return an Option, the value its
  body ends in and each `return` give one too: `Some(n + 1)`, not
  `n + 1`. The message that refuses the bare value says what the `?`
  returns, names the path that gives something else, and offers both
  ways out -- wrap that value, or give a default with `??` in place of
  the `?`.
- **`?` is refused outside every function**, at a program's top level,
  where there is nothing to return from; `??` and `match` are what is
  written there. Both operators are refused inside a lambda, a
  comprehension, a `while` condition, a `case` guard and a default
  value, where no statement can stand -- `option.unwrap_or` and
  `result.unwrap_or` are written there instead.
- **`b` in `a ?? b` has the value's type**, and the operator is
  right-associative: `a ?? b ?? c` tries `a`, then `b`, then takes `c`. It
  binds tighter than a comparison and looser than arithmetic, as
  Swift's does, so `n ?? 0 > 5` compares the value and `n ?? m + 1`
  defaults to `m + 1`.
- **Evaluation order is unchanged.** What is written before a `?` is
  worked out before it, what is written after it only where there was a
  value; a `?` in a branch that does not run -- of an `if ... then ...
  else`, the right of a Bool `and` or `or`, the default of a `??` -- does
  nothing.
- **What `e` is must be known where `?` is checked**: an unannotated
  parameter used only with `?` is refused with a request to annotate
  it.

A body ending in the bare value, after a `?` on an Option, is refused:

```pyking error
def plus_100(s: String):
    int_option(s)? + 100      # has to be Some(int_option(s)? + 100)

print(plus_100("12"))
```

Both are written in every mode, and mean the same on every target: the
checker types them, and `src/lower_try.ml` makes each a value-form
`match` before anything else reads the program -- `-t pyking` prints
that `match`, with a branch ending in `return` (see "`if`/`match`
statements as bound values").

### Defaults, `_option` and `_result`

Where a failure is part of the answer -- a file that is not there, text
that is no number -- a function comes **twice**, the builtin
conversions as well as the libraries' functions:

- **The plain name answers a default.** `fs.read_text(path)` is `""`
  where the file cannot be read, `int(s)` is 0 where `s` is no number.
  The default is the last parameter, so a call can give its own:
  `fs.read_text(path, "(none)")`, `int(s, -1)`. A real answer is still
  the answer -- `int("0", -1)` is 0. A function that does something
  rather than answering a value answers a `Bool`: `fs.write_text` is
  `true` where it wrote, and a program may leave that unused.
- **The twin named `..._option` answers an Option**, where the only failure
  is "there is none": `int_option(s)`, `float_option(s)`, `bool_option(s)` and
  `char_option(n)` (see "Conversions"), and `text.find_option(s, part)`.
- **The twin named `..._result` answers a Result**, whose `Error` says
  why: `fs.read_text_result(path)` is `Ok(text)` or an `fs.FsError` --
  `NotFound(path)`, `PermissionDenied(path)`, `InvalidUtf8(path)` and the
  rest. It is the one to write `?` after.

```pyking
print(int("42", -1), int("forty", -1))           # 42 -1
print(int_option("42"), int_option("forty"))           # Some(42) None
print(float_option("2.5") ?? 0.0, int_option("0"))     # 2.5 Some(0)
```

```pyking norun
import fs
import text

def line_count(path: String) -> Result(Int, fs.FsError):
    content = fs.read_text_result(path)?     # a NotFound is returned as it is
    Ok(len(text.lines(content)))

print(fs.read_text("settings.txt", "(no settings)"))   # (no settings)
match line_count("settings.txt"):
    case Ok(n): print(n, "lines")
    case Error(problem): print(fs.message(problem))     # no such file: settings.txt
```

**The suffix marks a twin.** A function with only one form has none,
whatever it answers: `list.first(xs)` and `map.lookup(m, k)` answer an
Option, as the type says, since there is no plain `list.first` to tell
them from. A new function gets both forms where a default makes sense,
and only the one answering an Option or a Result where it does not.

The suffixes are OCaml's `find_opt` and `int_of_string_opt`, and
Haskell's `readMaybe` and `readEither`, spelled as the types are: the
suffix names what comes back, `_option` and `_result` alike, and a
listing sorts each twin beside its plain form.

### `panic` and runtime errors

`panic(message)` stops the program with a runtime error that says
`message`, on every target. It is for a **broken promise** -- a bug in
the program, not a failure of the world: a list that cannot be empty
here, a case that cannot happen. `panic` answers any type, since it
never answers, so it stands wherever a value is wanted:

```pyking
def must_be_positive(n: Int) -> Int:
    if n > 0 then n else panic("expected a positive number, got " + string(n))

print(must_be_positive(3))
```

`option.unwrap(o)` and `result.unwrap(r)` are the value or a runtime
error; `option.expect(o, message)` and `result.expect(r, message)` say
`message` where it stops. They belong where the value is certain to be
there; where it may not be, `??`, `?` or a `match` is written. The
runtime errors of the language itself -- an index outside a list, a key
missing from a Map, a `match` no case fits -- are the same kind of stop.
An Int divided by zero is left to the target (see "Arithmetic operators
and parenthesized expressions").

### Which to use

- Reading input from the world -- a file, a number a user typed, an
  environment variable: the plain function with a default where any
  answer will do, the `_option` or `_result` twin where the program has
  something to say about the failure.
- A function of your own that can fail: answer `Option(T)` where "there
  is none" is all there is to say, `Result(T, E)` where there is more,
  with `E` a datatype of the ways it fails -- as `fs.FsError` is -- or a
  `String` for a small program.
- Passing a failure on: `?`. Ending it with a default: `??`. Doing
  something different for each case: `match`.
- A failure that cannot happen unless the program is wrong: `panic`.

## Objects

> **Available:** with `use objects` · **Compared with Python:** differs --
> Java's semantics (single inheritance, interfaces, dynamic dispatch) in
> Python's spelling

### Classes and interfaces — Pyking extension

Under `use objects`, a module declares **classes**, **abstract classes**
and **interfaces**. They follow Java's semantics -- objects are shared,
a class extends one parent and implements any number of interfaces,
dispatch is dynamic -- in Python's spelling, with `self` written. The
design, with the choices it made and the ones it did not, is
`design/plan-objects.md`.

```pyking
use objects

interface Shape:
    def area(self) -> Float
    def name(self) -> String
    def describe(self) -> String:
        self.name() + " of area " + string(self.area())

class Rect(width: Float, height: Float) implements Shape:
    override def area(self) -> Float:
        self.width * self.height
    override def name(self) -> String:
        "rectangle"

class Square(side: Float) extends Rect(side, side):
    override def name(self) -> String:
        "square"

shapes: [Shape] = [Rect(2.0, 3.0), Square(2.0)]
for s in shapes:
    print(s.describe())
print(Square(2.0))
```

prints `rectangle of area 6.0`, `square of area 4.0` and `Square(2.0)`.

**The gate.** Declaring a class or an interface needs `use objects`; a
module without it may still make objects of another module's classes,
call their methods and match them. A `var` field needs `use mutation` in
the module declaring it, and writing one (`o.f := v`) in the module
writing it.

**Fields and the constructor.** A class's header lists its fields, as a
struct's does, and they are its constructor's parameters, with defaults
and named arguments: `Account("ada", limit = 100.0)`. Every field says
its type, unless a literal default says it. Fields declared in the body,
`name: T = value` or `var name: T = value`, are set up from that value,
which may use the header's parameters by name -- not `self`, so nothing
calls a method on a half-made object. An object is set up in a fixed
order: its parent's part first, then its own header fields, then its
body fields in the order written. A class with nothing to declare under
its header has no `:`: `class Tag(name: String)`. A field never shares a
name with a method, nor with a field of a class above it. A constructor
is not a value: `Tag` alone is `Tag()` where every field has a default,
and is refused otherwise.

**Methods.** A method is a `def` in the class body whose first parameter
is `self`, written without a type; every other parameter says its type,
and its result is written after `->`, or is `()` where nothing is
written. A method reaches its object's fields and methods only through
`self` (`self.width`, `self.area()`). It is called with `obj.m(args)`,
named and default arguments as for any `def`; defaults are written where
a method is first declared, never on an override. `obj.m` without a call
is a function closed over the object, worked out once. A body ending in
a value it does not return is fine in a method answering `()`.
No member is named as Python names its special ones, `__del__` or
`__init__`: Python would give such a method or field a meaning of its
own there alone (`__del__` would run when the object is collected), so
the name is refused, with `eq` or `show` named where one of those is
what was meant. A struct's or a datatype's field is refused such a name
too.

**Objects are references.** Every object is shared by each name, element
and field holding it, as in Java and Python; `same(a, b)` asks whether
two names hold one object. An object with no `var` field never changes. `copy(o)` and `deepcopy(o)` make a new object of the class `o` is (see
"Copying").

**Equality and printing.** `a == b` and `a != b` call the class's `eq`,
written `def eq(self, other: C) -> Bool`, and are refused where it has
none -- `same` is the identity test. An object prints as its class's
name and its header's fields, `Square(2.0)`, or as its `show` says,
written `def show(self) -> String`: in `print` and `string`, inside a
printed list included. A header field written `private` prints as `_`:
`Account("ada", _)`. The REPL's echo of a value and the debugger's
Variables view show the header form, every field in it, since neither
runs a method to show one and both are for looking inside. Objects have
no order: `<` is refused.

**`private`.** A field or method written `private` is reached only from
the methods of the class declaring it, on any object of that class --
read, written, matched by a pattern, or given to the constructor;
classes below it do not see it, and none of them may declare a member of
its name. A header field written `private` is a parameter of the
constructor only the class's own methods give: everywhere else -- other
functions, other modules, a class below it and its `extends` -- it takes
its default, so it has one, and it comes after the header's other
fields. That is how a class keeps a promise about what it holds: every
object is made by its own methods.

```pyking
use objects

# Every group is made empty, `Group()`, and grows by `add`, so no name
# is in one twice.
class Group(private names: [String] = []):
    def add(self, name: String) -> Group:
        if any(lam n. n == name, self.names) then self else Group(self.names + [name])
    def size(self) -> Int:
        len(self.names)

g = Group().add("ada").add("bo").add("ada")
print(g.size(), g)    # 2 Group(_)
```

Outside its methods, giving it is refused, by position or by name:

```pyking error
use objects

class Group(private names: [String] = [])

forged = Group(["ada", "ada"])
```

A named argument that is the parameter's own default -- the literal its
header writes -- chooses nothing, and is not refused; that is how the
program `pyk compile -t pyking` prints writes every construction.

**Interfaces.** An interface declares method signatures and, where it
gives one, a default body; it has no fields, may `extends` other
interfaces and may have type parameters (`interface Source(a):`, which a
class implements as `implements Source(Int)`). An interface is a type --
a parameter, an element, a field -- and is never made.

**Inheritance.** `extends P(args)` names one parent class and what its
constructor is given; the arguments may use the header's parameters. A
header parameter with the name and type of an inherited field only
passes it on, so `extends` gives it to the parent as it is, in the place
of that field: `class B(m: Int, n: Int) extends A(n)`. Written anywhere
else -- `extends A(5)`, `extends A(n + 1)` -- the value given for it
would be dropped, and it is refused. A method replacing one a class or interface above has is
written `override def`, with the same parameters, by name and type, and
the same result; `override` where nothing is replaced is refused, and so
is replacing without it. `super.m(args)` calls the body the class
inherited: its parent chain's first, then an interface's default. A class
inheriting defaults of one name from two interfaces overrides it.

**Abstract classes.** An `abstract class` may declare `abstract def`s,
which have no body, and is never made; a class that can be made gives
every method a body, its own or one it inherits.

**Where an object is seen as a supertype.** A `Square` stands where a
`Shape` is written -- an annotated binding, a declared parameter or
result, a field (a class's, a struct's or a datatype constructor's, and
each `:=` to a mutable one), a `var` of a declared type and each `:=`
to it -- and inside a list, a
comprehension, a tuple, an `if` or a datatype's constructor written
there, each part on its own: a function declared to return
`Result(Shape, String)` may end in `Ok(Square(2.0))`, or `return` it, a
method declared to return `[Shape]` may end in `[self]`, or `return
[self, other]`, and `shapes: [Shape] = [Square(k) for k in sizes]` upcasts
what each turn of the comprehension gives. Nowhere else is a type guessed: `[Rect(1.0, 1.0), Circle(1.0)]` with nothing written is refused,
with where to write the type. Lists do not take subtypes: a `[Square]`
is not a `[Shape]`, so a list or comprehension made earlier and given
back later is refused; write it where the `[Shape]` is wanted, or
annotate it where it is made.

```pyking
use objects

interface Shape:
    def name(self) -> String

class Dot(r: Int) implements Shape:
    override def name(self) -> String:
        "dot"

    def alone(self) -> [Shape]:
        [self]

def pair() -> (Shape, Int):
    (Dot(1), 2)

def many(n: Int) -> [Shape]:
    if n == 0:
        return []
    [Dot(n), Dot(n + 1)]

dots: [Shape] = [Dot(k) for k in range(3)]

print([s.name() for s in Dot(1).alone()])   # ["dot"]
(s, k) = pair()
print(s.name(), k)                          # dot 2
print(len(many(3)), len(dots))              # 2 3
```

**A method call needs the class.** `x.m()` and `x.f` are checked where
the type of `x` is known there; a parameter with no type a body calls a
method on is refused with "annotate it", as a struct's field is.

**Class patterns.** `case Square(side):` matches an object of that class
or one below it, its header's fields matched as a struct's are, with `_`
for a `private` one outside the methods of the class declaring it; `case
c: Circle:` binds the object at its class or interface. A `match` on an
interface or a class others extend needs a `case _` (or a case for the
type itself), since there may be other classes:

```pyking
use objects

interface Pet:
    def name(self) -> String

class Dog(called: String, age: Int) implements Pet:
    override def name(self) -> String:
        self.called

class Cat(called: String) implements Pet:
    override def name(self) -> String:
        self.called

def describe(p: Pet) -> String:
    match p:
        case Dog(n, age) if age > 10:
            "an old dog, " + n
        case c: Cat:
            "a cat called " + c.name()
        case _:
            p.name()

print(describe(Dog("Rex", 12)))   # an old dog, Rex
print(describe(Dog("Fido", 3)))   # Fido
print(describe(Cat("Tom")))       # a cat called Tom
```

**Targets.** Every target compiles them, each in its own idiom:

| Target | A class is |
|---|---|
| Python | a class (an `abc.ABC` for an interface or abstract class), its methods defs named for it at the top level and given as attributes |
| JavaScript, web | an ES class, an interface's defaults copied into the classes without them |
| Java | a nested class, an interface a Java interface with `default` methods |
| OCaml | a class type, objects immediate objects built by a function, each method a function taking `self` |
| C | a struct starting with its class descriptor, a method table per class, one slot per method name of the program |
| interpreter | a value with its class's name and fields; methods kept by name |

A generic class is not compiled to C, which would need one copy of it per
type, and OCaml cannot write a generic class whose method gives the class
at other type arguments than its own (`swap` answering `Pair(b, a)`):
both are refused with a message saying so.

### Classes across modules — Pyking extension

`public class`, `public abstract class` and `public interface` export a
class or an interface. Another module may then use it, implement it and
extend it, as the module declaring it does:

```pyking norun
# shapes.pyk
use objects, mutation

public interface Shape:
    def area(self) -> Int
    def name(self) -> String
    def describe(self) -> String:
        self.name() + " of area " + string(self.area())

public class Rect(width: Int, height: Int = 1) implements Shape:
    private var moves: Int = 0
    override def area(self) -> Int:
        self.width * self.height
    override def name(self) -> String:
        "rectangle"
    def grow(self, by: Int = 2) -> ():
        self.moves := self.moves + by
```

```pyking norun
# main.pyk
use objects
import shapes
from shapes import Rect

class Circle(r: Int) implements shapes.Shape:
    override def area(self) -> Int:
        3 * self.r * self.r
    override def name(self) -> String:
        "circle"

class Square(side: Int) extends Rect(side, side):
    override def name(self) -> String:
        "square, a " + super.name()

all: [shapes.Shape] = [Rect(2), shapes.Rect(3, 4), Circle(1), Square(2)]
for s in all:
    print(s.describe())
match all[3]:
    case q: Square: print("a square of side", q.side)
    case _: print("something else")
```

prints `rectangle of area 2`, `rectangle of area 12`, `circle of area
3`, `square, a rectangle of area 4` and `a square of side 2`.

**What `public` exports.** The class or interface, its constructor (a
class's, not an abstract class's or an interface's), and every member
that is not `private`. A `private` member stays reachable only from the
methods of the class declaring it, wherever the object is, and a class
in another module extending it never declares a member of that name. So
another module makes the class without its `private` header fields --
`tally.Tally("a")` for `class Tally(label: String, private counts: [Int]
= [])` -- and a class pattern there writes `_` in their places.

**How it is named.** As a datatype of another module is: `shapes.Rect`
through `import shapes`, the alias through `import shapes as sh`
(`sh.Rect`), and `Rect` through `from shapes import Rect`. That holds in
a type, a constructor call, a class pattern (`case shapes.Rect(w, h)`,
`case r: shapes.Rect`), and after `extends` and `implements`.

**Everything else is as within one module.** Defaults and named
arguments of constructors and methods work from the importing module,
an override takes its defaults from where the method is first declared,
`super.m(...)` reaches a body in another module, and an interface's
default bodies are inherited. `==` calls `eq`, printing calls `show`,
and `copy` and `deepcopy` copy an object as its own class. A class of
another module is open: any module may extend it or implement it, so a
`match` on one needs a `case _` unless a case covers the class itself.

**What a public class may name.** A module importing a class has to be
able to name everything it is. So a public class builds only on public
classes and interfaces, and its members that are not `private` name
only public classes and datatypes. A public function, binding or
datatype naming a class follows the same rule:

```pyking error
use objects

interface Sized:
    def size(self) -> Int

public class Box(n: Int) implements Sized:
    override def size(self) -> Int: self.n
```

```
'box.pyk' 6:0-7:42 Type error: 'Box' is public, and builds on 'Sized',
  which is not: make 'Sized' public too, so that a module using 'Box'
  can see everything it is
```

**One class name per module.** Two modules may each declare a class of
the same name, private or public: each module's code means its own,
and another module names a public one through its module.

**Targets.** Every target compiles classes across modules:

| Target | Another module's class is |
|---|---|
| Python, JavaScript | its module's class, `shapes.Rect`, extended and implemented as its own |
| Java | a public nested class of its module's class, `Shapes.Rect`; a public class is not `final` |
| OCaml | its module's class type and functions, `Shapes.rect` and `Shapes.rect__new`, which its `.mli` declares; a class pattern tests one of its exceptions, since `exn` is the one extensible type every module shares |
| C | its module's descriptor and object struct, which its header declares; every module numbers an object's method table the same way |
| interpreter | its class by the name `module.Name`, so two modules' classes of one name are two classes |

## Types and type inference

> **Available:** in every module · **Compared with Python:** differs --
> every program is type-checked before it runs


**Pyking is statically typed.** Every program is checked before anything
is printed, compiled or run — there is no flag for it and no way round
it — and a failure stops the compile. Static semantics come in three
kinds, reported under three labels:

- the shape rules the grammar cannot state: a value-form `if` must have
  its `else` and every branch must end in an expression or a `return`
  (see the section
  on `if`/`match` statements as bound values), a `case` pattern may
  not bind the same name twice, and no name a program binds starts with
  an uppercase letter. These are reported as `Parsing error`.
- names and types, both settled by the checker: every name must be bound
  where it is used, and every value must have the type its use requires.
  An unbound name is a `Name error`; everything else below is a
  `Type error`.
- mutability, the one rule about a name that a type cannot state: `:=`
  may only name a `var`, and a `var` may not be shadowed (see "Names and
  scoping"). Also a `Name error`.

The checker covers a *fragment* of the language, and refuses everything
else rather than guessing:

```
'prog.pyk' 4:8-4:13 Type error: Construct is not supported
```

That is deliberate. A checker that quietly accepted what it had not
reasoned about would be worse than one that says where it stops — so
the list below is a floor that grows, not a description of what will
always be refused.

### Types

The checker works in the types "Type annotations" lists, and no others:
`Int`, `Float`, `String`, `Char`, `Bool`, list types `[T]`, tuple types
`(T1, T2, ...)`
— with `(T,)` the one-element one and `()`, the zero-element tuple, the
unit type — function types `(T1, T2, ...) -> T`, datatypes (`Shape`,
`Tree(Int)`; see "Datatypes"), and type *variables* (see "Type
variables" below). Two datatypes are one type when they are the same
declaration applied to the same types: two datatypes of one name in two
modules are two types.

There is no "one of these" type. A value is an `Int` or it is a
`String`; nothing says it may be either, and there is no narrowing that
would make such a thing usable. A function that has to serve several
types serves them the way `map` does — with a variable, which says the
*caller* chooses and the body does not care. Where the body does care
— `string(value)`, say, which asks what it was given — there is nothing to
write and nothing to infer, and the definition means the one type it
was first used at. Closing that gap needs something like type classes,
which Pyking does not have.

The function type is the one a program rarely writes but the checker
constantly infers, since it is what a `def`'s *name* means. So it is
what `pyk compile -t pyking` prints for a name bound to a function,
whether or not the source said so:

```pyking
def choose(a:Int, keep:Bool) -> Int:
    if keep:
        return a
    else:
        return 0


picker = choose      # picker: (Int, Bool) -> Int
```

Two types are the same type when they have the same structure; where
they were written, and whether one was written at all, does not enter
into it. So a parameter annotated `(Int) -> Int` accepts any function of
that shape, and rejects `(Int) -> Bool`.

### Numbers, and what the checker defaults to

`Int` and `Float` are two types and nothing converts between them on its
own. `+`, `-`, `*`, `/` and the five comparisons each take two operands
of **one** type, so one of each is refused where it is written:

```pyking error
print(1 + 1.0)
# Type error: `+` cannot be applied to Int and Float; it accepts
# Int + Int or Float + Float. Pyking mixes no numbers on its own:
# `float(n)` makes an Int a Float, and `int(x)` truncates a Float to an
# Int
```

Two builtins are what a program writes instead. `float(n)` widens an
`Int`; `int(x)` truncates a `Float` toward zero, the rounding `/`
already does on two Ints.

```pyking
total = 7
count = 2
print(total / count)                      # 3
print(float(total) / float(count))        # 3.5
```

Implicit widening is deliberately absent. It would mean `1 / 2` changed
meaning depending on what surrounded it, which is the thing about a
numeric tower that costs the most and is hardest to see.

**Where nothing has decided, an arithmetic operator means `Int`.** An
unannotated `def` whose parameters no literal and no call pins down is
an `Int` function:

```pyking
def add(a, b):
    return a + b          # add : (Int, Int) -> Int
```

That keeps every program written before Float existed compiling and
meaning what it did. A Float one says so — with an annotation, or with a
Float reaching the body:

```pyking
def fadd(a:Float, b:Float) -> Float:
    return a + b

def twice(x):
    return x * 2.0        # twice : (Float) -> Float
```

**The comparisons behave differently, and that is not an oversight.**
`<` answers `Bool` whichever type it compares, so it has nothing to
decide and leaves its operands open — exactly as `==` already did:

```pyking
def taller(a, b):
    return a > b          # settled by the first call, at either type
```

A `var` may hold a `Float`, as it may hold an `Int` or a `Bool`, which
is what a running total needs.

### What is checked

**Literals and names.** `1` is `Int`, `'s'` is `String`, `true` and
`false` are `Bool`. A name has the type of the binding it refers to,
under Pyking's ordinary lexical scoping.

**Operators.** Both operands must match the *same* signature:

| operator | accepts | gives |
|---|---|---|
| `+` | two `Int`s, two `Float`s, two `String`s, or two lists of one type | what the operands are |
| `-`, `*`, `/`, `%`, `^` | two `Int`s or two `Float`s | what the operands are |
| `-` (unary) | an `Int` or a `Float` | what the operand is |
| `<`, `<=`, `>`, `>=` | two `Int`s or two `Float`s | `Bool` |
| `==`, `!=` | two `Int`s, `Float`s, `String`s or `Bool`s | `Bool` |
| `and`, `or`, `xor` | two `Bool`s (logic), or two `Int`s (bitwise) | what the operands are |
| `not` | a `Bool`, or an `Int` | what the operand is |
| `&&`, `!` and or-or | `Bool`s | `Bool` |
| `&`, `<<`, `>>`, bitwise or | two `Int`s | `Int` |
| `~` | an `Int` | `Int` |
| `xs[i]` | a list `[a]`, an array, a DynArray, a view or a `String`, and an `Int` | the element (a `Char` for a `String`) |

(Bitwise or is `|` and the Bool or is `||`; a `|` cannot be written
inside a Markdown table cell.)

So `1 + 'a'` is an error -- `+` converts nothing -- and so is
`1 == 'a'`: a comparison of two different types is refused rather than
answered `false`. Where nothing has decided its operands, `and`, `or`
and `not` are Bool logic, `+` waits for a use to decide it and adds
two Ints if nothing does, and `xs[i]` leaves the kind of `xs` to the
first call and indexes a list if nothing decides it ("Functions without
annotations").

**Bindings and expression statements.** An `=` binding takes the type of
its right-hand side, and that is what its name means to the statements
that follow. An expression statement has its expression's type, which is
what lets a block yield a value.

A binding that *annotates* itself is checked against that annotation —
an annotation is a claim about the program, and where one is written it
is verified rather than replaced, which is the whole difference between
an annotation and a comment. Both forms of binding are checked, the
ordinary one and the value form:

```pyking
def foo(x:Int, y:Int) -> Int: x + y


ok:(Int, Int) -> Int = foo      # fine
# f:(Int, String) -> Int = foo  # error: foo is (Int, Int) -> Int
# n:String = 1 + 2              # error: the value is an Int
```

```
'prog.pyk' 3:2-3:22 Type error: this binding is annotated (Int,
  String) -> Int, but its value has type (Int, Int) -> Int
```

A binding with no annotation claims nothing and takes whatever its value
has; `-t pyking` then prints the type that was worked out, which is what
makes that output worth reading.

A `let` expression binds by the same rules: its value is checked where
the `let` is written, its annotation against that value, and its body
with the target bound. The `let` has its body's type. A name it binds
has one type, as a name an `=` binding binds does: binding a lambda
with `let` does not make it polymorphic.

**Blocks and `if`.** A block's type is its last statement's, and unit if
it is empty. Where that value is used, the two branches of an `if` must
have the *same* type — which is what makes `x = if ...` sound, since only
one branch runs but the binding has one type either way:

```pyking
flag = 3 < 4

best = if flag:      # both branches yield Int
    1
else:
    2

if flag:             # both branches yield unit
    a = 1
else:
    b = "two"
```

The **expression** form is checked the same way, and always yields a
value: its `else` is mandatory, so there is no way through it that
produces nothing, and its two branches must agree on a type just as a
statement's do. It is an expression like any other — an argument, an
operand, the right-hand side of a binding, or the whole body of a
function:

```pyking
def fact(n): if n <= 1 then 1 else fact(n - 1) * n


picked = if 3 < 4 then 10 else 20
print(fact(7), picked, "grade " + (if picked > 5 then "a" else "b"))
```

An `if` with no `else` supplies unit, whatever its one branch ends in:
there is a way through such a statement that runs no branch at all, so
there is no value it can be counted on for. A function that needed that
value is refused where the value was needed — at the function, not at
the `if`. A condition must be `Bool` — there is no truthiness.

**An `if` whose value nothing uses** need not have branches of one type.
Its value is used where it is bound (`x = if ...`, `return if ...`) and
where it is in tail position: the last statement of a function body, or
of a loop body that carries a value (see "Tail position"). Anywhere else
— with a statement after it, as the last statement of a loop that
carries nothing, or of the program — it is only run, and it supplies
unit. That reaches into its branches: an `if` ending a branch of such an
`if` is not used either. The arms of a `match` follow the same rule.

```pyking
def twice(n: Int) -> Int:
    n * 2


def first(n: Int) -> Int:
    if n > 0:
        twice(n)             # Int
    else:
        print("no")          # unit: fine, the `if` is only run
    n + 1


print(first(3))
```

Where the value is used, the branches are still held to one type, and
the error says why. Here the `if` is `pick`'s last statement, so it is
`pick`'s value:

```
def twice(n: Int) -> Int:
    n * 2
def pick(n: Int):
    if n > 0:
        twice(n)
    else:
        print("no")
```

```
'prog.pyk' 4:4-7:19 Type error: the branches of this 'if' have
  different types: Int and (). Its value is used -- it is bound, or it
  ends a function or a loop body that carries a value -- so its
  branches must give one type. With a statement after it, the 'if'
  would only be run, and its branches could differ
```

The REPL shows the value of every statement typed at its prompt, so
there an `if` on its own is used, and its branches must agree.

**Tuples.** `(e1, e2, ...)` has the tuple type of its elements, `()` is
unit, and a binding may take one apart -- `a, b = pair` binds each name
to its part, and is refused if the value is not a tuple of that many.

**Loops.** A loop has one type, and it is the accumulator's: its
initializer's, which an annotation on the header is checked against
exactly as a binding's is, and which what the body ends in must give.
The loop itself is worth that type, since a loop is worth the
accumulator it stopped with:

```pyking
counted = loop x = 1:      # carries Int
    if x > 3:
        break              # and is worth Int
    else:
        x + 1              # the next turn's accumulator
```

A body that ends in something else is refused, since a turn would hand
on a value the next one cannot take:

```
'prog.pyk' 12:4-12:12 Type error: this loop carries Int, but its body
  ends in ()
```

`break`, `continue` and `return` supply *nothing*, which is what lets a
branch that breaks sit beside one that ends in the next accumulator
without either being a special case: the branch that supplies a value
decides, exactly as it does in an `if` one of whose branches returns. A
body all of whose paths jump is asked for nothing at all. A `return`
written in a loop body leaves the *function*, so what it gives is one
of the function's answers like any other `return`.

A `break x` or `continue x` still supplies nothing where it stands, but
its value is held to the accumulator's type, exactly as what the body
ends in is -- it is the loop's value, or the next turn's accumulator:

```
'prog.pyk' 11:14-11:20 Type error: this loop carries Int, but this
  'break' gives it String
```

A `loop:` with no accumulator carries unit, is worth unit, and discards
whatever its body ends in -- so its body's last statement may be of any
type.

**Functions.** A `def` that is *fully* annotated — every parameter and
the return type — is checked where it is written. One that is not is
checked where it is *called*, and by exactly the same rules; see
"Functions without annotations" below. Either way, its type is the
function type above, and:

- every `return` must give the declared return type;
- the body must *produce* that type, either by returning on every path
  or by ending in a value of it — the two ways "Tail position"
  describes, and a body that does neither does not honour its own
  annotation;
- a call must give as many arguments as there are parameters, each of
  the parameter's type, and the call has the return type.

**Tail position is checked as the language defines it**: the body's last
statement supplies the function's value, recursively through branches,
with no `return` written. So this checks, and `scale` returns `Int`
because both branches of its one statement do:

```pyking
def scale(x:Int, factor:Int) -> Int:
    if x * factor == 4:
        8
    else:
        9
```

The two ways mix, because the checker asks every statement the same
question "Tail position" asks — *what value do you supply?* A `return`
is checked against the function's result type where it stands, and to
the statement around it supplies nothing, as `break` does: control never
falls through it. So a branch that returns and a branch that ends in an
expression are comparable, and one may return while the other supplies
the value:

```pyking
def size(n:Int) -> Int:
    if n > 0:
        return n
    else:
        0 - n
```

A body that ends in a value of the *wrong* type is an error, and so is
one that ends without producing anything at all:

```
'prog.pyk' 2:4-2:8 Type error: 'f' returns Int, but its body ends in a
  value of type String
'prog.pyk' 1:0-3:16 Type error: 'f' returns Int, so its body must
  return on every path, or end in an expression of that type
```

**A body is checked where it is written.** The checker reads a `def`'s
body in the environment at that `def`'s own position, which is what the
language says the body captures — so what it checks is what runs:

```pyking
x = 1

def show() -> Int:
    x

x = "two"          # fine: `show` was checked against the Int above
```

**Recursion and forward references check like anything else.** Every
`def` in a block is declared before any of the block is checked (see
"Names and scoping"), so a body has a type for its own name, for its
siblings', and for functions written below it — and a recursive or
mutually recursive call is then checked against that type like any other
call, argument by argument:

```pyking
def spell(n:Int) -> String:
    if n < 1:
        ""
    else:
        "x" + spell(n - 1)          # checked against (Int) -> String


def is_even(n:Int) -> Bool:
    if n == 0:
        true
    else:
        is_odd(n - 1)               # declared below, and known here


def is_odd(n:Int) -> Bool:
    if n == 0:
        false
    else:
        is_even(n - 1)
```

Nothing is taken on faith: the declared type is what the body is checked
*against*, and a body that does not honour it is refused. The same
applies to nested functions, per block.

Anything of function type may be called, not only a `def`'s own name, so
a parameter annotated with a function type is callable inside the body
and higher-order functions check like anything else:

```pyking
def inc(n:Int) -> Int:
    return n + 1


def twice(f:(Int) -> Int, x:Int) -> Int:
    return f(f(x))


answer = twice(inc, 5)      # answer: Int
```

Both body forms are checked the same way, and a function's parameters
are in scope only in its own body:

```pyking
def sign(n:Int) -> String:
    if n < 1:
        return "small"
    else if n == 1:
        return "one"
    else:
        return "large"


def shout(word:String) -> String: word + "!"


kind = sign(4)
loud = shout("hi")
```

### Type variables

An annotation may name a type it does not fix. A **type variable** is an
identifier beginning with a lowercase letter, and it stands for a type
the *caller* chooses:

```pyking
def id(x:a) -> a:
    return x


print(id(1))          # 1
print(id("two"))      # two
print(id(true))       # true
```

Every variable a written type leaves free is **quantified at its
outermost level**, so `(a) -> a` and `all a. (a) -> a` are the same
type. The quantifier may be written out, and one `all` may bind several
variables at once, but it is never needed at the top and is never
printed there:

```pyking
def pick(x:a, y:b) -> (a, a, b):     # all a b. (a, b) -> (a, a, b)
    return (x, x, y)
```

**A `def` need not write its whole type to be generic.** One that
writes a variable on a parameter and leaves the rest to be worked out
-- `def first(xs: [a], fallback: a):` -- is generic in that variable
just the same, and each call chooses it. The exception is an inner
`def` writing a variable of the definition it is inside, as in `def
inner(y: a)` within `def outer(xs: [a])`: that `a` is the enclosing
one, fixed for each call of `outer`, so `inner` takes only what `xs`
holds.

**A variable written twice is one type.** `(a, a) -> a` takes two
arguments of the same type, whichever the caller picks; two different
ones are refused. And a variable is **rigid inside the body that
declares it** — the body knows nothing about `a` beyond its being some
type, so `x + 1` on an `a` is an error where it is written rather than
at whichever call turned out to be wrong.

**Inside that body, an annotation's `a` is the definition's `a`.** A
binding annotated with one of the type variables the enclosing
definition's own types hold means that one, not a new one: in `def
f(xs: [a]) -> [a]`, `out: DynArray(a) = dynarray()` is a DynArray of
whatever `xs` holds. This is how `-t pyking` writes the types it worked
out back into a generic body.

**A type may be written on a line of its own.** `def name : type` gives
the type of the `def name(...)` in the same block; the two need not be
adjacent, and the definition then writes no annotations of its own,
since a `def` says its type in one place or the other:

```pyking
def compose : ((b) -> c, (a) -> b, a) -> c

def compose(g, f, x):
    return g(f(x))
```

**A `def` with no body is a signature too**, with its parameters named:
`def scale(n: Int, factor: Int) -> Int`, on a line of its own, says what
`def scale : (Int, Int) -> Int` says. Every parameter has a type and none
has a default, and the result type is written, since the line declares a
function rather than defining one:

```pyking
def scale(n: Int, factor: Int) -> Int

def scale(n, factor):
    return n * factor

print(scale(6, 7))
```

**A single parameter needs no parentheses**: `x -> x` and `(x) -> x` are
one type — the `->` after the `)` is what makes the parenthesized list a
parameter list. With no arrow after it, one type in parentheses is
*grouping*, `(x)` being `x`, as the notes on the Grammar say; a
one-element tuple is `(x,)`, written with the comma the value `(1,)` is
written with.

**An `all` written inside a type stays there**, which is first-class
polymorphism: a parameter can demand a function that is itself
polymorphic, rather than one at whatever single type the caller picked.

```pyking
def both_ways : (all x. (x) -> x) -> String
def both_ways(f):
    return f("a") + string(f(1))       # f used at two types, in one body
```

Without the inner `all` the variable would be bound at the top, and `f`
would be a function at one type for the whole body.

**A polymorphic value fits wherever one of its instances does.** Every
instance of `all a. (a) -> a` exists, so it is a `(Int) -> Int` where
one is asked for. The inner `all` above is the stronger demand, and only
a value that really is polymorphic meets that one:

```pyking
def apply(f:(Int) -> Int, x:Int) -> Int:
    return f(x)


def id(x:a) -> a:
    return x


print(apply(id, 3))                  # 3
```

Type variables are **written and also inferred**. A `def` with no
annotations gets one wherever its body never asks what a parameter is
(see "Functions without annotations"), so the two halves of this
section describe one kind of type reached two ways — and the inferred
half is checked against the body exactly as a written one is.

### Lists and `match`, checked

A list literal's elements agree on one type, the way an `if`'s branches
do and for the same reason: they are all elements of the same list. The
empty list is the exception that proves it — with nothing to disagree,
`[]` is `[a]` for a type variable nothing has constrained, and since a
Pyking list is immutable it fits wherever a list of anything is
wanted:

```pyking
def count(xs:[Int]) -> Int:
    return len(xs)


print(count([]), count([1, 2]))     # 0 2
```

A **pattern is checked against the type of what it matches**, and what
it answers is the names it binds: `case [x, ..rest]` over a `[Int]`
gives `x : Int` and `rest : [Int]`. A pattern that could never match —
a String pattern over an Int — is refused where it is written.

The **arms of a `match` agree on one type** where its value is used,
again the `if` rule — one with a statement after it is only run. Where
the arms disagree only in how general they are, the more general one
wins, which is what lets a base case return `[]`:

```pyking
def reverse(xs:[Int]) -> [Int]:
    match xs:
        case []:
            return []                    # [a], and so [Int] here
        case [x, ..rest]:
            return reverse(rest) + [x]
```

A constructor pattern is checked the same way: it demands that the
subject be its datatype, at parameters it leaves to be settled, and each
field's pattern is checked against that field's type. A guard is
checked in the environment its pattern binds, and must be a `Bool`.

A field written with no type has its default's type, worked out from
the default alone, where it is written: the field's uses agree with it
or are refused, and a default whose type is still open -- `[]`, or a
call answering a type variable -- is refused with a request to write the
type. An update `C(f = e, ..base)` is checked as `C(f = e, g = base.g,
...)`: `base` must have every field it fills, which is to say be a value
of `C`'s datatype.

### Exhaustiveness

**Every `match` matches every value of its subject's type**, whether
its value is taken or it is a statement. A `match` some value would
reach no case of is refused, and the refusal names such a value, as the
pattern that would match it:

```pyking error
datatype Shape:
    Circle(Float)
    Square(Float)
    Triangle(Float, Float, Float)


def area(s: Shape) -> Float:
    match s:
        case Circle(r): 3.0 * r * r
        case Square(a): a * a
```

```
'prog.pyk' 9:4-11:29 Type error: this 'match' does not match every
  value: no case matches Triangle(_, _, _). Add a case for it, or a
  'case _'
```

A `match` with nothing to do for most values says so with `case _: ()`.

What counts as covered is decided by the patterns and the type, exactly,
whatever they nest: a datatype's every constructor, both of a `Bool`'s
values, every length of a list (`[]` and `[x, ..rest]` between them take
them all), and a tuple position by position, so `(true, true)`,
`(true, false)` and `(false, _)` cover a `(Bool, Bool)`. An `Int` or a
`String` has too many values to name, so only a case that takes any of
them -- `_`, a name, or a `+` split with a name for all of the string
-- covers one.

**A case with a guard does not count towards covering**, since its
guard may be false:

```pyking error
def sign(n: Int) -> String:
    match n:
        case m if m > 0: "positive"
        case m if m <= 0: "not positive"
```

**Every case is reachable.** A case whose every value is taken by the
unguarded cases above it is refused rather than left as code that never
runs:

```pyking error
datatype Color:
    Red
    Blue


def name(c: Color) -> String:
    match c:
        case Red: "red"
        case _: "another"
        case Blue: "blue"
```

The two rules are one question asked twice -- is there a value this
pattern matches and no case above it does? -- which is how the refusal
can name the value it found.

A comprehension's `for` walks a list and its pattern binds over the
elements; an element the pattern does not match is left out rather than
being an error, matching what the construct already means.

### Functions without annotations

A `def` that did not write its type down is not checked where it is
written. It is worked out the first time something **uses** it —
calling it, or reading its name as a value — but not *from* that use. Its parameters start as types nothing has decided,
and what the **body** does with them is what decides them:

```pyking
def double(n):
    n * 2                    # nothing is checked here ...


doubled = double(21)         # ... here: `*` says n is Int, so double
                             # is (Int) -> Int
```

What comes out is the **principal type**: the most general type the body
has, from which every type it can be used at follows. So a definition is
worth the same whatever calls it and in whatever order:

```pyking
def apply(f, x):
    f(x)                     # apply : ((a) -> b, a) -> b, always
```

Three rules follow, and they are the whole of what a program has to
know:

**An annotation that *is* written is still a claim.** A half-annotated
`def` is checked against what it did say, at every call, exactly as a
fully annotated one is. Only what it left out comes from the call:

```pyking
def scale(n:Int, factor):    # `n` is a claim; `factor` is a question
    n * factor


print(scale(6, 7))
# print(scale("six", 7))     # error: argument 1 has type String, but
                             #        Int was expected
```

**A body is still checked where it is written.** The call says *when*
the body is checked; it does not say what is in scope while it is. A
body that names something bound *after* the `def` is an error, however
late the call comes:

```pyking error
def f(n):
    n + offset               # error: unbound name 'offset'


offset = 10
print(f(1))
```

**A definition is worked out once**, at its first use, and every later
one uses what came out. A parameter the body never asks about becomes a
**type variable**, which is what lets one definition serve every later
call, at a different type each time:

```pyking
def echo(x):
    x


number = echo(1)             # number : Int
word = echo("two")           # word   : String
same = echo                  # same : (a) -> a
```

A parameter the body asks a question no *one* type answers is the
exception. `string` accepts an Int, a Float, a String, a Bool, a list
and a tuple, and Pyking has no way to say "any of those" — so such a parameter cannot become a variable
and is fixed instead to what the first call passed:

```pyking
def announce(value):
    "got " + string(value)     # `string` asks what it was given


print(announce(1))           # announce : (Int) -> String
# print(announce(true))      # error: argument 1 has type Bool, but Int
                             #        was expected
```

That is a real limit rather than an oversight, and a written annotation
would not help either, because there is none to write.

**A parameter that is indexed takes its kind from the first call.**
`xs[i]`, `xs[i] := v`, `xs[i:j]`, `for x in xs` and a comprehension over
`xs` work on several kinds of store -- a list, an array, a DynArray, a
view and a String -- so a body that only does those leaves the *kind*
open, and the first call settles it. The *element* type is not fixed:
it is generalised as any other type is, so one definition serves lists
of Ints and lists of Strings once its first call has said "a list":

```pyking
use mutation

def vec_add(v1, v2):
    res = array(len(v1), 0)
    for i in range(len(v1)):
        res[i] := v1[i] + v2[i]
    return res


def first(xs):
    xs[0]


print(vec_add(array([2, 5]), array([3, 4])))    # array([5, 9])
print(first([1, 2]), first(["a", "b"]))         # 1 a
# print(first(array([1])))   # error: argument 1 has type Array(Int), but
                             #   [a] was expected: first's parameter xs was
                             #   fixed to a list by its first call, at line 15
```

A body narrows what its first call may pass: one that writes `xs[i]`
allows an array, a DynArray or a view, and one that slices `xs` allows
anything but a view (whose slice is an array). Until a call decides
it, such a parameter shows as `Indexed(a)`; one nothing ever decides --
a definition never called, or only handed on -- is a list, or an array
where the body writes it.

**A parameter is not generalised.** A parameter used at *two* types
inside one body would have to be polymorphic itself, and inference does
not invent that — a `def` gets a type variable, a parameter gets a type:

```pyking
def apply(f):
    print(f(1), f(true))     # error: argument 1 has type Bool, but Int
                             #        was expected
```

Writing the type down is how that program is expressed, and the checker
then enforces it (see "Type variables" above for the `all`):

```pyking
def apply : (all a. (a) -> a) -> ()
def apply(f):
    print(f(1), f(true))     # fine: `f` is polymorphic because it says so
```

That line is deliberate. Inferring such a type is undecidable in
general, and guessing at it made the checker's answers depend on the
order a program's calls were written in. Inference has one guarantee —
the principal type, always — and first-class polymorphism is written
rather than guessed.

**Handing over a polymorphic function does not narrow what receives
it.** What a body asks of a parameter is what that parameter is worth,
and being passed something more general than it asked for changes
nothing about the body:

```pyking
def id(x): x


def apply(f, x):             # apply : ((a) -> b, a) -> b
    f(x)


def bump(n): n + 1


print(apply(id, "hi"))       # hi
print(apply(bump, 1))        # 2
```

The same definition serves both calls, and it would serve them in either
order: what `apply` is worth does not depend on which caller reached it
first.

The inferred signature is not taken on trust. The body is checked
against it a second time with the variables rigid — the same check an
annotated polymorphic function gets — so what is reported is always
something the checker enforces.

**Recursion is not a special case.** While a body is checked, its own
name means a plain type rather than a variable one, so a recursive call
is an ordinary call and its result is one more thing the body decides:

```pyking
def fact(n):                 # (Int) -> Int
    if n < 1:
        1
    else:
        n * fact(n - 1)


def forever(n):              # (Int) -> Int: `+ 1` says what the
    forever(n + 1) + 1       # recursive call gave back
```

Functions that name **each other** are worked out together and get their
type variables together, so `even` and `odd` below are one question with
one answer. A function they merely call is worked out first, and is
polymorphic by the time they use it.

```pyking
def even(n):
    if n == 0 then true else odd(n - 1)


def odd(n):
    if n == 0 then false else even(n - 1)
```

**Two functions of unknown type are indistinguishable**, so an `if` that
yields one of them is refused: nothing could say which of the two a
later call would be checking. Annotating either one settles it.

Which functions ended up with which types is what
`pyk compile -t pyking` prints, and is the best way to see what
was worked out — the reasoning behind all of this is in
[docs/type_inference.md](docs/type_inference.md).

### Names, and what is not checked

**Names are the checker's too.** Its environment *is* the scope, so it
applies the rules under "Names and scoping" — a name must be bound where
it is used, a block's bindings do not escape it, a name is visible only
after its own binding *unless it is a `def`*, an inner binding shadows an
outer one, a `def` may not share its name with another binding of its
block, and the builtins are in scope throughout. An unbound name is
reported as a name error rather than a type error, since that is what it
is:

```
'prog.pyk' 14:16-14:23 Name error: unbound name 'missing'
```

**Did you mean.** Where a name that is not in scope is close to one
that is, or to a keyword, the message names it: `unbound name 'nmae':
did you mean 'name'?`, `unbound name 'braek': did you mean the keyword
'break'?`, and for an uppercase name, which is read as a constructor,
`unknown constructor 'True': ... Did you mean the keyword 'true'?`.
Close means a few single-character edits -- one inserted, removed or
changed, or two neighbours swapped -- none in a one-letter name, one in
a name of up to three letters, and two or more the longer it is.

Three mistakes that would otherwise be reported as something else are
named for what they are:

- **A misspelled keyword before an expression.** `returns x` is a name
  followed by a second statement on the same line, so it breaks the
  one-statement-per-line rule; the message says `'returns' is not a
  keyword: did you mean 'return'?`. A lone name that is no keyword's
  misspelling is told how a call is written instead: `prnt "hi"` gets
  `Did you mean 'print'? To call it, write print("hi")`.
- **`=` in a condition.** `if i = 5:`, `while i = 5:` and `else if i =
  5:` get `did you mean '=='? A single '=' binds a name; '==' compares
  two values`.
- **A loop body that ends in an `if` with no `else`.** The body of a
  loop carrying a value must give the next turn that value on every
  path; an `if` with no `else` at its end has a path that does not, and
  the message points at that `if`: `this loop carries Float, but its
  body can reach its end without a 'continue' or a 'break': this 'if'
  has no 'else', so when its condition is false nothing says what the
  loop does next`.

**Mutability is not a type.** A `var` may hold any type, and the checker
says only that each `:=` gives the type its declaration fixed; *which* names may be written to is a separate question, and
one a type cannot answer — the same `Int` is a `var` in one scope and an
`=` binding in another. So a pass of its own applies the two rules under
"Mutable variables": `:=` may only name a `var`, and nothing may shadow
one. Both are `Name error`s.

A name may be in scope and still have no type the checker knows — a
builtin, or a function's own name inside its own body. Using one is
refused as `Construct is not supported` rather than as an unbound name,
since the name is perfectly well bound; it is the *type* that is
missing.

## Overloading and implicits

> **Available:** in every module · **Compared with Python:** new in Pyking

Two features let one name stand for several functions, both settled at
compile time: static overloading, where the types at a call pick the
definition, and implicit parameters, which the compiler fills in from
the definitions in scope. Both are advanced; a program need use neither.

### Static overloading — Pyking extension

Two definitions may share a base name if a **qualifier** tells them
apart:

```pyking
def int::twice(x: Int) -> Int: x * 2
def string::twice(x: String) -> String: x + x

print(twice(21), twice("ab"))       # 42 abab
print(int::twice(3))                # 6
```

`int` and `float` are not special: the qualifier is part of the name and
nothing else, and `wow::twice` works exactly as well. What it does is
make the names unique, so both definitions may be written in one block.

A call may write the whole name or leave the qualifier out. Leaving it
out is resolved by the **arguments**: the one definition whose
parameters they fit is the one meant. Nothing else takes part — not the
result type, and not what the call is used for.

```pyking
def a::join(x: Int, y: Int) -> Int: x + y
def b::join(x: String, y: String) -> String: x + y

print(join(2, 3), join("hi", "!"))  # 5 hi!
```

Three rules follow, and each is refused where it is written:

- **A `::` name belongs to a `def` that takes at least one argument.**
  A binding, a `var`, a parameter, a loop variable, a pattern capture,
  a module name and an import alias may not carry one, and neither may
  a `def` with no parameters — there would be nothing to resolve it by.
- **A plain definition is not a member of any set.** If a block binds
  `twice` with no qualifier, `twice(...)` means that one and is a type
  error if it does not fit.
- **A builtin's name is never part of a set.** `string(1)` is the builtin
  whatever `q::string` definitions are in scope. The exceptions are the
  collection builtins, which *are* sets: `array` (`list::array`,
  `fill::array`, and a conversion per collection, `dynarray::array`,
  ...), `array_init`, `dynarray`, `mutmap` and `map` (see "Making and
  converting collections"), and the ones written in lib/prelude,
  `fmap`, `filter`, `foldl`, `foldr`, `any`, `all`, `list`, `list_init`,
  `dynarray_init`, `map_init` and `mutmap_init` (see "fmap and the
  folds"), whose members a module calling one has under their `::`
  names. Members of one arity are told apart by their arguments' types.

Resolution needs the argument types to be decided. Inside a function
whose parameter could be anything, they are not, and the call is
refused with the way out named:

```pyking
# def both(x): (twice(x), twice(x))
#   -- error: nothing here decides which 'twice' is meant. Annotate it,
#      or take the definition as an implicit parameter
```

Two definitions that both fit is an error too. There is no ordering
between them: write the one that is meant. Where a lambda is among the
arguments, its body may decide: `list.sort_on(lam p. p.age, people)`
fits every key type until the body says it gives an Int, so a
definition the lambda's body does not check against is set aside.

**A default parameter counts.** It lets a definition take fewer
arguments, so it is part of what says whether a call could mean that
definition — and two definitions taking one call, where one of them
needs a default, is refused:

```pyking
def b::my2(x: Bool, y: Int) -> Int: y + 100
def c::my2(x: Bool, y: Int, z: Int = 1000) -> Int: y + z

# print(my2(true, 1))
#   -- error: 'b::my2' takes them as written and 'c::my2' takes them
#      with its default for 'z'
```

Where only one definition can take the call that way, it is the one
meant and its default is used. A **named argument** may not be written
on an overloaded call at all: putting one in its parameter's place
needs to know which definition is meant, which the arguments have not
said yet.

### Implicits — Pyking extension

A parameter written `implicit` may be left out at a call, and is filled
from the calling context by **name** and by **type**:

```pyking
def foo(x: a, implicit bar: (a) -> b) -> (b, b):
    (bar(x), bar(x))

def my1() -> ():
    implicit def bar(z: Int) -> String: string(z) + "!"
    print(foo(78))                  # ("78!", "78!")

def my2() -> ():
    implicit def bar(z: String) -> String: z + "!"
    print(foo("hi"))                # ("hi!", "hi!")
```

`foo` is written once and means two things, because the implicit `bar`
it asks for is a different definition in each scope. The name matters:
`implicit bar` asks for something *called* `bar`, so the parameter's
name is part of `foo`'s type —

```
foo : (a, implicit bar: (a) -> b) -> (b, b)
```

— and that is what `-t pyking` prints and what a written annotation has
to say.

**Only an `implicit` definition is ever resolved to.** A binding of the
right name and the right type that was not written `implicit` is
invisible to the search:

```pyking error
def my3() -> ():
    def bar(z: Int) -> String: string(z)
    print(foo(1))       # error: there is a 'bar', but it is not
                        #        declared 'implicit'
```

`implicit` goes in front of a `def` or an `=` binding of one name, and
in front of `def` it follows `public`. Any value may be implicit, not
only a function:

```pyking
implicit width = 4

def pad(text: String, implicit width: Int) -> String:
    loop out = text while len(out) < width:
        out + "."

print(pad("a"))         # a...
print(pad("a", 8))      # a....... -- written out, which always works
```

Implicit parameters come after every ordinary one, each needs its type
written, and none may have a default value: an omitted implicit
argument is resolved rather than defaulted. A call writes out every
implicit argument or none of them, by position or by the parameter's
name (`pad("a", width = 8)`).

**A definition with implicit parameters, or one that is itself
implicit, writes its whole type down** — resolving is a question about
types, so there has to be a type to ask it of.

**An implicit obligation does not cross a `def`.** If a body calls
something whose type carries an implicit `bar` and that body has no
implicit `bar` in scope, it is an error there, and the fix is to write
`implicit bar` among its own parameters. What the body's *caller* has
in scope does not reach inside it.

What does work — and is why the parameter is part of the type — is
passing such a function as a value and calling it elsewhere. The
resolution happens where the **call** is written:

```pyking norun
def apply_twice(f: (Int, implicit bar: (Int) -> String) -> (String, String),
                n: Int) -> (String, String):
    implicit def bar(z: Int) -> String: string(z * 2)
    f(n)

print(apply_twice(foo, 5))          # ("10", "10")
```

An implicit may be resolved to a definition that takes implicits of its
own, and those are discharged in turn, in the scope of the call. A
chain that does not stop is cut at a fixed depth and reported.

**A function carrying an implicit parameter may be passed where an
ordinary function is wanted**, and its implicit is then resolved where
it is *passed*:

```pyking
implicit my = 10

def bar(a, f):                  # `f` is an ordinary (Int) -> a here:
    f(a + 1)                    # a body cannot discover an implicit

def foo(x: Int, implicit my: Int) -> Int: x + my

print(bar(7, foo))              # 18 -- foo's `my` is the 10 above
```

Writing the implicit into `f`'s own type says the other thing: resolve
it in `bar`'s body, against whatever is in scope there.

```pyking
def bar(a, f: (Int, implicit my: Int) -> Int):
    implicit my = 7
    f(a + 1)                    # 15
```

That is the whole of what the annotation decides, and it is why an
implicit parameter is part of a function's type.

The adaptation goes both ways, so the annotated `f` above still accepts
a function that asks for nothing — `bar(2, lam x. x + 1)` works, and the
lambda simply never sees the implicit. A function that needs less
stands wherever one that needs more is wanted.

The two features meet: an implicit definition may be overloaded, and
the search considers every qualifier.

```pyking
implicit def int::leq(x: Int, y: Int) -> Bool: x <= y
implicit def float::leq(x: Float, y: Float) -> Bool: x <= y

implicit def list::leq(xs: [a], ys: [a],
                       implicit leq: (a, a) -> Bool) -> Bool:
    match (xs, ys):
        case ([x] + xrest, [y] + yrest):
            if leq(x, y):
                list::leq(xrest, yrest)
            else:
                false
        case ([], []): true
        case (_, _): false

print(leq(88, 100), leq(79.12, 18.2), leq([171, 10], [188]))
# true false false
```

### Overloading and implicits, resolved

Two more things the checker settles, and the only two where it decides
what a *name* means rather than what a type is (see "Static
overloading" and "Implicits").

**An overloaded call is resolved by its arguments.** They are checked
once, and each `q::name` definition in scope is then tried against what
they turned out to be. Exactly one fitting resolves the call; none and
several are both errors, and an argument type nothing has decided fits
every candidate, which is reported as such. The test is unification, so
choosing a candidate may be what *decides* an argument's type —
`leq([171, 10], [188])` picks `list::leq` and settles the element type
by doing so.

**An implicit parameter is resolved by name and type.** Every
`implicit` binding in scope whose base name is the parameter's is
tried, with its own implicit parameters set aside as obligations to
discharge in turn, in the scope of the call. A binding that was not
written `implicit` is never considered. Exactly one fit resolves it.

Both are questions about the program's *text*, settled once, where the
call is written. Nothing is deferred to a caller and nothing is decided
at run time: a program that compiles has one definition per call site,
chosen before anything runs.

## Modules


**One file is one module.** A file called `list.pyk` is the module
`list`, and a program is that file together with every module it
reaches. There is no declaration to write and no directory layout to
follow: the file's own name is the module's name.

### Nothing is exported by default

A name at the top of a module is the module's own until `public` is
written in front of it. `public` goes before a `def`, before a `def`'s
signature line, or before an `=` binding:

```pyking
# list.pyk

step = 1

public def next(n:Int) -> Int:
    return n + step


public def previous : (Int) -> Int
def previous(n):
    return n - step


public first: Int = 0
```

`next`, `previous` and `first` are what another module can reach.
`step` is not, even though `first` and both functions are worked out
from it: what a module exports is a name, not the things that name was
built from.

A definition says its type in one place or the other (see "Type
variables"), and `public` follows the same rule loosely: writing it on
either the signature line or the definition exports the definition, and
writing it on both is allowed and means the same thing.

Two restrictions hold:

- **A `var` cannot be public.** A module exports values and functions,
  not variables another module could write to.
- **An exported name is bound once.** A module exports one thing under
  one name, so a name marked `public` is not also bound a second time at
  the top level, and two `public`s of one name are refused.

### What a module may export

**A module says what it exports, in the file that exports it.** An
exported name carries its complete type in the source: a public `def`
annotates every parameter and its return type, or has a signature line
of its own, and a public `=` binding annotates its name:

```pyking
# Each of these says what it is.

public def next(n:Int) -> Int:
    return n + 1


public def double : (Int) -> Int
def double(n): n * 2


public size: Int = 12
```

```pyking error
public def triple(n): n * 3
```

```
'list.pyk' 1:0-1:27 Type error: 'triple' is public, and a public
  function or value needs a complete annotated type signature:
  annotate every parameter and the return type, or give it a 'def
  triple : ...' signature line.
```

A `def` that writes no annotations is worked out from a call — inference
reads a definition off its own module's use of it (see "Functions
without annotations"). That works out what this module's own program
needs, and it is not a promise to another one, so a call here does not
stand in for the annotations: what crosses the boundary is what the
source wrote down.

A `public datatype` or `public struct` says its fields' types the same
way: a field whose default is not a literal has its type written beside
it (`value: Int = start()`).

A `public class`, `public abstract class` or `public interface` exports
the class with its constructor and every member that is not `private`
(see "Classes across modules"). Its members say their types already: a
method writes every parameter's type, and a field its own.

A written type is the type it always was, so an exported function is as
general as its annotation says. `identity` here is exported as
`(a) -> a` and may be used at every type:

```pyking
public def identity : (a) -> a
def identity(x): x
```

### Importing a whole module

`import` brings a module in under a name, and its public names are
reached through that name and a dot:

```pyking norun
import list
import web

print(list.next(7))
```

Several modules may be named on one line, which means exactly what the
separate lines mean:

```pyking norun
import list, web
```

A module may be brought in under a name of the program's choosing, which
is then the only name it has here:

```pyking norun
import numerical as nm

print(nm.sum(3))
```

### Importing names

`from` takes named things out of a module and binds them in this
module's own top level, so they are written without a qualifier. Each
may be renamed:

```pyking norun
from list import next, first
from list import previous as back

print(next(first))
print(back(2))
```

The module itself is *not* in scope after a `from` line: `list.next` is
an error there unless `import list` is also written.

**There is no `import *`.** Every name a module reaches is written down,
so reading the top of a file says where each of them comes from.

### What an import may name

A `from` line may only name something the module exports. A name the
module has but did not mark `public` is refused, and so is a name it
does not have at all.

Every name an import brings in must be free: a collision with anything
the importing module binds at its top level, with a builtin, or with
another import, is refused rather than settled by one of them winning.
`as` is how a collision is resolved.

An import belongs to a module's **top level** — it says what the module
is built from, so it cannot be written inside a `def`, a loop or a
branch. Like a `def`, an import is visible throughout the module rather
than from its line down, so where it is written among the other
top-level statements does not matter.

### Submodules

A definition whose name has a dot in it is in a **submodule** of its
module: `mymod.foo` is `foo` in the submodule `mymod`, and
`mymod.another.foo` is `foo` in `another` inside `mymod`. A submodule is
nothing but those names -- there is no file or declaration for it -- so
a library groups what it offers by subject inside one file:

```pyking norun
# hello.pyk
public def mymod.foo(x: Int) -> Int: x + 1
public def mymod.another.foo(x: Int) -> Int: x + 100
public mymod.limit: Int = 10

public datatype shapes.Shape:
    Circle(r: Float)
    Square(s: Float)

def mymod.helper(x: Int) -> Int: mymod.foo(x) * 2
```

A `def`, a signature line, an `=` binding and a datatype may have a
dotted name, at a module's top level only. A dotted datatype's
constructors are in its submodule too: `shapes.Circle(1.0)`, and `case
shapes.Circle(r):`. Each name is `public` or not on its own, as any
other is.

**Inside its own file**, a name in a submodule is always written with
its whole path -- `mymod.foo(1)`, even inside `mymod.helper` -- so a name
means the same thing wherever it is read. A submodule's name is then
taken in the whole file: nothing else there, at the top level or in any
block, may be called `mymod`, so `mymod.foo` is never a field of a
value. A dotted name and the plain one with `__` in place of each dot
(`mymod.foo` and `mymod__foo`) are one name, and a module may not define
both.

**From another module** there are four ways to reach one:

```pyking norun
import hello
print(hello.mymod.foo(7))          # through the module

from hello import mymod            # the submodule, by its own name
print(mymod.foo(8))
print(mymod.another.foo(8))

import hello.mymod as m            # the same, renamed; without `as`
print(m.foo(9))                    # it is known as `mymod`

from hello.mymod import foo        # one name out of it
print(foo(10))
```

`import hello.mymod` binds `mymod`, the last part, rather than `hello`.
A name a submodule did not make public is refused from outside, however
it is reached, and so are a submodule the module does not have and a
name the submodule does not have. A name that stands for a submodule
here -- `mymod` above, or `m` -- is taken in the whole file, as one of
the file's own is.

### A public implicit arrives unqualified

A `public` name is reached through the module name (`mod.less_index`).
A name that is **both `public` and `implicit`** is different: it is also
found by an unqualified call in the file that imports the module,
automatically, so an ordering a library defines is usable without being
named.

```pyking norun
# ordering.pyk
public implicit def int::leq(x: Int, y: Int) -> Bool: x <= y
public def less_index(elem: a, lst: [a],
                      implicit leq: (a, a) -> Bool) -> Int: ...
```

```pyking norun
# main.pyk
import ordering as ord

print(ord.int::leq(7, 8))       # by its full name, which always works
print(leq(88, 100))             # found because it is public *and* implicit
print(ord.less_index(10, [7, 4, 12, 2]))
```

`less_index` is public and not implicit, so it is reached through
`ord.` like anything else — but *its* implicit parameter is resolved at
each call, against everything in scope there, including implicits this
file writes itself.

Auto-import is **not transitive**: what is in scope is what this file
imports. If `main` imports `middle` and `middle` imports `ordering`,
`ordering`'s implicits do not reach `main`. The cost is that a library
cannot re-export another's orderings; the gain is that reading a file
says where every name it uses comes from.

### No circular imports

A module is compiled, and run, after everything it imports. Two modules
that import each other — directly, or round a longer ring — have no such
order, so a cycle is a compile-time error naming the ring it found:

```
'b.pyk' 1:0-1:8 Module error: these modules import one another: a -> b
  -> a. Pyking has no circular imports: a module is compiled, and run,
  after everything it imports
```

### When a module runs

A module's top level is ordinary code, and it runs **once**, before the
top level of anything that imports it. The order is the one the imports
themselves give, and the program's own module is last:

```pyking
# base.pyk
print("base")

public def one() -> Int:
    return 1
```

```pyking norun
# middle.pyk
import base

print("middle")

public def two() -> Int:
    return base.one() + 1
```

```pyking norun
# main.pyk
import middle

print("main")
print(middle.two())
```

```
base
middle
main
2
```

`base` runs before `middle` because `middle` imports it, and both run
before `main`. Nothing else about the order is promised, and nothing
needs to be: a program's modules form an acyclic graph, and every module
sees a fully-run version of everything it imports.

### Finding a module

`import list` in `dir/main.pyk` reads `dir/list.pyk` — a module is
looked for beside the file that imports it, whatever directory the
compiler was run from. There is no search path and no way to reach
another directory.

### A module implemented elsewhere

A module can be implemented in a target language rather than in Pyking.
A file called `sys_external.pyk` is still the module `sys`, but it holds
*signatures only* — every name it exports is written down with its type
and left without a body, in either form of a signature line; the one that
names its parameters says what each is for. A name ending in `_external` therefore never
names a module of its own: `import sys_external` is refused, and the
module is imported as `sys`.

```pyking norun
public def loadfile(path: String) -> String

public def start : Int
```

Importing it is no different from importing any other module, and a call
is checked against the type written here:

```pyking norun
import sys

print(sys.loadfile("notes.txt"))
print(sys.start)
```

Two rules hold of such a file, and each is refused where it is broken:

- **Signatures and nothing else.** No bodies, no top-level bindings. The
  file says what the module offers; something else provides it.
- **No type variables, and no functions but callbacks, in a
  signature.** A parameter may be a function whose own parameters cross
  the boundary and which answers `()`: the host calls it back, for its
  effect. No other function crosses, and one implementation cannot be
  polymorphic.

A plain `sys.pyk` is unaffected: a signature there still has to describe
a `def` in the same file, exactly as before.

**A module may be written in both.** `sys.pyk` and `sys_external.pyk`
are one module `sys`, not two: the first is written in Pyking against
what the second declares, and a program that imports `sys` reaches
everything either half offers, under the one name.

```pyking norun
# clock_external.pyk -- what the host provides
public def now() -> Int

def raw() -> Int


# clock.pyk -- written against it
public def doubled() -> Int:
    return raw() * 2
```

```pyking norun
import clock

print(clock.now())
print(clock.doubled())
```

Two things follow, and both are the ordinary rules read across the two
files rather than anything new:

- **A declaration is in scope in the Pyking half**, unqualified and with
  no import — `raw()` above is written as any other name of the module
  is, because it *is* one.
- **`public` means the same on either side.** `raw` is not public, so
  `clock.raw()` from another module is refused exactly as a `def`
  written without `public` would be. A name declared in one half and
  defined in the other is refused too: a module offers one thing under
  one name.

Everything else about such a module — which file implements it for which
target, what each Pyking type becomes on the other side, and how the
interpreter reaches it — is about *compiling* rather than about the
language, and lives in [docs/modules.md](docs/modules.md).

### Modules and types

An imported name has the type the checker gave it where it was written.
Nothing is inferred a second time and nothing crosses the boundary but
the exported names and their types, so a mistake about one is reported
where it is made:

```pyking norun
from list import next

print(next("seven"))
```

```
'main.pyk' 3:11-3:18 Type error: argument 1 has type String, but Int
  was expected
```

A public function whose type was never written down has the type the
checker worked out for it, including its type variables, so a
polymorphic function stays polymorphic across the boundary.

## Builtins and I/O

> **Available:** in every module · **Compared with Python:** similar --
> `print`, `len`, `range` and the conversions are Python's; `printsl`,
> `eprint`, `eprintsl` and `debug` are new

A few operations are built into the language rather than defined in a
library: printing, `len`, `range`, the conversions, copying and `panic`. A
builtin may only be called: it is not a value that can be stored or
passed.

### Builtin functions

`print`, `printsl`, `eprint`, `eprintsl`, `debug`, `range`, `string`,
`len`, `int`, `float`, `bool`, `char`, `int_option`, `float_option`, `bool_option`,
`char_option`, `copy`, `deepcopy` and `panic` are checked at the call, each by its own rule,
because none of them is a function *value*: a builtin is a host operation (see "Names
and scoping"), it has no type that can be written down, and it may be
called and nothing else.

| call | accepts | gives |
|---|---|---|
| `print(…)` | any number of arguments, of any type | `()` |
| `printsl(…)` | any number of arguments, of any type | `()` |
| `eprint(…)` | any number of arguments, of any type | `()` |
| `eprintsl(…)` | any number of arguments, of any type | `()` |
| `debug(…)` | any number of arguments, of any type | `()` |
| `string(x)` | one `Int`, `Float`, `String`, `Char`, `Bool`, list or tuple | `String` |
| `len(x)` | one list, array, DynArray, view, Map, MutMap or `String` (counted in characters) | `Int` |
| `panic(m)` | one `String`: stops the program with it as a runtime error | any type, since it never answers |
| `copy(x)` | one value of any type known at the call | a shallow copy, of the same type (see "Copying") |
| `deepcopy(x)` | one value of any type known at the call, holding no pointer | a deep copy, of the same type (see "Copying") |
| `range(n)` | one to three `Int`s | `[Int]` |
| `int(x)`, `int(x, default)` | one `Int`, `Float`, `String`, `Char` or `Bool`, and an optional `Int` | `Int` |
| `float(x)`, `float(x, default)` | one `Int`, `Float`, `String`, `Char` or `Bool`, and an optional `Float` | `Float` |
| `bool(x)`, `bool(x, default)` | one `Int`, `Float`, `String`, `Char` or `Bool`, and an optional `Bool` | `Bool` |
| `char(x)`, `char(x, default)` | one `Int`, `String` or `Char`, and an optional `Char` | `Char` |
| `int_option(x)`, `float_option(x)`, `bool_option(x)` | one `Int`, `Float`, `String`, `Char` or `Bool` | `Option(Int)`, `Option(Float)`, `Option(Bool)` |
| `char_option(x)` | one `Int`, `String` or `Char` | `Option(Char)` |

```pyking
count = len("hello")          # Int
label = "n = " + string(count)   # String
numbers = range(4)            # [Int]
ratio = float(count) / 2.0    # Float

print(label, numbers, count, ratio)  # anything, any number of them
```

### Conversions

`string`, `int`, `float`, `bool` and `char` are how a
value of one type becomes another — Pyking converts nothing on its own.
`string` writes a value exactly as `print` would. The other four answer
every argument they accept, and where there is no right answer they
answer a **default**: 0 for `int`, NaN for `float`, false for `bool`,
`'\0'` for `char`. A Char converts to and from its code point: `int(c)`,
`float(c)`, `char(n)`; `bool(c)` is false for `'\0'` only, and
`char(s)` is a String's first character.

- `int` truncates a Float toward zero, takes true to 1 and false to 0,
  and reads a String written as an optional `+` or `-` and decimal digits,
  with nothing around them — not a space, not a point, not `0x`. An
  answer outside the signed 32-bit range, and a Float with no Int to
  truncate to (a NaN, an infinity), is 0.
- `float` widens an Int, takes true to 1.0 and false to 0.0, and reads a
  String written the way a Float literal is — digits, an optional
  fraction, an optional exponent, and an optional sign — or as `inf`,
  `-inf` or `nan`, which is how `print` writes those. So
  `float(string(x))` is `x`.
- `bool` is true for `true`, the String `"true"`, the Int 1 and the Float
  1.0, and false for anything else — `"True"` and 2 included.

Each accepts its own type too, and answers it unchanged.

```pyking
print(int("42"), int("4 2"), int(-2.9), int(true))   # 42 0 -2 1
print(float("1e3"), float("one"), float(false))       # 1000.0 nan 0.0
print(bool("true"), bool("yes"), bool(1), bool(2.0))  # true false true false
print(string(1.5) + "!", string([1, 2]))             # 1.5! [1, 2]
```

**A second argument is the default to answer instead**, where the
conversion has no right answer: `int("x", -1)` is -1, `float("x", 0.0)`
is 0.0, `char(-1, '?')` is `'?'`. It is of the type the conversion
answers, and is worked out only where it is used. A real 0, NaN, false
or `'\0'` is still the answer -- `int("0", -1)` is 0 -- so a program can
tell `int("0")` from `int("zero")`. With a default, `bool` answers it for
a String other than `"true"` and `"false"`, an Int other than 1 and 0,
and a Float other than 1.0 and 0.0, rather than false.

```pyking
print(int("42", -1), int("zero", -1), int("0", -1))    # 42 -1 0
print(float("2.5", 0.0), float("x", 0.0))              # 2.5 0.0
print(bool("yes", true), char(-1, '?'))                # true ?
```

**`int_option`, `float_option`, `bool_option` and `char_option` answer an Option
instead**: `Some` of what the conversion answers, or `None` where it has
none -- the same cases the default stands for, so `int_option("0")` is
`Some(0)` and `int_option("zero")` is `None`. They take no default; that is
the plain conversion's second argument. They are what `?` and `??` are
written after (see "Error handling"), and a module using one has
lib/option's `Option`, as a module using `Some` does.

```pyking
print(int_option("42"), int_option("zero"), int_option(2.9))    # Some(42) None Some(2)
print(float_option("nan"), bool_option("yes"), char_option(65)) # Some(nan) None Some('A')
print(int_option("7") ?? 0)                               # 7
```

A program's own definition named `int_option` or one of the others means
itself, as a program's own `same` does: they are younger than the
programs that may use the names.

Using one as a value rather than calling it is an error — `shout = print`
is refused — which is also what the C and Java backends do with `print`.

### Printing

`print` writes its arguments, separated by spaces, as one line of
standard output. Three more builtins take and format their arguments
exactly as `print` does, and differ in where they write and whether they
end the line: an `e` in front writes to **standard error**, and `sl` at
the end writes on the **same line**, with no newline after.

| | ends the line | same line |
|---|---|---|
| standard output | `print` | `printsl` |
| standard error | `eprint` | `eprintsl` |

```pyking
printsl("loading")
printsl("...")
print(" done")              # loading... done
eprint("warning:", 3)       # warning: 3, on standard error
```

In a browser, standard error is the console's error stream, and a
`printsl` or `eprintsl` line is shown once it is complete. `eprint` and
`eprintsl` are the program's own output to standard error, and stay in
a program built in release mode; `debug`, below, does not.

### `debug`

`debug` is `print`'s twin for diagnostic output — Pyking extension. It
takes and formats its arguments exactly as `print` does, and writes the
line where diagnostics go rather than to the program's output, so
tracing a program never changes what it prints. A program built in
**release mode** has every call to `debug` removed, arguments and all,
and `print` kept:

```pyking
def square(x: Int) -> Int:
    debug("square of", x)       # a diagnostic line, gone in release mode
    return x * x

print(square(7))                # 49, in both modes
```

A call removed in release mode is worth the unit it always was, so a
program means the same thing in both modes except for its diagnostics —
and for anything an argument to `debug` would have done, which does not
happen at all. That difference is also the reason `debug` exists beside
`print`: writing a diagnostic is not something a program is *observed*
to do, so `debug` will be allowed in a pure function, where `print` will
not.

A program may define a `debug` of its own, like any other name; a call to
it is an ordinary call, and release mode leaves it alone.

### Input and output

`print` and `printsl` write to standard output, and `eprint`,
`eprintsl` and `debug` to standard error. Everything else a program
reads or writes goes through the standard library: `io` reads standard
input and writes without a newline, `sys`
gives the program's arguments, its environment, the system it runs on
and the directory it works in, and ends it with an exit code, and `fs`
reads and writes files -- whole, or a line at a time -- lists, makes,
copies, moves and removes files and directories, and takes paths apart
with its submodule `fs.path`.

```stdin
3
4
```

```pyking
import io

a = int(io.read_line())
b = int(io.read_line())
io.write_line("sum: " + string(a + b))
```

Each library's functions are listed on its page under Libraries, and
the page "Working with files", under Documentation, shows `sys` and
`fs` at work a task at a time.

## Warnings


A program that checks may still say something its writer did not mean.
The compiler reports what it can see of that as **warnings**: each is
printed before the program runs, and the program then runs as usual.
Today they are about names bound and never used.

```pyking
x = 5
if true:
    x = 10

def helper(n: Int) -> Int:
    return n + 1

print("done")
```

```
'prog.pyk' 1:0-1:1 Warning: Unused binding 'x', bound on line 1: it is
  never used in its scope. [-Wunused-binding]
'prog.pyk' 3:4-3:5 Warning: Unused binding 'x', bound on line 3: it is
  never used in its scope. Did you try to update x as a variable? Name
  x is bound on line 1, but is not defined as a mutable variable. The
  declaration on line 3 is shadowing x, and then never used in the
  scope. [-Wshadowed-update]
'prog.pyk' 5:4-5:10 Warning: Function 'helper' is defined but never
  used. [-Wunused-function]
done
```

The second is the one worth knowing about. `x = 10` inside the `if` is
a *new* binding of `x` for that block -- `=` never updates (see
"Immutable bindings") -- so the `x` outside is still 5 after it. Where
such a binding shadows a name from an enclosing block and is then never
used, an update is almost certainly what was meant, and the warning
asks whether it was. An update is written with a `var` and `:=` (see
"Mutable variables").

### What is reported

Each warning has a name, which is what its flag is called:

| warning | on by default | reports |
|---|---|---|
| `unused-binding` | yes | a name bound with `=`, or by a `let`, that nothing in its scope uses |
| `unused-function` | yes | a function defined with `def` that is never called or passed on |
| `unused-var` | yes | a `var` that is never read -- writing to it with `:=` does not count |
| `shadowed-update` | yes | an unused `=` binding in a block that shadows a name bound outside it, as above |
| `unused-pattern-var` | no | a name a `case` pattern binds that its arm never uses |
| `unused-parameter` | no | a parameter of a `def` or a lambda that its body never uses |
| `unused-loop-var` | no | a `for` variable, a loop's accumulator, or a name a comprehension binds, that is never used |
| `shared-fill` | yes | `array(n, v)` where `v` is itself an array, so every element is one and the same array (see "Arrays"); not for a size of 0 or 1 |

A function is used when something that runs calls it, or passes it on
as a value. A function that only calls itself is reported, and so is a
group of functions that only call one another; one called only by an
unused function is not reported as well, since the unused function is
the one to look at. A call that overloading or an implicit argument
resolves uses the definition it reaches, though its name is not
written there (see "Static overloading" and "Implicits"). A `var` read
anywhere is used, in the value of its own update too
(`count := count + 1`).

**A name starting with `_` is never reported**, which is how to say
that a name is meant to go unused: `_, second = pair`,
`for _ in range(3)`, `def handler(_event: String)`. Neither is a
module's `public` name, which another module uses, nor anything in a
module of a library.

### Flags

Which warnings are reported, and which are errors, is said with the
flags GCC uses, applied in the order they are written, so a later one
wins:

| flag | what it does |
|---|---|
| `-W<name>` | turns one warning on: `-Wunused-parameter` |
| `-Wno-<name>` | turns one off: `-Wno-unused-function` |
| `-Wall` | turns every warning on |
| `-w` | turns every warning off |
| `-Werror` | makes every warning that is on an error |
| `-Werror=<name>` | makes one an error, and turns it on |
| `-Wno-error` / `-Wno-error=<name>` | makes every warning, or one, a warning again |

```
pyk -Wall prog.pyk
pyk compile -Werror -Wno-error=unused-binding prog.pyk
```

**An error stops the program.** Every warning is still printed, those
that are errors as `Error:` with the flag that made them so, and then
nothing runs and nothing is written:

```
'prog.pyk' 5:4-5:10 Error: Function 'helper' is defined but never
  used. [-Werror=unused-function]
```

The flags are taken by `pyk <file>`, `pyk compile`, `pyk repl`, `pyk
lsp`, `pyk dap` and `pyk notebook`, and `pyk --help` lists every
warning. At the REPL an entry's own top-level names are never reported,
since a later entry may use them. An editor shows warnings under the
names they are about, set with its `warnings` setting (see "Editors"
on the website), and the playground has a Warnings tab in its settings
that says each flag and what it means.

## Grammar

This page is Pyking's syntax and nothing else: what may be written, and
how it is read. What each construct means is in the Language reference.

### Lexical structure

A source file is UTF-8 text. The lexer reads it into tokens and turns
its indentation into block structure.

- **Identifiers** start with a letter or `_` and go on with letters,
  digits and `_`. A name a program binds starts with a lowercase letter
  or `_`; a name starting with an uppercase letter is a type or a
  constructor.
- **Keywords**, which may not be used as names: `and`, `as`, `break`,
  `case`, `continue`, `datatype`, `def`, `else`, `false`, `for`, `from`,
  `if`, `implicit`, `import`, `in`, `lam`, `let`, `loop`, `match`,
  `mutable`, `not`, `or`, `public`, `return`, `struct`, `then`, `true`,
  `use`, `var`, `while`, `xor`, and the type names `Bool`, `Char`,
  `Float`, `Int` and `String`.
- **Reserved words** of objects, also never names: `abstract`, `class`,
  `extends`, `implements`, `interface`, `override`, `private`, `self`
  and `super`.
- **Literals**: integers (decimal, `0x` hexadecimal, `0b` binary),
  floats, `'c'` Chars, `"…"` Strings and `r"…"` raw Strings, written as
  "Values and basic types" in the Language reference says. An
  interpolation in a String -- `${…}` or `$name` -- is lexed as the
  tokens of its expression, and the parser rewrites it into `+` and
  `string(…)` before anything is checked.
- **Comments** start with `#`; see below.

### Comments

A `#` starts a line comment that runs to the end of the line. It may appear
on its own line or trail after other tokens.

```python
# This is a line comment.
x = 1  # comments may also trail after other tokens
print(x)
```

### Layout

Blocks are written by indentation, four spaces a level, as in Python. A
line goes on while a bracket is open, and a block may be written on its
header's own line.

#### Indentation-based blocks

Blocks are delimited purely by indentation, in 4-space increments — there
are no `{ }` or `begin`/`end` keywords. Increasing the indentation opens a
nested block (after a line ending in `:`); returning to a shallower
indentation closes it, and a single line may close several nested blocks
at once.

```python
def bucket(x):
    for limit in range(3):
        if x < limit:
            return limit
    return 3


print(bucket(0), bucket(5))
```

A non-breaking space (U+00A0) is a space wherever a space may stand:
in indentation, where it counts as one space, and between the words
of a line. Code copied out of a PDF, a slide or a web page often has
them in place of ordinary spaces, and it runs as it looks. Inside a
string or a comment one is kept as written. A tab is not a space. `pyk highlight`, and the
playground's Copy for slides, write indentation with them for this
reason (see the documentation's "Code on slides" page,
`sitesrc/documentation/slides.md`).

#### Lines and continuation

A statement ends where the tokens stop being able to continue it, and
each line's leading whitespace is what opens and closes blocks — but
**not while a bracket is open**. Inside an unclosed `(` or `[` the
indentation rules are suspended entirely, so a parameter list, a call's
arguments, a list literal, a comprehension and a tuple may each span
several lines:

```pyking
def window(
        start: Int,
        size: Int,
        step: Int) -> Int:
    return start + (size * step)


numbers = [
    1,
    2,
    3,
    4]

print(window(
    1,
    2,
    3))
```

The continuation lines are part of the same statement, and their own
indentation means nothing at all — it is there for the reader. Nesting
one bracket inside another keeps the line open until the outermost one
closes. Outside brackets, indentation means exactly what it did.

There is no backslash continuation: a line is continued by an open
bracket or not at all.

#### A block on its header's own line

Any header ending in `:` may carry its block on that same line instead
of indenting it, provided what it carries is **one line's worth**: an
expression, a `return`, `break` or `continue`, or an update with `:=`.
Python allows something similar but wider — any *simple* statement, and
`;` to write several.

```pyking
def square(x): x * x
def twice(x): x + x

if square(3) > 5: print("big")
else: print("small")

for i in range(3): print(i)
```

**It is the same program either way.** `def square(x): x * x` parses to
exactly what

```pyking
def square(x):
    x * x
```

parses to — one block, one statement — so nothing after the parser can
tell which was written, and the pretty-printer prints both indented. The
form is a layout, not a second kind of definition: what the body means,
where its names come from, whether its last expression is in tail
position (it is) are all unchanged.

It works for every header, because the rule belongs to the *block*:
`def`, `if` and its `else`, `for`, `while`, `loop`, and a `case` clause.

```pyking
def name_of(n):
    match n:
        case 0: "zero"
        case 1: "one"
        case _: "many"


print(name_of(0), name_of(7))
```

A `match`'s clause list is the one thing that looks like a block and is
not one: `match e:` opens a list of `case` clauses rather than a list of
statements, and a clause is not an expression, so there is nothing its
line could carry. The clauses are always indented under it.

###### What may be written there

One statement that fits on the line:

- an **expression** — the block's value, as it would be indented;
- a **`return`**, with a value or bare (see "`return` statements");
- a **`break`** or **`continue`**, with the accumulator it carries or
  without (see "`loop` loops");
- an **update**: `x := e`, `(a, b) := (b, a)`, `xs[i] := e`,
  `p.x := e`, `*p := e`, and the compound forms `x += e` and the rest.

```pyking
use mutation

datatype Tree: Leaf, Node(left: Tree, value: Int, right: Tree)


def total(t: Tree) -> Int:
    match t:
        case Leaf: return 0
        case Node(l, v, r): total(l) + v + total(r)


var odd = 0
for i in range(10):
    if i == 7: break
    if i % 2 == 0: continue
    odd += i
print(total(Node(Leaf, 3, Node(Leaf, 4, Leaf))), odd)
```

Each leaves the block or changes something that outlives it, so what
it does is seen at once. Two kinds of statement are refused where they
stand, with the reason:

- **A binding**, `=` or `var`. The block ends with the line, and the
  name with it, so it could never be used:

  ```
  'prog.pyk' 2:14-2:22 Parsing error: a binding written on its
    header's own line names something that is gone again where the line
    ends, so 'best = a' cannot be written there; write it in an
    indented block instead
  ```

- **Anything that opens a block of its own**: a nested `if` or `match`
  statement, a loop, a `def`, and `return` followed by a `match` or an
  `if` statement, which goes on over the lines below it:

  ```
  'prog.pyk' 2:11-2:32 Parsing error: a block written on its header's
    own line must be one expression, a 'return', 'break' or 'continue',
    or an update with ':=', and 'for x in xs:' is not; write it in an
    indented block instead
  ```

Note that a function ending in a value needs no `return` at all (see
"Tail position"), so a one-line `return` is mostly for leaving early —
a `case` that is done, a guard at the top of a body. And `if` written
inline is the `if`/`then`/`else` *expression*, which is an expression
like any other:

```pyking
def describe(n): if n < 0 then "negative" else "positive"
```

###### The line ends there

An inline block is the end of its line, and two rules follow. Each is
reported where it is written:

- **Nothing may be indented under it.** The header's line already held
  the block, so an indented line after it belongs to nothing — `if c:
  print(1)` with a second `print` indented below is refused rather than
  read as a two-statement body.
- **Nothing may continue the construct on that line.** An `else`
  belonging to the `if` starts the *next* line (see below).

So an `if` and its `else` each carry their own line:

```pyking
x = 2

if x > 1: print(7)
else: print(8)
```

Written `if x > 1: print(7) else: print(8)`, one line would hold an
`if`, its whole then-block, and the start of another block; that is the
run-on the one-statement-per-line rule exists to prevent, and it is
refused (`'else' must start on a new line: the block written on the
header's own line ends that line`). The same holds for an `else if`
rung.

A second *statement* sharing the line is caught by that
one-statement-per-line rule itself (see "Indentation-based blocks"
above): `if c: print(1) print(2)` puts the second `print` beside the
`if`, not inside it.

A block that begins on the *next* line without being indented is neither
form, and is the error it always was — `expected an indented block`.

### The grammar


EBNF for the subset currently accepted by `parse()` in `src/parser.ml`.
`INDENT`/`DEDENT` are not literal characters — they are synthesized by the
lexer from 4-space indentation changes (see "Indentation-based blocks"
below). Comments are stripped by the lexer and don't appear here.

```ebnf
(* An import and a `public` belong to a module's top level, so they are
   here rather than in `statement`, which is what a block holds. The
   `use` lines come before everything else. *)
program     = { use_stmt } , { top_statement } ;
use_stmt    = "use" , feature , { "," , feature } ;
feature     = "mutation" | "pointers" | "objects" ;
top_statement = import_stmt
            | from_stmt
            | public_stmt
            | datatype_stmt
            | struct_stmt
            | class_stmt
            | statement ;

import_stmt = "import" , module_item , { "," , module_item } ;
module_item = module_path , [ "as" , ident ] ;
from_stmt   = "from" , module_path , "import" , field_item , { "," , field_item } ;
(* A module, or a submodule of one: `hello`, `hello.mymod`. *)
module_path = ident , { "." , ident } ;
field_item  = ident , [ "as" , ident ] ;
public_stmt = "public" , ( function_def | function_sig | datatype_stmt
                          | struct_stmt | class_stmt | assignment ) ;

(* A datatype belongs to a module's top level. Its name and every
   constructor's start with an uppercase letter; its parameters are type
   variables. Its constructors follow the ':' on its own line, or on
   indented lines under it, or both; a line holds one or more,
   separated by commas. *)
datatype_stmt = "datatype" , [ sub_path , "." ] , upper_ident , [ "(" , type_var , { "," , type_var } , ")" ] ,
                ":" , ( constructor_line , [ INDENT , { constructor_line } , DEDENT ]
                      | INDENT , constructor_line , { constructor_line } , DEDENT ) ;
constructor_line = constructor , { "," , constructor } ;
constructor = upper_ident , [ "(" , [ field , { "," , field } ] , ")" ] ;
(* A field is a type alone (positional only), or named; a named field's
   type may be left to its default. Unnamed fields come first, and every
   field after one with a default has one too. *)
field       = type
            | ident , ":" , type , [ "=" , expr ]
            | ident , "=" , expr ;
upper_ident = ? an ident beginning with an uppercase letter ? ;

(* A struct is a datatype of one constructor, named as the type is. Its
   fields are in parentheses on its own line -- every type variable they
   name is then a parameter -- or on indented lines under its ':', a
   line holding one or more separated by commas, after the parameters
   written in parentheses. With neither it has no fields. "mutable"
   makes it a mutable struct, whose fields are written in place: it has
   at least one field, and needs `use mutation`. *)
struct_stmt = [ "mutable" ] , "struct" , [ sub_path , "." ] , upper_ident ,
              [ "(" , [ field , { "," , field } ] , ")"
              | [ "(" , type_var , { "," , type_var } , ")" ] , ":" ,
                INDENT , field_line , { field_line } , DEDENT ] ;
field_line  = field , { "," , field } ;

(* A class, an abstract class or an interface belongs to a module's top
   level and needs `use objects` (see "Classes and interfaces"). A
   class's header holds its type parameters (bare lowercase names) and
   its fields, which are its constructor's parameters; a parent class is
   written with its constructor's arguments, an interface with its type
   arguments. Its members are on indented lines under its ':'. *)
class_stmt  = ( [ "abstract" ] , "class" , upper_ident ,
                "(" , [ header_item , { "," , header_item } ] , ")" ,
                [ "extends" , class_name , "(" , [ args ] , ")" ] ,
                [ "implements" , iface , { "," , iface } ]
              | "interface" , upper_ident , [ "(" , type_var , { "," , type_var } , ")" ] ,
                [ "extends" , iface , { "," , iface } ] ) ,
              [ ":" , INDENT , member , { member } , DEDENT ] ;
header_item = type_var | member_field ;
class_name  = [ sub_path , "." ] , upper_ident ;
iface       = class_name , [ "(" , type , { "," , type } , ")" ] ;
member      = member_field | method ;
(* A header field has a default only where every one after it has; a
   body field always has its first value. *)
member_field = [ "private" ] , [ "var" ] , ident , ( ":" , type , [ "=" , expr ] | "=" , literal ) ;
(* A method's parameters after `self` all say their types; one with no
   body is abstract (in an abstract class) or an interface's. *)
method      = [ "private" ] , [ "override" ] , [ "abstract" ] ,
              "def" , ident , "(" , "self" , { "," , param } , ")" , [ "->" , type ] ,
              [ ":" , block ] ;

(* A block is indented under its header, or is the single statement
   written on the header's own line -- which the EBNF cannot say, since
   it cannot see where a line ends; see the notes below. *)
block       = INDENT , { statement } , DEDENT
            | inline_stmt ;
inline_stmt = expr_stmt | return_stmt | break_stmt | continue_stmt
            | mutation ;

statement   = function_def
            | function_sig
            | return_stmt
            | loop_stmt
            | break_stmt
            | continue_stmt
            | if_stmt
            | match_stmt
            | var_decl
            | assignment
            | mutation
            | expr_stmt ;

(* `implicit` marks a definition an implicit argument may be resolved
   to; a definition's own name may carry a `::` qualifier, which is what
   makes two definitions of one base name distinct. *)
function_def = [ "implicit" ] , "def" , def_name ,
               "(" , [ params ] , ")" , [ "->" , type ] , ":" , block ;
(* The second form names its parameters; it ends its line, every
   parameter has a type and none a default, and it means the first form
   with the parameter types in order. *)
function_sig = "def" , def_name , ":" , type
             | "def" , def_name , "(" , [ named_type , { "," , named_type } ] ,
               ")" , "->" , type ;
named_type   = ident , ":" , type ;
(* A dotted name defines in a submodule: `mymod.foo`, `mymod.deep.foo`. *)
def_name     = [ sub_path , "." ] , ( ident | qualified_name ) ;
sub_path     = ident , { "." , ident } ;
(* No whitespace is permitted on either side of the "::", and neither
   half may be a keyword. *)
qualified_name = ident , "::" , ident ;
(* Every parameter after the first one with a default has one too, and
   every implicit parameter comes after every ordinary one. *)
params       = param , { "," , param } , { "," , implicit_param }
             | implicit_param , { "," , implicit_param } ;
param        = ident , [ ":" , type ] , [ "=" , expr ] ;
implicit_param = "implicit" , ident , ":" , type ;

type         = type_atom , [ "->" , type ] ;
type_atom    = "Int" | "Float" | "String" | "Char" | "Bool"
             | type_var
             | [ sub_path , "." ] , upper_ident , [ "(" , type , { "," , type } , ")" ]
             | "all" , type_var , { type_var } , "." , type
             | "[" , type , "]"
             | type_paren ;
(* One parenthesized list, three readings, decided by the token after
   ")" and by whether a comma is written -- exactly as `tuple_lit` and a
   parenthesized expression are told apart among values. *)
type_paren   = "(" , [ type , { "," , type } ,
                       { "," , implicit_param } , [ "," ] ] , ")" ,
               "->" , type
             | "(" , implicit_param , { "," , implicit_param } , ")" ,
               "->" , type
             | "(" , type , ")"
             | "(" , ")"
             | "(" , type , "," , ")"
             | "(" , type , ( "," , type )+ , [ "," ] , ")" ;
type_var     = ? an ident beginning with a lowercase letter ? ;

(* With nothing after it on its line, and nothing indented under it,
   a `return` gives `()`. *)
return_stmt = "return" , [ bound_value ] ;

(* `for`, `while` and the accumulator loop are one construct with
   different halves written; every combination of them is a loop_stmt. *)
loop_stmt   = ( "loop" , accumulator , [ iteration ]
              | iteration ) , ":" , block ;
accumulator = target , [ ":" , type ] , "=" , tuple_or_expr ;
(* A name, `_`, or a tuple of them taken apart: what an `=` binding's
   target may be, never a pattern that may fail to match. *)
iteration   = "for" , target , "in" , expr | "while" , expr ;

(* The value, written on the `break`/`continue` line itself, is the
   accumulator the jump leaves with. *)
break_stmt    = "break" , [ tuple_or_expr ] ;
continue_stmt = "continue" , [ tuple_or_expr ] ;

if_stmt     = "if" , expr , ":" , block ,
              { "else" , "if" , expr , ":" , block } ,
              [ "else" , ":" , block ] ;

(* Always indented: a `match` opens a list of clauses rather than a
   block of statements, and a `case` clause is not an expression, so
   there is nothing its header's line could carry. *)
match_stmt  = "match" , expr , ":" , INDENT , case_clause , { case_clause } , DEDENT ;
case_clause = "case" , pattern , [ "if" , expr ] , ":" , block ;
pattern     = pattern_as , { "," , pattern_as } ;
pattern_as  = pattern_or , [ "as" , ident ] ;
pattern_or  = pattern_join , { "|" , pattern_join } ;
pattern_join = pattern_atom , { "+" , pattern_atom } ;
pattern_atom = int | "-" , int | string | char | bool | "_" | ident
             | constructor_pattern
             | "(" , ")"
             | "(" , pattern_as , ")"
             | "(" , pattern_as , "," , ")"
             | "(" , pattern_as , ( "," , pattern_as )+ , [ "," ] , ")"
             | list_pattern ;
(* Positional sub-patterns first, then named ones in any order; a field
   not mentioned matches anything. *)
constructor_pattern = [ sub_path , "." ] , upper_ident ,
                      [ "(" , [ field_pattern , { "," , field_pattern } ] , ")" ] ;
field_pattern = pattern_as | ident , "=" , pattern_as ;

list_pattern = "[" , [ list_pattern_items ] , "]" ;
list_pattern_items = list_pattern_item , { "," , list_pattern_item } ;
list_pattern_item  = pattern_as | rest_marker ;
rest_marker        = ".." , [ ident ] ;

var_decl    = "var" , ident , [ ":" , type ] , ( "=" | ":=" ) , bound_expr ;   (* ":=" is accepted as "=" *)
assignment  = [ "implicit" ] , target , [ ":" , type ] , "=" , bound_value ;
mutation    = ident , ":=" , bound_expr
            | target , ":=" , bound_expr            (* a tuple of names *)
            | ident , compound_op , bound_expr
            | atom , ( ":=" | compound_op ) , bound_expr
                       (* an array's element, an atom ending in an
                          index_tail, or a mutable struct's field, an atom
                          ending in "." ident *)
            | "*" , unary , ( ":=" | compound_op ) , bound_expr ;
                       (* what a pointer points at *)
compound_op = "+=" | "-=" | "*=" | "/=" | "%=" | "^="
            | "&=" | "|=" | "<<=" | ">>=" | "xor" "=" ;   (* no space in "xor=" *)

(* A bound value may start on the line after its "=", indented -- the
   lexer wraps it in the same INDENT/DEDENT any other block gets. *)
bound_value = tuple_or_expr | value_stmt | INDENT , bound_value , DEDENT ;
bound_expr  = tuple_or_expr | INDENT , bound_expr , DEDENT ;

value_stmt  = value_if | match_stmt | loop_stmt ;
value_if    = "if" , expr , ":" , block ,
              { "else" , "if" , expr , ":" , block } ,
              "else" , ":" , block ;

target      = target_atom , { "," , target_atom } ;
target_atom = ident
            | sub_path , "." , ident
            | "(" , ")"
            | "(" , target_atom , "," , ")"
            | "(" , target_atom , ( "," , target_atom )+ , [ "," ] , ")" ;

expr_stmt   = tuple_or_expr ;

tuple_or_expr = expr , { "," , expr } ;

expr        = lambda | if_expr | let_expr | disjunction ;

(* A lambda takes everything to its right that one expression can hold,
   so it associates to the right and binds looser than every operator;
   a comma ends it, since `lam x. a, b` is a pair. A parameter with a
   type, and more than one, are written in parentheses. *)
lambda      = "lam" , lambda_params , "." , expr ;
lambda_params = ident
            | "(" , [ param , { "," , param } ] , ")" ;

if_expr     = "if" , expr , "then" , expr , "else" , expr ;

(* Like a lambda, the body takes everything to its right that one
   expression can hold. *)
let_expr    = "let" , target , [ ":" , type ] , "=" , expr , "in" , expr ;

(* `and`/`or`/`not` and their symbol spellings bind looser than a
   comparison; the bitwise operators bind tighter, as Python's do. *)
disjunction = conjunction , { ( "or" | "||" ) , conjunction } ;
conjunction = negation , { ( "and" | "&&" ) , negation } ;
negation    = "not" , negation | comparison ;

comparison  = coalesce , [ comp_op , coalesce ] ;
comp_op     = "<" | "<=" | ">" | ">=" | "==" | "!=" ;

(* `??`, right-associative: an Option's or a Result's value, or what
   follows. Tighter than a comparison, looser than arithmetic. *)
coalesce    = bit_or , [ "??" , coalesce ] ;

bit_or      = bit_xor , { "|" , bit_xor } ;
bit_xor     = bit_and , { "xor" , bit_and } ;
bit_and     = shift , { "&" , shift } ;
shift       = additive , { ( "<<" | ">>" ) , additive } ;
additive    = multiplicative , { ( "+" | "-" ) , multiplicative } ;
multiplicative = unary , { ( "*" | "/" | "%" ) , unary } ;
unary       = ( "-" | "!" | "~" | "&" | "*" ) , unary | power ;
                       (* "&" and "*" are a pointer's, under
                          `use pointers`: an address and what a pointer
                          points at *)
(* `^` associates to the right, and its right operand may be negated:
   `2 ^ -1`. It binds tighter than unary minus: `-2 ^ 2` is `-(2 ^ 2)`. *)
power       = atom , [ "^" , unary ] ;

atom        = ( float | int | string | char | bool | ident | list_lit | list_comp
              | tuple_lit | construct
              | "(" , expr , ")" ) ,
              { call_tail | field_tail | index_tail | try_tail } ;
(* `e?`, on the row `e` ends on: an Option's or a Result's value, or the
   function returns its `None` or `Error`. *)
try_tail    = "?" ;
(* `xs[i]`: the `[` on the row the indexed expression ends on. Of a
   tuple, the index is an `int`, or `-` and an `int`: which part is
   taken is decided when the program is checked. *)
index_tail  = "[" , expr , "]"
            | "[" , [ expr ] , ":" , [ expr ] , "]" ;   (* a slice: a copy *)
(* A constructor applied to its fields, with a call's arguments; one with
   no fields is written bare. *)
construct   = [ sub_path , "." ] , upper_ident , [ call_tail ] ;
field_tail  = "." , ident ;
(* Every named argument comes after every positional one; the named
   ones may be written in any order. A constructor's arguments may end
   in `..expr`, which gives every field not written before it. *)
call_tail   = "(" , [ call_args ] , ")" ;
call_args   = expr , { "," , expr } , { "," , named_arg } , [ "," , update ]
            | named_arg , { "," , named_arg } , [ "," , update ]
            | update ;
named_arg   = ident , "=" , expr ;
update      = ".." , expr ;
args        = expr , { "," , expr } ;

list_lit    = "[" , [ args ] , "]" ;

list_comp   = "[" , expr , comp_for , { comp_for | comp_if } , "]" ;
comp_for    = "for" , pattern , "in" , expr ;
comp_if     = "if" , expr ;

tuple_lit   = "(" , ")"
            | "(" , expr , "," , ")"
            | "(" , expr , ( "," , expr )+ , [ "," ] , ")" ;

ident       = letter , { letter | digit } ;
int         = digit , { digit }
            | "0" , ( "x" | "X" ) , hex_digit , { [ "_" ] , hex_digit }
            | "0" , ( "b" | "B" ) , bin_digit , { [ "_" ] , bin_digit } ;
hex_digit   = digit | "a" | "b" | "c" | "d" | "e" | "f"
            | "A" | "B" | "C" | "D" | "E" | "F" ;
bin_digit   = "0" | "1" ;
(* A point needs a digit on each side, so `1.` and `.5` are not floats.
   An exponent alone makes one: `1e9` is a Float. *)
float       = digits , "." , digits , [ exponent ]
            | digits , exponent ;
digits      = digit , { digit } ;
exponent    = ( "e" | "E" ) , [ "+" | "-" ] , digits ;
bool        = "true" | "false" ;
(* A String is in double quotes; a Char is exactly one character -- one
   Unicode code point, or one escape -- in single quotes. A String may
   interpolate: `${` an expression `}`, or `$` and a name. A `$` before
   anything else is a dollar sign. A raw String, `r"..."`, is its
   characters as written, with no escapes and no interpolation. *)
string      = '"' , { string_char | interpolation } , '"'
            | 'r"' , { any_char_except_double_quote } , '"' ;
interpolation = "${" , expr , { "," , expr } , "}"
            | "$" , ident ;
char        = "'" , char_char , "'" ;
string_char = any_char_except_double_quote_or_backslash
            | "\" , escape ;
char_char   = any_char_except_single_quote_or_backslash
            | "\" , escape ;
escape      = "n" | "t" | "r" | "0" | "\" | "'" | '"' | "$" ;
```

### Notes on the grammar

Notes that don't fall out of the grammar alone:

- **A statement starts a line of its own**, and so does a `case` clause.
  There is no statement separator in Pyking: a statement ends where the
  tokens stop being able to continue it, which by itself would make

  ```
  print h
  ```

  *two* statements — a bare `print`, then a bare `h` — and so a program
  that reads as though it prints and does not. The rule cannot be stated
  in the EBNF, because the grammar cannot see line boundaries: the lexer
  turns indentation into block structure and emits nothing at all for the
  end of a line. It is checked against the source positions the tokens
  carry, and reported as an ordinary `Parsing error`:

  ```
  'prog.pyk' 2:6-2:7 Parsing error: each statement must start on a new
    line. In this case, 'print' and 'h' are seen as two different
    statements
  ```

  Both are quoted back, because the mistake is not that something is in
  the wrong place but that *two* things were read where one was meant.

  One line may still hold a whole statement whose header opens a block
  (`x = if c:`), and a statement may still span as many lines as its
  blocks need. What one line may not hold is *two* statements.
- Two rules about `break`/`continue` cannot be stated in the grammar and
  are checked in `src/parser.ml` beside the others, so they hold in
  every mode and are reported as a `Parsing error`. First, each may only
  appear in the body of a `loop`, and may not reach out of a `for`, a
  `while` or a `def` to find one:

  ```
  'prog.pyk' 3:8-3:13 Parsing error: 'break' may only appear in the
    body of a 'loop', and this one is inside a 'for', which it may not
    reach out of
  ```

  Second, nothing may be written after one in the same block, since
  nothing there can run:

  ```
  'prog.pyk' 3:4-3:17 Parsing error: this statement cannot be reached:
    'continue' has already left the loop, so nothing written after it
    in the same block runs
  ```

  A `return` is deliberately not part of that second rule: statements
  after one are legal Pyking, and a branch that returns is an ordinary
  way to leave a body early.

  Third, a `break x`/`continue x` gives the loop it belongs to an
  accumulator, so the loop must have one to give: a value is refused in
  a `loop:` with none written, and in a plain `for`/`while`:

  ```
  'prog.pyk' 2:10-2:12 Parsing error: this loop carries nothing, so
    'break' takes no value: give the loop an accumulator ('loop acc =
    ...') for 'break' to give one
  ```

  The value is whatever follows the keyword on its own line, a bare
  tuple included (`break n, acc`), exactly as a loop header's
  initializer is written. A second thing after it on the line is two
  statements on one line, refused as such.
- A `loop_stmt` is a `value_stmt`, so a loop may be bound with `=` or
  returned with `return`, exactly as a value-form `if`/`match` may. It
  needs none of the rules those two obey -- every loop has an
  accumulator (unit where none was written), so there is no way through
  one that produces nothing.
- `comp_op` does not repeat — `1 < 2 < 3` is not a valid `expr`
  (comparisons don't chain), and the parser says what to write instead:
  `'prog.pyk' 1:12-1:13 Parsing error: comparisons do not chain: write
  'a < b and b < c' rather than 'a < b < c'`.
- Three spellings Pyking no longer has are refused where they stand,
  each with the one it has instead: `++` (`'++' is now written '+'`),
  `=>` (`a lambda is now written 'lam x. x + 1'`) and `**` (`a power is
  written with '^'`).
- A `use` line is written before anything else in a module, comments
  aside; one written later is refused (`'use' turns on a feature for
  the whole module, so it is written before anything else`), and so is
  a feature `use` does not know, or one named twice. What a feature
  turns on is parsed in every module and refused, as a `Parsing error`,
  in one that has not turned it on: see "Features turned on with
  `use`".
- `while_stmt` has no `else` clause (unlike Python's `while`/`else`).
- An `if_stmt`'s chain is written `else if`, two ordinary keywords —
  there is no `elif` keyword to reserve. The chained header must be the
  *statement* form, i.e. end in `:`; `else if c then a else b` is an
  error, since an `if_expr` may not start an `else` tail. This makes
  `else if` exactly equivalent to an `else` block holding one nested
  `if_stmt`, and that is how it is parsed: `src/parser.ml` builds no
  ladder node, just an `SIf` whose `else_body` is a one-element list
  holding the next `SIf`. Both pretty-printers undo the nesting when
  printing (as `else if` in Pyking's own syntax), so
  a ladder round-trips flat instead of stepping one level right per
  branch — and an `else:` block a program *did* write with a single
  nested `if_stmt` inside prints as an `else if` chain, the two being
  the same AST.
- A trailing `else` is optional at every point in the chain, so a ladder
  may end after its last `else if` block and run no branch at all.
- `if_expr` sits at the very bottom of the precedence ladder, below
  `comparison`, and its three sub-expressions are each a full `expr`. Two
  consequences: the branches extend as far right as they can (`if c then
  1 else 2 + 1` has `2 + 1` as its else branch, not `(if ...) + 1`), and
  an `if_expr` cannot be an operand without parentheses (`1 + if c then a
  else b` is a syntax error; write `1 + (if c then a else b)`).
- The branches are `expr`, not `tuple_or_expr`, so a comma ends the
  `if_expr` instead of being absorbed into it: `if c then a else b, d` is
  a two-element tuple whose first element is the `if_expr`. This matches
  how Python reads `a if c else b, d`.
- `if_expr` is right-associative, so an `else` branch that is itself an
  `if_expr` chains flat, with the very same `else if` keyword pair the
  `if_stmt` ladder uses, only inline:
  `if a then 1 else if b then 2 else 3`.
- Unlike `if_stmt`, `if_expr`'s `else` is **mandatory**, and that is what
  makes the two `if`s coexist without ambiguity. Because every `else`
  therefore has exactly one possible owner, even
  `if a then if b then c else d else e` has a single valid parse (the
  inner `if` must claim the first `else`, so the outer claims the
  second). The classic dangling-else ambiguity comes from `else` being
  *optional* — true of Pyking's `if_stmt`, deliberately not of its
  `if_expr`. The two also never compete for the same token in practice:
  an `if_stmt`'s `else` always starts a line after a DEDENT, an
  `if_expr`'s is always inline. This holds for the `else if` pair too,
  and what follows it separates the two cases the same way a leading
  `if` is separated at `statement` (see the next note): a `:` ends an
  `if_stmt` chain's condition, a `then` an `if_expr` chain's.
- A `statement` beginning with `if` is where the real parsing difficulty
  lies: it may be an `if_stmt` or an `expr_stmt` holding an `if_expr`,
  and the two share the entire `"if" , expr` prefix. Since that `expr`
  can be arbitrarily long, no bounded lookahead separates them — the
  grammar is not LL(1) at `statement`. `src/parser.ml` handles this
  without backtracking by parsing the shared prefix once and then
  dispatching on the single token that follows it: `:` means `if_stmt`,
  `then` means `if_expr`. (An `if_stmt` whose *condition* is an `if_expr`
  needs no special handling — `expr` already covers it, so
  `if if a then b else c:` parses.)
- The right-hand side of an `assignment` faces that same standoff and
  resolves it the same way: `x = if c:` is a `value_stmt`, `x = if c
  then a else b` an ordinary `expr`, and only the token after the shared
  `"if" , expr` prefix (`:` or `then`) tells them apart. A `match` on
  the right of `=` needs no such care — `match` is a reserved keyword,
  so it can never begin an `expr`.
- Two restrictions on a `value_stmt` are not expressible in the grammar
  and are checked by the parser instead, since every backend depends on
  both: every branch's `block` must **end in an expression**
  (an `expr_stmt`, a `return_stmt`, which leaves the function and so
  needs to supply nothing, or a nested `value_stmt` that recursively
  ends in one), and a `value_if`'s final `else` is **mandatory** — a binding
  cannot be left without a value when no condition holds. A `match_stmt`
  needs no such existence rule: it already requires at least one
  `case_clause`, and a subject matching none of them is a runtime error,
  not a silently skipped branch. The nested-`value_stmt` case is also
  what makes an `else if` ladder work in value form, a ladder being
  exactly a nested `if_stmt` as its `else` branch's only statement.
- `assignment` and `return_stmt` accept a `value_stmt`; `var_decl` and
  `mutation` keep taking a plain `tuple_or_expr`, and the parser says so
  explicitly if you try. The value form works by pushing something into
  each branch's tail — an assignment to the target for `assignment`, a
  `return` for `return_stmt` — and both of those are single, unambiguous
  things to push. `var`/`:=` distinguish *declaring* from *updating*,
  and a form that expands to one of them per branch has no way to say
  which of the two each of those is.
- The indented `bound_value`/`bound_expr` form holds exactly **one**
  value: anything left in the block before its DEDENT is an error
  (`expected a single value in the indented block after '='`). It exists
  mainly for a `value_stmt` whose header would otherwise share the `=`
  line, but nothing restricts it to those — `x =` followed by an
  indented `1 + 2` is the same rule, as is `var`/`:=` (both take a
  `bound_expr`: the next-line layout, but no `value_stmt`). Both
  pretty-printers
  normalize it away, printing the value back on the `=` line; the two
  spellings are the same AST.
- A `value_stmt` is rejected in each `bound_expr` position with an error
  naming it (`a 'var' declaration takes an expression; a value-form
  'if'/'match' can only be bound with '='`). A value form binds its
  target in every branch tail, which is what `var` declares and `:=`
  updates — neither of which the branches can decide between.
- Statements before a branch's last one are ordinary statements, run for
  their effect: a branch may bind local names, print, or update an
  enclosing `var` before yielding its value. This is a consequence of
  how a `value_stmt` compiles — it stays one `if`/`match` *statement*,
  with only the branch tails turned into assignments to the target — and
  is why the value form is not the same as an `if_expr` spread over
  several lines.
- `comp_if` and `comp_for`'s sequence are the one place an `if_expr`
  needs parentheses: `[x for x in xs if (if a then b else c)]`. Written
  bare, the comprehension's own `if`/`in` would run straight into the
  `if_expr`'s keywords. Python restricts these exact two positions for
  exactly this reason (its grammar admits only an `or_test` there,
  excluding the conditional expression), so `[x for x in xs if b if a
  else c]` is a syntax error in Python too. Pyking's parser is in fact
  lenient enough to recover in some of these cases, but both
  pretty-printers always emit the parentheses.
- `additive`, `multiplicative`, `shift`, `bit_and`, `bit_xor`, `bit_or`,
  `conjunction` and `disjunction` are left-associative; `power` and
  `coalesce` are right-associative.
- `try_tail`, `?`, is postfix and binds as a call does, so `f(x)?.name`
  reads the field of what `f(x)?` gave and `-f(x)?` negates it. `??` is
  read as one token: two `?` in a row are `(e?)?`, written with the
  parentheses. Neither may be written inside a lambda, a comprehension,
  a `while` condition, a `case` guard or a default value, and `?` not
  outside a function (see "The `?` and `??` operators").
- `call_tail` can repeat after any atom, so `f(1)(2)` parses (a call
  result can itself be called), even though no example in this document
  uses that. This chaining only applies to a `(` on the *same source row*
  as the atom it follows — a `(` that starts a new row is always treated
  as the start of the next statement instead, never as a continuation of
  the previous one. (There are no statement-separator tokens in this
  grammar at all — see the parser module comment in `src/parser.ml` —
  so without this row check, a statement immediately followed by one
  starting with `(`, e.g. a parenthesized tuple destructuring assignment,
  would be misparsed as one giant chained call.)
- `unary` is where the prefix operators are: `-expr` negates, `!expr`
  is `not` and `~expr` is a bitwise not, and each nests (`- -x`). It
  sits between `multiplicative` and `power`, so it binds tighter than
  `*`/`/` and looser than `^` and a `call_tail` — `-x * y` is
  `(-x) * y`, `-2 ^ 2` is `-(2 ^ 2)`, and `-f(x)` negates the call's
  *result*, not `f`. `not`, the word, binds as loosely as Python's
  instead: `not a == b` is `not (a == b)`, where `!a == b` is
  `(!a) == b`. It
  applies to the operand it precedes and no further, so parentheses are
  what extend it over a sum: `-x + 1` is `(-x) + 1`, not `-(x + 1)`.
- The same `-` token serves both operators and they never compete: a
  binary `-` can only appear where an expression has just ended, a unary
  one only where an expression is about to begin, so spacing never
  matters (`10 - -3`, `10 - - 3` and `10 - -3` all subtract minus three).
  One consequence of the grammar having no statement separators (see
  `call_tail` above) does follow: a statement *starting* with `-` on the
  line after an expression statement continues that expression instead
  of starting a new one, exactly as a leading `(` does.
- A `pattern_atom` admits a negative integer, matching Python
  (`case -1:`). Only a literal — a pattern is matched, never evaluated,
  so there is no expression there for the general `unary` rule to apply
  to.
- `match_stmt` requires at least one `case_clause`.
- Unlike Python, where `match`/`case` are context-sensitive ("soft")
  keywords, they're always reserved in Pyking — a variable or parameter
  can't be named `match` or `case`. The same is true of `Int`, `String`,
  and `Bool` (the atomic type names): they're reserved everywhere, not
  just in type position, so no identifier may be named after one of them
  either; of `then` and `let`, which have no Python counterpart at all; and of
  `true`/`false`, which do have a Python counterpart (`True`/`False`) but
  not this spelling of one — a Pyking program cannot use `true`, `false`,
  `True`, or `False` as an identifier (the first two because they're
  keywords, the last two because they're simply unbound: Pyking has no
  binding for Python's capitalised spelling). `use`, `lam`, `and`, `or`,
  `not`, `xor` and `mutable` (of `mutable struct`) are keywords too, and `class`, `interface`, `extends`,
  `self` and `super` are reserved for a later part of the language:
  nothing uses them yet, and no program may bind one (`'class' is
  reserved for a later part of the language, so it cannot be used as a
  name`).
- `assignment`'s `[ ":" , type ]` annotates the *binding*, e.g.
  `x: Int = 1`. Like every other annotation it is optional and nothing
  verifies it (see "Type annotations"), but it is the one the type
  checker writes back into: `pyk compile -t pyking` prints each binding
  with the type it inferred, in exactly this syntax, so that output can
  be fed back to the compiler. A destructuring target takes one
  annotation for the whole binding, not one per name.
- `param`'s `[ ":" , type ]` and `function_def`'s `[ "->" , type ]` are
  both optional and independent — a function may annotate none, some, or
  all of its parameters, with or without a return type. Annotations are
  purely syntactic in an ordinary compile: they're parsed, stored in the
  AST, and pretty-printed back out, and every backend erases them
  completely — no generated code carries type syntax at all. Whether
  anything is *verified* against them is a separate question, answered by
  "Types and type inference" in the Language reference.
- **A tuple type is written the way the tuple value is.** A tuple `type`
  with zero elements, `()`, is the Unit type; one with a single element
  is `(Int,)`, carrying the same comma the singleton value `(1,)`
  carries; and `(Int, Bool)` upwards needs no comma to be a tuple, with
  a trailing one allowed as it is among values. So `(1,)` has type
  `(Int,)` and `(1, true)` has type `(Int, Bool)`, each spelled like the
  value it describes. Tuple and list types nest arbitrarily, e.g.
  `[(Int, Bool)]`, `(Int, [String], (Bool, Bool))` or `((Int,),)`.
- **Parentheses around one type are grouping**, exactly as they are
  around one expression: `(Int)` is `Int`, `((Int))` is `Int` again, and
  `(1)` is likewise just `1`. The comma is the whole difference between
  grouping and a singleton, in types and in values alike — which is why
  a singleton must be written with it in both.
- The trailing `[ "->" , type ]` in `type` is what makes a **function
  type**, `(Int, Bool) -> Int`. The parenthesized list before the arrow
  is the *parameter list*, and the same list without an arrow after it is
  a tuple — which is the whole rule, decided by the one token after `)`.
  So `(Int, Bool)` is a pair, `(Int, Bool) -> Int` takes two parameters,
  and `((Int, Bool)) -> Int` takes one parameter that is a pair. The
  arrow settles the singleton too: `(Int) -> Int` and `(Int,) -> Int`
  both take one `Int` — the comma is a list's, and there is no tuple
  there for it to make — while `((Int,)) -> Int` takes one parameter
  that *is* a one-tuple. The
  result is a `type` in its turn, so `->` groups to the right:
  `(Int) -> (Int) -> Int` returns a function and needs no parentheses of
  its own. A function type may appear wherever a type may, including
  nested inside list and tuple types — `[(Int) -> Bool]`,
  `((Int) -> Int, Int)` — and as another function type's parameter,
  `((Int) -> Int) -> Int`.
- The same is true of `tuple_lit`, `target_atom`, and `pattern_atom` —
  and of `type_paren` above, which is the point of writing them alike:
  `()` is the empty tuple, and a *parenthesized* single element followed
  by a comma, e.g. `(1,)`, `(x,)`, `case (p,):` or `(Int,)`, is a genuine
  singleton tuple/target/pattern/type, distinct from a plain
  parenthesized `(1)`/`(x)`/`(p)`/`(Int)` (which is just grouping,
  unwrapped by the parser). Tuples nest arbitrarily in all four
  positions.
- `tuple_or_expr`, `target`, and `pattern` all also accept a *bare*
  (unparenthesized) form — `1, 2`, `a, b`, `case a, b:` — but deliberately
  require at least two elements and forbid a trailing comma there: a
  singleton must be written with explicit parens, `(e,)`/`(name,)`/
  `case (p,):`. This isn't just a style rule — since (as noted above)
  there are no statement-separator tokens, a bare trailing comma is
  genuinely ambiguous with the start of the next statement, and the
  parser doesn't detect or reject it: `x = 1,` followed by `print(x)` on
  the next line silently parses as the single statement
  `x = (1, print(x))` instead of two statements. Always use the
  parenthesized singleton form when there's any doubt.
- `pattern_atom` is intentionally minimal beyond tuples and lists: an
  integer, string, or boolean literal matches only that exact value; `_`
  always matches, discarding the value; a plain `ident` also always
  matches, but binds the value to that name; a parenthesized group
  destructures a tuple value element-by-element; a `list_pattern`
  destructures a list value; a `constructor_pattern` destructures a
  datatype's value. All of these nest arbitrarily (e.g.
  `case (a, [b, ..c]):`). An identifier starting with an uppercase
  letter is a constructor wherever a pattern holds it, so `case Red:`
  matches the constructor `Red` rather than binding a name.
- `|` binds looser than `+` and tighter than `as`, which binds looser
  than everything but the comma: `case 1 | 2, x as y:` is
  `case (1 | 2), (x as y):`. Every alternative of a `|` binds the same
  names, refused at parse time otherwise:

  ```
  'prog.pyk' 3:22-3:28 Parsing error: every alternative of '|' binds
    the same names, and 'x' is bound in one of them but not in this one
  ```
- A guard is any expression, read after the pattern and up to the
  `:`. It is asked only once its pattern has matched, and it sees the
  names the pattern binds.
- A `datatype` is written at a module's top level only; inside a block
  it is a parse error. Two constructors on one line are separated by a
  comma, and a line of them after the header's starts a line of its
  own. A field written
  `name = default` with no type takes its default's type (see
  "Datatypes"). A `struct` is written at the top level too, and two
  fields on one of its lines are separated by a comma.
- `..expr` is written only as the last argument of a constructor, and
  at most once; in a call to a `def` it is a parse error.
- An uppercase identifier in an expression is a constructor. Every
  name a program binds -- with `=`, `var` or `def`, as a parameter, a
  loop variable, in a pattern, or as an import's alias -- starts with a
  lowercase letter or `_`; one starting with an uppercase letter is
  refused at parse time, since an uppercase name is a type or a
  constructor. A constant is written `pi = 3.14`, not `PI = 3.14`. A
  `from` line renaming a datatype or a constructor gives it a name
  starting with an uppercase letter, as the name it renames does.
- `x.name` reads a field where `x` is a value, and reaches a module's
  public name where `x` is an imported module; the two are told apart by
  what `x` is bound to. The `.` and the field name are on the line the
  value ends on.
- No pattern (tuple, list, or nested combination of either) may bind the
  same name more than once — e.g. `case [a, ..b, a]:` is rejected at
  parse time with "duplicate binding 'a' in pattern". This mirrors
  Python's own restriction on repeated names within one `match` pattern,
  mirroring Python's own restriction on repeated names within one
  `match` pattern.
- `list_pattern_items` may contain **at most one** `rest_marker`,
  appearing anywhere among the items — patterns before it are a prefix
  that must match the start of the list, patterns after it are a suffix
  that must match the end, and `rest_marker` itself consumes everything
  in between (possibly nothing). A bare `..` matches and discards that
  middle portion; `..name` matches and binds it (as a list) to `name`.
  With no rest marker at all, `list_pattern` matches only a list of
  exactly that length. `[]` matches only the empty list.
- `comp_for`'s `pattern` is `pattern` (i.e. the *full* pattern grammar,
  same as a `case_clause`'s), not just a name or Python's assignment-like
  targets — this is Pyking's one deliberate departure from Python's own
  comprehension grammar. An element the pattern doesn't match (a literal
  that doesn't equal it, or a list pattern whose shape doesn't fit) is
  silently filtered out of the result — it never raises an error. (A
  `match`, unlike a comprehension, has to match every value; see
  "Exhaustiveness".) `list_comp` always starts with a `comp_for`; `comp_for`/
  `comp_if` may then repeat in any order, matching Python's own
  multi-clause comprehensions (nested `for`s, interspersed `if`s).
- A `qualified_name` may be a **definition's** name and nothing else --
  not a binding, a `var`, a parameter, a loop variable, a pattern
  capture, a module name or an import alias -- and the definition must
  take at least one argument, since the arguments of a call are what
  resolve which of them is meant. Both are refused where they are
  written (`'int::zero' takes no argument, so nothing could say which
  definition of 'zero' a call means`). A module-qualified name is
  `m.int::leq`: the module is written with a `.` and the definition's
  own qualifier with a `::`, and the two never mix.
- A **dotted** `def_name`, datatype name or `=` target -- `mymod.foo` --
  defines a name in a submodule (see "Submodules"), and is written only
  at a module's top level: inside a block it is refused. A
  `qualified_name` goes last, `mymod.int::abs`. Every `.` in a dotted
  name, in a `module_path` and in a `sub_path` is on the row the name
  before it ended on.
- `implicit` in front of a statement marks a `def` or an `=` binding of
  one name, and nothing else. It is a statement's prefix rather than a
  top-level one, so a definition inside a function may be implicit
  there and nowhere else; `public implicit def ...` is written in that
  order.
- An `implicit_param` needs both its name and its type written: the
  pair is what resolves it. It may not carry a default value, and a
  lambda may not have one at all.
- `lambda_params` shares `param` with `function_def`, but a lambda
  parameter may **not** carry a default value: a default is evaluated in
  the scope the definition is written in, and a lambda is an expression
  written wherever it stands. Writing one is refused (`the lambda
  parameter 'x' may not have a default value; only a 'def' parameter
  may`).
- A lambda starts with `lam`, so nothing has to be tried to tell one
  from a parenthesized expression: `(x)` after `lam` is a parameter
  list, and anywhere else the expression `x`. The `.` ending the
  parameters is the first one after them, which is why a parameter with
  a type is parenthesized: `lam x: geo.Point. x` would end its type at
  the wrong `.`.
- In a pattern, `+` joins pieces (`[x] + xs`) and `|` separates
  alternatives; `||` there is refused as the slip it is (`alternatives
  in a pattern are separated by '|', not '||'`). A pattern holds no
  expressions, so its `|` and an expression's bitwise `|` never meet --
  a guard is an expression, and its `|` is bitwise or.
- **A line may be continued while a bracket is open.** The lexer
  synthesizes `INDENT`/`DEDENT` from each physical line's leading
  whitespace (see "Indentation-based blocks" below), and suspends that
  entirely while an `(` or `[` is unclosed — so a parameter list, a
  call's arguments, a list literal, a comprehension and a tuple may each
  span several lines. The continuation lines are part of the same
  statement and their own indentation means nothing; outside brackets,
  indentation means exactly what it did. See "Lines and continuation".
- `block`'s `inline_stmt` alternative is taken **only** when that
  statement begins on the row the header's `:` ends on. The EBNF cannot
  state this, for the same reason it cannot state "a statement starts a
  line of its own": the lexer emits no token for a line break, so both
  are checked in `src/parser.ml` against the positions the tokens
  already carry. A block that begins on the *next* line without being
  indented is therefore not an inline block but the error it always was
  (`expected an indented block`).
- It is an `inline_stmt`, not any `statement`. A binding is refused
  where it stands (`a binding written on its header's own line names
  something that is gone again where the line ends, ...`), and so is a
  nested header (`a block written on its header's own line must be one
  expression, a 'return', 'break' or 'continue', or an update with
  ':=', and 'for x in xs:' is not; ...`), as is a `return` of a
  `value_stmt`, which spans lines. An `if` written there is the
  `if_expr`, which is an expression; the statement form is not.
- A `return_stmt`'s `bound_value` is left out when the next token is
  on a later row and not an `INDENT` — read off the rows, as `break`'s
  and `continue`'s value is.
- An inline block **ends its line**. Nothing may be indented under it
  (`a block written on its header's own line is the whole block, so
  nothing may be indented under it`), and nothing may continue the
  construct on the same line — an `else` has to start the next one
  (`'else' must start on a new line: the block written on the header's
  own line ends that line`). A second *statement* after it on the line
  is caught by the one-statement-per-line rule instead, since it is a
  sibling of the header rather than part of its block.
- The two layouts are the same program. `def add(a, b): a + b` parses to
  exactly what `def add(a, b):` followed by an indented `a + b` parses
  to, so nothing after the parser can tell them apart — including the
  pretty-printer, which prints every block indented.
- The rule is the *block's*, so it holds wherever a block does:
  `function_def`, `if_stmt` and its `else`, `for_stmt`, `while_stmt`,
  `loop_stmt` and `case_clause`. A `match_stmt`'s clause list is not a
  block and has no inline form.

### Syntax by mode

One parser reads every module. A `use` line adds no syntax; it allows
what the parser already reads:

| Mode | Allows |
|---|---|
| `use mutation` | `var_decl`, `:=` and compound assignment, `mutable struct`, and the calls that make and write Arrays, DynArrays, MutMaps and views |
| `use pointers` (with `mutation`) | `&` and `*` in expressions, and `*p := v` |
| `use objects` | `class`, `abstract class` and `interface` declarations |

A construct of a mode the module has not turned on is refused as a
`Parsing error` that names the `use` line it needs.

### Compared with Python

**The same as Python:** indentation-based blocks, `def`, `if`/`else`,
`for … in`, `while`, `return`, list comprehensions, `match`/`case`,
indexing and slicing, `import`, `from … import … as`, `#` comments, and
most operators (`+ - * / %`, comparisons, `and`/`or`/`not`, bitwise
operators).

**Different:**

| Python | Pyking |
|---|---|
| `True`, `False` | `true`, `false` |
| `elif` | `else if` |
| `a ** b` | `a ^ b` |
| `lambda x: x + 1` | `lam x. x + 1` |
| `a if c else b` | `if c then a else b` |
| `'text'` or `"text"` | `"text"`; `'c'` is a Char |
| `f"{a} and {b + 1}"` | `"$a and ${b + 1}"`, in every String |
| `print(x, end="")`, `print(x, file=sys.stderr)` | `printsl(x)`, `eprint(x)` |
| `1 < 2 < 3` | refused: `1 < 2 and 2 < 3` |
| `x = x + 1` updating `x` | `x := x + 1`, on a `var x` |
| `(y := 3)`, the walrus | `:=` is a statement, never an expression |
| `class A:` with fields assigned in `__init__` | `class A(x: Int):`, under `use objects` |
| `copy.copy(x)`, `copy.deepcopy(x)` | `copy(x)`, `deepcopy(x)`: builtins, no import |
| `open(p).read()`, `with open(p) as f: for line in f:` | `fs.read_text(p)`; `fs.for_lines(p, f)`, `fs.fold_lines(p, init, f)`, or `fs.with_reader(p, f, default)`, which closes the file when `f` returns |
| `os.path.join(a, b)`, `os.listdir(p)`, `os.getcwd()` | `fs.path.join(a, b)`; `fs.list_dir(p)`, sorted; `sys.current_dir()` |

**New in Pyking:** `use`, `var`, `datatype`, `struct`, `mutable struct`,
`$name` interpolation without braces, `printsl`/`eprint`/`eprintsl`,
`let … in`, `loop`, `public`, `implicit`, `Type::name` overloading, type
annotations that are checked, and pointers (`&`, `*`).

**Not in Pyking:** `try`/`except`/`raise` (use `Result` and `panic`),
`with` (files are closed by `fs.with_reader` and `fs.with_writer`), decorators (`@` is not a character Pyking reads), `*args` and
`**kwargs`, `yield`, `async`, `global`/`nonlocal`, `assert`, `del`,
format specifications (`{x:.2f}`), dict and set literals (`{` is not read; use `map(...)`), the
`in` and `is` operators, `//` (Int `/` already truncates), and
`while … else`. Where the parser can tell what was meant -- `elif`,
`**`, a chained comparison, a String in single quotes -- the error says
what to write instead.
