---
title: Files and the system
description: A tutorial on the libraries sys and fs -- arguments, the environment and the exit code; reading and writing files whole or a line at a time; paths; directories; and what to do when something fails.
sidebar:
  label: Working with files
  order: 3
  group: Language
---

Two libraries connect a program to the computer it runs on:

- **`sys`** is the program's own process: its arguments, its
  environment, the system it runs on, the directory it works in, and
  its exit code.
- **`fs`** is the filesystem. It reads and writes files, whole or a
  line at a time. It lists, makes, copies, moves and removes files and
  directories. Its submodule `fs.path` takes paths apart and puts them
  together.

This page shows how the two are used, a task at a time. Every function
is described in full on its library page: [sys](/libraries/sys/) and
[fs](/libraries/fs/).

The examples need a real filesystem, and a page in a browser has none,
so they don't run here. Save one as `prog.pyk` and run it with
`pyk prog.pyk` in an empty directory, and it prints what is shown
below it.

## Two ways to call a function

Each `fs` function that can fail comes in two forms:

- **The plain one** answers a value even when it fails. For a read,
  that is a default, such as `""` or `[]`, and most reads let you
  choose it. For an action, such as a write, it is `true` or `false`.
- **The one named `..._result`** answers a `Result`. Its `Error` holds
  an `FsError` that says why: `NotFound`, `PermissionDenied`, and so on.

```pyking norun
import fs

print(fs.read_text("settings.txt", "(no settings)"))
print(fs.read_text_result("settings.txt"))
```

```stdout visible = true
(no settings)
Error(NotFound("settings.txt"))
```

