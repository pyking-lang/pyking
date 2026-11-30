(** The interpreter: a resumable small-step machine that runs a Pyking
    program directly from the AST, instead of translating it to a host
    language. It runs the fragment typesystem.ml accepts, and pyk.ml
    type-checks before handing a program here -- that is the whole of
    the gate, so there is no second list of supported constructs to keep
    in step. Values are 32-bit signed integers, wrapping on overflow.
    This is the reference implementation of Pyking's runtime semantics.
    See docs/interpreter.md.

    Data structures:
      Runtime_error -- a runtime failure, with the source position.
      value -- what a Pyking expression evaluates to.
      env -- a persistent chain of frames.
      control -- what the machine does next.
      kont -- what to do with the value that is about to arrive.
      frame -- one Pyking call in progress.
      loop -- one `loop` in progress.
      runtime -- what a run never changes.
      state -- a machine state.
      host -- where print and debug go.

    Functions:
      run_program stmts host -- runs a whole program to completion.
      initial_state stmts host -- a machine about to run stmts.
      step state -- one small step.
      run state steps -- steps until the machine stops or steps run out.
      apply state callee args -- a function value called in a finished
        machine, which is how a host delivers an event.
      callback state info callee args -- the same, answering the value,
        for a host calling back during an external call.
      run_modules units host -- runs a program of several modules, each
        in a top level of its own, in dependency order.
      load_modules state units exports -- the same, into a machine
        already running.
      bind_imports state stmts exports -- an entry's imports, bound.
      with_host state host -- the machine with another host.
      eval_statement state stmt -- runs one statement in an existing
        machine's environment (for the REPL).
      start_modules units host / runner_step r -- a program of several
        modules as a runner, a top-level statement at a time (for a
        debugger).
      statement_at / call_depth / calls / own_bindings -- what a
        debugger reads of a machine.
      format_value value / display_value value -- formats a value as
        print emits it / as a value is shown. *)

open Lexer
open Syntax

