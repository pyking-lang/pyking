(* The OCaml implementation of the names declared in fs_external.pyk.
   OCaml's own module name comes from this file's name, which is what
   the generated code refers to. It serves the OCaml target and, loaded
   as a plugin, the interpreter.

   Every standard-library module is written `Stdlib.`-qualified where a
   Pyking library could have a module of the same name: a Pyking module
   compiles to an OCaml module of that name, so a program importing the
   `sys`, `list` or `text` library alongside this one puts a module
   `Sys`, `List` or `Text` in the same directory, and an unqualified
   `Sys.file_exists` would resolve to *that* one.

   The last call's failure is kept as fs_external.pyk numbers it. `Unix`
   reports one with its errno, which says the kind exactly; OCaml's own
   channels report a Sys_error holding the system's message, `path: No
   such file or directory`, so there the kind is read from the message's
   end. `Unix` is linked already: the OCaml target links it, and the
   interpreter is built with it. *)

let error = ref 0
let error_text = ref ""

let failed kind text =
  error := kind;
  error_text := text

let ends_with text suffix =
  let n = Stdlib.String.length text and k = Stdlib.String.length suffix in
  n >= k && Stdlib.String.sub text (n - k) k = suffix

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
  let words =
    match Stdlib.String.rindex_opt message ':' with
    | Some at when kind <> 6 -> Stdlib.String.trim (Stdlib.String.sub message (at + 1) (Stdlib.String.length message - at - 1))
    | _ -> message
  in
  failed kind words

let from_unix code =
  (* Compared rather than matched: a match with a catch-all over a
     variant is the fragile match the OCaml target warns about. *)
  let kind =
    if code = Unix.ENOENT then 1
    else if code = Unix.EACCES || code = Unix.EPERM then 2
    else if code = Unix.EISDIR then 3
    else if code = Unix.EEXIST then 7
    else if code = Unix.ENOTDIR then 8
    else if code = Unix.ENOTEMPTY then 9
    else if code = Unix.EXDEV then 12
    else 6
  in
  failed kind (Unix.error_message code)

(* Runs `action`, keeping its failure; answers what it answered, or
   `otherwise` where it failed. *)
let attempt action otherwise =
  failed 0 "";
  try action () with
  | Unix.Unix_error (code, _, _) ->
      from_unix code;
      otherwise
  | Sys_error message ->
      from_host message;
      otherwise

let is_directory name = try (Unix.stat name).Unix.st_kind = Unix.S_DIR with Unix.Unix_error _ -> false

(* --- whole files --- *)

let host_read name =
  failed 0 "";
  (* A directory opens for reading, and only measuring it fails, with
     words that do not say why: so it is asked first. *)
  if is_directory name then (
    failed 3 "Is a directory";
    "")
  else
    match
      let channel = open_in_bin name in
      Fun.protect
        ~finally:(fun () -> close_in_noerr channel)
        (fun () -> really_input_string channel (in_channel_length channel))
    with
    | contents ->
        if Stdlib.String.is_valid_utf_8 contents then contents
        else (
          failed 4 "not UTF-8";
          "")
    | exception Sys_error message ->
        from_host message;
        ""

let put flags name text =
  attempt
    (fun () ->
      let channel = open_out_gen (Open_wronly :: Open_binary :: flags) 0o666 name in
      Fun.protect ~finally:(fun () -> close_out_noerr channel) (fun () ->
          output_string channel text;
          close_out channel))
    ()

let host_write name text = put [ Open_creat; Open_trunc ] name text
let host_append name text = put [ Open_creat; Open_append ] name text
let host_create_new name text = put [ Open_creat; Open_excl ] name text
let host_error () = !error
let host_error_text () = !error_text
let exists name = Stdlib.Sys.file_exists name && not (Stdlib.Sys.is_directory name)

(* --- what is at a path --- *)

let stat_size = ref 0
let stat_modified = ref 0
let stat_readonly = ref false

let host_stat name follow =
  match attempt (fun () -> Some (if follow then Unix.stat name else Unix.lstat name)) None with
  | None -> -1
  | Some found ->
      let kind =
        let k = found.Unix.st_kind in
        if k = Unix.S_LNK then 3 else if k = Unix.S_DIR then 2 else if k = Unix.S_REG then 1 else 4
      in
      stat_size := if kind = 2 then 0 else found.Unix.st_size;
      stat_modified := int_of_float found.Unix.st_mtime;
      stat_readonly := found.Unix.st_perm land 0o222 = 0;
      kind

let host_size () = !stat_size
let host_modified () = !stat_modified
let host_readonly () = !stat_readonly

(* --- directories --- *)

let entries = ref [||]

let host_list name =
  match attempt (fun () -> Some (Stdlib.Sys.readdir name)) None with
  | None ->
      entries := [||];
      -1
  | Some found ->
      entries := found;
      Stdlib.Array.length found

let host_entry i = !entries.(i)
let host_create_dir name = attempt (fun () -> Unix.mkdir name 0o777) ()
let host_remove_file name = attempt (fun () -> Unix.unlink name) ()
let host_remove_dir name = attempt (fun () -> Unix.rmdir name) ()
let host_rename source dest = attempt (fun () -> Unix.rename source dest) ()

let host_copy_file source dest =
  match attempt (fun () -> Some (open_in_bin source)) None with
  | None -> 1
  | Some reading ->
      Fun.protect
        ~finally:(fun () -> close_in_noerr reading)
        (fun () ->
          match attempt (fun () -> Some (open_out_bin dest)) None with
          | None -> 2
          | Some writing ->
              let block = Stdlib.Bytes.create 65536 in
              let rec copy () =
                let got = input reading block 0 (Stdlib.Bytes.length block) in
                if got > 0 then (
                  output writing block 0 got;
                  copy ())
              in
              if
                attempt
                  (fun () ->
                    copy ();
                    close_out writing;
                    true)
                  false
              then 0
              else (
                close_out_noerr writing;
                2))

let host_temp_dir () =
  let dir = Filename.get_temp_dir_name () in
  let rec trim d = if Stdlib.String.length d > 1 && ends_with d "/" then trim (Stdlib.String.sub d 0 (Stdlib.String.length d - 1)) else d in
  trim dir

(* A random name, claimed by making it, which fails where it is taken,
   until one is not. *)
let host_make_temp prefix dir =
  let state = Stdlib.Random.State.make_self_init () in
  let rec go tries =
    let name =
      Filename.concat (host_temp_dir ())
        (prefix ^ Printf.sprintf "%06x" (Stdlib.Random.State.bits state land 0xFFFFFF))
    in
    let made =
      attempt
        (fun () ->
          if dir then Unix.mkdir name 0o700
          else Unix.close (Unix.openfile name [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL ] 0o600);
          true)
        false
    in
    if made then name else if !error = 7 && tries < 100 then go (tries + 1) else ""
  in
  go 0

let host_canonical name = attempt (fun () -> Unix.realpath name) ""

let host_set_readonly name flag =
  attempt
    (fun () ->
      let mode = (Unix.stat name).Unix.st_perm in
      Unix.chmod name (if flag then mode land lnot 0o222 else mode lor 0o200))
    ()

let host_read_link name = attempt (fun () -> Unix.readlink name) ""
let host_symlink target link = attempt (fun () -> Unix.symlink target link) ()

(* --- open files ---

   A reader reads its channel a block of bytes at a time, and keeps what
   it has not yet given out in `pending`, from `start` on. Lines are
   found by their newline byte, which is never part of a longer UTF-8
   character, and each piece given out is checked to be UTF-8. *)

type opened = {
  reading : in_channel option;
  writing : out_channel option;
  mutable pending : string;
  mutable start : int;
  mutable ended : bool;
}

let table : (int, opened) Stdlib.Hashtbl.t = Stdlib.Hashtbl.create 8
let next_number = ref 1

let host_open name mode =
  failed 0 "";
  let made =
    attempt
      (fun () ->
        if mode = 0 then Some { reading = Some (open_in_bin name); writing = None; pending = ""; start = 0; ended = false }
        else
          let flags = if mode = 1 then [ Open_creat; Open_trunc ] else [ Open_creat; Open_append ] in
          let channel = open_out_gen (Open_wronly :: Open_binary :: flags) 0o666 name in
          Some { reading = None; writing = Some channel; pending = ""; start = 0; ended = false })
      None
  in
  match made with
  | None -> -1
  | Some found ->
      let number = !next_number in
      incr next_number;
      Stdlib.Hashtbl.replace table number found;
      number

let find number =
  match Stdlib.Hashtbl.find_opt table number with
  | Some found -> Some found
  | None ->
      failed 10 "the file is closed";
      None

let block = Stdlib.Bytes.create 65536

(* Reads one more block into `pending`; false at the end, or where
   reading fails, which `error` then says. *)
let fill found channel =
  if found.ended then false
  else
    match attempt (fun () -> input channel block 0 (Stdlib.Bytes.length block)) (-1) with
    | got when got <= 0 ->
        found.ended <- true;
        false
    | got ->
        found.pending <-
          Stdlib.String.sub found.pending found.start (Stdlib.String.length found.pending - found.start)
          ^ Stdlib.Bytes.sub_string block 0 got;
        found.start <- 0;
        true

let reader number =
  failed 0 "";
  match find number with
  | Some ({ reading = Some channel; _ } as found) -> Some (found, channel)
  | Some _ ->
      failed 6 "the file is not open for reading";
      None
  | None -> None

(* `text`, where it is UTF-8; "" and kind 4 where it is not. *)
let checked text =
  if Stdlib.String.is_valid_utf_8 text then text
  else (
    failed 4 "not UTF-8";
    "")

let host_read_line number =
  match reader number with
  | None -> ""
  | Some (found, channel) ->
      let rec newline () =
        match Stdlib.String.index_from_opt found.pending found.start '\n' with
        | Some at -> Some at
        | None -> if fill found channel then newline () else None
      in
      let at = newline () in
      if !error <> 0 then ""
      else if found.start >= Stdlib.String.length found.pending then (
        failed 11 "the end of the file";
        "")
      else
        let stop = match at with Some at -> at | None -> Stdlib.String.length found.pending in
        let line = Stdlib.String.sub found.pending found.start (stop - found.start) in
        found.start <- (match at with Some at -> at + 1 | None -> stop);
        let line = if ends_with line "\r" then Stdlib.String.sub line 0 (Stdlib.String.length line - 1) else line in
        checked line

(* Where the `count`th character from `start` ends, counting by the
   bytes that start a character; the end of `text` where it has fewer. *)
let after_characters text start count =
  let n = Stdlib.String.length text in
  let rec go k seen =
    if k >= n then n
    else if Char.code text.[k] land 0xC0 <> 0x80 then if seen = count then k else go (k + 1) (seen + 1)
    else go (k + 1) seen
  in
  go start 0

let host_read_chars number count =
  match reader number with
  | None -> ""
  | Some (found, channel) ->
      let rec enough () =
        let n = Stdlib.String.length found.pending in
        if count >= 0 && after_characters found.pending found.start count < n then ()
        else if fill found channel then enough ()
      in
      enough ();
      if !error <> 0 then ""
      else
        let stop = if count < 0 then Stdlib.String.length found.pending else after_characters found.pending found.start count in
        let text = Stdlib.String.sub found.pending found.start (stop - found.start) in
        found.start <- stop;
        checked text

let host_at_end number =
  failed 0 "";
  match find number with
  | Some ({ reading = Some channel; _ } as found) ->
      found.start >= Stdlib.String.length found.pending && not (fill found channel)
  | _ -> true

let host_write_to number text =
  failed 0 "";
  match find number with
  | Some { writing = Some channel; _ } -> attempt (fun () -> output_string channel text) ()
  | Some _ -> failed 6 "the file is not open for writing"
  | None -> ()

let host_flush number =
  failed 0 "";
  match find number with
  | Some { writing = Some channel; _ } -> attempt (fun () -> flush channel) ()
  | _ -> ()

let host_close number =
  failed 0 "";
  match find number with
  | None -> ()
  | Some found -> (
      Stdlib.Hashtbl.remove table number;
      match found with
      | { reading = Some channel; _ } -> close_in_noerr channel
      | { writing = Some channel; _ } -> attempt (fun () -> close_out channel) ()
      | _ -> ())