Use the plain form when a default is the right answer, as in a short
script. Use `_result` when the program should say what went wrong, or
pass the failure on with `?`. [When something fails](#when-something-fails)
shows how.

## The program and its system

`sys.args()` is the list of the program's arguments, the words given
after `--`:

```args
notes.txt --verbose
```

```pyking norun
import list
import sys

print(sys.args())
print(list.contains("--verbose", sys.args()))
```

```stdout visible = true
["notes.txt", "--verbose"]
true
```

```sh
$ pyk prog.pyk -- notes.txt --verbose
```

A compiled program takes its arguments directly:
`./prog notes.txt --verbose`. `sys.prog_name()` is the program's name,
and `sys.prog_path()` the path it was started by.

Read environment variables with `env_get`. It answers `""` for a
variable that is not set. `env_has` tells an unset variable from one
set to `""`, and `sys.env()` lists every variable as name-value pairs.

```pyking norun
import sys

home = sys.env_get("HOME")
editor = if sys.env_has("EDITOR") then sys.env_get("EDITOR") else "vi"
print(len(home) > 0, len(sys.env()) > 0)
```

```stdout visible = true
true true
```

`sys.os()` names the operating system: `"linux"`, `"macos"`,
`"windows"`, `"freebsd"`, and so on, or `"browser"` in a web page.

`sys.exit(code)` ends the program with an exit code. By convention, 0
means success and anything else means failure. `exit` never returns, so
it can stand wherever a value of any type is expected:

```pyking norun
import sys
import fs

def need(name: String) -> String:
    match fs.read_text_result(name):
        case Ok(text): text
        case Error(problem):
            eprint("prog:", fs.message(problem))
            sys.exit(1)

print("reading input.txt")
print(need("input.txt"))
print("never printed")
```

```stdout visible = true
reading input.txt
```

The program writes `prog: no such file: input.txt` on standard error
and ends with exit code 1.

### The current directory

A relative path, such as `notes.txt`, is found in the directory the
program works in. `sys.current_dir()` is that directory, as an absolute
path. `sys.set_current_dir(name)` changes it for the rest of the
program, and answers whether it could. Its twin
`set_current_dir_result` answers a `Result` whose `Error` says why not.

```pyking norun
import sys
import fs

start = sys.current_dir()
fs.create_dir("work")
fs.write_text("work/todo.txt", "write the report")
if sys.set_current_dir("work"):
    print(fs.read_text("todo.txt"))
print(sys.set_current_dir_result("no-such-directory") == Ok(()))
sys.set_current_dir(start)
print(fs.is_dir("work"))
```

```stdout visible = true
write the report
false
true
```

## Whole files

Most files are small enough to read or write in one go:

```pyking norun
import fs

fs.write_text("shopping.txt", "milk\neggs\n")
fs.append_text("shopping.txt", "bread\n")
print(fs.read_text("shopping.txt"))
print(fs.read_lines("shopping.txt"))

fs.write_lines("numbers.txt", ["1", "2", "3"])
print(fs.read_text("numbers.txt") == "1\n2\n3\n")
```

```stdout visible = true
milk
eggs
bread

["milk", "eggs", "bread"]
true
```

- `write_text` makes the file, or replaces what it held.
- `append_text` adds to the end, and makes the file if it isn't there.
- `write_lines` puts a newline after each line.
- `read_lines` splits at line ends, drops them, and treats `\r\n` the
  same as `\n`.

Files are read and written as UTF-8 text on every target. A file that
is not valid UTF-8 fails with `InvalidUtf8`; nothing is guessed or
replaced.

`create_new` writes a file only if none is there. Use it for a lock
file, or to avoid overwriting someone's work:

```pyking norun
import fs

print(fs.create_new("lock", "taken"))
print(fs.create_new("lock", "taken again"))
print(fs.create_new_result("lock", "taken again"))
```

```stdout visible = true
true
false
Error(AlreadyExists("lock"))
```

## When something fails

An `FsError` names the path it happened at. Match on it to handle a
case of your own, and use `fs.message` to describe the others in words:

```pyking norun
import fs

def show(name: String) -> ():
    match fs.read_text_result(name):
        case Ok(text): print(text)
        case Error(fs.NotFound(_)): print("(no file yet)")
        case Error(problem): print("cannot read:", fs.message(problem))

fs.create_dir("drafts")
show("missing.txt")
show("drafts")
```

```stdout visible = true
(no file yet)
cannot read: a directory, not a file: drafts
```

The cases are `NotFound`, `PermissionDenied`, `AlreadyExists`,
`NotADirectory`, `IsADirectory`, `DirectoryNotEmpty`, `InvalidUtf8`,
`Closed`, `Unsupported` (no filesystem, as in a browser), and
`Other(name, message)` for anything else, in the system's own words.

When a function does several things that can fail, write `?` after
each `_result` call. If a call fails, the function returns its `Error`
at once, so the steps read as a list:

```pyking norun
import fs

def backup(name: String) -> Result(Int, fs.FsError):
    text = fs.read_text_result(name)?
    fs.create_dir_all_result("backup")?
    fs.write_text_result(fs.path.join("backup", name), text)?
    Ok(len(text))

fs.write_text("diary.txt", "Dear diary")
print(backup("diary.txt"))
print(backup("nothing.txt"))
print(fs.read_text("backup/diary.txt"))
```

```stdout visible = true
Ok(10)
Error(NotFound("nothing.txt"))
Dear diary
```

## Paths

A path is a `String`. The functions in `fs.path` only work on the
text and never look at the disk, so they also work in a browser:

```pyking norun
import fs

p = fs.path.join_all(["reports", "2026", "summary.txt"])
print(p)
print(fs.path.parent(p), fs.path.file_name(p))
print(fs.path.stem(p), fs.path.extension(p))
print(fs.path.with_extension(p, "md"))
print(fs.path.components("/home/ann/../bo/notes.txt"))
print(fs.path.normalize("/home/ann/../bo/./notes.txt"))
print(fs.path.relative_to("/home/bo/notes.txt", "/home"))
print(fs.path.is_absolute(p), fs.path.join("/tmp", "/etc"))
```

```stdout visible = true
reports/2026/summary.txt
Some("reports/2026") Some("summary.txt")
Some("summary") Some("txt")
reports/2026/summary.md
["/", "home", "ann", "..", "bo", "notes.txt"]
/home/bo/notes.txt
Some("bo/notes.txt")
false /etc
```

Some details to know:

- `parent`, `file_name`, `stem` and `extension` answer an `Option`. A
  path may have no parent (`/`) and no extension (`Makefile`).
- An extension doesn't include the dot.
- `join` of an absolute second path answers that path, as in most
  languages.

Write paths with `/`. It works on every system, Windows included.
`fs.path.native(p)` turns the separators into the system's own (`\` on
Windows) where a path is shown to a user or given to another program,
and `fs.path.separator` is that separator.