(** A Pyking runtime error, with the source position. The machine never
    raises it -- a failing step produces a CFailed state holding one
    instead -- but the driver reports it like every other stage's. *)
exception Runtime_error of info * string

(** How the direct evaluator and the operator rules report a failure to
    their caller. Caught before it crosses `step`'s boundary and turned
    into a CFailed state. *)
exception Trap of info * string

(** How a host's `externals.call` says that the answer is not ready: the
    call waits, and the machine stops in a waiting state holding the
    number the host gave, until `resume` hands it the answer. Only a host
    that can come back later -- a page -- raises it. *)
exception Wait of int


module SMap = Map.Make (String)

let unsupported_message = "Construct is not supported"

(* --- integers ---

   A Pyking `Int` holds at least the signed 32-bit range; what a program
   may *write down* stops there (src/lexer.ml refuses a wider literal),
   but what arithmetic may *produce* is not bounded by the language --
   past that range the result is undefined (see PYKING.md, "Integers").
   So nothing here narrows a result: an Int is the host's own int, which
   is 63 bits natively and 32 under js_of_ocaml, and the two may
   therefore disagree about a program that overflows. Both are right,
   because the language promises nothing there. *)

(* --- values and environments --- *)

(** What a Pyking expression evaluates to. These hold no host objects:
    the representation has to survive the rewrite into Pyking. *)
type value =
  | VInt of int (* always within 32 signed bits *)
  | VFloat of float (* IEEE 754 binary64 *)
  | VString of string
  | VChar of int (* one Unicode code point *)
  | VBool of bool
  | VUnit (* `()`: what a statement, a print and a program produce *)
  | VList of value list
  | VTuple of value list
  | VClosure of string * string list * stmt list * env
      (* a function and the environment it was written in *)
  | VBuiltin of string (* one of Builtin.names, callable as a value *)
  | VHostFun of string * string
      (* <module>.<field> of an external module: a function the host
         implements in a target language, called through host.externals
         rather than by interpreting a body. *)
  | VUndefined of string (* a hoisted `def` whose definition has not run *)
  | VData of string * (string option * value) array
      (* a value of a datatype: its constructor, and each field with its
         name where it has one. A `mutable struct`'s fields are written in
         place, and the value is shared by every name holding it; no other
         datatype's ever are, so for them the sharing is never seen *)
  | VArray of value array
      (* an array: one store of elements, shared by every name holding
         it and written in place (PYKING.md, "Arrays") *)
  | VDynArray of dynarray
      (* a DynArray: an array that grows, shared by every name holding it
         (PYKING.md, "DynArrays") *)
  | VMutMap of mutmap
      (* a MutMap: a map from keys to values that keeps the order its keys
         were put in, shared by every name holding it (PYKING.md, "MutMaps") *)
  | VMap of mutmap
      (* a Map: a MutMap's storage that nothing writes once it is made, so
         the sharing is never seen (PYKING.md, "Maps") *)
  | VView of view
      (* a view of a run of an array's elements, which it shares
         (PYKING.md, "Slices") *)
  | VPtr of location
      (* a pointer: the place it points at (PYKING.md, "Pointers") *)

(** A persistent chain of frames: the names this frame introduces, and
    the frame outside it. A binding is a cell rather than a value, which
    is what lets a `var` be written to and a closure over the frame
    holding it see what was written -- the only two places anything here
    changes (`define` and `mutate`). *)
(* A DynArray's storage: `items` has room for at least `size` elements, and
   only the first `size` are its elements; the rest are never read, and a
   removed element's slot is cleared, so it holds nothing alive. *)
and dynarray = { mutable items : value array; mutable size : int }

(* A view: elements `offset` up to `offset + length` of `owner`. *)
and view = { owner : value array; offset : int; length : int }

(* Where a pointer points: a `var`'s cell, an element of an array (a
   view's is its array's), or a field of a mutable struct. Two pointers are
   equal when they name one place. *)
and location = LCell of value ref | LElem of value array * int | LField of (string option * value) array * int

(* A MutMap's storage: its entries in the order their keys were put in,
   `None` where one was removed; `index` finds a key's position, by the
   key's structure (a key is never a Float, a function or anything that
   changes, so OCaml's structural hash and equality are Pyking's);
   `version` counts insertions and removals, which a `for` over the MutMap
   watches. *)
and mutmap = {
  mutable entries : (value * value) option array;
  mutable used : int;
  mutable live : int;
  index : (value, int) Hashtbl.t;
  mutable version : int;
}

and env = { bindings : value ref SMap.t; parent : env option }

let unit_value = VUnit
let boolean b = VBool b

(* --- objects ---
   An object is a VData of its class's name holding every field it has,
   its parents' first, each by name, written in place: so a field is read,
   written, pointed at and printed as a mutable struct's is. What makes it an
   object is its class being in `classes`, which the program's own
   declarations fill before anything runs (`register_classes`). A method
   is a def named `Class.method`, taking `self` first; constructing one is
   a def `Class.__new__`, and setting up its fields `Class.__init__`, the
   parent's first. The closures are kept in `methods` once the class
   statement has run, so an object reaches its methods wherever it is,
   another module included (PYKING.md, "Classes and interfaces"). *)

(** What running a program needs to know of one class or interface. *)
type class_rt = {
  k_kind : class_kind;
  k_parent : string option;
  k_supers : string list; (* the parent, then the interfaces it names *)
  k_fields : string list; (* every field, its parents' first *)
  k_header : string list; (* what its constructor takes and a pattern matches *)
  k_own_header : string list; (* the header's fields that are its own *)
  k_private : string list; (* the header's fields written `private`, which printing writes as `_` *)
  k_bodies : string list; (* the methods it gives a body *)
}

(** Every class and interface the program declares, by name. *)
let classes : (string, class_rt) Hashtbl.t = Hashtbl.create 16

(** Every method body, constructor and field set-up, by its def's name. *)
let methods : (string, value) Hashtbl.t = Hashtbl.create 32

(** The text `show` gave each object printing is about to write, by its
    fields: worked out (it runs a method) before the printing starts. *)
let shown_texts : ((string option * value) array * string) list ref = ref []

(** Whether a VData of this name is an object. string -> bool *)
let is_object name = Hashtbl.mem classes name

(** Whether objects of class `name` are `target`s: the class itself, or a
    class or interface above it. string -> string -> bool *)
let rec is_a name target =
  name = target
  || match Hashtbl.find_opt classes name with
     | Some k -> List.exists (fun super -> is_a super target) k.k_supers
     | None -> false

(** The class whose body runs for `m` on an object of class `name`: a body
    in the class chain first, then a default of an interface, nearest
    first -- the order the checker found it in. string -> string -> string? *)
let resolve_method name m =
  let rec chain n =
    match Hashtbl.find_opt classes n with
    | Some k when List.mem m k.k_bodies -> Some n
    | Some { k_parent = Some p; _ } -> chain p
    | _ -> None
  in
  match chain name with
  | Some found -> Some found
  | None ->
      let rec breadth seen queue =
        match queue with
        | [] -> None
        | n :: rest when List.mem n seen -> breadth seen rest
        | n :: rest -> (
            match Hashtbl.find_opt classes n with
            | Some k when List.mem m k.k_bodies -> Some n
            | Some k -> breadth (n :: seen) (rest @ k.k_supers)
            | None -> breadth (n :: seen) rest)
      in
      breadth [] [ name ]

(** The operations objects are run by, which no program can name: making
    an object's fields, calling a method by the object's class, and
    calling a def of a class by its name. *)
let object_operations = [ "__object"; "__send"; "__invoke" ]

(** A symbol for a node built here, which no symbolized node has: one the
    call-free table never holds. () -> int *)
let next_built = ref (-1)

let built_sym () =
  let s = !next_built in
  decr next_built;
  s

(** Records every class and interface these statements declare. A
    parent declared further down is recorded first, so each class knows
    all of its fields. [stmt] -> () *)
let register_classes stmts =
  let decls = List.filter_map (function SClass (_, c, _) -> Some c | _ -> None) stmts in
  let rec add c =
    (
      let parent = Option.map (fun (ClassRef (_, _, n, _, _, _)) -> n) c.c_extends in
      (match parent with
      | Some p -> (match List.find_opt (fun d -> d.c_name = p) decls with Some d when d != c -> add d | _ -> ())
      | None -> ());
      let inherited = match parent with Some p -> (match Hashtbl.find_opt classes p with Some k -> k.k_fields | None -> []) | None -> [] in
      let header = List.map (fun (MemberField (_, n, _, _, _, _, _)) -> n) c.c_header in
      let own_header = List.filter (fun n -> not (List.mem n inherited)) header in
      let body = List.map (fun (MemberField (_, n, _, _, _, _, _)) -> n) c.c_fields in
      Hashtbl.replace classes c.c_name
        {
          k_kind = c.c_kind;
          k_parent = parent;
          k_supers = Option.to_list parent @ List.map (fun (ClassRef (_, _, n, _, _, _)) -> n) c.c_implements;
          k_fields = inherited @ own_header @ body;
          k_header = header;
          k_own_header = own_header;
          k_private =
            List.filter_map (fun (MemberField (_, n, _, _, _, p, _)) -> if p then Some n else None) c.c_header;
          k_bodies =
            List.filter_map (fun (MethodDecl (_, n, _, _, b, _, _, _)) -> if b = None then None else Some n) c.c_methods;
        })
  in
  List.iter add decls

(** The defs a class stands for: each method with a body as
    `Class.method(self, ...)`, and for a class its constructor and the
    def setting up its fields. info -> class_decl -> [stmt] *)
let class_defs info c =
  let var i n = EVar (i, n, built_sym ()) in
  let str i t = EString (i, t, built_sym ()) in
  let call i name args = ECall (i, var i name, List.map (fun a -> (None, a)) args, built_sym ()) in
  let param i n = Param (i, n, None, None, built_sym ()) in
  let def i name params body = SFunctionDef (i, name, List.map (param i) params, body, None, built_sym (), false, [], false) in
  let methods_ =
    List.filter_map
      (fun (MethodDecl (mi, n, params, _, body, _, _, _)) ->
        match body with
        | None -> None
        | Some body ->
            Some
              (SFunctionDef
                 ( mi,
                   c.c_name ^ "." ^ n,
                   param mi "self" :: List.map (fun (Param (pi, pn, pt, _, ps)) -> Param (pi, pn, pt, None, ps)) params,
                   body,
                   None,
                   built_sym (),
                   false,
                   [],
                   false )))
      c.c_methods
  in
  if c.c_kind = ClassInterface then methods_
  else
    let k = Hashtbl.find classes c.c_name in
    let header = k.k_header in
    let parent_init =
      match c.c_extends with
      | Some (ClassRef (ri, _, p, _, args, _)) ->
          [ SExprStmt (ri, call ri "__invoke" (str ri (p ^ ".__init__") :: var ri "self" :: arg_exprs args), built_sym ()) ]
      | None -> []
    in
    let set i n value = SSetField (i, var i "self", n, value, built_sym ()) in
    let own =
      List.map (fun n -> set info n (var info n)) k.k_own_header
      @ List.filter_map
          (fun (MemberField (fi, n, _, v, _, _, _)) -> Option.map (fun v -> set fi n v) v)
          c.c_fields
    in
    let init = def info (c.c_name ^ ".__init__") ("self" :: header) (parent_init @ own @ [ SExprStmt (info, ETuple (info, [], built_sym ()), built_sym ()) ]) in
    let made = "__self__" in
    let new_ =
      def info (c.c_name ^ ".__new__") header
        [
          SLet (info, TargetName (info, made, built_sym ()), call info "__object" [ str info c.c_name ], None, built_sym (), false, false);
          SExprStmt (info, call info "__invoke" (str info (c.c_name ^ ".__init__") :: var info made :: List.map (var info) header), built_sym ());
          SExprStmt (info, var info made, built_sym ());
        ]
    in
    (init :: new_ :: methods_)

(** The names of the defs a block's classes stand for. [stmt] -> [string] *)
let class_def_names stmts =
  List.concat_map
    (function
      | SClass (_, c, _) ->
          List.filter_map (fun (MethodDecl (_, n, _, _, b, _, _, _)) -> if b = None then None else Some (c.c_name ^ "." ^ n)) c.c_methods
          @ (if c.c_kind = ClassInterface then [] else [ c.c_name ^ ".__init__"; c.c_name ^ ".__new__" ])
      | _ -> [])
    stmts

(* --- formatting --- *)

let quote text = Builtin.quote_string text

(* What `display_value` walks: a value still to be written, or a literal
   piece of text already decided on, or the end of a value that holds
   others, which leaves the path printing is on. *)
type piece = Item of value | Text of string | Leave

(** What a pointer points at, now. location -> value *)
let read_location location =
  match location with
  | LCell r -> !r
  | LElem (a, i) -> a.(i)
  | LField (f, i) -> snd f.(i)

(** Writes what a pointer points at. location -> value -> () *)
let write_location location value =
  match location with
  | LCell r -> r := value
  | LElem (a, i) -> a.(i) <- value
  | LField (f, i) -> f.(i) <- (fst f.(i), value)

(** Formats a value as it appears inside a larger one, or as a
    prompt/debugger shows it: like format_value, but a string is quoted.
    Iterative, so nesting cannot overflow the host stack. An array or a
    struct met again inside itself -- a cycle, which only a `mutable struct`
    or an array can make -- prints as `...`; one that is only shared
    prints in full wherever it is (PYKING.md, "Mutable structs"). An
    object's private header field is written `_`, as `print` writes it,
    unless `full` -- what the prompt's echo and the debugger show, since
    they are for looking inside (PYKING.md, "Equality and printing").
    ?full:bool -> value -> string *)
let display_value ?(full = false) value =
  let out = Buffer.create 32 in
  (* The arrays and structs printing is inside of, innermost first. *)
  let path = ref [] in
  let store_of item =
    match item with
    | VArray elements -> Some (Obj.repr elements)
    | VDynArray v -> Some (Obj.repr v)
    | VMutMap d -> Some (Obj.repr d)
    | VView v -> Some (Obj.repr v.owner)
    (* A pointer is on the path as the store it points into. *)
    | VPtr (LCell r) -> Some (Obj.repr r)
    | VPtr (LElem (a, _)) -> Some (Obj.repr a)
    | VPtr (LField (f, _)) -> Some (Obj.repr f)
    | VData (_, fields) when Array.length fields > 0 -> Some (Obj.repr fields)
    | _ -> None
  in
  let rec go stack =
    match stack with
    | [] -> ()
    | Text text :: rest ->
        Buffer.add_string out text;
        go rest
    | Leave :: rest ->
        path := List.tl !path;
        go rest
    | Item item :: rest when (match store_of item with Some s -> List.memq s !path | None -> false) ->
        Buffer.add_string out "...";
        go rest
    | Item item :: rest -> (
        let commas elements closing =
          (* Each element, with ", " between them, then the closing
             bracket -- pushed so the walk meets them in order. *)
          let rec spread index elements =
            match elements with
            | [] -> [ Text closing ]
            | [ last ] -> Item last :: [ Text closing ]
            | one :: more -> Item one :: Text ", " :: spread (index + 1) more
          in
          spread 0 elements
        in
        match item with
        | VInt n ->
            Buffer.add_string out (string_of_int n);
            go rest
        | VFloat x ->
            Buffer.add_string out (Builtin.float_text x);
            go rest
        | VString text ->
            Buffer.add_string out (quote text);
            go rest
        | VChar c ->
            Buffer.add_string out (Builtin.quote_char c);
            go rest
        | VBool b ->
            Buffer.add_string out (if b then "true" else "false");
            go rest
        | VUnit ->
            Buffer.add_string out "()";
            go rest
        | VList elements ->
            Buffer.add_string out "[";
            go (commas elements "]" @ rest)
        | VArray elements ->
            (* Written as what makes one, so it is told from a list. *)
            Buffer.add_string out "array([";
            path := Obj.repr elements :: !path;
            go (commas (Array.to_list elements) "])" @ (Leave :: rest))
        | VDynArray v ->
            Buffer.add_string out "dynarray([";
            path := Obj.repr v :: !path;
            go (commas (Array.to_list (Array.sub v.items 0 v.size)) "])" @ (Leave :: rest))
        | VPtr location ->
            (* What it points at now, never an address: the same on every
               target. *)
            Buffer.add_string out "Ptr(";
            path := Option.get (store_of item) :: !path;
            go (Item (read_location location) :: Text ")" :: Leave :: rest)
        | VView v ->
            (* Its elements as they are now, marked as a view of them. *)
            Buffer.add_string out "view([";
            path := Obj.repr v.owner :: !path;
            go (commas (Array.to_list (Array.sub v.owner v.offset v.length)) "])" @ (Leave :: rest))
        | VMutMap d | VMap d ->
            (* Written as what makes one: the list of its entries. *)
            Buffer.add_string out (match item with VMap _ -> "map([" | _ -> "mutmap([");
            path := Obj.repr d :: !path;
            let entries =
              List.filter_map
                (fun e -> Option.map (fun (k, v) -> VTuple [ k; v ]) e)
                (Array.to_list (Array.sub d.entries 0 d.used))
            in
            go (commas entries "])" @ (Leave :: rest))
        | VTuple elements ->
            (* A singleton keeps the comma that tells it from a
               parenthesized value, exactly as the source form does. *)
            Buffer.add_string out "(";
            go
              (commas elements
                 (if List.length elements = 1 then ",)" else ")")
              @ rest)
        | VClosure (name, _, _, _) ->
            Buffer.add_string out (Printf.sprintf "<function %s>" name);
            go rest
        | VBuiltin name ->
            Buffer.add_string out (Printf.sprintf "<builtin %s>" name);
            go rest
        | VHostFun (module_, field) ->
            Buffer.add_string out (Printf.sprintf "<%s.%s>" module_ field);
            go rest
        | VData (name, fields) when is_object name -> (
            (* An object prints what its `show` says, or else as a struct
               does with its header's fields. *)
            match List.assq_opt fields !shown_texts with
            | Some text ->
                Buffer.add_string out text;
                go rest
            | None ->
                let k = Hashtbl.find classes name in
                let values =
                  List.filter_map
                    (fun h ->
                      if (not full) && List.mem h k.k_private then Some (Text "_")
                      else
                        Option.map (fun (_, v) -> Item v) (Array.find_opt (fun (label, _) -> label = Some h) fields))
                    k.k_header
                in
                (* A class of another module is named `module.Name` in the
                   program's table, and prints by its own name. *)
                let name = match String.rindex_opt name '.' with Some k -> String.sub name (k + 1) (String.length name - k - 1) | None -> name in
                if values = [] then (
                  Buffer.add_string out name;
                  go rest)
                else (
                  Buffer.add_string out (name ^ "(");
                  path := Obj.repr fields :: !path;
                  let rec spread = function
                    | [] -> [ Text ")" ]
                    | [ last ] -> [ last; Text ")" ]
                    | one :: more -> one :: Text ", " :: spread more
                  in
                  go (spread values @ (Leave :: rest))))
        | VData (name, [||]) ->
            Buffer.add_string out name;
            go rest
        | VData (name, fields) ->
            (* Every field, by position, as a constructor is written. *)
            Buffer.add_string out (name ^ "(");
            path := Obj.repr fields :: !path;
            go (commas (List.map snd (Array.to_list fields)) ")" @ (Leave :: rest))
        | VUndefined _ -> go rest)
  in
  go [ Item value ];
  Buffer.contents out

(** What a `for` or a comprehension walks: a String as the list of its
    Chars, anything else as itself. value -> value *)
let sequence_items value =
  match value with
  | VString text -> VList (List.map (fun c -> VChar c) (Builtin.code_points text))
  | VArray elements -> VList (Array.to_list elements)
  | VDynArray v -> VList (Array.to_list (Array.sub v.items 0 v.size))
  | VMutMap d | VMap d ->
      VList (List.filter_map (Option.map fst) (Array.to_list (Array.sub d.entries 0 d.used)))
  | VView v -> VList (Array.to_list (Array.sub v.owner v.offset v.length))
  | value -> value

(** Formats a value as print writes it (builtin.ml's rules): a
    string bare, everything else as display_value. value -> string *)
let format_value value =
  match value with
  | VString text -> text
  | VChar c -> Builtin.utf8 c
  | value -> display_value value

(** A value's type name, as Pyking spells it, for an error message.
    value -> string *)
let describe value =
  match value with
  | VInt _ -> "Int"
  | VFloat _ -> "Float"
  | VString _ -> "String"
  | VChar _ -> "Char"
  | VBool _ -> "Bool"
  | VUnit -> "()"
  | VList _ -> "a list"
  | VArray _ -> "an array"
  | VDynArray _ -> "a DynArray"
  | VMutMap _ -> "a MutMap"
  | VMap _ -> "a Map"
  | VView _ -> "a view"
  | VPtr _ -> "a pointer"
  | VTuple elements -> Printf.sprintf "a tuple of %d" (List.length elements)
  | VClosure _ | VBuiltin _ | VHostFun _ -> "a function"
  | VData (name, _) -> "a value built by '" ^ name ^ "'"
  | VUndefined _ -> "a value"

(* --- hosts --- *)

(** How a host reaches a module implemented in a target language: what
    one of its value exports is, and how to call one of its functions.
    Both take the module's name and the field's; `call` is handed
    first how to call back a Pyking function it was given. *)
type externals = {
  field : string -> string -> value;
  call : (value -> value list -> value) -> string -> string -> value list -> value;
}

type host = {
  (* Where `print` and `printsl` write: the program's own output, as
     text -- a line's newline is part of what `print` hands over, and
     `printsl` hands over none. *)
  write_out : string -> unit;
  (* Where `eprint`, `eprintsl` and `debug` write: the host's diagnostic
     channel, kept apart from what the program prints. *)
  write_err : string -> unit;
  (* A module implemented in a target language has no AST to interpret,
     so a host that cannot call into that language leaves this None and
     a program importing one is refused before it runs (docs/modules.md,
     "Running one"). The browser can: `iweb` interprets a program whose
     external modules are JavaScript. *)
  externals : externals option;
}

(** Writes text to standard error, at once. string -> () *)
let standard_error text =
  prerr_string text;
  flush stderr

(** Writes to standard output and standard error, and reaches no
    external module: nothing in a terminal can call a target language's
    own code. Each write is flushed, so the two interleave as they ran
    and a `printsl` prompt shows before a read. host *)
let console_host =
  {
    write_out = (fun text -> print_string text; flush stdout);
    write_err = standard_error;
    externals = None;
  }

(** A host that hands what the program writes, as text, to a function,
    and what it writes to standard error to another -- standard error
    itself unless one is given.
    externals? -> (string -> ())? -> (string -> ()) -> host *)
let callback_host ?externals ?error write =
  let write_err = match error with Some error -> error | None -> standard_error in
  { write_out = write; write_err; externals }

(* --- environments --- *)

(** env with name bound to value, as a new frame.
    env -> string -> value -> env *)
let extend env name value =
  { bindings = SMap.singleton name (ref value); parent = Some env }

(** env with a whole group of names bound at once, as a new frame.
    env -> [(string, value)] -> env *)
let extend_all env bindings =
  {
    bindings =
      List.fold_left
        (fun map (name, value) -> SMap.add name (ref value) map)
        SMap.empty bindings;
    parent = Some env;
  }

(** The cell name denotes in env, or None. Walks outward, so the
    innermost binding wins. env -> string -> value ref option *)
let rec cell env name =
  match SMap.find_opt name env.bindings with
  | Some found -> Some found
  | None -> (
      match env.parent with None -> None | Some parent -> cell parent name)

(** The value name denotes in env, or None. env -> string -> value option *)
let lookup env name = Option.map ( ! ) (cell env name)

(** Every name visible from env, as name -> value, innermost first.
    env -> [(string, value)] *)
let bindings_in_scope env =
  let rec go env seen =
    match env with
    | None -> seen
    | Some env ->
        let seen =
          SMap.fold
            (fun name held seen ->
              if List.mem_assoc name seen then seen else seen @ [ (name, !held) ])
            env.bindings seen
        in
        go env.parent seen
  in
  go (Some env) []

(** The environment a program starts in: the builtins, nothing else.
    () -> env *)
let top_level_env () =
  {
    bindings =
      List.fold_left
        (fun map name -> SMap.add name (ref (VBuiltin name)) map)
        SMap.empty (Builtin.names @ Builtin.member_names);
    parent = None;
  }

(** env with every def at the top of this block bound as a name
    (VUndefined, not yet a function; see PYKING.md, "Names and
    scoping"). [stmt] -> env -> env *)
let declare stmts env =
  register_classes stmts;
  match List.map fst (Analyses.block_functions stmts) @ class_def_names stmts with
  | [] -> env
  | functions ->
      {
        bindings =
          List.fold_left
            (fun map name -> SMap.add name (ref (VUndefined name)) map)
            SMap.empty functions;
        parent = Some env;
      }

(** The closure a def denotes, capturing env. stmt -> env -> value *)
let closure node env =
  match node with
  | SFunctionDef (_, name, params, body, _, _, _, _, _) ->
      VClosure (name, List.map (fun (Param (_, n, _, _, _)) -> n) params, body, env)
  | _ -> VUnit

(** Fills in the cell `declare` made for this def, with the closure it
    denotes here. The first of this module's two writes.
    env -> stmt -> env *)
let define env node =
  let name = match node with SFunctionDef (_, name, _, _, _, _, _, _, _) -> name | _ -> "" in
  match cell env name with
  (* A `def` whose name `declare` never saw: only reachable if a caller
     ran a statement without declaring its block first. *)
  | None -> extend env name (closure node env)
  | Some held ->
      held := closure node env;
      env

(** Writes value into the cell that holds name, and answers whether one
    did. The second of this module's two writes: a `var` is one cell, so
    a closure over the environment holding it sees what is written there
    afterwards. env -> string -> value -> bool *)
let mutate env name value =
  match cell env name with
  | None -> false
  | Some held ->
      held := value;
      true

(* --- control, continuations, frames, state --- *)

(** What the machine is in the middle of doing. *)
type control =
  | CEval of expr (* evaluate an expression *)
  | CStmt of stmt (* execute one statement *)
  | CApply of value (* hand a value to the continuation *)
  | CDone of value (* finished; nothing is pending *)
  | CFailed of info * string (* stopped on a runtime error *)
  | CWaiting of int * info (* an external call waits for the host's answer *)

(** What a comprehension is waiting for. *)
type want = WSequence | WTest | WElement

(** What to do with the value that is about to arrive. Each holds the
    rest of the chain, so pushing and popping are one allocation and no
    copying, and two states can share a tail -- which is what makes a
    paused state cheap to keep.

    Most of them also hold the env their remaining work runs in, and the
    machine restores it when the continuation is popped. That is the
    rule that keeps scopes straight: an expression is evaluated in the
    environment it is *written* in, whatever the value being delivered
    was computed in. `KSeq` is the single deliberate exception -- it
    adopts the environment it is handed, because that is exactly how a
    binding becomes visible to the statements after it. *)
type kont =
  | KSeq of stmt array * int * env * kont option
      (* run stmts from index onwards, then deliver the last one's value
         with exit_env restored. The index is what keeps a block from
         growing the continuation chain. *)
  | KBind of assign_target * env * kont option
  | KVarBind of string * env * kont option
  | KMutate of string * info * env * kont option
  | KSetArray of expr * expr * info * env * kont option
      (* an element write's array has arrived: its index, the value, the
         statement *)
  | KSetIndex of value * expr * info * env * kont option
      (* its index has arrived: the array, the value *)
  | KSetValue of value * int * info * env * kont option
      (* the value has arrived: the array and the checked index *)
  | KSetEntry of mutmap * value * env * kont option
  | KDerefTarget of expr * info * env * kont option
      (* a write through a pointer: the pointer has arrived; the value *)
  | KDerefWrite of location * env * kont option
      (* the value has arrived: the place to write it *)
      (* a MutMap write's value has arrived: the MutMap and the key *)
  | KSetOwner of string * expr * info * env * kont option
      (* a field write's struct has arrived: the field, the value, the
         statement *)
  | KSetField of value * string * info * env * kont option
      (* the value has arrived: the struct and the field *)
  | KBinaryLeft of expr * expr * env * kont option
  | KBinaryRight of expr * value * env * kont option
  | KCallee of expr * env * kont option
  | KArgument of expr * value * value list * expr list * env * kont option
  | KElement of expr * value list * expr list * env * kont option
  | KNegate of expr * env * kont option
  | KField of expr * env * kont option (* the value whose field is read *)
  | KScrutinee of stmt * env * kont option
  | KGuard of value * match_case list * stmt list * env * env * kont option
      (* a case's guard: the subject, the cases after this one, this
         case's body, the environment its pattern bound and the one the
         `match` is written in *)
  | KComprehend of
      expr
      * want
      * int
      * (int * value list * env) list
      * value list
      * env
      * env
      * kont option
      (* one value of a comprehension has arrived. The frames are the
         iteration in progress, innermost last; `done` is what has been
         collected so far; the two envs are where the awaited value is
         evaluated and where the whole comprehension was written. *)
  | KBranch of stmt * env * kont option
  | KChoose of expr * env * kont option
  | KLet of assign_target * expr * env * kont option
      (* a `let`'s value has arrived: the target it is bound to, the
         body, and the environment the `let` was written in *)
  | KDiscard of env * kont option
      (* throw the incoming value away and deliver unit instead: what an
         `if` with no `else` supplies. *)
  | KStartLoop of loop
  | KSequence of loop (* a `for`'s sequence *)
  | KTest of loop (* a `while`'s condition *)
  | KIterate of loop
      (* a turn of the body has produced its value: that value is the
         accumulator for the next turn. This replaces itself rather than
         stacking, which is what lets a loop run for ever in constant
         memory. *)
  | KJump of stmt * loop
      (* the value a `break`/`continue` carries has arrived: the loop
         ends worth it, or goes round with it as the accumulator *)
  | KReturnTo of frame

(** One Pyking call in progress. Pyking's call stack, held in the
    machine's own data rather than the host's. `frame_loops` is the
    caller's loop stack: a call enters with none of its own, since a
    `break` may not cross a `def`. *)
and frame = {
  frame_name : string;
  frame_info : info;
  frame_kont : kont option;
  frame_env : env;
  frame_parent : frame option;
  depth : int;
  frame_loops : loop option;
  frame_captured : env; (* the environment the callee was written in *)
}

(** One `loop` in progress: what a `break`/`continue` in its body needs
    in order to leave it or go round again. `accumulator` is what the
    current turn started with (a `break` yields exactly that), `loop_env`
    the environment the loop is written in -- where each turn binds the
    accumulator afresh -- and `loop_kont` where the loop's own value goes
    when it ends. *)
and loop = {
  loop_node : stmt;
  accumulator : value;
  loop_env : env;
  loop_kont : kont option;
  loop_parent : loop option;
  remaining : value list; (* what a `for` has left to walk *)
  walking : (value * int) option;
      (* an array or a DynArray a `for` walks, and the index of the next
         turn's element: read as each turn is reached, so a write to a
         later element is seen, and a DynArray is walked while the index is
         below its length as it is then (PYKING.md, "Arrays", "DynArrays");
         a MutMap's next entry, its keys in order *)
  walking_version : int;
      (* the version of the MutMap a `for` walks, when it started: an
         insertion or a removal during the walk is an error *)
}

(* Maximum Pyking call depth before the machine raises a runtime
   error. *)
let max_call_depth = 10_000

(** The part of a state that never changes while it runs: the host, the
    call-free symbol table (see `evaluate`), the depth limit, and how a
    machine the host calls back into is run to its end -- stepped here,
    unless a debugger said otherwise. *)
type runtime = {
  host : host;
  simple : IntSet.t;
  max_depth : int;
  drive : (state -> state) option;
}

(** A machine state: what it is doing, the environment, the pending
    continuation, the call stack, the run's settings, and the loops it
    is inside. A plain value; keeping one is how a debugger pauses. *)
and state = {
  control : control;
  env : env;
  kont : kont option;
  stack : frame option;
  runtime : runtime;
  loops : loop option;
}

(** A function called back by a host waited (see Wait): what a host's
    callback raises, with the number it waits on and the machine stopped
    there, which the host resumes once the answer has come. *)
exception Suspended of int * state

(** state with error in the control position; nothing else changed or
    unwound. state -> info -> string -> state *)
let failed state info message = { state with control = CFailed (info, message) }

(* --- the call-free fast path ---

   An expression containing no call can neither suspend nor reach the
   host, so the machine has nothing to gain from taking it apart one
   continuation at a time: it can be evaluated in one go. Which
   expressions those are is worked out once, before the program runs,
   and carried in `runtime.simple`.

   The recursion in `evaluate` is bounded by how deeply the *source*
   nests expressions, not by anything the program computes at run time,
   so it cannot be driven deep by a long-running program the way a
   recursive evaluator could. *)

(** Whether this subtree is free of calls, and the symbols of every
    expression in it that is. Walk.node -> IntSet.t -> (bool, IntSet.t) *)
let rec call_free_walk n found =
  match n with
  | Walk.NExpr (ECall _ | EMethod _ | ESuper _) ->
      ( false,
        List.fold_left
          (fun found child -> snd (call_free_walk child found))
          found (Walk.children n) )
  | Walk.NExpr (EConstruct (_, _, name, _, _)) when is_object name ->
      (false, List.fold_left (fun found child -> snd (call_free_walk child found)) found (Walk.children n))
  | Walk.NExpr (ELambda (_, _, body, _) as lambda) ->
      (* Building a closure calls nothing, whatever its body holds -- the
         body runs when the lambda is applied, not here. Its symbols are
         still collected, since the body is stepped later. *)
      let found = snd (call_free_walk (Walk.NExpr body) found) in
      (true, IntSet.add (expr_sym lambda) found)
  | n ->
      let free, found =
        List.fold_left
          (fun (free, found) child ->
            let child_free, found = call_free_walk child found in
            (free && child_free, found))
          (true, found) (Walk.children n)
      in
      let found =
        match n with
        | Walk.NExpr e when free -> IntSet.add (expr_sym e) found
        | _ -> found
      in
      (free, found)

(** The symbols of every expression in a program that contains no call.
    [stmt] -> IntSet.t *)
let call_free_symbols stmts =
  register_classes stmts;
  List.fold_left
    (fun found s -> snd (call_free_walk (Walk.NStmt s) found))
    IntSet.empty stmts

(* --- operators ---

   What each operator does. The rule takes the two values and gives back
   a value, or None when the operator does not apply to them -- which,
   after type checking, only a program that reached the machine another
   way can manage. The table is deliberately shaped like
   Typesystem's: the same operators, with what they *compute* here
   beside what they *accept* there. *)

(* A rule that fails for a reason of its own -- a division by zero, an
   index outside its list, a negative exponent or shift -- has no node to
   hand, so it raises with this and `apply_binary` puts the real position
   in. A rule given operands it does not take answers None instead, and
   lets the operand message below do the reporting. *)
let divide_info = { file = "<division>"; row1 = 0; col1 = 0; row2 = 0; col2 = 0 }

(** The pointer to a place, given the values naming it: an array's or a
    view's element (the index checked), a mutable struct's field, or what a
    pointer points at. expr -> [value] -> value *)
let address_of place parts =
  match (place, parts) with
  | EIndex _, [ VArray a; VInt i ] ->
      if i < 0 || i >= Array.length a then
        raise
          (Trap
             ( divide_info,
               Printf.sprintf "the index %d is outside an array of %d element%s" i (Array.length a)
                 (if Array.length a = 1 then "" else "s") ));
      VPtr (LElem (a, i))
  | EIndex _, [ VView v; VInt i ] ->
      if i < 0 || i >= v.length then
        raise
          (Trap
             ( divide_info,
               Printf.sprintf "the index %d is outside a view of %d element%s" i v.length
                 (if v.length = 1 then "" else "s") ));
      VPtr (LElem (v.owner, v.offset + i))
  | EField (_, _, field, _), [ VData (_, fields) ] -> (
      let rec find k =
        if k >= Array.length fields then raise (Trap (divide_info, Printf.sprintf "no field '%s'" field))
        else if fst fields.(k) = Some field then VPtr (LField (fields, k))
        else find (k + 1)
      in
      find 0)
  | EDeref _, [ (VPtr _ as p) ] -> p
  | _ -> raise (Trap (divide_info, "'&' takes the address of a place"))


(** Raises the error an index outside an array is, before anything reads
    or writes there. value array -> int -> () *)
let check_array_index elements i =
  let n = Array.length elements in
  if i < 0 || i >= n then
    raise
      (Trap
         ( divide_info,
           Printf.sprintf "the index %d is outside an array of %d element%s" i n
             (if n = 1 then "" else "s") ))

(** Raises the error an index outside a DynArray is. dynarray -> int -> () *)
let check_dynarray_index v i =
  if i < 0 || i >= v.size then
    raise
      (Trap
         ( divide_info,
           Printf.sprintf "the index %d is outside a DynArray of %d element%s" i v.size
             (if v.size = 1 then "" else "s") ))

(** A DynArray with room for one more element, its storage doubled where it
    is full. dynarray -> () *)
let grow v =
  if v.size = Array.length v.items then (
    let items = Array.make (max 4 (2 * v.size)) VUnit in
    Array.blit v.items 0 items 0 v.size;
    v.items <- items)

(** Raises the error an index outside a view is. view -> int -> () *)
let check_view_index v i =
  if i < 0 || i >= v.length then
    raise
      (Trap
         ( divide_info,
           Printf.sprintf "the index %d is outside a view of %d element%s" i v.length
             (if v.length = 1 then "" else "s") ))

(** `seq[low:high]`: a copy of the run, of seq's own kind -- a view's is
    an array. The bounds are checked: 0 <= low <= high <= its length,
    `high` the length where it was left out (PYKING.md, "Slices").
    value -> int -> int option -> value *)
let slice_value seq low high =
  let length, what =
    match seq with
    | VList items -> (List.length items, "a list")
    | VString text -> (Builtin.utf8_length text, "a String")
    | VArray a -> (Array.length a, "an array")
    | VDynArray v -> (v.size, "a DynArray")
    | VView v -> (v.length, "a view")
    | _ -> (0, "a value")
  in
  let high = Option.value high ~default:length in
  if low < 0 || low > high || high > length then
    raise
      (Trap
         ( divide_info,
           Printf.sprintf "the slice %d:%d is outside %s of %d element%s" low high what length
             (if length = 1 then "" else "s") ));
  match seq with
  | VList items -> VList (List.filteri (fun i _ -> i >= low && i < high) items)
  | VString text -> VString (Builtin.utf8_sub text low high)
  | VArray a -> VArray (Array.sub a low (high - low))
  | VDynArray v -> let items = Array.sub v.items low (high - low) in VDynArray { items; size = high - low }
  | VView v -> VArray (Array.sub v.owner (v.offset + low) (high - low))
  | other -> other

(* --- MutMaps --- *)

(** A new MutMap with no entries. () -> mutmap *)
let new_mutmap () = { entries = [||]; used = 0; live = 0; index = Hashtbl.create 8; version = 0 }

(** The entries of a MutMap, in order. mutmap -> [(value * value)] *)
let mutmap_entries d =
  let rec go i out =
    if i < 0 then out else go (i - 1) (match d.entries.(i) with Some e -> e :: out | None -> out)
  in
  go (d.used - 1) []

(** d with every entry in a store just big enough, the removed ones
    gone and every position renumbered. mutmap -> () *)
let compact d =
  let live = mutmap_entries d in
  let entries = Array.make (max 8 (2 * List.length live)) None in
  Hashtbl.reset d.index;
  List.iteri
    (fun i (k, v) ->
      entries.(i) <- Some (k, v);
      Hashtbl.replace d.index k i)
    live;
  d.entries <- entries;
  d.used <- List.length live

(** Puts an entry in a MutMap, or replaces the value of the one its key
    has, which keeps its place. mutmap -> value -> value -> () *)
let mutmap_set d key value =
  match Hashtbl.find_opt d.index key with
  | Some i -> d.entries.(i) <- Some (key, value)
  | None ->
      if d.used = Array.length d.entries then compact d;
      if d.used = Array.length d.entries then (
        let entries = Array.make (2 * Array.length d.entries) None in
        Array.blit d.entries 0 entries 0 d.used;
        d.entries <- entries);
      d.entries.(d.used) <- Some (key, value);
      Hashtbl.replace d.index key d.used;
      d.used <- d.used + 1;
      d.live <- d.live + 1;
      d.version <- d.version + 1

(** A key's value, or None where the MutMap has no entry for it.
    mutmap -> value -> value option *)
let mutmap_find d key =
  match Hashtbl.find_opt d.index key with
  | Some i -> Option.map snd d.entries.(i)
  | None -> None

(** Takes a key's entry out of a MutMap, answering its value, or None
    where it had none. mutmap -> value -> value option *)
let mutmap_take d key =
  match Hashtbl.find_opt d.index key with
  | Some i ->
      let value = Option.map snd d.entries.(i) in
      d.entries.(i) <- None;
      Hashtbl.remove d.index key;
      d.live <- d.live - 1;
      d.version <- d.version + 1;
      value
  | None -> None

(** Raises the error a size no array can have is: a negative one, or one
    larger than the host can hold -- checked before anything is
    allocated. int -> () *)
let check_array_size n =
  if n < 0 then
    raise (Trap (divide_info, Printf.sprintf "an array's size is never negative, and this one is %d" n))
  else if n > Sys.max_array_length then
    raise (Trap (divide_info, Printf.sprintf "an array of %d elements is more than this machine can hold" n))

let arith op float_op left right =
  match (left, right) with
  | VInt a, VInt b -> Some (VInt (op a b))
  | VFloat a, VFloat b -> Some (VFloat (float_op a b))
  | _ -> None

(* Every Float comparison unwraps to two floats first. OCaml's
   polymorphic `=` on a value that holds one is `compare`, which reports
   two NaNs equal; the primitive on two floats is IEEE's, which does
   not. *)
let compare_with op float_op left right =
  match (left, right) with
  | VInt a, VInt b | VChar a, VChar b -> Some (boolean (op a b))
  | VFloat a, VFloat b -> Some (boolean (float_op a b))
  | _ -> None

(** Integer division, truncating toward zero. Division by zero is a
    Pyking error rather than a crash: `step` is total
    (docs/interpreter.md). value -> value -> value option *)
let divide left right =
  match (left, right) with
  | VInt _, VInt 0 -> raise (Trap (divide_info, "division by zero"))
  | VInt a, VInt b ->
      let quotient = abs a / abs b in
      Some (VInt (if a < 0 = (b < 0) then quotient else -quotient))
  (* Float division never traps: dividing by zero is an infinity or a
     NaN, which is IEEE's own answer (PYKING.md, "Floats"). *)
  | VFloat a, VFloat b -> Some (VFloat (a /. b))
  | _ -> None

let concat left right =
  match (left, right) with
  | VString a, VString b -> Some (VString (a ^ b))
  | VList a, VList b -> Some (VList (a @ b))
  | _ -> None

(** Whether two values are equal, part by part (PYKING.md, "Comparison
    operators"): scalars by value -- a Float by IEEE's rule, so two NaNs
    are not equal and the two zeros are -- lists and tuples element by
    element, datatypes by constructor and then field by field. The
    checker lets nothing else reach it. None for two values `==` does not
    compare. value -> value -> bool option *)
let rec equal_parts left right =
  match (left, right) with
  | VInt a, VInt b -> Some (a = b)
  | VFloat a, VFloat b -> Some (a = b)
  | VString a, VString b -> Some (a = b)
  | VChar a, VChar b -> Some (a = b)
  | VBool a, VBool b -> Some (a = b)
  | VUnit, VUnit -> Some true
  | VList a, VList b | VTuple a, VTuple b ->
      if List.length a <> List.length b then Some false else all_equal a b
  | VPtr p, VPtr q ->
      (* One place: the same cell, or the same slot of the same store. *)
      Some
        (match (p, q) with
        | LCell r, LCell s -> r == s
        | LElem (a, i), LElem (b, j) -> a == b && i = j
        | LField (f, i), LField (g, j) -> f == g && i = j
        | _ -> false)
  | VData (c, a), VData (d, b) ->
      if c <> d || Array.length a <> Array.length b then Some false
      else all_equal (List.map snd (Array.to_list a)) (List.map snd (Array.to_list b))
  | VMap a, VMap b ->
      (* The same keys, each with an equal value, in whatever order
         (PYKING.md, "Maps"). *)
      if a.live <> b.live then Some false
      else
        List.fold_left
          (fun answer (k, v) ->
            match answer with
            | Some true -> ( match mutmap_find b k with Some w -> equal_parts v w | None -> Some false)
            | other -> other)
          (Some true) (mutmap_entries a)
  | _ -> None

and all_equal a b =
  List.fold_left2
    (fun answer x y -> match answer with Some true -> equal_parts x y | other -> other)
    (Some true) a b

let equals left right = Option.map boolean (equal_parts left right)

let not_equals left right =
  match equals left right with
  | Some (VBool b) -> Some (boolean (not b))
  | other -> other

(** The remainder, truncating toward zero as `/` does, so that
    `a == (a / b) * b + a % b`; OCaml's `mod` is exactly that. A Float
    remainder is IEEE's fmod. value -> value -> value option *)
let remainder left right =
  match (left, right) with
  | VInt _, VInt 0 -> raise (Trap (divide_info, "division by zero"))
  | VInt a, VInt b -> Some (VInt (a mod b))
  | VFloat a, VFloat b -> Some (VFloat (Float.rem a b))
  | _ -> None

(** `^`: an Int raised to an Int at least 0 by repeated squaring, a
    Float to a Float by IEEE's pow. A negative Int exponent has no Int
    answer. value -> value -> value option *)
let power left right =
  match (left, right) with
  | VInt _, VInt b when b < 0 ->
      raise
        (Trap
           ( divide_info,
             Printf.sprintf
               "an Int raised to %d: an Int power is an Int, so the \
                exponent is at least 0"
               b ))
  | VInt a, VInt b ->
      let rec go base exponent acc =
        if exponent = 0 then acc
        else
          go (base * base) (exponent / 2)
            (if exponent mod 2 = 1 then acc * base else acc)
      in
      Some (VInt (go a b 1))
  | VFloat a, VFloat b -> Some (VFloat (Float.pow a b))
  | _ -> None

let bitwise op left right =
  match (left, right) with VInt a, VInt b -> Some (VInt (op a b)) | _ -> None

(** A shift by a count from 0 up. Past the host's width the bits are all
    gone: a left shift is 0, and a right one keeps only the sign.
    bool -> value -> value -> value option *)
let shift left_shift left right =
  match (left, right) with
  | VInt _, VInt n when n < 0 ->
      raise (Trap (divide_info, Printf.sprintf "a shift by %d: the count is at least 0" n))
  | VInt a, VInt n ->
      let width = Sys.int_size in
      Some
        (VInt
           (if left_shift then if n >= width then 0 else a lsl n
            else if n >= width then if a < 0 then -1 else 0
            else a asr n))
  | _ -> None

(** Element i of an array, or the error an index outside it is: checked
    on every target (PYKING.md, "Arrays"). value array -> int -> value *)
let array_element elements i =
  check_array_index elements i;
  elements.(i)

(** `xs[i]`: element i of a list, counting from 0. An index outside the
    list is a Pyking error rather than a crash. value -> value -> value option *)
let element left right =
  match (left, right) with
  | VList items, VInt i ->
      let n = List.length items in
      if i < 0 || i >= n then
        raise
          (Trap
             ( divide_info,
               Printf.sprintf "the index %d is outside a list of %d element%s" i n
                 (if n = 1 then "" else "s") ))
      else Some (List.nth items i)
  | VArray elements, VInt i -> Some (array_element elements i)
  | VDynArray v, VInt i ->
      check_dynarray_index v i;
      Some v.items.(i)
  | VView v, VInt i ->
      check_view_index v i;
      Some v.owner.(v.offset + i)
  | (VMutMap d | VMap d), key -> (
      match mutmap_find d key with
      | Some value -> Some value
      | None ->
          raise
            (Trap
               ( divide_info,
                 Printf.sprintf "the %s has no key %s"
                   (match left with VMap _ -> "Map" | _ -> "MutMap")
                   (display_value key) )))
  | VString text, VInt i -> (
      (* The character is found by walking to it, so reading a String
         by index costs the index rather than the whole String listed. *)
      match Builtin.code_point_at text i with
      | Some code -> Some (VChar code)
      | None ->
          let n = Builtin.utf8_length text in
          raise
            (Trap
               ( divide_info,
                 Printf.sprintf "the index %d is outside a String of %d character%s" i n
                   (if n = 1 then "" else "s") )))
  | _ -> None

(** An operator's spelling and what it computes, or None for an
    expression that is not one.
    expr -> (string, value -> value -> value option) option *)
let operator_rule e =
  match e with
  (* `+` on two Strings or two lists is an EConcat by the time it runs
     (elaborate.ml); one the checker left open until later -- a REPL
     entry's lambda, decided by the next entry -- joins here too. *)
  | EAdd _ ->
      Some
        ( "+",
          fun left right ->
            match arith (fun a b -> a + b) (fun a b -> a +. b) left right with
            | Some value -> Some value
            | None -> concat left right )
  | EConcat _ -> Some ("+", concat)
  | ESub _ -> Some ("-", arith (fun a b -> a - b) (fun a b -> a -. b))
  | EMul _ -> Some ("*", arith (fun a b -> a * b) (fun a b -> a *. b))
  | EDiv _ -> Some ("/", divide)
  | ELessThan _ ->
      Some ("<", compare_with (fun a b -> a < b) (fun a b -> a < b))
  | ELessThanEq _ ->
      Some ("<=", compare_with (fun a b -> a <= b) (fun a b -> a <= b))
  | EGreatThan _ ->
      Some (">", compare_with (fun a b -> a > b) (fun a b -> a > b))
  | EGreatThanEq _ ->
      Some (">=", compare_with (fun a b -> a >= b) (fun a b -> a >= b))
  | EEq _ -> Some ("==", equals)
  | EIndex _ -> Some ("[]", element)
  | EBinary (_, op, _, _, _) ->
      let rule =
        match op with
        | BMod -> remainder
        | BPow -> power
        | BNeq | BBoolXor -> not_equals
        | BBitAnd _ -> bitwise ( land )
        | BBitOr _ -> bitwise ( lor )
        | BXor -> bitwise ( lxor )
        | BShiftLeft -> shift true
        | BShiftRight -> shift false
        (* Short-circuit: never applied to two values, since the machine
           takes them as the `if` they mean (`as_choice`). *)
        | BAnd _ | BOr _ -> fun _ _ -> None
      in
      Some (binop_text op, rule)
  | _ -> None

(** The two operands of a binary operator application.
    expr -> (expr, expr) option *)
let binary_operands e =
  match e with
  | EAdd (_, left, right, _)
  | EConcat (_, left, right, _)
  | ESub (_, left, right, _)
  | EMul (_, left, right, _)
  | EDiv (_, left, right, _)
  | ELessThan (_, left, right, _)
  | ELessThanEq (_, left, right, _)
  | EGreatThan (_, left, right, _)
  | EGreatThanEq (_, left, right, _)
  | EEq (_, left, right, _)
  | EBinary (_, _, left, right, _)
  | EIndex (_, left, right, _) ->
      Some (left, right)
  | _ -> None

(** `a and b` and `a or b` on Bools as the `if` they mean, so the right
    operand runs only where it decides the answer; None for any other
    expression. expr -> expr option *)
let as_choice e =
  match e with
  | EBinary (i, BAnd _, l, r, s) -> Some (EIf (i, l, r, EBool (i, false, 0), s))
  | EBinary (i, BOr _, l, r, s) -> Some (EIf (i, l, EBool (i, true, 0), r, s))
  | _ -> None

(** The value of one binary operator application. Raises Trap for
    operands the operator does not accept. expr -> value -> value -> value *)
let apply_binary node left right =
  match operator_rule node with
  | None -> raise (Trap (expr_info node, unsupported_message))
  | Some (spelling, rule) -> (
      let answer =
        try rule left right
        with Trap (_, message) -> raise (Trap (expr_info node, message))
      in
      match answer with
      | Some value -> value
      | None ->
          raise
            (Trap
               ( expr_info node,
                 Printf.sprintf "`%s` cannot be applied to %s and %s" spelling
                   (describe left) (describe right) )))

(** The value of a unary operator application. Raises Trap for an
    operand the operator does not accept. expr -> value -> value *)
let apply_unary node operand =
  match (node, operand) with
  | ENeg _, VInt a -> VInt (-a)
  | ENeg _, VFloat a -> VFloat (-.a)
  | EUnary (_, UNot _, _, _), VBool b -> VBool (not b)
  | EUnary (_, UBitNot _, _, _), VInt a -> VInt (lnot a)
  | _ ->
      let spelling = match node with EUnary (_, op, _, _) -> unop_text op | _ -> "-" in
      raise
        (Trap
           ( expr_info node,
             Printf.sprintf "`%s` cannot be applied to %s" spelling (describe operand) ))

(* --- builtins --- *)

(** `range` builds a *list*: Pyking has lists and no lazy-sequence type,
    and the checker says so. int -> int -> int -> info -> value *)
let range_list start stop step info =
  if step = 0 then raise (Trap (info, "'range' step must not be zero"));
  let rec go n out =
    if (step > 0 && n >= stop) || (step < 0 && n <= stop) then List.rev out
    else go (n + step) (VInt n :: out)
  in
  VList (go start [])

(* --- copying (PYKING.md, "Copying") --- *)

(** `copy(v)`: a new outermost store holding what v's holds. A datatype's
    value is copied too, which no one can tell from v itself unless it
    is a mutable struct or an object. value -> value *)
let shallow_copy v =
  match v with
  | VArray a -> VArray (Array.copy a)
  | VDynArray d -> VDynArray { items = Array.copy d.items; size = d.size }
  | VMutMap m -> VMutMap { m with entries = Array.copy m.entries; index = Hashtbl.copy m.index; version = 0 }
  | VView w -> VView { w with owner = Array.copy w.owner }
  | VData (name, fields) -> VData (name, Array.copy fields)
  | v -> v

(** `deepcopy(v)`: a value equal to v that shares nothing writable with
    it. Each store met -- an array, a DynArray, a MutMap or a Map, a
    datatype's fields -- is copied once: met again, its copy is used, so
    what v shares, and its cycles, its copy shares too. Functions are
    shared; a pointer stops the copy, since the place it points at is
    not part of the value (the checker refuses what it can see of this).
    The table of copies is keyed by identity, bucketed by a hash of what
    each store held, which the copy never changes. info -> value -> value *)
let deep_copy info v =
  let copies : (int, (Obj.t * value) list) Hashtbl.t = Hashtbl.create 64 in
  let known key =
    match Hashtbl.find_opt copies (Hashtbl.hash key) with
    | Some bucket -> List.assq_opt key bucket
    | None -> None
  in
  let remember key copy =
    let h = Hashtbl.hash key in
    let bucket = Option.value ~default:[] (Hashtbl.find_opt copies h) in
    Hashtbl.replace copies h ((key, copy) :: bucket)
  in
  let rec go v =
    match v with
    | VList items -> VList (List.map go items)
    | VTuple items -> VTuple (List.map go items)
    | VArray a -> VArray (array a)
    | VData (name, fields) -> (
        let key = Obj.repr fields in
        match known key with
        | Some copy -> copy
        | None ->
            let made = Array.copy fields in
            let copy = VData (name, made) in
            remember key copy;
            Array.iteri (fun i (n, x) -> made.(i) <- (n, go x)) fields;
            copy)
    | VDynArray d -> (
        let key = Obj.repr d in
        match known key with
        | Some copy -> copy
        | None ->
            let made = { items = Array.copy d.items; size = d.size } in
            let copy = VDynArray made in
            remember key copy;
            for i = 0 to d.size - 1 do
              made.items.(i) <- go d.items.(i)
            done;
            copy)
    | VMutMap m -> (
        let key = Obj.repr m in
        match known key with
        | Some copy -> copy
        | None ->
            let made = table m in
            let copy = VMutMap made in
            remember key copy;
            fill m made;
            copy)
    | VMap m -> (
        let key = Obj.repr m in
        match known key with
        | Some copy -> copy
        | None ->
            let made = table m in
            let copy = VMap made in
            remember key copy;
            fill m made;
            copy)
    | VView w -> VView { w with owner = array w.owner }
    | VPtr _ -> raise (Trap (info, "deepcopy met a pointer, which cannot be deep-copied: the place it points at is not part of the value"))
    | v -> v
  and array a =
    let key = Obj.repr a in
    match known key with
    | Some (VArray copy) -> copy
    | _ ->
        let made = Array.copy a in
        remember key (VArray made);
        Array.iteri (fun i x -> made.(i) <- go x) a;
        made
  and table m = { m with entries = Array.copy m.entries; index = Hashtbl.copy m.index; version = 0 }
  and fill m made =
    Array.iteri
      (fun i entry -> match entry with Some (k, x) -> made.entries.(i) <- Some (k, go x) | None -> ())
      m.entries
  in
  go v

(** Applies one of Builtin.names. print crosses the host boundary
    through host; the rest are pure.
    string -> [value] -> info -> host -> value *)
let apply_builtin name args info host =
  match (name, args) with
  | name, _ when Builtin.crosses_host name ->
      let text =
        String.concat " " (List.map format_value args)
        ^ if Builtin.ends_line name then "\n" else ""
      in
      if Builtin.writes_error name then host.write_err text
      else host.write_out text;
      unit_value
  | "string", [ value ] -> VString (format_value value)
  (* The conversions answer a default where there is no right answer,
     by the rules builtin.ml states. *)
  | "int", [ VInt n ] -> VInt n
  | "int", [ VFloat x ] -> VInt (Builtin.truncate_float x)
  | "int", [ VBool b ] -> VInt (if b then 1 else 0)
  | "int", [ VChar c ] -> VInt c
  | "int", [ VString text ] ->
      VInt (Option.value (Builtin.parse_int text) ~default:0)
  | "float", [ VInt n ] -> VFloat (float_of_int n)
  | "float", [ VFloat x ] -> VFloat x
  | "float", [ VBool b ] -> VFloat (if b then 1.0 else 0.0)
  | "float", [ VChar c ] -> VFloat (float_of_int c)
  | "float", [ VString text ] ->
      VFloat (Option.value (Builtin.parse_float text) ~default:Float.nan)
  | "bool", [ VBool b ] -> VBool b
  | "bool", [ VInt n ] -> VBool (n = 1)
  | "bool", [ VFloat x ] -> VBool (x = 1.0)
  | "bool", [ VString text ] -> VBool (text = "true")
  | "bool", [ VChar c ] -> VBool (c <> 0)
  | "char", [ VInt n ] -> VChar (Builtin.char_of_int n)
  | "char", [ VString text ] -> VChar (Builtin.char_of_string text)
  | "char", [ VChar c ] -> VChar c
  | "len", [ VString text ] -> VInt (Builtin.utf8_length text)
  | "len", [ VList elements ] -> VInt (List.length elements)
  | "len", [ VArray elements ] -> VInt (Array.length elements)
  | "__object", [ VString name ] ->
      (* An object of this class, every field still to be set up. *)
      let k = Hashtbl.find classes name in
      VData (name, Array.of_list (List.map (fun f -> (Some f, VUnit)) k.k_fields))
  | "copy", [ v ] -> shallow_copy v
  | "deepcopy", [ v ] -> deep_copy info v
  | "same", [ VArray a; VArray b ] -> VBool (a == b)
  | "same", [ VData (_, a); VData (_, b) ] -> VBool (a == b)
  | "same", [ VDynArray a; VDynArray b ] -> VBool (a == b)
  | "len", [ VDynArray v ] -> VInt v.size
  | "empty__dynarray", [] -> VDynArray { items = [||]; size = 0 }
  | "list__dynarray", [ VList items ] ->
      let items = Array.of_list items in
      VDynArray { items; size = Array.length items }
  | "push", [ VDynArray v; x ] ->
      grow v;
      v.items.(v.size) <- x;
      v.size <- v.size + 1;
      VUnit
  | "pop", [ VDynArray v ] ->
      if v.size = 0 then raise (Trap (divide_info, "pop from an empty DynArray"));
      v.size <- v.size - 1;
      let last = v.items.(v.size) in
      v.items.(v.size) <- VUnit;
      last
  | "insert", [ VDynArray v; VInt i; x ] ->
      if i < 0 || i > v.size then
        raise
          (Trap
             ( divide_info,
               Printf.sprintf "insert's index %d is outside 0 to %d, the DynArray's length" i v.size ));
      grow v;
      Array.blit v.items i v.items (i + 1) (v.size - i);
      v.items.(i) <- x;
      v.size <- v.size + 1;
      VUnit
  | "remove", [ VDynArray v; VInt i ] ->
      check_dynarray_index v i;
      let taken = v.items.(i) in
      Array.blit v.items (i + 1) v.items i (v.size - i - 1);
      v.size <- v.size - 1;
      v.items.(v.size) <- VUnit;
      taken
  | "clear", [ VDynArray v ] ->
      Array.fill v.items 0 v.size VUnit;
      v.size <- 0;
      VUnit
  | "len", [ (VMutMap d | VMap d) ] -> VInt d.live
  | "panic", [ VString message ] -> raise (Trap (divide_info, message))
  | "len", [ VView v ] -> VInt v.length
  | "same", [ VView a; VView b ] -> VBool (a == b)
  | "view", [ seq; VInt i; VInt j ] -> (
      let owner, offset, length =
        match seq with
        | VArray a -> (a, 0, Array.length a)
        | VView v -> (v.owner, v.offset, v.length)
        | _ -> ([||], 0, 0)
      in
      if i < 0 || i > j || j > length then
        raise
          (Trap
             ( divide_info,
               Printf.sprintf "the view %d:%d is outside %s of %d element%s" i j
                 (match seq with VView _ -> "a view" | _ -> "an array")
                 length (if length = 1 then "" else "s") ));
      VView { owner; offset = offset + i; length = j - i })
  | "copy_into", [ dst; src ] ->
      let run value =
        match value with
        | VArray a -> (a, 0, Array.length a)
        | VView v -> (v.owner, v.offset, v.length)
        | _ -> ([||], 0, 0)
      in
      let da, doff, dlen = run dst and sa, soff, slen = run src in
      if slen > dlen then
        raise
          (Trap
             ( divide_info,
               Printf.sprintf "copy_into copies %d element%s into %d" slen
                 (if slen = 1 then "" else "s") dlen ));
      (* Array.blit is memmove: right where the two overlap. *)
      Array.blit sa soff da doff slen;
      VUnit
  | "same", [ VMutMap a; VMutMap b ] -> VBool (a == b)
  | "empty__mutmap", [] -> VMutMap (new_mutmap ())
  | "empty__map", [] -> VMap (new_mutmap ())
  | "list__map", [ VList pairs ] ->
      let d = new_mutmap () in
      List.iter (function VTuple [ k; v ] -> mutmap_set d k v | _ -> ()) pairs;
      VMap d
  | "list__mutmap", [ VList pairs ] ->
      (* A key written twice keeps its first place and its last value. *)
      let d = new_mutmap () in
      List.iter (function VTuple [ k; v ] -> mutmap_set d k v | _ -> ()) pairs;
      VMutMap d
  | "remove", [ VMutMap d; key ] -> (
      match mutmap_take d key with
      | Some value -> value
      | None -> raise (Trap (divide_info, Printf.sprintf "the MutMap has no key %s to remove" (display_value key))))
  | "discard", [ VMutMap d; key ] ->
      ignore (mutmap_take d key);
      VUnit
  | "get", [ (VMutMap d | VMap d); key; default ] -> (
      match mutmap_find d key with Some value -> value | None -> default)
  | "has", [ (VMutMap d | VMap d); key ] -> VBool (mutmap_find d key <> None)
  | "keys", [ (VMutMap d | VMap d) ] -> VList (List.map fst (mutmap_entries d))
  | "values", [ (VMutMap d | VMap d) ] -> VList (List.map snd (mutmap_entries d))
  | "items", [ (VMutMap d | VMap d) ] -> VList (List.map (fun (k, v) -> VTuple [ k; v ]) (mutmap_entries d))
  | "clear", [ VMutMap d ] ->
      d.entries <- [||];
      d.used <- 0;
      d.live <- 0;
      Hashtbl.reset d.index;
      d.version <- d.version + 1;
      VUnit
  | "list__array", [ VList items ] -> VArray (Array.of_list items)
  | "fill__array", [ VInt n; value ] ->
      check_array_size n;
      VArray (Array.make n value)
  | "range", [ VInt stop ] -> range_list 0 stop 1 info
  | "range", [ VInt start; VInt stop ] -> range_list start stop 1 info
  | "range", [ VInt start; VInt stop; VInt step ] ->
      range_list start stop step info
  | _ ->
      raise
        (Trap
           ( info,
             Printf.sprintf "'%s' cannot be applied to (%s)" name
               (String.concat ", " (List.map describe args)) ))

(* --- matching --- *)

(** A list pattern against a list's items: the prefix from the front,
    the suffix from the back, and the rest marker whatever is left over.
    Without a rest marker the length must be exact.
    env -> [pattern] -> list_rest option -> [pattern] -> [value]
    -> env option *)
let rec match_list env prefix rest suffix items =
  let count = List.length items in
  let taken, middle, fits =
    match rest with
    | None ->
        if count <> List.length prefix then ([], [], false)
        else (items, [], true)
    | Some _ ->
        if count < List.length prefix + List.length suffix then ([], [], false)
        else
          let front = List.filteri (fun i _ -> i < List.length prefix) items in
          let back =
            List.filteri (fun i _ -> i >= count - List.length suffix) items
          in
          let middle =
            List.filteri
              (fun i _ ->
                i >= List.length prefix && i < count - List.length suffix)
              items
          in
          if suffix = [] then (front, middle, true)
          else (front @ back, middle, true)
  in
  if not fits then None
  else
    let rec walk env patterns values =
      match (patterns, values) with
      | [], _ | _, [] -> Some env
      | pattern :: patterns, item :: values -> (
          match match_pattern env pattern item with
          | None -> None
          | Some env -> walk env patterns values)
    in
    match walk env (prefix @ suffix) taken with
    | None -> None
    | Some env -> (
        match rest with
        | Some (ListRest (_, Some name, _)) ->
            Some (extend env name (VList middle))
        | _ -> Some env)

(** The environment a pattern binds when it matches value, or None when
    it does not. Nothing here evaluates, so matching can neither suspend
    nor fail at run time -- a pattern that cannot match simply says so.
    env -> pattern -> value -> env option *)
and match_pattern env pattern value =
  match (pattern, value) with
  | PWildcard _, _ -> Some env
  | PCapture (_, name, _), _ -> Some (extend env name value)
  | PInt (_, wanted, _), VInt got -> if wanted = got then Some env else None
  | PString (_, wanted, _), VString got ->
      if wanted = got then Some env else None
  | PChar (_, wanted, _), VChar got -> if wanted = got then Some env else None
  | PBool (_, wanted, _), VBool got -> if wanted = got then Some env else None
  | PTuple (_, elements, _), VTuple parts
    when List.length elements = List.length parts ->
      List.fold_left2
        (fun env element part ->
          match env with
          | None -> None
          | Some env -> match_pattern env element part)
        (Some env) elements parts
  | PText (_, prefix, name, suffix, _), VString text ->
      let starts =
        String.length text >= String.length prefix
        && String.sub text 0 (String.length prefix) = prefix
      in
      let ends =
        String.length text >= String.length suffix
        && String.sub text
             (String.length text - String.length suffix)
             (String.length suffix)
           = suffix
      in
      if
        String.length text < String.length prefix + String.length suffix
        || (not starts) || not ends
      then None
      else
        let middle =
          String.sub text (String.length prefix)
            (String.length text - String.length suffix - String.length prefix)
        in
        (match name with
        | None -> Some env
        | Some name -> Some (extend env name (VString middle)))
  | PList (_, prefix, rest, suffix, _), VList items ->
      match_list env prefix rest suffix items
  | PConstructor (_, _, name, patterns, _, _), VData (built, fields) when is_object name ->
      (* An object of that class or one below it, its header's fields
         read as they are now. *)
      if not (is_a built name) then None
      else
        let k = Hashtbl.find classes name in
        let read h = match Array.find_opt (fun (label, _) -> label = Some h) fields with Some (_, v) -> v | None -> VUnit in
        if List.length patterns <> List.length k.k_header then None
        else
          List.fold_left2
            (fun env one h -> match env with None -> None | Some env -> match_pattern env one (read h))
            (Some env) patterns k.k_header
  | PTyped (_, bound, t, _), VData (built, _) when is_object built ->
      let target = match t with TCon (_, n, _, _) -> n | _ -> "" in
      if is_a built target then Some (extend env bound value) else None
  | PConstructor (_, _, name, patterns, _, _), VData (built, fields)
    when name = built && List.length patterns = Array.length fields ->
      (* A `mutable struct`'s fields are read as they are now. *)
      List.fold_left2
        (fun env one (_, part) ->
          match env with None -> None | Some env -> match_pattern env one part)
        (Some env) patterns (Array.to_list fields)
  | POr (_, alternatives, _), _ ->
      List.fold_left
        (fun found one ->
          match found with
          | Some _ -> found
          | None -> match_pattern env one value)
        None alternatives
  | PAs (_, inner, name, _), _ -> (
      match match_pattern env inner value with
      | None -> None
      | Some env -> Some (extend env name value))
  | _ -> None

(** The value of a named field. Raises Trap where the value has no such
    field, which only a program that reached the machine unchecked can
    manage. info -> value -> string -> value *)
let field_of info value name =
  match value with
  | VData (_, fields) -> (
      match Array.find_opt (fun (label, _) -> label = Some name) fields with
      | Some (_, v) -> v
      | None ->
          raise
            (Trap
               (info, Printf.sprintf "%s has no field '%s'" (describe value) name)))
  | _ ->
      raise
        (Trap (info, Printf.sprintf "%s has no field '%s'" (describe value) name))

(** env with every name in an assignment target bound to its part of
    value. Raises Trap if a destructuring target does not fit the value
    it was given. env -> assign_target -> value -> env *)
let rec bind_target env target value =
  match target with
  | TargetName (_, name, _) -> extend env name value
  | TargetTuple (info, elements, _) -> (
      match value with
      | VTuple parts when List.length parts = List.length elements ->
          List.fold_left2
            (fun env element part -> bind_target env element part)
            env elements parts
      | _ ->
          raise
            (Trap
               ( info,
                 Printf.sprintf
                   "this binding takes %d values apart, but it was given %s"
                   (List.length elements) (describe value) )))

(* --- evaluating a call-free expression in one go --- *)

(** A call-free expression's value, computed directly (only called for
    an expression in `runtime.simple`). expr -> env -> value *)
let rec evaluate e env =
  match e with
  | EInt (_, value, _) -> VInt value
  | EFloat (_, value, _) -> VFloat value
  | EString (_, value, _) -> VString value
  | EChar (_, value, _) -> VChar value
  | EBool (_, value, _) -> boolean value
  | EQualified (info, module_, name, _) -> (
      (* A public name of an imported module, bound under its qualified
         spelling when this module's environment was built, so the
         lookup is the one below. *)
      match lookup env (Printf.sprintf "%s.%s" module_ name) with
      | None ->
          raise
            (Trap
               ( info,
                 Printf.sprintf "unbound name '%s.%s'" module_ name ))
      | Some value -> value)
  | EVar (info, name, _) -> (
      match lookup env name with
      | None -> raise (Trap (info, Printf.sprintf "unbound name '%s'" name))
      (* In scope -- its `def` is in this block -- but the definition has
         not run yet, which is a different mistake from naming something
         that does not exist, and worth saying so. *)
      | Some (VUndefined _) ->
          raise
            (Trap
               ( info,
                 Printf.sprintf
                   "'%s' is in scope, but its 'def' has not run yet" name ))
      | Some value -> value)
  | ETuple (_, elements, _) ->
      VTuple (List.map (fun element -> evaluate element env) elements)
  | EList (_, elements, _) ->
      VList (List.map (fun element -> evaluate element env) elements)
  | EConstruct (_, _, name, args, _) ->
      VData (name, Array.of_list (List.map (fun (label, a) -> (label, evaluate a env)) args))
  | EAddr (info, place, _) -> (
      match place with
      | EVar (_, name, _) -> (
          match cell env name with
          | Some r -> VPtr (LCell r)
          | None -> raise (Trap (info, Printf.sprintf "unbound name '%s'" name)))
      | EIndex (_, owner, index, _) -> address_of place [ evaluate owner env; evaluate index env ]
      | EField (_, owner, _, _) | EDeref (_, owner, _) -> address_of place [ evaluate owner env ]
      | _ -> raise (Trap (info, "'&' takes the address of a place")))
  | EDeref (info, pointer, _) -> (
      match evaluate pointer env with
      | VPtr location -> read_location location
      | _ -> raise (Trap (info, "only a pointer is read through")))
  | ESlice (_, seq, low, high, _) -> (
      let seq = evaluate seq env in
      let bound b = match b with Some e -> (match evaluate e env with VInt n -> Some n | _ -> None) | None -> None in
      let low = Option.value (bound low) ~default:0 in
      slice_value seq low (bound high))
  | EField (info, record, name, _) -> field_of info (evaluate record env) name
  | EUpcast (_, inner, _, _) -> evaluate inner env
  | EListComp (_, element, clauses, _) ->
      VList
        (List.map
           (fun inner -> evaluate element inner)
           (comprehension_envs clauses env))
  | ELambda (_, params, body, _) ->
      (* The body is one expression, so the closure holds the one
         statement that supplies it -- `VClosure` is then applied by the
         machinery every other function goes through. *)
      VClosure
        ( "lambda",
          List.map (fun (Param (_, n, _, _, _)) -> n) params,
          [ SExprStmt (expr_info body, body, 0) ],
          env )
  | ENeg (_, operand, _) | EUnary (_, _, operand, _) -> apply_unary e (evaluate operand env)
  | EBinary (_, (BAnd _ | BOr _), _, _, _) -> evaluate (Option.get (as_choice e)) env
  | ELet (_, target, _, value, body, _) ->
      evaluate body (bind_target env target (evaluate value env))
  | EIf (_, cond, then_expr, else_expr, _) -> (
      (* Only the branch that is chosen is evaluated, here as in the
         machine: an `if` expression chooses, it does not compute both
         and pick. *)
      match evaluate cond env with
      | VBool true -> evaluate then_expr env
      | VBool false -> evaluate else_expr env
      | other ->
          raise
            (Trap
               ( expr_info cond,
                 Printf.sprintf
                   "the condition of an 'if' must be Bool, not %s"
                   (describe other) )))
  | e -> (
      match binary_operands e with
      | Some (left, right) ->
          let left = evaluate left env in
          let right = evaluate right env in
          apply_binary e left right
      | None -> raise (Trap (expr_info e, unsupported_message)))

(** Every environment a comprehension's clauses produce, in order. Used
    only where the whole comprehension is call-free, so nothing here can
    suspend or print. [comp_clause] -> env -> [env] *)
and comprehension_envs clauses env =
  match clauses with
  | [] -> [ env ]
  | CompFor (info, pattern, sequence, _) :: rest -> (
      match sequence_items (evaluate sequence env) with
      | VList items ->
          List.concat_map
            (fun item ->
              match match_pattern env pattern item with
              | None -> []
              | Some inner -> comprehension_envs rest inner)
            items
      | other ->
          raise
            (Trap
               ( info,
                 Printf.sprintf "a comprehension walks a list or a String, not %s"
                   (describe other) )))
  | CompIf (info, condition, _) :: rest -> (
      match evaluate condition env with
      | VBool true -> comprehension_envs rest env
      | VBool false -> []
      | other ->
          raise
            (Trap
               ( info,
                 Printf.sprintf
                   "the condition of a comprehension must be Bool, not %s"
                   (describe other) )))

(* --- the machine --- *)

(** Enters a block: declares its defs, then runs its statements in
    order, delivering the last one's value to rest.
    state -> [stmt] -> env -> kont option -> state *)
let enter_block state stmts env rest =
  {
    state with
    control = CApply unit_value;
    env = declare stmts env;
    kont = Some (KSeq (Array.of_list stmts, 0, env, rest));
  }

(** Ends loop with value: the loop's own value, delivered where the loop
    statement stood. state -> loop -> value -> state *)
let leave state loop value =
  {
    state with
    control = CApply value;
    env = loop.loop_env;
    kont = loop.loop_kont;
    loops = loop.loop_parent;
  }

(** The loop has run out of turns, so it is worth the accumulator it
    stopped with. state -> loop -> state *)
let finish state loop = leave state loop loop.accumulator

(** The iteration clause a loop was written with.
    loop -> loop_iter option *)
let loop_iterate loop =
  match loop.loop_node with
  | SLoop (_, _, _, _, iterate, _, _) -> iterate
  | _ -> None

(** The accumulator target a loop was written with.
    loop -> assign_target option *)
let loop_target loop =
  match loop.loop_node with
  | SLoop (_, target, _, _, _, _, _) -> target
  | _ -> None

(** The body a loop was written with. loop -> [stmt] *)
let loop_body loop =
  match loop.loop_node with SLoop (_, _, _, _, _, body, _) -> body | _ -> []

(** Starts a turn of loop's body, with the accumulator bound afresh. The
    body's value goes to KIterate, which comes back here -- so a turn
    costs no continuation chain, however many turns there are.
    state -> loop -> state *)
let turn state loop =
  match
    try
      let env =
        match loop_target loop with
        | None -> loop.loop_env
        | Some target -> bind_target loop.loop_env target loop.accumulator
      in
      Ok env
    with Trap (info, message) -> Error (info, message)
  with
  | Error (info, message) -> failed state info message
  | Ok env ->
      let env, loop =
        match (loop_iterate loop, loop.walking, loop.remaining) with
        | Some (ForIn (_, name_target, _, _)), Some (elements, i), _ ->
            let name = loop_name name_target in
            let item =
              match elements with
              | VArray a -> a.(i)
              | VDynArray v -> v.items.(i)
              | VView v -> v.owner.(v.offset + i)
              | VMutMap d -> (match d.entries.(i) with Some (k, _) -> k | None -> VUnit)
              | other -> other
            in
            (extend env name item, { loop with walking = Some (elements, i + 1) })
        (* Each turn binds the element afresh, and the loop keeps what is
           left for the next one. *)
        | Some (ForIn (_, name_target, _, _)), None, first :: rest ->
            let name = loop_name name_target in
            (extend env name first, { loop with remaining = rest })
        | _ -> (env, loop)
      in
      enter_block { state with loops = Some loop } (loop_body loop) env
        (Some (KIterate loop))

(** Decides whether the loop takes another turn, and starts it. A `for`
    takes the next item, a `while` asks its condition, and a bare `loop:`
    goes round unconditionally. state -> loop -> state *)
let begin_turn state loop =
  match loop_iterate loop with
  | Some (ForIn _) -> (
      match loop.walking with
      | Some (VMutMap d, i) ->
          (* Checked at every advance, the last included (FCR-F4). *)
          if d.version <> loop.walking_version then
            failed state
              (match loop_iterate loop with Some it -> loop_iter_info it | None -> divide_info)
              "the MutMap changed while a for loop was reading it"
          else
            let rec next i = if i < d.used && d.entries.(i) = None then next (i + 1) else i in
            let i = next i in
            if i >= d.used then finish state loop else turn state { loop with walking = Some (VMutMap d, i) }
      | Some (elements, i) ->
          let length =
            match elements with VArray a -> Array.length a | VDynArray v -> v.size | VView v -> v.length | _ -> 0
          in
          if i >= length then finish state loop else turn state loop
      | None -> if loop.remaining = [] then finish state loop else turn state loop)
  | Some (WhileTest (_, condition, _)) -> (
      (* The condition can ask about the accumulator, so it is evaluated
         where the accumulator is bound. *)
      match
        try
          Ok
            (match loop_target loop with
            | None -> loop.loop_env
            | Some target ->
                bind_target loop.loop_env target loop.accumulator)
        with Trap (info, message) -> Error (info, message)
      with
      | Error (info, message) -> failed state info message
      | Ok env ->
          {
            state with
            control = CEval condition;
            env;
            kont = Some (KTest loop);
            loops = loop.loop_parent;
          })
  | None -> turn state loop

(** The first thing a loop needs: a `for`'s sequence, evaluated once
    before any turn. state -> loop -> state *)
let start_loop state loop =
  match loop_iterate loop with
  | Some (ForIn (_, _, sequence, _)) ->
      {
        state with
        control = CEval sequence;
        env = loop.loop_env;
        kont = Some (KSequence loop);
        loops = loop.loop_parent;
      }
  | _ -> begin_turn state loop

(** Whether these are values no object with `show` can be inside: then
    printing needs nothing worked out first. [value] -> bool *)
let no_show args =
  if Hashtbl.length classes = 0 then true
  else
    (* A mutable struct or an array may hold itself: each is looked into once. *)
    let seen = ref [] in
    let rec has = function
      | VData (_, fields) when List.memq (Obj.repr fields) !seen -> false
      | VData (name, fields) ->
          seen := Obj.repr fields :: !seen;
          (is_object name && resolve_method name "show" <> None) || Array.exists (fun (_, v) -> has v) fields
      | VList vs | VTuple vs -> List.exists has vs
      | VArray a when List.memq (Obj.repr a) !seen -> false
      | VArray a ->
          seen := Obj.repr a :: !seen;
          Array.exists has a
      | _ -> false
    in
    not (List.exists has args)

(** Applies callee (a builtin or closure) to args.
    state -> expr -> value -> [value] -> env -> kont option -> state *)
let rec call state call_node callee args env rest =
  let info = expr_info call_node in
  (* A builtin's own failure has no node of its own: it is the call's. *)
  let at where = if where == divide_info then info else where in
  match callee with
  | VBuiltin (("init__array_init" | "unfold__array_init") as name) -> (
      (* The generated forms call a Pyking function once per element, in
         index order and never for n = 0, each in a machine of its own
         as a host's callback is (PYKING.md, "Arrays"). *)
      match
        try
          match (name, args) with
          | "init__array_init", [ VInt n; f ] ->
              check_array_size n;
              Ok (VArray (Array.init n (fun i -> callback state info f [ VInt i ])))
          | "unfold__array_init", [ VInt n; seed; f ] ->
              check_array_size n;
              let state_now = ref seed in
              Ok
                (VArray
                   (Array.init n (fun _ ->
                        match callback state info f [ !state_now ] with
                        | VTuple [ element; next ] ->
                            state_now := next;
                            element
                        | other ->
                            raise
                              (Trap
                                 ( info,
                                   Printf.sprintf
                                     "an unfolding array's function answers an \
                                      element and the next seed, not %s"
                                     (describe other) )))))
          | _ -> Error (info, Printf.sprintf "'%s' cannot be applied to (%s)" name
                              (String.concat ", " (List.map describe args)))
        with
        | Trap (where, message) -> Error (at where, message)
        | Runtime_error (where, message) -> Error (where, message)
      with
      | Error (info, message) -> failed state info message
      | Ok value -> { state with control = CApply value; env; kont = rest })
  | VBuiltin "__send" -> (
      (* A method, found by the class of the object it is called on. *)
      match args with
      | VString m :: (VData (cls, _) as obj) :: more -> (
          match Option.bind (resolve_method cls m) (fun owner -> Hashtbl.find_opt methods (owner ^ "." ^ m)) with
          | Some closure -> call state call_node closure (obj :: more) env rest
          | None -> failed state info (Printf.sprintf "%s has no method '%s'" cls m))
      | _ -> failed state info "a method is called on an object")
  | VBuiltin "__invoke" -> (
      match args with
      | VString key :: more -> (
          match Hashtbl.find_opt methods key with
          | Some closure -> call state call_node closure more env rest
          | None -> failed state info (Printf.sprintf "'%s' has not run yet" key))
      | _ -> failed state info "a class's def is called by its name")
  | VBuiltin (("print" | "printsl" | "eprint" | "eprintsl" | "string" | "debug") as name) when not (no_show args) -> (
      (* An object whose class has `show` prints what it says, which is a
         method to run: each is worked out first, then printing starts. *)
      match
        try
          let texts = shown_for state info args in
          Ok
            (Fun.protect
               ~finally:(fun () -> shown_texts := [])
               (fun () ->
                 shown_texts := texts;
                 apply_builtin name args info state.runtime.host))
        with
        | Trap (where, message) -> Error (at where, message)
        | Runtime_error (where, message) -> Error (where, message)
      with
      | Error (info, message) -> failed state info message
      | Ok value -> { state with control = CApply value; env; kont = rest })
  | VBuiltin name -> (
      match
        try Ok (apply_builtin name args info state.runtime.host)
        with Trap (where, message) -> Error (at where, message)
      with
      | Error (info, message) -> failed state info message
      | Ok value -> { state with control = CApply value; env; kont = rest })
  | VHostFun (module_, field) -> (
      (* A function an external module implements: there is no body to
         interpret, so the host runs it and answers with a value. Only a
         host that can reach the target language has one, and a program
         importing such a module is refused before it runs otherwise. *)
      match state.runtime.host.externals with
      | None ->
          failed state info
            (Printf.sprintf
               "'%s.%s' is implemented in a target language, which this host \
                cannot call"
               module_ field)
      | Some externals -> (
          match
            try Ok (Ok (externals.call (callback state info) module_ field args))
            with
            (* The host answers later: the machine waits here. *)
            | Wait id -> Ok (Error id)
            (* A refusal the host made itself is written nowhere in the
               program, so it is reported at the call. *)
            | Trap (where, message) when where.file = "<host>" -> Error (info, message)
            | Trap (info, message) | Runtime_error (info, message) ->
                Error (info, message)
            (* A function the external called back waited, which only a
               callback the host makes on its own can do: here the
               external is waiting for its answer now. *)
            | Suspended _ ->
                Error
                  ( info,
                    Printf.sprintf
                      "a function '%s.%s' called back waited for the page, which only a \
                       function the page calls on its own may do"
                      module_ field )
          with
          | Error (info, message) -> failed state info message
          | Ok (Ok value) -> { state with control = CApply value; env; kont = rest }
          | Ok (Error id) -> { state with control = CWaiting (id, info); env; kont = rest }))
  | VClosure (name, params, body, captured) ->
      if List.length args <> List.length params then
        failed state info
          (Printf.sprintf "'%s' takes %d argument%s, but %d %s given" name
             (List.length params)
             (if List.length params = 1 then "" else "s")
             (List.length args)
             (if List.length args = 1 then "was" else "were"))
      else
        let depth =
          (match state.stack with None -> 0 | Some frame -> frame.depth) + 1
        in
        if depth > state.runtime.max_depth then
          failed state info
            (Printf.sprintf
               "maximum call depth of %d exceeded; this is what a recursion \
                that never ends looks like"
               state.runtime.max_depth)
        else
          let frame =
            {
              frame_name = name;
              frame_info = info;
              frame_kont = rest;
              frame_env = env;
              frame_parent = state.stack;
              depth;
              frame_loops = state.loops;
              frame_captured = captured;
            }
          in
          let call_env = extend_all captured (List.combine params args) in
          (* The frame is pushed here; `KReturnTo` is what pops it, and
             what puts the caller's own environment, continuation and
             loops back when the call produces its value. The callee runs
             inside none of the caller's loops, which is the same thing
             parser.ml says statically about a `break`. *)
          enter_block
            {
              state with
              control = CApply unit_value;
              stack = Some frame;
              loops = None;
            }
            body call_env (Some (KReturnTo frame))
  | callee ->
      failed state info
        (Printf.sprintf "this call applies %s, which is not a function"
           (describe callee))

(** The text `show` gives each object inside these values whose class has
    it, each run in a machine of its own as a callback is.
    state -> info -> [value] -> [((string option * value) array * string)] *)
and shown_for state info args =
  let found = ref [] in
  let rec walk seen v =
    match v with
    | VData (name, fields) when List.memq (Obj.repr fields) seen -> ignore name
    | VData (name, fields) ->
        (if is_object name && not (List.mem_assq fields !found) then
           match Option.bind (resolve_method name "show") (fun owner -> Hashtbl.find_opt methods (owner ^ ".show")) with
           | Some closure -> (
               match callback state info closure [ v ] with
               | VString text -> found := (fields, text) :: !found
               | _ -> ())
           | None -> ());
        Array.iter (fun (_, x) -> walk (Obj.repr fields :: seen) x) fields
    | VList vs | VTuple vs -> List.iter (walk seen) vs
    | VArray a when List.memq (Obj.repr a) seen -> ()
    | VArray a -> Array.iter (walk (Obj.repr a :: seen)) a
    | _ -> ()
  in
  List.iter (walk []) args;
  !found

(** Applies callee to args in a machine of its own, sharing state's
    runtime, and answers the value -- how a host calls back a Pyking
    function it was handed. A failure raises Runtime_error.
    state -> info -> value -> [value] -> value *)
and callback state info callee args =
  let rec drive state =
    match state.control with
    | CDone _ | CFailed _ | CWaiting _ -> state
    | _ -> drive (step state)
  in
  let start =
    call
      { state with control = CApply unit_value; kont = None; stack = None; loops = None }
      (ETuple (info, [], 0)) callee args state.env None
  in
  let ended =
    match state.runtime.drive with Some run -> run start | None -> drive start
  in
  match ended.control with
  | CDone value -> value
  | CFailed (info, message) -> raise (Runtime_error (info, message))
  | CWaiting (id, _) -> raise (Suspended (id, ended))
  | _ -> raise (Runtime_error (info, "a callback was left unfinished"))

(** Evaluates the next argument, or makes the call if todo is empty.
    state -> expr -> value -> [value] -> [expr] -> env -> kont option
    -> state *)
and start_arguments state call_node callee done_ todo env rest =
  match todo with
  | next :: more ->
      {
        state with
        control = CEval next;
        env;
        kont = Some (KArgument (call_node, callee, done_, more, env, rest));
      }
  | [] -> call state call_node callee done_ env rest

(** Evaluates the next element of a tuple or a list literal, or builds it
    if todo is empty. The two are one path because they differ only in
    what is built at the end.
    state -> expr -> [value] -> [expr] -> env -> kont option -> state *)
and start_elements state node done_ todo env rest =
  match todo with
  | next :: more ->
      {
        state with
        control = CEval next;
        env;
        kont = Some (KElement (node, done_, more, env, rest));
      }
  | [] -> (
      match
        match node with
        | EList _ -> VList done_
        | EConstruct (_, _, name, args, _) ->
            VData (name, Array.of_list (List.combine (List.map fst args) done_))
        | ESlice _ -> (
            match done_ with
            | [ seq; VInt low ] -> slice_value seq low None
            | [ seq; VInt low; VInt high ] -> slice_value seq low (Some high)
            | _ -> VUnit)
        | EAddr (_, place, _) -> address_of place done_
        | EDeref _ -> (
            match done_ with
            | [ VPtr location ] -> read_location location
            | _ -> raise (Trap (divide_info, "only a pointer is read through")))
        | _ -> VTuple done_
      with
      | built -> { state with control = CApply built; env; kont = rest }
      | exception Trap (_, message) -> failed state (expr_info node) message)

(** Tries a `match`'s cases on its subject in order and runs the body of
    the first whose pattern fits -- once its guard, where it has one, has
    been evaluated to true. A `match` that fits none supplies unit, which
    exhaustive.ml makes unreachable.
    state -> value -> [match_case] -> env -> kont option -> state *)
and try_cases state value cases env rest =
  match cases with
  | [] -> { state with control = CApply unit_value; env; kont = rest }
  | MatchCase (_, pattern, guard, body, _) :: more -> (
      match match_pattern env pattern value with
      | None -> try_cases state value more env rest
      | Some inner -> (
          match guard with
          | None ->
              {
                state with
                control = CApply unit_value;
                env = inner;
                kont = Some (KSeq (Array.of_list body, 0, env, rest));
              }
          | Some g ->
              {
                state with
                control = CEval g;
                env = inner;
                kont = Some (KGuard (value, more, body, inner, env, rest));
              }))

(* A comprehension is a nested loop that builds a list, and the machine
   runs it as one: `frames` is the loop stack, innermost *first* (the
   Python keeps it innermost last; a list is cheaper to push and pop at
   the head), each frame holding which clause it belongs to, the items it
   has left, and the environment that clause was entered in.
   `comprehend` asks for the next thing to be evaluated; `comprehended`
   receives it. Everything that can suspend -- a sequence, a condition,
   an element -- goes round that pair, which is what lets a
   comprehension calling a printing function interleave correctly. *)

(** The clauses a comprehension was written with. expr -> [comp_clause] *)
and comp_clauses node =
  match node with EListComp (_, _, clauses, _) -> clauses | _ -> []

(** The element expression a comprehension was written with. expr -> expr *)
and comp_element node =
  match node with EListComp (_, element, _, _) -> element | _ -> node

(** Drives a comprehension one step: enters the next clause, or takes the
    next item, or builds the list when nothing is left.
    state -> expr -> [(int, [value], env)] -> [value] -> env -> env
    -> kont option -> state *)
and comprehend state node frames done_ env outer rest =
  let clauses = comp_clauses node in
  let index = List.length frames in
  if index = List.length clauses then
    (* Every clause is entered: this environment yields one element. *)
    {
      state with
      control = CEval (comp_element node);
      env;
      kont =
        Some (KComprehend (node, WElement, index, frames, done_, env, outer, rest));
    }
  else
    match List.nth clauses index with
    | CompFor (_, _, sequence, _) ->
        {
          state with
          control = CEval sequence;
          env;
          kont =
            Some
              (KComprehend
                 (node, WSequence, index, frames, done_, env, outer, rest));
        }
    | CompIf (_, condition, _) ->
        {
          state with
          control = CEval condition;
          env;
          kont =
            Some
              (KComprehend (node, WTest, index, frames, done_, env, outer, rest));
        }

(** Takes the next item of the innermost `for`, skipping items its
    pattern does not match, and unwinds a frame that has run out.
    state -> expr -> [(int, [value], env)] -> [value] -> env
    -> kont option -> state *)
and take state node frames done_ outer rest =
  match frames with
  | [] ->
      (* The elements were gathered last first, so each is added in
         constant time. *)
      { state with control = CApply (VList (List.rev done_)); env = outer; kont = rest }
  | (index, items, entered) :: outer_frames -> (
      match List.nth (comp_clauses node) index with
      (* A test's frame holds no items; it is a marker that the test
         passed, and unwinding it is all there is to do. *)
      | CompIf _ -> take state node outer_frames done_ outer rest
      | CompFor (_, pattern, _, _) -> (
          match items with
          | [] -> take state node outer_frames done_ outer rest
          | first :: more -> (
              let frames = (index, more, entered) :: outer_frames in
              match match_pattern entered pattern first with
              (* the pattern filters it out *)
              | None -> take state node frames done_ outer rest
              | Some inner -> comprehend state node frames done_ inner outer rest)))

(** One value a comprehension asked for has arrived.
    state -> expr -> want -> int -> [(int, [value], env)] -> [value]
    -> value -> env -> env -> kont option -> state *)
and comprehended state node want index frames done_ value env outer rest =
  let clause_info () =
    match List.nth (comp_clauses node) index with
    | CompFor (info, _, _, _) | CompIf (info, _, _) -> info
  in
  match want with
  | WElement -> take state node frames (value :: done_) outer rest
  | WTest -> (
      match value with
      | VBool true ->
          comprehend state node ((index, [], env) :: frames) done_ env outer rest
      | VBool false -> take state node frames done_ outer rest
      | value ->
          failed state (clause_info ())
            (Printf.sprintf
               "the condition of a comprehension must be Bool, not %s"
               (describe value)))
  | WSequence -> (
      match sequence_items value with
      | VList items ->
          take state node ((index, items, env) :: frames) done_ outer rest
      | value ->
          failed state (clause_info ())
            (Printf.sprintf "a comprehension walks a list or a String, not %s"
               (describe value)))

(** Starts on an expression: evaluates it directly if call-free,
    otherwise pushes the first continuation it needs.
    state -> expr -> state *)
and step_eval state e =
  if IntSet.mem (expr_sym e) state.runtime.simple then
    match evaluate e state.env with
    | value -> { state with control = CApply value }
    | exception Trap (info, message) ->
        (* A check deep in an operator knows no position: the expression
           being evaluated is where it failed. *)
        failed state (if info == divide_info then expr_info e else info) message
  else
    match e with
    | ECall (_, func, _, _) ->
        {
          state with
          control = CEval func;
          kont = Some (KCallee (e, state.env, state.kont));
        }
    | ETuple (_, elements, _) | EList (_, elements, _) ->
        start_elements state e [] elements state.env state.kont
    | EConstruct (i, _, name, args, s) when is_object name ->
        step_eval state
          (ECall (i, EVar (i, "__invoke", built_sym ()), (None, EString (i, name ^ ".__new__", built_sym ())) :: args, s))
    | EMethod (i, obj, name, args, s) ->
        step_eval state
          (ECall
             ( i,
               EVar (i, "__send", built_sym ()),
               (None, EString (i, name, built_sym ())) :: (None, obj) :: args,
               s ))
    | ESuper (i, owner, name, args, s) ->
        step_eval state
          (ECall
             ( i,
               EVar (i, "__invoke", built_sym ()),
               (None, EString (i, owner ^ "." ^ name, built_sym ())) :: (None, EVar (i, "self", built_sym ())) :: args,
               s ))
    | EUpcast (_, inner, _, _) -> step_eval state inner
    | EVar (_, name, _) when List.mem name object_operations ->
        (* No program can name one, and no environment holds them: the
           machine's own, which the listing of what is bound leaves out. *)
        { state with control = CApply (VBuiltin name) }
    | EVar _ | EQualified _ -> (
        match evaluate e state.env with
        | value -> { state with control = CApply value }
        | exception Trap (info, message) -> failed state info message)
    | EConstruct (_, _, _, args, _) ->
        start_elements state e [] (arg_exprs args) state.env state.kont
    | EAddr (_, place, _) -> (
        (* The parts that name the place, left to right; the place is
           not read. *)
        match place with
        | EVar (info, name, _) -> (
            match cell state.env name with
            | Some r -> { state with control = CApply (VPtr (LCell r)) }
            | None -> failed state info (Printf.sprintf "unbound name '%s'" name))
        | EIndex (_, owner, index, _) -> start_elements state e [] [ owner; index ] state.env state.kont
        | EField (_, owner, _, _) | EDeref (_, owner, _) -> start_elements state e [] [ owner ] state.env state.kont
        | _ -> failed state (expr_info e) "'&' takes the address of a place")
    | EDeref (_, pointer, _) -> start_elements state e [] [ pointer ] state.env state.kont
    | ESlice (i, seq, low, high, _) ->
        (* The sequence, then the bounds, left to right; a left-out low
           bound is 0, a left-out high one the length. *)
        start_elements state e [] (seq :: Option.value low ~default:(EInt (i, 0, 0)) :: Option.to_list high) state.env
          state.kont
    | EField (_, record, _, _) ->
        {
          state with
          control = CEval record;
          kont = Some (KField (e, state.env, state.kont));
        }
    | ENeg (_, operand, _) | EUnary (_, _, operand, _) ->
        {
          state with
          control = CEval operand;
          kont = Some (KNegate (e, state.env, state.kont));
        }
    | EBinary (_, (BAnd _ | BOr _), _, _, _) -> step_eval state (Option.get (as_choice e))
    (* A literal the machine built itself -- the `false` an `and` is
       taken as (`as_choice`) -- has no symbol of its own to be found
       call-free by. *)
    | EInt _ | EFloat _ | EString _ | EChar _ | EBool _ -> (
        match evaluate e state.env with
        | value -> { state with control = CApply value }
        | exception Trap (info, message) -> failed state info message)
    | EListComp _ -> comprehend state e [] [] state.env state.env state.kont
    | EIf (_, cond, _, _, _) ->
        {
          state with
          control = CEval cond;
          kont = Some (KChoose (e, state.env, state.kont));
        }
    | ELet (_, target, _, value, body, _) ->
        {
          state with
          control = CEval value;
          kont = Some (KLet (target, body, state.env, state.kont));
        }
    | e -> (
        match binary_operands e with
        | Some (left, right) ->
            {
              state with
              control = CEval left;
              kont = Some (KBinaryLeft (e, right, state.env, state.kont));
            }
        (* A literal or a name: call-free, so the fast path above has
           already dealt with it. Anything else is outside the
           fragment. *)
        | None -> failed state (expr_info e) unsupported_message)

(** Starts on a statement: delivers what it supplies (PYKING.md, "Tail
    position") to its continuation. state -> stmt -> state *)
and step_stmt state stmt =
  match stmt with
  | SLet (_, target, e, _, _, _, _) ->
      {
        state with
        control = CEval e;
        kont = Some (KBind (target, state.env, state.kont));
      }
  | SLetStmt (_, target, inner, _, _, _) ->
      (* `x = if c: ...` binds whatever the branch that runs yields;
         `x = loop ...` the accumulator it stopped with. *)
      {
        state with
        control = CStmt inner;
        kont = Some (KBind (target, state.env, state.kont));
      }
  | SVar (_, name, e, _, _) ->
      {
        state with
        control = CEval e;
        kont = Some (KVarBind (name, state.env, state.kont));
      }
  | SMutateTuple _ -> after_desugar "interpreter"
  | SSetIndex (info, owner, index, value, _) ->
      (* The array, then the index, which is checked before the value is
         worked out; the value is then written into the array first
         worked out (PYKING.md, "Arrays"). *)
      {
        state with
        control = CEval owner;
        kont = Some (KSetArray (index, value, info, state.env, state.kont));
      }
  | SSetDeref (info, pointer, value, _) ->
      (* The pointer, then the value, which is written into the place the
         pointer named (PYKING.md, "Pointers"). *)
      {
        state with
        control = CEval pointer;
        kont = Some (KDerefTarget (value, info, state.env, state.kont));
      }
  | SSetField (info, owner, field, value, _) ->
      (* The struct, then the value, which is written into the struct
         first worked out (PYKING.md, "Mutable structs"). *)
      {
        state with
        control = CEval owner;
        kont = Some (KSetOwner (field, value, info, state.env, state.kont));
      }
  | SMutate (info, name, e, _) ->
      {
        state with
        control = CEval e;
        kont = Some (KMutate (name, info, state.env, state.kont));
      }
  | SExprStmt (_, e, _) ->
      (* Supplies its expression's value, and binds nothing, so its
         continuation is simply the one that was already there. *)
      { state with control = CEval e }
  | SIf (_, cond, _, _, _) ->
      {
        state with
        control = CEval cond;
        kont = Some (KBranch (stmt, state.env, state.kont));
      }
  | SLoop (_, target, init, _, _, _, _) -> (
      let loop =
        {
          loop_node = stmt;
          accumulator = unit_value;
          loop_env = state.env;
          loop_kont = state.kont;
          loop_parent = state.loops;
          remaining = [];
          walking = None;
          walking_version = 0;
        }
      in
      match (target, init) with
      (* No accumulator to work out: go straight on to whatever decides
         the first turn. Every turn carries unit. *)
      | None, _ -> start_loop state loop
      | Some _, None -> start_loop state loop
      | Some _, Some init ->
          { state with control = CEval init; kont = Some (KStartLoop loop) })
  | SBreak (info, value, _) | SContinue (info, value, _) -> (
      match state.loops with
      | None ->
          let keyword =
            match stmt with SBreak _ -> "break" | _ -> "continue"
          in
          failed state info (Printf.sprintf "'%s' outside a loop" keyword)
      (* A `break` leaves with the accumulator this turn started with,
         which is what the loop is worth. A `continue` goes round with
         that same accumulator -- through `begin_turn` like every other
         way round, since what comes next may be the end of a `for`'s
         list rather than another turn. *)
      | Some loop -> (
          match value with
          | Some e ->
              (* A value written: it is what the loop is worth, or what
                 the next turn starts with, once it has arrived. *)
              { state with control = CEval e; kont = Some (KJump (stmt, loop)) }
          | None -> (
              match stmt with
              | SBreak _ -> leave state loop loop.accumulator
              | _ -> begin_turn state loop)))
  | SReturn (info, e, _) -> (
      match state.stack with
      | None -> failed state info "'return' outside a function"
      | Some frame ->
          { state with control = CEval e; kont = Some (KReturnTo frame) })
  | SReturnStmt (info, inner, _) -> (
      match state.stack with
      | None -> failed state info "'return' outside a function"
      | Some frame ->
          { state with control = CStmt inner; kont = Some (KReturnTo frame) })
  | SMatch (_, subject, _, _) ->
      {
        state with
        control = CEval subject;
        kont = Some (KScrutinee (stmt, state.env, state.kont));
      }
  (* What an import brings in was bound before the module's first
     statement ran (see `run_modules`), so there is nothing to do here.
     It supplies unit. And a signature says what a `def` in this block
     is: the checker has read it, there is nothing to run, and it
     supplies unit too. *)
  | SImport _ | SFunctionSig _ | SDatatype _ ->
      { state with control = CApply unit_value }
  | SFunctionDef _ ->
      (* The name has been in scope since the block began; this is where
         it becomes a function, capturing what is bound here. The
         statement itself supplies unit. *)
      { state with control = CApply unit_value; env = define state.env stmt }
  | SClass (info, c, _) ->
      (* Each def the class stands for becomes a function here, as a
         `def` does, and is kept where its objects find it. *)
      let env =
        List.fold_left
          (fun env node ->
            let env = define env node in
            (match node with
            | SFunctionDef (_, name, _, _, _, _, _, _, _) ->
                Option.iter (fun v -> Hashtbl.replace methods name v) (lookup env name)
            | _ -> ());
            env)
          state.env (class_defs info c)
      in
      { state with control = CApply unit_value; env }

(** Hands value to whatever was waiting for it (state.kont).
    state -> value -> state *)
and step_apply state value =
  match state.kont with
  | None -> { state with control = CDone value }
  | Some (KSeq (stmts, index, exit_env, rest)) ->
      (* The one continuation that adopts the environment it is handed:
         that is how a binding reaches the statements after it. When the
         block is done, `exit_env` puts the enclosing scope back, which
         is what keeps the block's bindings inside it. *)
      if index < Array.length stmts then
        {
          state with
          control = CStmt stmts.(index);
          kont = Some (KSeq (stmts, index + 1, exit_env, rest));
        }
      else { state with control = CApply value; env = exit_env; kont = rest }
  | Some (KBind (target, env, rest)) -> (
      match bind_target env target value with
      | bound -> { state with control = CApply unit_value; env = bound; kont = rest }
      | exception Trap (info, message) -> failed state info message)
  | Some (KVarBind (name, env, rest)) ->
      {
        state with
        control = CApply unit_value;
        env = extend env name value;
        kont = rest;
      }
  | Some (KSetArray (index, value_expr, info, env, rest)) ->
      { state with control = CEval index; env; kont = Some (KSetIndex (value, value_expr, info, env, rest)) }
  | Some (KSetIndex (owner, value_expr, info, env, rest)) -> (
      match (owner, value) with
      | VArray elements, VInt i -> (
          match check_array_index elements i with
          | () -> { state with control = CEval value_expr; env; kont = Some (KSetValue (owner, i, info, env, rest)) }
          | exception Trap (_, message) -> failed state info message)
      | VDynArray v, VInt i -> (
          match check_dynarray_index v i with
          | () -> { state with control = CEval value_expr; env; kont = Some (KSetValue (owner, i, info, env, rest)) }
          | exception Trap (_, message) -> failed state info message)
      | VView v, VInt i -> (
          match check_view_index v i with
          | () -> { state with control = CEval value_expr; env; kont = Some (KSetValue (owner, i, info, env, rest)) }
          | exception Trap (_, message) -> failed state info message)
      | VMutMap d, key -> { state with control = CEval value_expr; env; kont = Some (KSetEntry (d, key, env, rest)) }
      | _ ->
          failed state info
            (Printf.sprintf "only an array's or a DynArray's element is written, not %s's" (describe owner)))
  | Some (KSetValue (owner, i, info, env, rest)) -> (
      (* A DynArray is checked again: the value's own work may have shrunk it
         (PYKING.md, "DynArrays"). *)
      match owner with
      | VDynArray v when i >= v.size -> (
          match check_dynarray_index v i with () -> state | exception Trap (_, message) -> failed state info message)
      | _ ->
      (match owner with
      | VArray elements -> elements.(i) <- value
      | VDynArray v -> v.items.(i) <- value
      | VView v -> v.owner.(v.offset + i) <- value
      | _ -> ());
      { state with control = CApply unit_value; env; kont = rest })
  | Some (KSetEntry (d, key, env, rest)) ->
      mutmap_set d key value;
      { state with control = CApply unit_value; env; kont = rest }
  | Some (KDerefTarget (value_expr, info, env, rest)) -> (
      match value with
      | VPtr location -> { state with control = CEval value_expr; env; kont = Some (KDerefWrite (location, env, rest)) }
      | _ -> failed state info (Printf.sprintf "only a pointer is written through, not %s" (describe value)))
  | Some (KDerefWrite (location, env, rest)) ->
      write_location location value;
      { state with control = CApply unit_value; env; kont = rest }
  | Some (KSetOwner (field, value_expr, info, env, rest)) -> (
      match value with
      | VData (_, fields) when Array.exists (fun (label, _) -> label = Some field) fields ->
          { state with control = CEval value_expr; env; kont = Some (KSetField (value, field, info, env, rest)) }
      | _ -> failed state info (Printf.sprintf "%s has no field '%s'" (describe value) field))
  | Some (KSetField (owner, field, _, env, rest)) ->
      (match owner with
      | VData (_, fields) ->
          Array.iteri (fun k (label, _) -> if label = Some field then fields.(k) <- (label, value)) fields
      | _ -> ());
      { state with control = CApply unit_value; env; kont = rest }
  | Some (KMutate (name, info, env, rest)) ->
      if not (mutate env name value) then
        failed state info (Printf.sprintf "unbound name '%s'" name)
      else { state with control = CApply unit_value; env; kont = rest }
  | Some (KBinaryLeft (node, right, env, rest)) ->
      {
        state with
        control = CEval right;
        env;
        kont = Some (KBinaryRight (node, value, env, rest));
      }
  | Some (KBinaryRight (node, left, env, rest)) -> (
      match apply_binary node left value with
      | answer -> { state with control = CApply answer; env; kont = rest }
      | exception Trap (info, message) -> failed state info message)
  | Some (KCallee (call_node, env, rest)) ->
      let args =
        match call_node with
        | ECall (_, _, args, _) -> arg_exprs args
        | _ -> []
      in
      start_arguments state call_node value [] args env rest
  | Some (KArgument (call_node, callee, done_, todo, env, rest)) ->
      start_arguments state call_node callee (done_ @ [ value ]) todo env rest
  | Some (KElement (node, done_, todo, env, rest)) ->
      start_elements state node (done_ @ [ value ]) todo env rest
  | Some (KBranch (stmt, env, rest)) -> (
      let cond, then_body, else_body =
        match stmt with
        | SIf (_, cond, then_body, else_body, _) -> (cond, then_body, else_body)
        | _ -> (EBool (stmt_info stmt, true, 0), [], None)
      in
      match value with
      | VBool chosen -> (
          let body = if chosen then Some then_body else else_body in
          match body with
          | None -> { state with control = CApply unit_value; env; kont = rest }
          | Some body ->
              (* An `if` with no `else` supplies nothing, whatever the
                 branch it does have ends in -- so the branch's value is
                 discarded. *)
              let after =
                if else_body <> None then rest else Some (KDiscard (env, rest))
              in
              enter_block state body env after)
      | value ->
          failed state (expr_info cond)
            (Printf.sprintf "the condition of an 'if' must be Bool, not %s"
               (describe value)))
  | Some (KChoose (node, env, rest)) -> (
      let cond, then_expr, else_expr =
        match node with
        | EIf (_, cond, then_expr, else_expr, _) -> (cond, then_expr, else_expr)
        | _ -> (node, node, node)
      in
      match value with
      | VBool chosen ->
          {
            state with
            control = CEval (if chosen then then_expr else else_expr);
            env;
            kont = rest;
          }
      | value ->
          failed state (expr_info cond)
            (Printf.sprintf "the condition of an 'if' must be Bool, not %s"
               (describe value)))
  | Some (KLet (target, body, env, rest)) -> (
      (* The value was evaluated where the `let` is written; only the
         body sees what it binds. *)
      match bind_target env target value with
      | bound -> { state with control = CEval body; env = bound; kont = rest }
      | exception Trap (info, message) -> failed state info message)
  | Some (KDiscard (env, rest)) ->
      { state with control = CApply unit_value; env; kont = rest }
  | Some (KStartLoop loop) ->
      start_loop state { loop with accumulator = value }
  | Some (KSequence loop) -> (
      match sequence_items value with
      | _ when (match value with VArray _ | VDynArray _ | VMutMap _ | VView _ -> true | _ -> false) ->
          let version = match value with VMutMap d -> d.version | _ -> 0 in
          begin_turn state { loop with walking = Some (value, 0); walking_version = version }
      | VList items -> begin_turn state { loop with remaining = items }
      | value ->
          failed state
            (match loop_iterate loop with
            | Some it -> loop_iter_info it
            | None -> stmt_info loop.loop_node)
            (Printf.sprintf "a 'for' loop walks a list or a String, not %s"
               (describe value)))
  | Some (KTest loop) -> (
      match value with
      | VBool true -> turn state loop
      | VBool false -> finish state loop
      | value ->
          failed state
            (match loop_iterate loop with
            | Some it -> loop_iter_info it
            | None -> stmt_info loop.loop_node)
            (Printf.sprintf "the condition of a 'while' must be Bool, not %s"
               (describe value)))
  | Some (KIterate loop) ->
      (* What the body produced is the next turn's accumulator -- unless
         the loop carries none, in which case it is thrown away and every
         turn starts from unit again. *)
      if loop_target loop = None then begin_turn state loop
      else begin_turn state { loop with accumulator = value }
  | Some (KJump (stmt, loop)) -> (
      match stmt with
      | SBreak _ -> leave state loop value
      | _ -> begin_turn state { loop with accumulator = value })
  | Some (KNegate (node, env, rest)) -> (
      match apply_unary node value with
      | answer -> { state with control = CApply answer; env; kont = rest }
      | exception Trap (info, message) -> failed state info message)
  | Some (KScrutinee (stmt, env, rest)) -> (
      (* Matching evaluates nothing, so every arm is tried here and the
         first that fits has its body run. A `match` that fits none does
         nothing and supplies unit (PYKING.md). *)
      let cases = match stmt with SMatch (_, _, cases, _) -> cases | _ -> [] in
      try_cases state value cases env rest)
  | Some (KGuard (subject, more, body, inner, env, rest)) -> (
      match value with
      | VBool true ->
          {
            state with
            control = CApply unit_value;
            env = inner;
            kont = Some (KSeq (Array.of_list body, 0, env, rest));
          }
      | VBool false -> try_cases state subject more env rest
      | other ->
          failed state
            (match body with first :: _ -> stmt_info first | [] -> divide_info)
            (Printf.sprintf "the guard of a 'case' must be Bool, not %s"
               (describe other)))
  | Some (KField (node, env, rest)) -> (
      match node with
      | EField (info, _, name, _) -> (
          match field_of info value name with
          | answer -> { state with control = CApply answer; env; kont = rest }
          | exception Trap (info, message) -> failed state info message)
      | _ -> failed state (expr_info node) unsupported_message)
  | Some (KComprehend (node, want, index, frames, done_, env, outer, rest)) ->
      comprehended state node want index frames done_ value env outer rest
  | Some (KReturnTo frame) ->
      {
        state with
        control = CApply value;
        env = frame.frame_env;
        kont = frame.frame_kont;
        stack = frame.frame_parent;
        loops = frame.frame_loops;
      }

(** One small step. Total: every state, including a finished or failed
    one, has a successor. state -> state *)
and step state =
  match state.control with
  | CEval e -> step_eval state e
  | CStmt stmt -> step_stmt state stmt
  | CApply value -> step_apply state value
  | CDone _ | CFailed _ | CWaiting _ -> state

(* --- driving the machine --- *)

(** The symbols of every call-free expression in one statement.
    stmt -> IntSet.t *)
let call_free_of_stmt stmt = snd (call_free_walk (Walk.NStmt stmt) IntSet.empty)

(** A machine about to run stmts, not yet stepped. `env`, if given, lets
    a caller continue an earlier session (default: a fresh top level).
    [stmt] -> host -> env option -> int -> state *)
let initial_state ?env ?(max_depth = max_call_depth) ?drive stmts host =
  let start = match env with None -> top_level_env () | Some env -> env in
  let runtime = { host; simple = call_free_symbols stmts; max_depth; drive } in
  let state =
    {
      control = CApply unit_value;
      env = start;
      kont = None;
      stack = None;
      runtime;
      loops = None;
    }
  in
  enter_block state stmts start None

(** Whether the machine has stopped (done or failed). state -> bool *)
let finished state =
  match state.control with CDone _ | CFailed _ -> true | _ -> false

(** The number the machine waits on, where an external call is waiting
    for the host's answer (see Wait). state -> int option *)
let waiting state = match state.control with CWaiting (id, _) -> Some id | _ -> None

(** A waiting machine with the answer its external call was waiting for,
    going on from there; any other machine as it is. state -> value ->
    state *)
let resume state value =
  match state.control with CWaiting _ -> { state with control = CApply value } | _ -> state

(** Steps until the machine stops, waits, or `steps` steps have been
    taken, whichever comes first. state -> int option -> state *)
let run ?steps state =
  let rec go state taken =
    if finished state || waiting state <> None then state
    else
      match steps with
      | Some limit when taken >= limit -> state
      | _ -> go (step state) (taken + 1)
  in
  go state 0

(** The value a finished machine produced, or None if it failed or has
    not finished. state -> value option *)
let result state =
  match state.control with CDone value -> Some value | _ -> None

(** The error a machine stopped on, or None. state -> exn option *)
let failure state =
  match state.control with
  | CFailed (info, message) -> Some (Runtime_error (info, message))
  | _ -> None

(** The calls in progress, innermost first. state -> [(string, info)] *)
let stack_trace state =
  let rec go frame trace =
    match frame with
    | None -> List.rev trace
    | Some frame ->
        go frame.frame_parent ((frame.frame_name, frame.frame_info) :: trace)
  in
  go state.stack []

(** The error a machine stopped on, moved out of library code, with the
    calls in progress from there: where it happened in a file `inside`
    says is a library's, it is reported at the call that entered the
    library from outside it. (string -> bool) -> state -> exn -> (exn,
    [(string, info)]) *)
let outside_libraries inside state error =
  let trace = stack_trace state in
  match error with
  | Runtime_error (info, message) when inside info.Lexer.file ->
      let rec go calls =
        match calls with
        | (_, call) :: rest when inside call.Lexer.file -> go rest
        | (_, call) :: rest -> (Runtime_error (call, message), rest)
        | [] -> (error, trace)
      in
      go trace
  | _ -> (error, trace)

(** Applies callee to args in finished machine's environment, as a
    machine of its own run to completion: how a host delivers an event
    to a callback after the program's top level has ended.
    state -> value -> [value] -> state *)
let apply state callee args =
  let info = { Lexer.file = "<callback>"; row1 = 1; col1 = 0; row2 = 1; col2 = 0 } in
  run
    (call
       { state with control = CApply unit_value; kont = None; stack = None; loops = None }
       (ETuple (info, [], 0)) callee args state.env None)

(** Runs a whole (already checked and symbolized) program to completion.
    [stmt] -> host -> state *)
let run_program ?(max_depth = max_call_depth) stmts host =
  run (initial_state ~max_depth stmts host)

(** state with every def in stmts declared, as one group (their names
    come into scope together). state -> [stmt] -> state *)
let declare_entry state stmts = { state with env = declare stmts state.env }

(** Runs one statement in state's environment as it stands (nothing is
    declared first), with a continuation chain of its own. Answers the
    state it leaves behind. state -> stmt -> state *)
let eval_in ?steps state stmt =
  let runtime =
    {
      state.runtime with
      simple = IntSet.union state.runtime.simple (call_free_of_stmt stmt);
    }
  in
  run ?steps
    {
      control = CStmt stmt;
      env = state.env;
      kont = None;
      stack = None;
      runtime;
      loops = None;
    }

(** Declares and runs one statement: `eval_in` for a group of one.
    state -> stmt -> state *)
let eval_statement state stmt = eval_in (declare_entry state [ stmt ]) stmt

(** The top level a module runs in: the builtins, and everything its
    imports bring in -- each selected name under the name it is known by
    here, and each field of a plain import under `alias.field`, which is
    the spelling `EQualified` looks up. The same environment the checker
    builds for the same statements (Typesystem.import_env).
    [stmt] -> [(string, [(string, value)])] -> env *)
let rec module_env stmts exports =
  let brought = imported_bindings stmts exports in
  if brought = [] then top_level_env ()
  else
    {
      bindings =
        List.fold_left
          (fun map (name, value) -> SMap.add name (ref value) map)
          SMap.empty brought;
      parent = Some (top_level_env ());
    }

(** What a module's imports bring in, as each name it is known by here
    and its value: a selected name under its local name, and a field of a
    plain import under `alias.field`.
    [stmt] -> [(string, [(string, value)])] -> [(string, value)] *)
and imported_bindings stmts exports =
    List.fold_left
      (fun brought statement ->
        match statement with
        | SImport (_, module_, name, selected, fields, _) ->
            List.fold_left
              (fun brought (exported, local) ->
                let bound =
                  if selected then local
                  else Printf.sprintf "%s.%s" name exported
                in
                (* A datatype and its constructors are no value of the
                   module's: a constructor is applied where it is
                   written. *)
                match List.assoc_opt exported (List.assoc module_ exports) with
                | Some value -> brought @ [ (bound, value) ]
                | None -> brought)
              brought fields
        | _ -> brought)
      [] stmts

(** What a module leaves for the modules that import it: the value each
    of its public names ended up with. Read from the environment the
    module's top level left behind, so a `def` gives its closure and a
    binding its value. [stmt] -> state -> [(string, value)] *)
let exported_values stmts state =
  let visible = bindings_in_scope state.env in
  List.filter_map
    (fun (name, _) ->
      match List.assoc_opt name visible with
      | Some value -> Some (name, value)
      | None -> None)
    (Module.public_names stmts)

(** What an external module exports, for a host that can reach one: a
    function becomes a VHostFun the host runs when it is called, and
    anything else is asked of the host now. The declaration is what says
    which is which -- there is no body here to look at.
    [stmt] -> string -> host -> [(string, value)] *)
let host_values signatures name host =
  match host.externals with
  | None -> []
  | Some externals ->
      List.map
        (fun (field, type_) ->
          match type_ with
          | TFunction _ -> (field, VHostFun (name, field))
          | _ -> (field, externals.field name field))
        signatures

(** A program of several modules in progress, one top-level statement at
    a time: the machine running now, the statements of its module still
    to start, the module it belongs to, the modules not started yet, and
    what the modules finished so far export. *)
type runner = {
  machine : state;
  todo : stmt list;
  running : (string * stmt list * stmt list) option;
  pending : (string * stmt list * stmt list) list;
  exports : (string * (string * value) list) list;
}

(** A module's statements with its classes named as the whole program
    names them, `module.Name` (PYKING.md, "Classes across modules"): the
    classes it declares, wherever its own code names one -- a constructor
    call, a pattern, `super`, a supertype -- and the supertypes it takes
    from another module, by that module's name rather than the import's.
    The classes of a program share one table, so two modules may each
    declare a class of one name; another module's code already names
    them so, since the checker wrote each constructor call and pattern by
    the class's canonical name (elaborate.ml).
    string -> [stmt] -> [stmt] *)
let qualify_classes module_name stmts =
  let own = List.filter_map (function SClass (_, c, _) -> Some c.c_name | _ -> None) stmts in
  if own = [] && not (List.exists (function SClass _ -> true | _ -> false) stmts) then stmts
  else
    let here n = if List.mem n own then module_name ^ "." ^ n else n in
    let imported =
      List.concat_map
        (function
          | SImport (_, m, alias, selected, fields, _) ->
              if selected then List.map (fun (exported, local) -> (local, m ^ "." ^ exported)) fields else [ (alias ^ ".", m ^ ".") ]
          | _ -> [])
        stmts
    in
    let supertype (ClassRef (i, module_, n, targs, args, s)) =
      let named =
        match module_ with
        | Some a -> ( match List.assoc_opt (a ^ ".") imported with Some m -> m ^ n | None -> a ^ "." ^ n)
        | None -> if List.mem n own then here n else ( match List.assoc_opt n imported with Some c -> c | None -> n)
      in
      ClassRef (i, None, named, targs, args, s)
    in
    let rec pattern p =
      match p with
      | PConstructor (i, None, n, fields, named, s) when List.mem n own ->
          PConstructor (i, None, here n, List.map pattern fields, List.map (fun (k, q) -> (k, pattern q)) named, s)
      | PConstructor (i, m, n, fields, named, s) -> PConstructor (i, m, n, List.map pattern fields, List.map (fun (k, q) -> (k, pattern q)) named, s)
      | PTyped (i, b, TCon (ti, n, ts, tsym), s) when List.mem n own -> PTyped (i, b, TCon (ti, here n, ts, tsym), s)
      | PTuple (i, ps, s) -> PTuple (i, List.map pattern ps, s)
      | PList (i, before, rest, after, s) -> PList (i, List.map pattern before, rest, List.map pattern after, s)
      | POr (i, ps, s) -> POr (i, List.map pattern ps, s)
      | PAs (i, q, n, s) -> PAs (i, pattern q, n, s)
      | p -> p
    in
    let rec block ss = List.map statement ss
    and statement st =
      match st with
      | SMatch (i, subject, cases, s) ->
          SMatch (i, subject, List.map (fun (MatchCase (ci, p, g, b, cs)) -> MatchCase (ci, pattern p, g, block b, cs)) cases, s)
      | SIf (i, c, a, b, s) -> SIf (i, c, block a, Option.map block b, s)
      | SLoop (i, t, init, a, it, body, s) -> SLoop (i, t, init, a, it, block body, s)
      | SFunctionDef (i, n, ps, body, r, s, p, imps, im) -> SFunctionDef (i, n, ps, block body, r, s, p, imps, im)
      | SReturnStmt (i, inner, s) -> SReturnStmt (i, statement inner, s)
      | SLetStmt (i, t, inner, a, s, p) -> SLetStmt (i, t, statement inner, a, s, p)
      | SClass (i, c, s) ->
          SClass
            ( i,
              {
                c with
                c_name = here c.c_name;
                c_extends = Option.map supertype c.c_extends;
                c_implements = List.map supertype c.c_implements;
                c_methods =
                  List.map (fun (MethodDecl (mi, n, ps, r, b, o, p, ms)) -> MethodDecl (mi, n, ps, r, Option.map block b, o, p, ms)) c.c_methods;
              },
              s )
      | st -> st
    in
    let expression e =
      match e with
      | EConstruct (i, None, n, a, s) when List.mem n own -> EConstruct (i, None, here n, a, s)
      | ESuper (i, c, n, a, s) when List.mem c own -> ESuper (i, here c, n, a, s)
      | e -> e
    in
    block (Walk.map_stmts expression stmts)

(** A runner about to run units into machine, against the modules
    `exports` already holds. One call-free table serves the whole
    program, since a closure one module exports is called from the
    module that imported it.
    state -> [(string, [stmt], [stmt])] -> [(string, [(string, value)])]
    -> runner *)
let begin_loading machine units exports =
  let units = List.map (fun (name, stmts, declarations) -> (name, qualify_classes name stmts, declarations)) units in
  (* Symbols are unique across a program (Analyses.symbolize), so the
     union is exactly right. *)
  let simple =
    List.fold_left
      (fun simple (_, stmts, _) -> IntSet.union simple (call_free_symbols stmts))
      machine.runtime.simple units
  in
  {
    machine = { machine with runtime = { machine.runtime with simple } };
    todo = [];
    running = None;
    pending = units;
    exports;
  }

(** Whether a runner has nothing left to do: a module failed, or every
    statement of every module has run. runner -> bool *)
let runner_done r =
  finished r.machine
  && (failure r.machine <> None || (r.todo = [] && r.running = None && r.pending = []))

(** One step of a runner: a step of the machine, or the next top-level
    statement started where the last one ended, or the next module
    started where the last one is finished. A module's own declaration
    half is in scope in its Pyking half, unqualified and private ones
    included, since the two files are one module; what it exports is the
    public ones only. runner -> runner *)
let rec runner_step r =
  let runtime = r.machine.runtime in
  let fresh control env =
    { control; env; kont = None; stack = None; runtime; loops = None }
  in
  if not (finished r.machine) then { r with machine = step r.machine }
  else if failure r.machine <> None then r
  else
    match (r.todo, r.running, r.pending) with
    | statement :: rest, _, _ ->
        { r with machine = fresh (CStmt statement) r.machine.env; todo = rest }
    | [], Some (name, stmts, declarations), _ ->
        runner_step
          {
            r with
            running = None;
            exports =
              r.exports
              @ [
                  ( name,
                    exported_values stmts r.machine
                    @ host_values
                        (List.map
                           (fun (n, t, _) -> (n, t))
                           (Module.public_declarations declarations))
                        name runtime.host );
                ];
          }
    | [], None, [] -> r
    | [], None, (name, [], declarations) :: rest ->
        (* Only a declaration half: there is no top level to run, and
           what it exports is the host's. *)
        runner_step
          {
            r with
            pending = rest;
            exports =
              r.exports
              @ [ (name, host_values (Module.external_signatures declarations) name runtime.host) ];
          }
    | [], None, ((name, stmts, declarations) as unit) :: rest ->
        let env =
          List.fold_left
            (fun env (field, value) -> extend env field value)
            (module_env stmts r.exports)
            (host_values (Module.external_signatures declarations) name runtime.host)
        in
        {
          r with
          machine = fresh (CDone unit_value) (declare stmts env);
          todo = stmts;
          running = Some unit;
          pending = rest;
        }

(** Runs modules into a machine that is already running -- what a REPL
    entry's imports do -- each in a top level of its own and in the order
    given, against the modules `exports` already holds. Answers the
    machine, with the modules' call-free table added to its own, and the
    exports with theirs added; where one failed, the failed machine, so
    `failure` and `stack_trace` report it.
    state -> [(string, [stmt], [stmt])] -> [(string, [(string, value)])]
    -> (state, [(string, [(string, value)])]) *)
let load_modules machine units exports =
  let rec go r = if runner_done r || waiting r.machine <> None then r else go (runner_step r) in
  let r = go (begin_loading machine units exports) in
  if failure r.machine <> None then (r.machine, r.exports)
  else ({ machine with runtime = r.machine.runtime }, r.exports)

(** A runner about to run a program of several modules, each in a top
    level of its own, in the order given -- what a debugger steps.
    int? -> (state -> state)? -> [(string, [stmt], [stmt])] -> host
    -> runner *)
let start_modules ?(max_depth = max_call_depth) ?drive units host =
  begin_loading (run (initial_state ~max_depth ?drive [] host)) units []

(** The machine a runner is running now. runner -> state *)
let runner_machine r = r.machine

(** The number a runner's machine waits on, where an external call is
    waiting for the host's answer. runner -> int option *)
let runner_waiting r = waiting r.machine

(** A runner with its machine replaced: how a debugger hands back a
    machine it changed or stepped itself. runner -> state -> runner *)
let with_machine r machine = { r with machine }

(** Runs a program of several modules, each in a top level of its own,
    in the order given -- which is dependency order, so a module runs
    after everything it imports (docs/modules.md, "Running a program of
    several modules"). The state answered is the last module's, so
    `failure` and `stack_trace` report a failure in whichever module hit
    it and the run stops there.
    Each unit is a module's name, its Pyking half and its declaration
    half -- a module is up to two files, and both are needed here: the
    declarations are what the host answers for.
    [(string, [stmt], [stmt])] -> host -> state *)
let run_modules ?(max_depth = max_call_depth) units host =
  fst (load_modules (run (initial_state ~max_depth [] host)) units [])

(** machine with an entry's imports bound: each selected name under the
    name it is known by here, and each field of a plain import under
    `alias.field`, from the modules `exports` holds.
    state -> [stmt] -> [(string, [(string, value)])] -> state *)
let bind_imports machine stmts exports =
  match imported_bindings stmts exports with
  | [] -> machine
  | brought -> { machine with env = extend_all machine.env brought }

(** machine with host in place of the one it had: how a REPL gives the
    machine a module implemented in a target language once an entry has
    imported one. state -> host -> state *)
let with_host machine host = { machine with runtime = { machine.runtime with host } }

(* --- what a debugger reads --- *)

(** The statement a machine is about to start, or None between
    statements. state -> stmt option *)
let statement_at state =
  match state.control with CStmt stmt -> Some stmt | _ -> None

(** How many Pyking calls are in progress. state -> int *)
let call_depth state =
  match state.stack with None -> 0 | Some frame -> frame.depth

(** Where the innermost call in progress was made, or None at the top
    level. state -> info option *)
let innermost_call_site state =
  match state.stack with None -> None | Some frame -> Some frame.frame_info

(** One call in progress, as a debugger shows it: the function's name,
    where it was called from, the caller's environment at that call, and
    the environment the function was written in. *)
type call_view = {
  call_name : string;
  call_site : info;
  caller_env : env;
  written_in : env;
}

(** The calls in progress, innermost first. state -> [call_view] *)
let calls state =
  let rec go frame out =
    match frame with
    | None -> List.rev out
    | Some f ->
        go f.frame_parent
          ({
             call_name = f.frame_name;
             call_site = f.frame_info;
             caller_env = f.frame_env;
             written_in = f.frame_captured;
           }
          :: out)
  in
  go state.stack []

(** The names bound from env outwards up to, and not including, `upto`
    -- every name visible where `upto` is None -- innermost first, each
    once. env -> env option -> [(string, value)] *)
let own_bindings env upto =
  let rec go env seen =
    match env with
    | None -> seen
    | Some e when (match upto with Some u -> e == u | None -> false) -> seen
    | Some e ->
        let seen =
          SMap.fold
            (fun name held seen ->
              if List.mem_assoc name seen then seen else seen @ [ (name, !held) ])
            e.bindings seen
        in
        go e.parent seen
  in
  go (Some env) []

(** state with env as its environment: how a debugger evaluates in the
    frame a reader chose. state -> env -> state *)
let with_env state env = { state with env }

(** Writes value into the cell name denotes in env, and answers whether
    one did: what a debugger's "set value" does to a `var`.
    env -> string -> value -> bool *)
let assign env name value = mutate env name value
