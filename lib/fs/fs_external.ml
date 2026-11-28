(* The OCaml implementation of the names declared in fs_external.pyk.
   OCaml's own module name comes from this file's name, which is what
   the generated code refers to.

   `Sys` is written `Stdlib.Sys`, and has to be: a Pyking module
   compiles to an OCaml module of the same name, so a program importing
   the `sys` library alongside this one puts a module `Sys` in the same
   directory, and an unqualified `Sys.file_exists` would resolve to
   *that* one.

   The last call's failure is kept as fs_external.pyk numbers it. OCaml
   reports one as a Sys_error holding the system's message, `path: No
   such file or directory`, so the kind is read from that message's
   end. *)

let error = ref 0
let error_text = ref ""

let failed kind text =
  error := kind;
  error_text := text

let ends_with text suffix =
  let n = String.length text and k = String.length suffix in
  n >= k && String.sub text (n - k) k = suffix

let from_host message =
  let kind =
    if ends_with message "No such file or directory" then 1
    else if ends_with message "Permission denied" || ends_with message "Operation not permitted" then 2
    else if ends_with message "Is a directory" then 3
    else if ends_with message "File exists" then 7
    else if ends_with message "Not a directory" then 8
    else if ends_with message "Directory not empty" then 9
    else 6
  in
  failed kind message

let host_read filename =
  failed 0 "";
  (* A directory opens for reading, and only measuring it fails, with
     words that do not say why: so it is asked first. *)
  if Stdlib.Sys.file_exists filename && Stdlib.Sys.is_directory filename then (
    failed 3 "Is a directory";
    "")
  else
    match
      let channel = open_in_bin filename in
      Fun.protect
        ~finally:(fun () -> close_in_noerr channel)
        (fun () -> really_input_string channel (in_channel_length channel))
    with
    | contents ->
        if String.is_valid_utf_8 contents then contents
        else (
          failed 4 "not UTF-8";
          "")
    | exception Sys_error message ->
        from_host message;
        ""

let host_write filename text =
  failed 0 "";
  try
    let channel = open_out_bin filename in
    output_string channel text;
    close_out channel
  with Sys_error message -> from_host message

let host_error () = !error
let host_error_text () = !error_text

let exists filename = Stdlib.Sys.file_exists filename && not (Stdlib.Sys.is_directory filename)