## What is at a path

```pyking norun
import fs

fs.write_text("a.txt", "hello")
fs.create_dir("docs")
print(fs.exists("a.txt"), fs.exists("docs"), fs.exists("nothing"))
print(fs.is_file("a.txt"), fs.is_dir("docs"))
print(fs.size("a.txt"), fs.modified("a.txt") > 0)
match fs.metadata("a.txt"):
    case Some(m): print(m.is_file, m.size, m.readonly)
    case None: print("not there")
```

```stdout visible = true
true false false
true true
5 true
true 5 false
```

`exists` answers `true` for a file only. A directory is not a file, so
use `is_dir` to check for one. The other details:

- `size` is in bytes.
- `modified` is the time of the last change, in seconds since 1970.
  Compare it with `time.now()`.
- `metadata` answers everything at once, in a `Metadata` struct.
- `set_readonly(name, true)` stops a file from being changed.

## Directories

Make a directory with `create_dir`, or with `create_dir_all` to make
any missing parents too. `list_dir` answers the names in a directory,
sorted, without `.` and `..`. `list_paths` answers the same entries as
paths, ready to open.

```pyking norun
import fs

fs.create_dir_all("project/src/util")
fs.write_text("project/README.md", "# Project")
fs.write_text("project/src/main.pyk", "print(1)")
fs.write_text("project/src/util/text.pyk", "")

print(fs.list_dir("project"))
print(fs.list_paths("project/src"))
print(fs.walk("project"))
print(fs.glob("project/**/*.pyk"))
```

```stdout visible = true
["README.md", "src"]
["project/src/main.pyk", "project/src/util"]
["project/README.md", "project/src", "project/src/main.pyk", "project/src/util", "project/src/util/text.pyk"]
["project/src/main.pyk", "project/src/util/text.pyk"]
```

`walk` lists a whole tree, every directory before what it holds.
`glob` finds the paths that match a pattern:

| Pattern | Matches |
|---|---|
| `*` | any run of characters in a name |
| `?` | one character |
| `[abc]`, `[a-z]` | one character of a set; `[!abc]` one not in it |
| `**` | any number of directories |

Because listings are sorted, a program prints the same on every
system.

### Copying, moving and removing

```pyking norun
import fs

fs.create_dir_all("site/images")
fs.write_text("site/index.html", "<h1>Hi</h1>")
fs.write_text("site/images/logo.svg", "<svg/>")

fs.copy_file("site/index.html", "site/old.html")
fs.copy_dir_all("site", "site-backup")
fs.rename("site/old.html", "site/previous.html")
fs.move("site-backup", "archive")
print(fs.walk("archive"))

print(fs.remove_dir("site"))
print(fs.remove_dir_result("site"))
fs.remove_dir_all("site")
fs.remove_file("archive/old.html")
print(fs.is_dir("site"), fs.list_dir("archive"))
```

```stdout visible = true
["archive/images", "archive/images/logo.svg", "archive/index.html", "archive/old.html"]
false
Error(DirectoryNotEmpty("site"))
false ["images", "index.html"]
```

- `rename` renames a file or a directory on the same disk. `move` also
  works across disks, by copying and then removing.
- `remove_file` removes a file, and `remove_dir` an empty directory.
  `remove_dir_all` removes a directory and everything in it, so be
  careful with it.
- `remove` removes whichever of the two is there.

