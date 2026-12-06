(* The OCaml implementation of the names declared in sys_external.pyk.
   OCaml's own module name comes from this file's name, which is what
   the generated code refers to.

   Every standard-library name here is written `Stdlib.`-qualified, and
   has to be: a Pyking module compiles to an OCaml module of the same
   name, so a program importing `sys` puts a module `Sys` in the same
   directory as this file, and an unqualified `Sys.argv` would resolve
   to that one.

   `Sys.argv` is the standard library's, but enumerating the environment
   is not: nothing in Stdlib lists it, so this file uses `Unix`, and the
   OCaml target links it (docs/target_ocaml.md, "Linking unix"). *)

let variables =
  lazy
    (Stdlib.List.filter_map
       (fun entry ->
         match Stdlib.String.index_opt entry '=' with
         | None -> None
         | Some at ->
             Some
               ( Stdlib.String.sub entry 0 at,
                 Stdlib.String.sub entry (at + 1)
                   (Stdlib.String.length entry - at - 1) ))
       (Stdlib.Array.to_list (Unix.environment ())))

(* argv.(0) is the program itself; a program's own arguments start at 1. *)
let args () =
  Stdlib.Array.to_list
    (Stdlib.Array.sub Stdlib.Sys.argv 1 (Stdlib.Array.length Stdlib.Sys.argv - 1))

let env () = Stdlib.Lazy.force variables
let prog_name () = Stdlib.Filename.basename Stdlib.Sys.argv.(0)

let prog_path () =
  let path = Stdlib.Sys.argv.(0) in
  let directory = Stdlib.Filename.dirname path in
  if Stdlib.Filename.is_relative directory then
    Stdlib.Filename.concat (Stdlib.Sys.getcwd ()) directory
  else directory

(* `host_exit` writes out every channel before the process ends. Its
   type is the declared `(Int) -> ()` rather than Stdlib.exit's own,
   which says it never returns -- a statement after a call to it would
   be a warning. sys.pyk's `exit` is what a program calls. *)
let host_exit (code : int) : unit = Stdlib.exit code

(* OCaml's `Sys.os_type` tells Unix from Windows and no more, so on Unix
   the kernel's name is asked of `uname -s`, once. *)
let system =
  lazy
    (match Stdlib.Sys.os_type with
     | "Win32" | "Cygwin" -> "windows"
     | _ -> (
         match Unix.open_process_args_in "uname" [| "uname"; "-s" |] with
         | exception _ -> "unknown"
         | channel -> (
             let name = try Stdlib.String.trim (Stdlib.input_line channel) with End_of_file -> "" in
             ignore (Unix.close_process_in channel);
             match Stdlib.String.lowercase_ascii name with
             | "linux" -> "linux"
             | "darwin" -> "macos"
             | "freebsd" -> "freebsd"
             | _ -> "unknown")))

let os () = Stdlib.Lazy.force system
let current_dir () = Stdlib.Sys.getcwd ()

(* "" where it changed, and the system's words for why not where it did
   not. Sys_error's message is "path: words", so the words are its end. *)
let host_set_current_dir path =
  match Stdlib.Sys.chdir path with
  | () -> ""
  | exception Sys_error message -> (
      match Stdlib.String.rindex_opt message ':' with
      | Some at -> Stdlib.String.trim (Stdlib.String.sub message (at + 1) (Stdlib.String.length message - at - 1))
      | None -> message)