### Temporary files

```pyking norun
import fs

dir = fs.make_temp_dir("myapp-")
scratch = fs.path.join(dir, "data.txt")
fs.write_text(scratch, "working")
print(fs.read_text(scratch))
print(fs.path.is_absolute(dir), fs.list_dir(dir))
fs.remove_dir_all(dir)
```

```stdout visible = true
working
true ["data.txt"]
```

`make_temp_dir` and `make_temp_file` make a new directory or an empty
file with a name of their own, starting with the prefix. They make it
in `fs.temp_dir()`, the system's directory for temporary files, and
answer its path. Nothing removes it afterwards, so remove it yourself
when you are done.

## Big files, a line at a time

`read_text` and `read_lines` hold the whole file in memory. For a big
file, such as a log, handle it one line at a time instead:

```pyking norun
import fs
import text

fs.write_lines("server.log", ["ok start", "ERROR disk full", "ok retry", "ERROR timeout"])

print(fs.count_lines("server.log"))
errors = fs.fold_lines("server.log", 0, lam (n, line). if text.starts_with(line, "ERROR") then n + 1 else n)
print("errors:", errors)
fs.for_lines("server.log", lam line. if text.contains(line, "disk") then print(line) else ())
```

```stdout visible = true
4
errors: 2
ERROR disk full
```

- `fold_lines(name, start, f)` carries a value through the file. It
  calls `f` with the value so far and the next line.
- `for_lines` calls a function on each line, for its effect.
- Both read in constant memory and close the file at the end.

### Readers and writers

For full control, `with_reader` opens a file and hands a `Reader` to
your function. The file is closed when the function returns, whatever
happens. Read with `read_line_option`, which answers `None` at the end
of the file:

```pyking norun
import fs
import text

def first_match(r: fs.Reader, word: String) -> Option(String):
    match fs.read_line_option(r):
        case None: None
        case Some(line):
            if text.contains(line, word) then Some(line) else first_match(r, word)

fs.write_lines("poem.txt", ["The fog comes", "on little cat feet.", "It sits looking"])
print(fs.with_reader("poem.txt", lam r. first_match(r, "cat"), None))
print(fs.with_reader("missing.txt", lam r. first_match(r, "cat"), None))
```

```stdout visible = true
Some("on little cat feet.")
None
```

The last argument of `with_reader` is what it answers if the file
cannot be opened. `with_reader_result` answers a `Result` instead. A
reader also has these functions:

- `read_line(r)` answers `""` at the end.
- `read_chars(r, n)` reads `n` characters, not bytes.
- `read_rest(r)` reads everything left.
- `is_eof(r)` tells whether anything is left.

`with_writer` makes or replaces a file and hands your function a
`Writer`. `with_appender` adds to the end of a file instead. Write with
`write`, add a line end with `write_line`, and push buffered text to
the disk early with `flush`:

```pyking norun
import fs

def squares(w: fs.Writer, i: Int, last: Int) -> Bool:
    if i > last then true
    else if not fs.write_line(w, "$i ${i * i}") then false
    else squares(w, i + 1, last)

print(fs.with_writer("squares.txt", lam w. squares(w, 1, 100000), false))
print(fs.count_lines("squares.txt"))
fs.with_appender("squares.txt", lam w. fs.write_line(w, "done"), false)
print(fs.fold_lines("squares.txt", "", lam (last, line). line))
```

```stdout visible = true
true
100000
done
```

A reader or writer is closed once the function it was handed to
returns. A program that keeps one and uses it later gets the error
`Closed`.

## Links and real paths

```pyking norun
import fs

fs.create_dir_all("releases/v2")
fs.symlink("releases/v2", "current")
print(fs.is_symlink("current"), fs.is_dir("current"))
print(fs.read_link("current"))
print(fs.canonical("current") == fs.canonical("releases/v2"))
```

```stdout visible = true
true true
releases/v2
true
```

- `symlink(target, link)` makes a symbolic link at `link` that points
  to `target`.
- `read_link` answers where a link points.
- `is_dir` and `is_file` follow a link, but `is_symlink` doesn't.
- `canonical` answers the absolute path with every link and `..`
  resolved.

## A complete program

This program counts the lines of every `.pyk` file under a directory
named on the command line, and writes a report:

```args
project
```

```pyking norun
import fs
import sys

def shown(p: String, root: String) -> String:
    fs.path.relative_to(p, root) ?? p

def count_all(root: String) -> Result([(String, Int)], fs.FsError):
    if not fs.is_dir(root):
        return Error(fs.NotADirectory(root))
    found = fs.walk_result(root)?
    files = [p for p in found if fs.path.extension(p) == Some("pyk")]
    Ok([(shown(p, root), fs.count_lines(p)) for p in files])

# Something to count.
fs.create_dir_all("project/lib")
fs.write_lines("project/main.pyk", ["import lib", "print(1)"])
fs.write_lines("project/lib/util.pyk", ["def f() -> Int:", "    1", ""])

root = match sys.args():
    case [name]: name
    case _:
        eprint("usage: count DIRECTORY")
        sys.exit(2)

match count_all(root):
    case Ok(counts):
        lines = ["$name: $n" for (name, n) in counts]
        fs.write_lines("report.txt", lines)
        print(fs.read_text("report.txt"))
    case Error(problem):
        eprint("count:", fs.message(problem))
        sys.exit(1)
```

```stdout visible = true
lib/util.pyk: 3
main.pyk: 2

```

## Where it runs

| Target | `sys` and `fs` |
|---|---|
| The interpreter, Python, Node, Java, OCaml, `c23-gc` | Everything. |
| Plain C (`c89`, `c99`, `c23`) | Everything that needs no list. The functions that answer a list, and those built on one (`walk`, `glob`, `copy_dir_all`, `remove_dir_all` and `move`), need `c23-gc`. |
| `web` and `iweb` (a browser page) | `fs.path` works. Every other `fs` function fails with `Unsupported`, and `exists` and the `is_` functions answer `false`. `sys.os()` is `"browser"`. |

On Java, a program can't change the directory of the running JVM, so
`sys.set_current_dir` changes a directory that `sys` keeps, and `fs`
finds relative paths there. A program sees no difference.

## Compared with Python

| Python | Pyking |
|---|---|
| `open(p).read()` | `fs.read_text(p)` |
| `open(p, "w").write(s)` | `fs.write_text(p, s)` |
| `with open(p) as f: for line in f:` | `fs.for_lines(p, f)`, `fs.fold_lines(p, start, f)` or `fs.with_reader(p, f, default)` |
| `try: ... except FileNotFoundError:` | `match fs.read_text_result(p):` with `case Error(fs.NotFound(_)):` |
| `os.path.exists(p)` | `fs.exists(p)` for a file, `fs.is_dir(p)` for a directory |
| `os.listdir(p)` | `fs.list_dir(p)`, sorted |
| `os.walk(p)`, `glob.glob(pat, recursive=True)` | `fs.walk(p)`, `fs.glob(pat)` |
| `os.makedirs(p, exist_ok=True)` | `fs.create_dir_all(p)` |
| `shutil.copytree`, `shutil.rmtree`, `shutil.move` | `fs.copy_dir_all`, `fs.remove_dir_all`, `fs.move` |
| `tempfile.mkdtemp(prefix=...)` | `fs.make_temp_dir(prefix)` |
| `os.path.join`, `os.path.splitext` | `fs.path.join`, `fs.path.stem` and `fs.path.extension` |
| `sys.argv[1:]` | `sys.args()` |
| `os.environ.get(k, "")` | `sys.env_get(k)` |
| `os.getcwd()`, `os.chdir(p)` | `sys.current_dir()`, `sys.set_current_dir(p)` |
| `sys.exit(1)` | `sys.exit(1)` |

To read standard input, use the library [io](/libraries/io/):
`io.read_line()` and `io.is_eof()`.
