(** The OCaml code-generation backend. Unlike the other backends, it
    infers no types of its own: it reads translated expressions' types
    out of the checker's tmap, which pyk.ml fills and hands it -- so a
    program that does not type-check is refused before translation
    begins. Its subset is nearly all of what typesystem.ml accepts, less
    a short list of shapes OCaml cannot be given, each refused with a
    source position (docs/target_ocaml.md, "What is not supported"). It
    is also the one target compiled from the program as *written*: OCaml
    eliminates tail calls itself, so pyk.ml skips opt_tailcall.ml here
    rather than have a rewrite this module would only undo.
    See docs/target_ocaml.md.

    Data structures:
      Unsupported -- a construct this backend cannot compile.
      oexpr / oitem / obinding / opattern -- the OCaml AST.
      oprogram -- a translated module.
      ctx -- what a translation reads: the checker's types, the names
        plan, and the scopes it is inside.
      acc -- what a translation accumulates: the temporaries handed out
        and which preludes are wanted.

    Functions:
      translate_program stmts tmap context -- translates a whole module.
      pprint_ocaml_program program source -- the module as OCaml source.
      pprint_ocaml_interface program source -- the `.mli` a module the
        program imports is seen through. *)

open Lexer
open Syntax

let extension = ".ml"

(* What a module the program imports says it exports, beside its own
   implementation. It is the whole of privacy on this target: a name not
   named here cannot be reached from outside the file. *)
let interface_extension = ".mli"

(** Raised for a Pyking construct this backend cannot compile; carries
    the source position, like the other stages' errors. *)
exception Unsupported of info * string

(* Raised where a `return` leaves a loop whose value is wanted where it
   stands: `function_binding` answers it by translating the body again
   with an escape in scope (docs/target_ocaml.md, "Leaving a function
   early"). *)
exception Needs_escape

(** Raises Unsupported at info with message. info -> string -> 'a *)
let unsupported info message = raise (Unsupported (info, message))

module SMap = Map.Make (String)

(* --- the OCaml AST ---

   OCaml is an expression language, so this is much smaller than the C,
   Java or Python ASTs: a block of Pyking statements becomes *one*
   expression, and the only statement-shaped thing left is the top
   level. *)

(** What a binding binds: a name, or a tuple taken apart. *)
type opattern = OPatName of string | OPatTuple of opattern list

type oexpr =
  | OInt of int
  | OFloat of float
  | OStr of string
  | OBool of bool
  | OUnit
  | OVar of string (* a name, already mangled *)
  | OApp of oexpr * oexpr list (* f x y *)
  | OTuple of oexpr list
  | OList of oexpr list
  | ONeg of string * oexpr (* `-` on an int, `-.` on a float *)
  | OMatch of oexpr * (string * oexpr option * oexpr) list
      (* the arms are (pattern text, body), in source order *)
  | OFun of (string * oexpr) list
      (* OCaml's `function`: a lambda that matches its one argument *)
  | OLambda of opattern list * oexpr (* fun x y -> body *)
  | OBin of string * oexpr * oexpr
  | OIf of oexpr * oexpr * oexpr option
  | OLet of obinding list * oexpr * bool (* let a = x and b = y in body *)
  | OSeq of oexpr * oexpr (* first; rest *)
  | ORef of oexpr (* ref e -- a mutable cell holding e *)
  | ODeref of string (* !x -- reading one *)
  | OAssign of string * oexpr (* x := e -- writing one *)
  | OIgnore of oexpr (* ignore (expr) *)
  | OTyped of oexpr * typ (* (e : t) -- what OCaml could not tell *)
  | OField of oexpr * string (* e.field -- a polymorphic parameter, used *)
  | ORecord of string * oexpr (* { field = e } -- one, passed *)
  | OBuild of string * (string * oexpr) list
      (* C { f = e; ... } -- a mutable struct made, its fields named *)
  | OSetField of oexpr * string * oexpr (* e.field <- v -- one written *)
  | OSend of oexpr * string (* e#method -- a pointer's, or an object's *)
  | OObject of (string * bool * oexpr) list * (string * string list * oexpr) list
      (* object (self) val [mutable] f = e ... method m p = e ... end --
         an object of a Pyking class (docs/target_ocaml.md, "Classes") *)
  | OCoerce of oexpr * string (* (e :> t) -- an object seen as a supertype *)
  | OEscape of string * string * string * oexpr
      (* a function body a `return` leaves early: the exception it is
         left by, the cell the value is put in, the name the value comes
         back under, and the body *)

and obinding = { bound : opattern; params : opattern list; value : oexpr }

(** One top-level definition. *)
type oitem = OItemLet of obinding list * bool | OItemUnit of oexpr

(** A translated module: its items, which of the generated prelude's
    printers the program uses, the module's own name, whether it is the
    program's own module (which nothing imports and so which has no
    interface), and each exported OCaml name with its type as the `.mli`
    writes them. *)
type oprogram = {
  items : oitem list;
  needs_list_printer : bool;
  needs_quote : bool;
  needs_float : bool;
  needs_range : bool;
  conversions : string list;
  program_name : string;
  main : bool;
  interface : (string * string) list;
  types : string list;
  printers : oitem list;
  printer_interface : (string * string) list;
  fragile : bool;
}

(* --- names ---

   An OCaml value name must start lowercase or underscore, and must not
   be a keyword; both are fixed by mangling, only when needed. See
   docs/target_ocaml.md, "Names".

   `_` is in the list because OCaml's is the wildcard pattern rather
   than a name: `let _ = 2` binds nothing and `_` is not an expression.
   It is an ordinary Pyking name, so it is mangled like any other word
   OCaml has taken. *)
let reserved =
  List.fold_left
    (fun set name -> StringSet.add name set)
    StringSet.empty
    (String.split_on_char ' '
       "and as assert asr begin class constraint do done downto else end \
        effect exception external false for fun function functor if in \
        include inherit initializer land lazy let lor lsl lsr lxor match method mod \
        module mutable new nonrec object of open or private rec sig struct \
        then to true try type val virtual when while with _")

(** A field's or a method's OCaml label: an OCaml keyword, `begin` or
    `end`, takes an underscore, as a name does. string -> string *)
let method_label name = if StringSet.mem name reserved then name ^ "_" else name

(** name as a legal OCaml value name, before collisions are resolved.
    string -> string *)
let mangle_base name =
  if String.contains name '.' && name.[0] >= 'A' && name.[0] <= 'Z' then
    (* Already OCaml's: another module's class function, `Shapes.rect__new`. *)
    name
  else if StringSet.mem name reserved then name ^ "_"
  else if String.length name > 0 && name.[0] >= 'A' && name.[0] <= 'Z' then
    "v_" ^ name
  else name

(** The OCaml name a module's public `name` is compiled under. A pure
    function of the name alone, unlike the names plan: the module that
    imports it must spell it the same without having seen the module it
    comes from. string -> string *)
let public_name name =
  let base = mangle_base name in
  if StringSet.mem base reserved then base ^ "2" else base

(** Every identifier used anywhere in a program. [stmt] -> StringSet.t *)
let collect_identifiers stmts =
  Walk.fold_stmts
    (fun found node ->
      match Walk.name_field node with
      | Some name -> StringSet.add name found
      | None -> found)
    StringSet.empty stmts

(** Chooses one OCaml name per Pyking name in stmts, so that no two of
    them land on the same one. A name OCaml already accepts keeps its own
    spelling; the rest take the first free `base`, `base2`, ... An
    exported name is settled first and by `public_name` alone, since the
    module that imports it spells it without seeing this one.
    [stmt] -> [string] -> string SMap.t *)
let plan_names stmts exported =
  let used = collect_identifiers stmts in
  let marked = Module.public_names stmts in
  let plan, taken =
    List.fold_left
      (fun (plan, taken) name ->
        let settled = public_name name in
        if StringSet.mem settled taken then
          unsupported
            (stmt_info (List.assoc name marked))
            (Printf.sprintf
               "'%s' and another name this module exports are both '%s' in \
                OCaml; give one of them another name"
               name settled)
        else (SMap.add name settled plan, StringSet.add settled taken))
      (SMap.empty, StringSet.empty) exported
  in
  (* A name that needs no change is settled next, so that the ones that
     do are what move out of the way -- keeping generated OCaml as close
     to the source's own spelling as it can be. *)
  let unchanged =
    StringSet.filter
      (fun n ->
        (not (SMap.mem n plan)) && mangle_base n = n && not (StringSet.mem n taken))
      used
  in
  let taken = StringSet.union taken unchanged in
  let plan = StringSet.fold (fun name plan -> SMap.add name name plan) unchanged plan in
  let rest =
    List.sort compare
      (StringSet.elements (StringSet.filter (fun n -> not (SMap.mem n plan)) used))
  in
  let plan, _ =
    List.fold_left
      (fun (plan, taken) name ->
        let base = mangle_base name in
        let rec go candidate suffix =
          if StringSet.mem candidate taken || StringSet.mem candidate reserved then
            go (Printf.sprintf "%s%d" base (suffix + 1)) (suffix + 1)
          else candidate
        in
        let candidate = go base 1 in
        (SMap.add name candidate plan, StringSet.add candidate taken))
      (plan, taken) rest
  in
  plan

(** The OCaml module a Pyking module is compiled to: OCaml names a module
    after its file, capitalised. string -> string *)
let ocaml_module name =
  if name = "" then name
  else String.make 1 (Char.uppercase_ascii name.[0]) ^ String.sub name 1 (String.length name - 1)

(** How a public name of another module is written here.
    string -> string -> string *)
let reached module_name field =
  Printf.sprintf "%s.%s" (ocaml_module module_name) (public_name field)

(* OCaml's own type names, which a datatype's must not take: the module's
   own code uses them. *)
let predefined_types =
  List.fold_left
    (fun set name -> StringSet.add name set)
    StringSet.empty
    (String.split_on_char ' '
       "int float string bool unit list option array ref exn char bytes \
        result format format4 format6 lazy_t in_channel out_channel seq")

(* OCaml's own constructors, which a datatype's must not take: Stdlib's
   would then mean the program's in everything written after it. *)
let predefined_constructors =
  List.fold_left
    (fun set name -> StringSet.add name set)
    StringSet.empty
    (String.split_on_char ' '
       "None Some Ok Error Left Right Failure Exit Not_found \
        Invalid_argument End_of_file Division_by_zero Sys_error \
        Stack_overflow Out_of_memory Match_failure Assert_failure")

(** A canonical datatype name split into its module, where it is
    another's, and its own name. string -> (string?, string) *)
let split_canonical canonical =
  match String.rindex_opt canonical '.' with
  | Some at ->
      ( Some (String.sub canonical 0 at),
        String.sub canonical (at + 1) (String.length canonical - at - 1) )
  | None -> (None, canonical)

(** A datatype's OCaml type name, in its own module. string -> string *)
let type_base name =
  let lower = String.uncapitalize_ascii name in
  if StringSet.mem lower reserved || StringSet.mem lower predefined_types then
    lower ^ "_"
  else lower

(** How a datatype is written here, from its canonical name.
    string -> string *)
let datatype_name canonical =
  match split_canonical canonical with
  | Some m, n -> ocaml_module m ^ "." ^ type_base n
  | None, n -> type_base n

(** A constructor's OCaml name in its own module. string -> string *)
let constructor_base name =
  if StringSet.mem name predefined_constructors then name ^ "_" else name

(** How a constructor of the datatype `canonical` is written here.
    string -> string -> string *)
let constructor_name canonical name =
  match split_canonical canonical with
  | Some m, _ -> ocaml_module m ^ "." ^ constructor_base name
  | None, _ -> constructor_base name

(** The function that prints a datatype's values, from its canonical
    name. string -> string *)
let printer_name canonical =
  match split_canonical canonical with
  | Some m, n -> ocaml_module m ^ ".pyk_show_" ^ type_base n
  | None, n -> "pyk_show_" ^ type_base n

(** Every name a `from` line brings in, mapped to the OCaml name it reads
    as: a value of the module that exports it, reached through that
    module. Nothing is bound here for it -- the name simply means the
    other module's. [stmt] -> [(string, string)] *)
let imported_names external_fields stmts =
  List.concat_map
    (fun statement ->
      match statement with
      | SImport (_, name, _, true, fields, _) ->
          List.map
            (fun (exported, local) ->
              ( local,
                reached
                  (Module.reached_module external_fields name exported)
                  exported ))
            fields
      | _ -> [])
    stmts

(** A prefix no name in the program starts with, for the temporaries that
    fix evaluation order (docs/target_ocaml.md, "Evaluation order").
    [stmt] -> string *)
let unused_prefix stmts =
  let names = collect_identifiers stmts in
  let rec go prefix =
    if
      StringSet.exists
        (fun name ->
          String.length name >= String.length prefix
          && String.sub name 0 (String.length prefix) = prefix)
        names
    then go (prefix ^ "_")
    else prefix
  in
  go "tmp"

(* --- reading the checker's types --- *)

let is_int t = match t with TInt _ -> true | _ -> false
let is_float t = match t with TFloat _ -> true | _ -> false
let is_string t = match t with TString _ -> true | _ -> false
let is_char t = match t with TChar _ -> true | _ -> false
let is_bool t = match t with TBool _ -> true | _ -> false
let is_unit t = match t with TTuple (_, [], _) -> true | _ -> false

let is_list t = match t with TList _ -> true | _ -> false

let dynarray_element = Typesystem.dynarray_element
let mutmap_parts = Typesystem.mutmap_parts

(** The key and value types of a Map type, or None for any other type.
    typ -> (typ * typ) option *)
let map_parts t = match t with TCon (_, "Map", [ key; value ], _) -> Some (key, value) | _ -> None

(** The key and value types of a Map or a MutMap, which are read alike
    (docs/target_ocaml.md, "Maps"), or None for any other type.
    typ -> (typ * typ) option *)
let table_parts t = match mutmap_parts t with Some parts -> Some parts | None -> map_parts t

(** The type a pointer type, `Ptr(T)`, points at, or None for any other
    type. typ -> typ option *)
let ptr_target t = match t with TCon (_, "Ptr", [ target ], _) -> Some target | _ -> None

(** The element type of a view's type, `Slice(T)`, or None for any
    other type. typ -> typ option *)
let slice_element t = match t with TCon (_, "Slice", [ element ], _) -> Some element | _ -> None

(** The element type of an array, a DynArray or a view, or None for any other
    type. typ -> typ option *)
let store_element t =
  match Typesystem.array_element t with
  | Some element -> Some element
  | None -> ( match dynarray_element t with Some element -> Some element | None -> slice_element t)

(** What a container of mutable values holds, as printing and the path
    see it: an array's or a DynArray's element, a MutMap's `(key, value)`
    entry. typ -> typ option *)
let held_element t =
  match store_element t with
  | Some element -> Some element
  | None when ptr_target t <> None -> ptr_target t
  | None -> (
      match table_parts t with
      | Some (key, value) -> Some
          (TTuple ({ file = "<ocaml>"; row1 = 1; col1 = 0; row2 = 1; col2 = 0 }, [ key; value ], 0))
      | None -> None)

(** t as it would be written in source. typ -> string *)
let name_of t = pprint_type default_config t

(* --- binding patterns ---

   A binding or a parameter is either a name or a tuple taken apart, and
   the three things done to one -- reading its names, printing it, and
   underscoring what nothing reads -- are the same either way. *)

(** Every name a binding pattern binds. opattern -> [string] *)
let rec pattern_names pattern =
  match pattern with
  | OPatName name -> (
      (* A name written with its polymorphic type, `f : 'a. ...`, binds f. *)
      match String.index_opt name ' ' with Some k -> [ String.sub name 0 k ] | None -> [ name ])
  | OPatTuple parts -> List.concat_map pattern_names parts

(** A binding pattern as OCaml source text. opattern -> string *)
let rec pattern_text pattern =
  match pattern with
  | OPatName name -> name
  | OPatTuple parts ->
      Printf.sprintf "(%s)" (String.concat ", " (List.map pattern_text parts))

(** pattern with every name it binds again further right replaced by
    `_`, so the last binding of a name is the one kept.
    opattern -> opattern *)
let distinct pattern =
  let rec go pattern later =
    match pattern with
    | OPatName name ->
        if name <> "_" && StringSet.mem name later then (OPatName "_", later)
        else (pattern, StringSet.add name later)
    | OPatTuple parts ->
        let parts, later =
          List.fold_left
            (fun (parts, later) part ->
              let part, later = go part later in
              (part :: parts, later))
            ([], later) (List.rev parts)
        in
        (OPatTuple parts, later)
  in
  fst (go pattern StringSet.empty)

(** pattern with every name nothing in used reads renamed _name.
    opattern -> StringSet.t -> opattern *)
let rec pattern_polished pattern used =
  match pattern with
  | OPatTuple parts ->
      OPatTuple (List.map (fun part -> pattern_polished part used) parts)
  | OPatName name ->
      if StringSet.mem name used then pattern
      else if String.length name > 0 && name.[0] = '_' then OPatName "_"
      else OPatName ("_" ^ name)

(** A bound name as OCaml should spell it: `_name` where the body never
    reads it, so that a warning-free build stays warning-free.
    string -> StringSet.t option -> string *)
let unread name used =
  match used with
  | None -> name
  | Some used ->
      if StringSet.mem name used then name
      else if String.length name > 0 && name.[0] = '_' then "_"
      else "_" ^ name

(* --- free variables of the generated OCaml ---

   Every question this backend asks about names -- is this group
   recursive, does this function reach one written further down -- is a
   question about free variables, answered on the OCaml AST since that
   is where the binders are explicit. *)

let union_all sets = List.fold_left StringSet.union StringSet.empty sets

(** Every name e reads from outside itself. oexpr -> StringSet.t *)
let rec free e =
  match e with
  | OInt _ | OFloat _ | OStr _ | OBool _ | OUnit -> StringSet.empty
  | OVar name -> StringSet.singleton name
  | OIgnore e | ORef e | OField (e, _) | ORecord (_, e) | OTyped (e, _) -> free e
  | OBuild (_, fields) -> union_all (List.map (fun (_, e) -> free e) fields)
  | OSetField (owner, _, value) -> StringSet.union (free owner) (free value)
  | OSend (e, _) | OCoerce (e, _) -> free e
  | OObject (fields, methods) ->
      union_all
        (List.map (fun (_, _, e) -> free e) fields
        @ List.map (fun (_, params, e) -> StringSet.diff (free e) (StringSet.of_list ("self" :: params))) methods)
  | ODeref name -> StringSet.singleton name
  | OAssign (name, value) -> StringSet.add name (free value)
  | OApp (func, args) -> union_all (free func :: List.map free args)
  | OTuple elements | OList elements -> union_all (List.map free elements)
  | ONeg (_, operand) -> free operand
  | OMatch (subject, arms) ->
      (* An arm's own bindings are its pattern's, and a pattern is
         printed text by the time it is here -- so what an arm reads from
         outside is over-reported rather than under-reported, which is
         the safe direction for `let rec` grouping. *)
      union_all
        (free subject
        :: List.map
             (fun (_, guard, b) ->
               match guard with
               | None -> free b
               | Some guard -> StringSet.union (free guard) (free b))
             arms)
  | OFun arms -> union_all (List.map (fun (_, b) -> free b) arms)
  | OLambda (params, body) ->
      StringSet.diff (free body)
        (union_all
           (List.map (fun p -> StringSet.of_list (pattern_names p)) params))
  | OBin (_, left, right) -> StringSet.union (free left) (free right)
  | OIf (cond, then_, else_) ->
      let found = StringSet.union (free cond) (free then_) in
      (match else_ with None -> found | Some e -> StringSet.union found (free e))
  | OSeq (first, rest) -> StringSet.union (free first) (free rest)
  | OEscape (_, cell, _, inner) -> StringSet.remove cell (free inner)
  | OLet (bindings, body, recursive) ->
      let names =
        union_all
          (List.map (fun b -> StringSet.of_list (pattern_names b.bound)) bindings)
      in
      let values = union_all (List.map free_in_binding bindings) in
      let values = if recursive then StringSet.diff values names else values in
      StringSet.union values (StringSet.diff (free body) names)

(** A binding's free names: its value's, less its own parameters.
    obinding -> StringSet.t *)
and free_in_binding binding =
  let bound =
    union_all
      (List.map (fun p -> StringSet.of_list (pattern_names p)) binding.params)
  in
  StringSet.diff (free binding.value) bound

(** Whether a block always leaves what it is in -- a function by a
    `return`, a loop by a `break` or a `continue`. [stmt] -> bool *)
let rec definitely_exits stmts =
  match List.rev stmts with
  | last :: _ -> (
      match last with
      | SReturn _ | SReturnStmt _ | SBreak _ | SContinue _ -> true
      | SIf (_, _, then_body, else_body, _) -> (
          match else_body with
          | None -> false
          | Some else_body ->
              definitely_exits then_body && definitely_exits else_body)
      | _ -> false)
  | [] -> false

(* --- translation --- *)

(** One `loop` being translated: the local function that is the loop,
    what a `break`/`continue` uses, whether the loop was written with an
    accumulator at all, and whether the loop is the function's own
    value. *)
type oloop = {
  loop_name : string;
  loop_accumulator : oexpr;
  carries : bool;
  returning : bool;
  (* What is left of a `for`'s sequence, which the next turn walks on
     from; nothing for a loop written without one. *)
  walking : oexpr option;
}

(** Where a block's value goes: a function's, nowhere, the accumulator
    the next turn of a loop carries, or a value-form `if`/`match`'s --
    an expression inside the function, which a `return` there leaves
    rather than supplies. *)
type position = Tail | Effect | InLoop of oloop | Value

(** What a translation reads. *)
(* --- polymorphic parameters ---

   OCaml takes a polymorphic parameter only as a record with a
   polymorphic field, so each such parameter type is one record type,
   declared at the top of the module (docs/target_ocaml.md, "Polymorphic
   parameters"). *)

let no_info = { file = "<ocaml>"; row1 = 1; col1 = 0; row2 = 1; col2 = 0 }

(** Every type variable named in a type, bound or not. typ -> [string] *)
let rec type_vars type_ =
  match type_ with
  | TVar (_, v, _, _) -> [ v ]
  | TList (_, e, _) -> type_vars e
  | TTuple (_, es, _) | TCon (_, _, es, _) -> List.concat_map type_vars es
  | TFunction (_, ps, r, _, _, _, _) -> List.concat_map type_vars ps @ type_vars r
  | TForall (_, _, b, _) -> type_vars b
  | _ -> []

(** A polymorphic parameter's body with its own variables renamed `b0`,
    `b1`, ... and every part naming none of them a hole `h0`, `h1`, ...;
    answers the shaped body and the holes' count. Two parameter types
    with one shape share a record, whatever fills the holes.
    typ -> (typ, int) *)
let poly_shape forall =
  let index v bound =
    let rec go i = function
      | [] -> 0
      | x :: rest -> if x = v then i else go (i + 1) rest
    in
    go 0 bound
  in
  let rec shape bound holes t =
    if not (List.exists (fun v -> List.mem v bound) (type_vars t)) then
      (TVar (no_info, Printf.sprintf "h%d" holes, 0, true), holes + 1)
    else
      match t with
      | TVar (i, v, s, r) -> (TVar (i, Printf.sprintf "b%d" (index v bound), s, r), holes)
      | TList (i, e, s) ->
          let e, holes = shape bound holes e in
          (TList (i, e, s), holes)
      | TTuple (i, es, s) ->
          let es, holes = shape_all bound holes es in
          (TTuple (i, es, s), holes)
      | TCon (i, c, es, s) ->
          let es, holes = shape_all bound holes es in
          (TCon (i, c, es, s), holes)
      | TFunction (i, ps, r, a, b, c, d) ->
          let ps, holes = shape_all bound holes ps in
          let r, holes = shape bound holes r in
          (TFunction (i, ps, r, a, b, c, d), holes)
      | TForall (i, vs, body, s) ->
          let bound = bound @ vs in
          let body, holes = shape bound holes body in
          (TForall (i, List.map (fun v -> Printf.sprintf "b%d" (index v bound)) vs, body, s), holes)
      | t -> (t, holes)
  and shape_all bound holes ts =
    List.fold_left
      (fun (out, holes) t ->
        let t, holes = shape bound holes t in
        (out @ [ t ], holes))
      ([], holes) ts
  in
  match forall with
  | TForall (_, vs, body, _) -> shape vs 0 body
  | t -> (t, 0)

(** What tells two polymorphic parameter types apart: their shape.
    typ -> string *)
let poly_key forall =
  let shaped, _ = poly_shape forall in
  let count = match forall with TForall (_, vs, _, _) -> List.length vs | _ -> 0 in
  Printf.sprintf "%d.%s" count (pprint_type default_config shaped)

(** Every polymorphic parameter type in a type, at any depth.
    typ -> [typ] *)
let rec param_foralls type_ =
  match type_ with
  | TFunction (_, ps, r, _, _, _, _) ->
      List.concat_map
        (fun p -> (match p with TForall _ -> [ p ] | _ -> []) @ param_foralls p)
        ps
      @ param_foralls r
  | TForall (_, _, b, _) -> param_foralls b
  | TList (_, e, _) -> param_foralls e
  | TTuple (_, es, _) | TCon (_, _, es, _) -> List.concat_map param_foralls es
  | _ -> []

type ctx = {
  tmap : typ IntMap.t;
  (* The record each polymorphic parameter type is passed as, by
     `poly_key`, and the parameters in scope that are one, by name. *)
  polys : (string * string) list;
  poly_params : string SMap.t;
  printing : Analyses.effects;
  (* The program's functions that can change what a caller sees, and
     whether a call this module cannot follow is taken to (see
     `changing_functions`). *)
  defined : StringSet.t;
  changing : StringSet.t;
  unknown_changes : bool;
  prefix : string;
  (* The names currently declared `var`, which are OCaml `ref`s: a read
     of one is `!x` rather than `x`. Pyking refuses to shadow a `var`,
     so a name in here means the same cell wherever it is read. *)
  refs : StringSet.t;
  (* The `loop`s being translated, innermost last. *)
  loops : oloop list;
  (* What each definition's type variables turned out to be, and those
     of the one being translated now. *)
  specialisations : (string * typ) list IntMap.t;
  specialised : (string * typ) list;
  (* The exception a `return` raises to leave the function it is in, and
     the cell it leaves its value in; absent until a body is found to
     need one. *)
  escape : (string * string) option;
  (* What each name a module was imported under actually names, so that
     `nm.sum` finds the module `numerical`. *)
  modules : (string * string) list;
  (* Which of each module's names the target's own source provides, so
     that `foo.g1` reaches Foo_external and `foo.f1` reaches Foo. *)
  external_fields : (string * string list) list;
  (* This module's own name, and the names it declared rather than
     defined -- the host's half of it. *)
  own_module : string;
  own_external : string list;
  names : string SMap.t;
  (* Every datatype this module can see, by canonical name, and -- while
     a datatype's printer is being written -- the printer each of its
     type variables is printed with. *)
  datatypes : datatype SMap.t;
  shows : (string * oexpr) list;
  (* Whether those printers are handed the path as well (a printer that
     takes one passes it on), and the path a value formatted here is
     inside: the arrays and mutable structs being formatted further out,
     `[]` where formatting starts (docs/target_ocaml.md, "Var structs"). *)
  shows_path : bool;
  path : oexpr;
  (* Whether the Stdlib has `List.take` and `List.drop` (OCaml 5.3 on). *)
  slices : bool;
  (* The program's classes and interfaces. *)
  classes : Classes.table;
}

(** What a translation accumulates. *)
type acc = {
  temporaries : int;
  needs_quote : bool;
  needs_list_printer : bool;
  needs_float : bool;
  needs_range : bool;
  conversions : string list;
}

(** The OCaml name a Pyking name is translated to, as `plan_names`
    settled it. ctx -> string -> string *)
let mangle ctx name =
  match SMap.find_opt name ctx.names with
  | Some found -> found
  | None -> mangle_base name

(** A fresh evaluation-order temporary name. ctx -> acc -> (string, acc) *)
let fresh_name ctx acc =
  let acc = { acc with temporaries = acc.temporaries + 1 } in
  (Printf.sprintf "%s%d" ctx.prefix acc.temporaries, acc)

(** A Pyking assignment target as an OCaml binding pattern.
    ctx -> assign_target -> opattern *)
let rec target_pattern ctx target =
  match target with
  | TargetName (_, name, _) -> OPatName (mangle ctx name)
  | TargetTuple (_, elements, _) ->
      OPatTuple (List.map (target_pattern ctx) elements)

(** A target read back as an expression: what a loop's accumulator holds
    on the turn it is bound. ctx -> assign_target -> oexpr *)
let rec target_expr ctx target =
  match target with
  | TargetName (_, name, _) -> OVar (mangle ctx name)
  | TargetTuple (_, elements, _) -> OTuple (List.map (target_expr ctx) elements)

(** The run of consecutive defs beginning at start.
    [stmt] -> int -> [stmt] *)
let function_run stmts start =
  let rec go index run =
    if index >= List.length stmts then List.rev run
    else
      match List.nth stmts index with
      | SFunctionDef _ as s -> go (index + 1) (s :: run)
      | _ -> List.rev run
  in
  go start []

(** The names the defs in stmts bind, as OCaml spells them.
    ctx -> [stmt] -> StringSet.t *)
let later_functions ctx stmts =
  List.fold_left
    (fun found s ->
      match s with
      | SFunctionDef (_, name, _, _, _, _, _, _, _) ->
          StringSet.add (mangle ctx name) found
      | _ -> found)
    StringSet.empty stmts

(** The names a statement binds where the rest of its block can see
    them, which is what makes moving a `def` past it change what that
    `def` reads. stmt -> StringSet.t *)
let bound_names stmt =
  let rec target_names target =
    match target with
    | TargetName (_, name, _) -> [ name ]
    | TargetTuple (_, parts, _) -> List.concat_map target_names parts
  in
  match stmt with
  | SLet (_, target, _, _, _, _, _) | SLetStmt (_, target, _, _, _, _) ->
      StringSet.of_list (target_names target)
  | SVar (_, name, _, _, _) -> StringSet.singleton name
  | SFunctionDef (_, name, _, _, _, _, _, _, _) -> StringSet.singleton name
  | _ -> StringSet.empty

(** stmts with every `def` written after each `def` it names, which is
    what OCaml needs: a group naming each other is one `let rec ... and
    ...`, written together, and a function is in scope only below its
    `let`. A `def` naming one written further down is moved to join it,
    and so is one naming a `def` that moves -- each to just after the
    last `def` it reaches, the ones it calls first. A `def` binds no
    value and runs nothing, so moving one changes nothing -- unless
    something it moves past names it, or rebinds a name its body reads,
    which is refused. Only this list is reordered; a nested block is its
    own. [stmt] -> [stmt] *)
let regroup stmts =
  let all = Array.of_list stmts in
  let count = Array.length all in
  let def_name index =
    match all.(index) with
    | SFunctionDef (_, name, _, _, _, _, _, _, _) -> Some name
    | _ -> None
  in
  let defs = List.filter (fun i -> def_name i <> None) (List.init count Fun.id) in
  (* Over-reported on purpose: a name the body binds itself only moves a
     definition down past others, which is safe where nothing between
     names it. *)
  let reads = List.map (fun i -> (i, collect_identifiers [ all.(i) ])) defs in
  let named i = List.filter (fun j -> j <> i && StringSet.mem (Option.get (def_name j)) (List.assoc i reads)) defs in
  let calls = List.map (fun i -> (i, named i)) defs in
  (* Where each `def` is written: after the statement at its slot, which
     is its own place or the slot of a `def` it names, if that is further
     down. A group naming each other shares one slot. *)
  let slots = Hashtbl.create 16 in
  List.iter (fun i -> Hashtbl.replace slots i i) defs;
  let rec settle () =
    let moved =
      List.fold_left
        (fun moved i ->
          let slot =
            List.fold_left (fun slot j -> max slot (Hashtbl.find slots j)) (Hashtbl.find slots i) (List.assoc i calls)
          in
          if slot > Hashtbl.find slots i then (Hashtbl.replace slots i slot; true) else moved)
        false defs
    in
    if moved then settle ()
  in
  settle ();
  let moving = List.filter (fun i -> Hashtbl.find slots i > i) defs in
  if moving = [] then stmts
  else begin
    List.iter
      (fun index ->
        let last = Hashtbl.find slots index in
        let between = List.filter (fun j -> j > index && j <= last) (List.init count Fun.id) in
        let mine = Option.get (def_name index) in
        let refuse reason =
          unsupported (stmt_info all.(index))
            (String.concat ""
               [
                 Printf.sprintf "`%s` names a `def` written further down: " mine;
                 "OCaml binds a group of mutually recursive functions with ";
                 "`let rec ... and ...`, which has to be written together, ";
                 "and this one cannot be moved down to join it -- ";
                 reason;
               ])
        in
        (* Moved past something that names it, it would be read before it
           is written -- a `def` that names it moves too; moved past
           something that binds a name its body reads, it would be given
           the later binding. *)
        if
          List.exists
            (fun j -> def_name j = None && StringSet.mem mine (collect_identifiers [ all.(j) ]))
            between
        then refuse (Printf.sprintf "`%s` is named in between" mine);
        let passed =
          List.fold_left
            (fun found j -> if def_name j = None then StringSet.union found (bound_names all.(j)) else found)
            StringSet.empty between
        in
        let shadowed = StringSet.inter passed (List.assoc index reads) in
        match StringSet.elements shadowed with
        | [] -> ()
        | first :: _ ->
            refuse
              (Printf.sprintf
                 "`%s` is bound again in between, so moving it would give it the later one"
                 first))
      moving;
    (* The `def`s sharing a slot, the ones called first: a `def` goes
       once every one it reaches has gone or reaches it back, the
       earliest written first. So each group naming each other is
       consecutive, below everything it calls. *)
    let reaches i =
      let rec go seen frontier =
        match frontier with
        | [] -> seen
        | j :: rest ->
            let fresh = List.filter (fun k -> not (List.mem k seen)) (List.assoc j calls) in
            go (seen @ fresh) (rest @ fresh)
      in
      go [] [ i ]
    in
    let reach = List.map (fun i -> (i, reaches i)) defs in
    let rank = Hashtbl.create 16 in
    let rec order left next =
      match left with
      | [] -> ()
      | _ ->
          let ready i =
            List.for_all
              (fun j -> (not (List.mem j left)) || List.mem i (List.assoc j reach))
              (List.assoc i reach)
          in
          let first = match List.find_opt ready left with Some i -> i | None -> List.hd left in
          (* first's whole group goes with it. *)
          let group =
            List.filter
              (fun j -> j = first || (List.mem j (List.assoc first reach) && List.mem first (List.assoc j reach)))
              left
          in
          List.iteri (fun k j -> Hashtbl.replace rank j (next + k)) group;
          order (List.filter (fun j -> not (List.mem j group)) left) (next + List.length group)
    in
    let by_slot = List.sort_uniq compare (List.map (fun i -> Hashtbl.find slots i) defs) in
    List.iter
      (fun slot -> order (List.filter (fun i -> Hashtbl.find slots i = slot) defs) 0)
      by_slot;
    let key index =
      match Hashtbl.find_opt slots index with
      | Some slot -> (slot, 1 + Hashtbl.find rank index)
      | None -> (index, 0)
    in
    List.map snd
      (List.stable_sort
         (fun (a, _) (b, _) -> compare (key a) (key b))
         (List.mapi (fun index stmt -> (index, stmt)) stmts))
  end

(** Raises Unsupported if a def in run names one in later with something
    other than a def in between (docs/target_ocaml.md, "A def naming one
    written further down, with something in between").
    [stmt] -> [StringSet.t] -> StringSet.t -> () *)
let check_no_split_group run free_sets later =
  let names =
    List.fold_left
      (fun set f ->
        match f with
        | SFunctionDef (_, name, _, _, _, _, _, _, _) -> StringSet.add name set
        | _ -> set)
      StringSet.empty run
  in
  List.iter2
    (fun func used ->
      let reached =
        List.sort compare
          (StringSet.elements
             (StringSet.diff (StringSet.inter used later) names))
      in
      match reached with
      | [] -> ()
      | first :: _ ->
          let name =
            match func with
            | SFunctionDef (_, name, _, _, _, _, _, _, _) -> name
            | _ -> ""
          in
          unsupported (stmt_info func)
            (Printf.sprintf
               "`%s` names `%s`, which is written further down with something \
                in between: OCaml binds a group of mutually recursive \
                functions with `let rec ... and ...`, which has to be written \
                together"
               name first))
    run free_sets

(* What a `break`/`continue` OCaml cannot place is refused with. The
   guard rewrite in `block` covers the common shapes; this is what is
   left (docs/target_ocaml.md, "A break that is neither in tail position
   nor a guard"). *)
let no_early_exit =
  "a `break`/`continue` with statements after it: OCaml has no early exit, \
   so only one in tail position -- or one guarding the rest of the body -- \
   can be compiled"

(** The name of the statement node kind, for a refusal with nothing
    better to say. stmt -> string *)
let stmt_kind_name s =
  match s with
  | SLet _ -> "SLet"
  | SLetStmt _ -> "SLetStmt"
  | SVar _ -> "SVar"
  | SMutateTuple _ -> "SMutateTuple"
  | SMutate _ -> "SMutate"
  | SSetIndex _ -> "SSetIndex"
  | SSetDeref _ -> "SSetDeref"
  | SSetField _ -> "SSetField"
  | SReturn _ -> "SReturn"
  | SReturnStmt _ -> "SReturnStmt"
  | SExprStmt _ -> "SExprStmt"
  | SLoop _ -> "SLoop"
  | SBreak _ -> "SBreak"
  | SContinue _ -> "SContinue"
  | SIf _ -> "SIf"
  | SFunctionDef _ -> "SFunctionDef"
  | SFunctionSig _ -> "SFunctionSig"
  | SMatch _ -> "SMatch"
  | SImport _ -> "SImport"
  | SDatatype _ -> "SDatatype"
  | SClass _ -> "SClass"

let escape_char c =
  match c with
  | '\\' -> "\\\\"
  | '"' -> "\\\""
  | '\n' -> "\\n"
  | '\t' -> "\\t"
  | '\r' -> "\\r"
  | c -> String.make 1 c

(** s as a double-quoted OCaml string literal. string -> string *)
let quote s =
  let buffer = Buffer.create (String.length s + 2) in
  Buffer.add_char buffer '"';
  String.iter (fun c -> Buffer.add_string buffer (escape_char c)) s;
  Buffer.add_char buffer '"';
  Buffer.contents buffer

(** type_ with each named variable replaced by what it turned out to be.
    (string, typ) list -> typ -> typ *)
let rec substituted bindings type_ =
  if bindings = [] then type_
  else
    match type_ with
    | TVar (_, name, _, true) -> (
        match List.assoc_opt name bindings with
        | Some found -> found
        | None -> type_)
    | TList (info, element, sym) ->
        TList (info, substituted bindings element, sym)
    | TTuple (info, elements, sym) ->
        TTuple (info, List.map (substituted bindings) elements, sym)
    | TFunction (info, params, result, sym, tmsym, node, implicits) ->
        TFunction
          ( info,
            List.map (substituted bindings) params,
            substituted bindings result,
            sym,
            tmsym,
            node,
            implicits )
    | TForall (info, vars, inner, sym) ->
        TForall (info, vars, substituted bindings inner, sym)
    | type_ -> type_

(** The type the checker gave this expression. ctx -> expr -> typ *)
let type_of ctx e =
  let found = IntMap.find (expr_sym e) ctx.tmap in
  substituted ctx.specialised found

(* --- specialising a definition that prints a type variable ---

   OCaml has no runtime type, so a value of a type variable cannot be
   printed there at all. A definition every caller in this module uses at
   one type is compiled at that type instead, which is what the four
   `print`s of a parameter in the suite need. See
   docs/target_ocaml.md, "Printing a polymorphic value". *)

(** every variable in type_, in order of first appearance.
    typ -> [string] *)
let rec variables_in type_ =
  match type_ with
  | TVar (_, name, _, true) -> [ name ]
  | TList (_, element, _) -> variables_in element
  | TTuple (_, elements, _) -> List.concat_map variables_in elements
  | TFunction (_, params, result, _, _, _, _) ->
      List.concat_map variables_in params @ variables_in result
  | TForall (_, _, inner, _) -> variables_in inner
  | _ -> []

(** What declared's variables have to be for it to be actual. `None`
    where the two disagree about one of them.
    typ -> typ -> (string, typ) list -> (string, typ) list option *)
let rec matched declared actual found =
  match (declared, actual) with
  | TForall (_, _, inner, _), _ -> matched inner actual found
  | _, TForall (_, _, inner, _) -> matched declared inner found
  | TVar (_, name, _, true), _ -> (
      match List.assoc_opt name found with
      | None -> Some (found @ [ (name, actual) ])
      | Some already ->
          if Typesystem.same_type already actual then Some found else None)
  | TList (_, mine, _), TList (_, theirs, _) -> matched mine theirs found
  | TTuple (_, mine, _), TTuple (_, theirs, _)
    when List.length mine = List.length theirs ->
      List.fold_left2
        (fun found mine theirs ->
          match found with None -> None | Some found -> matched mine theirs found)
        (Some found) mine theirs
  | TFunction (_, mine, my_result, _, _, _, _),
    TFunction (_, theirs, their_result, _, _, _, _)
    when List.length mine = List.length theirs ->
      let found =
        List.fold_left2
          (fun found mine theirs ->
            match found with
            | None -> None
            | Some found -> matched mine theirs found)
          (Some found) mine theirs
      in
      (match found with
      | None -> None
      | Some found -> matched my_result their_result found)
  | _ -> Some found

(** One `def` per name in stmts, and only where that name is never used
    except as the callee of a call -- the two things that make reading
    a definition's instantiations off its call sites safe.
    [stmt] -> IntMap key is the def's symbol.
    [stmt] -> (string, stmt) list *)
let callable_definitions stmts =
  let counted =
    Walk.fold_stmts
      (fun found node ->
        match node with
        | Walk.NStmt (SFunctionDef (_, name, _, _, _, _, _, _, _) as node) ->
            (name, node) :: found
        | _ -> found)
      [] stmts
  in
  let names = List.map fst counted in
  let once name = List.length (List.filter (fun n -> n = name) names) = 1 in
  List.filter (fun (name, _) -> once name) counted

(** Every call in stmts, as (callee name, arguments).
    [stmt] -> (string, [expr]) list *)
let calls_in stmts =
  Walk.fold_stmts
    (fun found node ->
      match node with
      | Walk.NExpr (ECall (_, EVar (_, name, _), args, _)) ->
          found @ [ (name, arg_exprs args) ]
      | _ -> found)
    [] stmts

(** Whether name is read anywhere but as the callee of a call: a
    definition handed somewhere is used at whatever type that place
    wants, which its call sites do not say. [stmt] -> string -> bool *)
let used_as_value stmts name =
  let callees =
    Walk.fold_stmts
      (fun found node ->
        match node with
        | Walk.NExpr (ECall (_, (EVar (_, called, _) as callee), _, _))
          when called = name ->
            expr_sym callee :: found
        | _ -> found)
      [] stmts
  in
  Walk.exists_stmts
    (fun node ->
      match node with
      | Walk.NExpr (EVar (_, read, sym)) ->
          read = name && not (List.mem sym callees)
      | _ -> false)
    stmts

(** What each definition's type variables turn out to be, where every
    call in the module agrees and nothing else uses the name. A
    definition no entry names is compiled as written.
    [stmt] -> typ IntMap.t -> (string, typ) list IntMap.t *)
let specialisations stmts tmap =
  let calls = calls_in stmts in
  List.fold_left
    (fun found (name, node) ->
      let sym = stmt_sym node in
      match IntMap.find_opt sym tmap with
      | None -> found
      | Some declared ->
          if variables_in declared = [] || used_as_value stmts name then found
          else
            let params =
              match declared with
              | TForall (_, _, TFunction (_, params, _, _, _, _, _), _)
              | TFunction (_, params, _, _, _, _, _) ->
                  params
              | _ -> []
            in
            let mine = List.filter (fun (called, _) -> called = name) calls in
            if mine = [] then found
            else
              let settled =
                List.fold_left
                  (fun settled (_, args) ->
                    match settled with
                    | None -> None
                    | Some settled ->
                        if List.length args <> List.length params then None
                        else
                          List.fold_left2
                            (fun settled param arg ->
                              match (settled, IntMap.find_opt (expr_sym arg) tmap) with
                              | None, _ -> None
                              | Some settled, None -> Some settled
                              | Some settled, Some actual ->
                                  matched param actual settled)
                            (Some settled) params args)
                  (Some []) mine
              in
              (match settled with
              | None -> found
              | Some settled ->
                  if
                    List.for_all
                      (fun v -> List.mem_assoc v settled)
                      (variables_in declared)
                  then IntMap.add sym settled found
                  else found))
    IntMap.empty (callable_definitions stmts)


(* The prelude this backend has (docs/target_ocaml.md, "Builtins"): two
   printers for what OCaml has no printing of its own for. *)

let list_printer = "pyk_string_of_int_list"

let list_printer_def =
  Printf.sprintf
    "let %s xs =\n  \"[\" ^ Stdlib.String.concat \", \" (Stdlib.List.map string_of_int xs) ^ \"]\""
    list_printer

let float_helper = "pyk_float_str"

(* builtin.ml's rule, in OCaml. The same algorithm every other backend
   emits, so one .out file holds for all of them. *)
let float_helper_def =
  String.concat "\n"
    [
      Printf.sprintf "let %s x =" float_helper;
      "  if x <> x then \"nan\"";
      "  else if x = infinity then \"inf\"";
      "  else if x = neg_infinity then \"-inf\"";
      "  else";
      "    let negative = x < 0.0 || (x = 0.0 && 1.0 /. x < 0.0) in";
      "    let sign = if negative then \"-\" else \"\" in";
      "    let a = abs_float x in";
      "    if a = 0.0 then sign ^ \"0.0\"";
      "    else";
      "      let rec shortest p =";
      "        let s = Stdlib.Printf.sprintf \"%.*e\" p a in";
      "        if p >= 16 || float_of_string s = a then s else shortest (p + 1)";
      "      in";
      "      let s = shortest 0 in";
      "      let at = Stdlib.String.index s 'e' in";
      "      let digits =";
      "        Stdlib.String.concat \"\" (Stdlib.String.split_on_char '.' (Stdlib.String.sub s 0 at))";
      "      in";
      "      let rec trim n =";
      "        if n > 1 && digits.[n - 1] = '0' then trim (n - 1) else n";
      "      in";
      "      let digits = Stdlib.String.sub digits 0 (trim (Stdlib.String.length digits)) in";
      "      let len = Stdlib.String.length digits in";
      "      let decpt =";
      "        int_of_string (Stdlib.String.sub s (at + 1) (Stdlib.String.length s - at - 1))";
      "        + 1";
      "      in";
      "      let zeros n = Stdlib.String.make (max 0 n) '0' in";
      "      if decpt <= -4 || decpt > 16 then";
      "        let mantissa =";
      "          if len = 1 then digits";
      "          else Stdlib.String.sub digits 0 1 ^ \".\" ^ Stdlib.String.sub digits 1 (len - 1)";
      "        in";
      "        sign ^ mantissa ^ \"e\" ^ string_of_int (decpt - 1)";
      "      else if decpt <= 0 then sign ^ \"0.\" ^ zeros (-decpt) ^ digits";
      "      else if decpt >= len then sign ^ digits ^ zeros (decpt - len) ^ \".0\"";
      "      else";
      "        sign ^ Stdlib.String.sub digits 0 decpt ^ \".\"";
      "        ^ Stdlib.String.sub digits decpt (len - decpt)";
    ]

let range_helper = "pyk_range"

(* builtin.ml's rule, in OCaml: the Ints from start up to but not
   including stop, stepping by step. `List.init` covers the one-argument
   form on its own, so only the other two reach this. *)
let range_helper_def =
  String.concat "\n"
    [
      Printf.sprintf "let %s start stop step =" range_helper;
      "  if step = 0 then failwith \"'range' step must not be zero\";";
      "  let rec go n out =";
      "    if (step > 0 && n >= stop) || (step < 0 && n <= stop) then";
      "      Stdlib.List.rev out";
      "    else go (n + step) (n :: out)";
      "  in";
      "  go start []";
    ]

(* --- characters ---

   A Char is an OCaml int, its code point, and a String is UTF-8 counted
   in code points (builtin.ml, "characters"). Each helper below stands
   alone, so they can be written in whatever order the program first
   needed them; they ride along in `conversions`. *)

let char_text_helper = "pyk_char_text"
let char_quote_helper = "pyk_quote_char"
let char_length_helper = "pyk_char_length"
let char_get_helper = "pyk_char_at"
let chars_helper = "pyk_chars"
let char_of_int_helper = "pyk_char_of_int"
let char_of_string_helper = "pyk_char_of_string"

(** The lines of a character helper, or None for another name.
    string -> [string]? *)
let char_helper_lines name =
  if name = char_text_helper then
    Some
      [
        Printf.sprintf "let %s c =" name;
        "  let out = Stdlib.Buffer.create 4 in";
        "  Stdlib.Buffer.add_utf_8_uchar out (Stdlib.Uchar.of_int c);";
        "  Stdlib.Buffer.contents out";
      ]
  else if name = char_quote_helper then
    Some
      [
        Printf.sprintf "let %s c =" name;
        "  match c with";
        "  | 0x27 -> \"'\\\\''\"";
        "  | 0x5C -> \"'\\\\\\\\'\"";
        "  | 0x0A -> \"'\\\\n'\"";
        "  | 0x09 -> \"'\\\\t'\"";
        "  | 0x0D -> \"'\\\\r'\"";
        "  | 0x00 -> \"'\\\\0'\"";
        "  | _ ->";
        "      let out = Stdlib.Buffer.create 6 in";
        "      Stdlib.Buffer.add_char out '\\'';";
        "      Stdlib.Buffer.add_utf_8_uchar out (Stdlib.Uchar.of_int c);";
        "      Stdlib.Buffer.add_char out '\\'';";
        "      Stdlib.Buffer.contents out";
      ]
  else if name = char_length_helper then
    Some
      [
        Printf.sprintf "let %s s =" name;
        "  let rec go k n =";
        "    if k >= Stdlib.String.length s then n";
        "    else go (k + Stdlib.Uchar.utf_decode_length (Stdlib.String.get_utf_8_uchar s k)) (n + 1)";
        "  in";
        "  go 0 0";
      ]
  else if name = char_get_helper then
    Some
      [
        Printf.sprintf "let %s s i =" name;
        "  let rec go k j =";
        "    if i < 0 || k >= Stdlib.String.length s then invalid_arg \"index out of range\"";
        "    else";
        "      let d = Stdlib.String.get_utf_8_uchar s k in";
        "      if j = i then Stdlib.Uchar.to_int (Stdlib.Uchar.utf_decode_uchar d)";
        "      else go (k + Stdlib.Uchar.utf_decode_length d) (j + 1)";
        "  in";
        "  go 0 0";
      ]
  else if name = chars_helper then
    Some
      [
        Printf.sprintf "let %s s =" name;
        "  let rec go k out =";
        "    if k >= Stdlib.String.length s then Stdlib.List.rev out";
        "    else";
        "      let d = Stdlib.String.get_utf_8_uchar s k in";
        "      go (k + Stdlib.Uchar.utf_decode_length d) (Stdlib.Uchar.to_int (Stdlib.Uchar.utf_decode_uchar d) :: out)";
        "  in";
        "  go 0 []";
      ]
  else if name = char_of_int_helper then
    Some
      [
        Printf.sprintf "let %s n =" name;
        "  if n >= 0 && n <= 0x10FFFF && not (n >= 0xD800 && n <= 0xDFFF) then n else 0";
      ]
  else if name = char_of_string_helper then
    Some
      [
        Printf.sprintf "let %s s =" name;
        "  if s = \"\" then 0";
        "  else Stdlib.Uchar.to_int (Stdlib.Uchar.utf_decode_uchar (Stdlib.String.get_utf_8_uchar s 0))";
      ]
  else None

(* --- arrays ---

   An Array(T) is OCaml's own `T array`, shared by reference as Pyking's
   is. OCaml's bounds checks raise Invalid_argument, which says nothing a
   Pyking programmer wrote, so every index is checked here first and a
   bad one stops the program with interpreter.ml's message
   (docs/target_ocaml.md, "Arrays"). The helpers lean on each other, so
   `need_array` asks for what each one calls before the helper itself:
   the conversions are written in the order they were first needed. *)

let array_fail_helper = "pyk_array_fail"
let array_size_helper = "pyk_array_size"
let array_check_helper = "pyk_array_check"
let array_get_helper = "pyk_array_get"
let array_fill_helper = "pyk_array_fill"
let array_init_helper = "pyk_array_init"
let array_unfold_helper = "pyk_array_unfold"

(* Not an array helper, but it lives with them: what stops a cycle of
   arrays and mutable structs from printing forever. *)
let guard_helper = "pyk_guard"

(* A DynArray's helpers (docs/target_ocaml.md, "DynArrays"). *)
let dynarray_of_list_helper = "pyk_dynarray_of_list"
let dynarray_length_helper = "pyk_dynarray_length"
let dynarray_item_helper = "pyk_dynarray_item"
let dynarray_check_helper = "pyk_dynarray_check"
let dynarray_get_helper = "pyk_dynarray_get"
let dynarray_set_helper = "pyk_dynarray_set"
let dynarray_room_helper = "pyk_dynarray_room"
let dynarray_push_helper = "pyk_dynarray_push"
let dynarray_pop_helper = "pyk_dynarray_pop"
let dynarray_insert_helper = "pyk_dynarray_insert"
let dynarray_remove_helper = "pyk_dynarray_remove"
let dynarray_clear_helper = "pyk_dynarray_clear"
let dynarray_to_list_helper = "pyk_dynarray_to_list"

(* Slices', views' and copy_into's helpers (docs/target_ocaml.md,
   "Slices and views"). *)
let slice_bounds_helper = "pyk_slice_bounds"
let view_helper = "pyk_view"
let view_of_view_helper = "pyk_view_of_view"
let view_length_helper = "pyk_view_length"
let view_owner_helper = "pyk_view_owner"
let view_item_helper = "pyk_view_item"
let view_check_helper = "pyk_view_check"
let view_get_helper = "pyk_view_get"
let view_set_helper = "pyk_view_set"
let view_to_list_helper = "pyk_view_to_list"
let whole_helper = "pyk_whole"
let copy_into_helper = "pyk_copy_into"

(* `copy` and `deepcopy` (PYKING.md, "Copying"). A shallow copy is made
   for the type at the call: a new outermost store, the parts shared. A
   deep copy walks the value's own blocks (docs/target_ocaml.md,
   "Copying"). *)
let copy_dynarray_helper = "pyk_copy_dynarray"
let copy_mutmap_helper = "pyk_copy_mutmap"
let copy_view_helper = "pyk_copy_view"
let copy_block_helper = "pyk_copy_block"
let deepcopy_helper = "pyk_deepcopy"

(* Pointers' helpers (docs/target_ocaml.md, "Pointers"). *)
let ptr_cell_helper = "pyk_ptr_cell"
let ptr_elem_helper = "pyk_ptr_elem"
let ptr_view_elem_helper = "pyk_ptr_view_elem"
let ptr_field_helper = "pyk_ptr_field"
let ptr_same_helper = "pyk_ptr_same"
let ptr_store_helper = "pyk_ptr_store"
let equal_helper = "pyk_equal"

(** The helper that slices a value of this kind. string -> string *)
let slice_helper kind = "pyk_slice_" ^ kind

(* A MutMap's helpers (docs/target_ocaml.md, "MutMaps"). *)
let mutmap_set_helper = "pyk_mutmap_set"
let mutmap_of_list_helper = "pyk_mutmap_of_list"
let mutmap_items_helper = "pyk_mutmap_items"
let mutmap_keys_helper = "pyk_mutmap_keys"
let mutmap_values_helper = "pyk_mutmap_values"
let mutmap_get_helper = "pyk_mutmap_get"
let mutmap_get_or_helper = "pyk_mutmap_get_or"
let mutmap_has_helper = "pyk_mutmap_has"
let mutmap_length_helper = "pyk_mutmap_length"
let mutmap_remove_helper = "pyk_mutmap_remove"
let mutmap_discard_helper = "pyk_mutmap_discard"
let mutmap_clear_helper = "pyk_mutmap_clear"
let mutmap_walk_helper = "pyk_mutmap_walk"
let mutmap_walk_length_helper = "pyk_mutmap_walk_length"
let mutmap_walk_key_helper = "pyk_mutmap_walk_key"

(* A Map's own helpers (docs/target_ocaml.md, "Maps"); the rest are a
   MutMap's. *)
let map_of_list_helper = "pyk_map_of_list"
let map_get_helper = "pyk_map_get"

(* Writes a map's key of a type variable for an error message. *)
let show_key_helper = "pyk_show_key"

(** The helpers each array helper calls, nearest first. string -> [string] *)
let array_helper_needs name =
  if name = array_size_helper || name = array_check_helper then [ array_fail_helper ]
  else if name = array_get_helper then [ array_fail_helper; array_check_helper ]
  else if name = dynarray_check_helper then [ array_fail_helper; dynarray_length_helper ]
  else if name = dynarray_get_helper || name = dynarray_set_helper then
    [ array_fail_helper; dynarray_length_helper; dynarray_check_helper; dynarray_item_helper ]
  else if name = dynarray_push_helper then [ dynarray_room_helper ]
  else if name = dynarray_pop_helper then [ array_fail_helper; dynarray_item_helper ]
  else if name = dynarray_insert_helper then [ array_fail_helper; dynarray_room_helper ]
  else if name = dynarray_remove_helper then
    [ array_fail_helper; dynarray_length_helper; dynarray_check_helper; dynarray_item_helper ]
  else if name = dynarray_to_list_helper then [ dynarray_item_helper ]
  else if name = view_helper || name = view_of_view_helper || name = copy_into_helper then
    [ array_fail_helper ]
  else if name = view_check_helper then [ array_fail_helper ]
  else if name = view_get_helper || name = view_set_helper then [ array_fail_helper; view_check_helper ]
  else if name = slice_helper "string" then
    [ array_fail_helper; slice_bounds_helper; chars_helper; char_text_helper ]
  else if String.length name > 10 && String.sub name 0 10 = "pyk_slice_" && name <> slice_bounds_helper
  then [ array_fail_helper; slice_bounds_helper ]
  else if name = ptr_elem_helper || name = deepcopy_helper then [ array_fail_helper ]
  else if name = ptr_view_elem_helper then [ array_fail_helper; ptr_elem_helper ]
  else if name = equal_helper then [ ptr_same_helper ]
  else if name = map_of_list_helper then [ mutmap_set_helper; mutmap_of_list_helper ]
  else if name = map_get_helper then [ array_fail_helper ]
  else if name = mutmap_of_list_helper then [ mutmap_set_helper ]
  else if name = mutmap_keys_helper || name = mutmap_values_helper then [ mutmap_items_helper ]
  else if name = mutmap_get_helper || name = mutmap_remove_helper then [ array_fail_helper ]
  else if name = mutmap_walk_helper then [ mutmap_items_helper; mutmap_keys_helper ]
  else if name = mutmap_walk_length_helper then [ array_fail_helper ]
  else if name = array_fill_helper || name = array_init_helper || name = array_unfold_helper
  then [ array_fail_helper; array_size_helper ]
  else []

(** The lines of an array helper, or None for another name.
    string -> [string]? *)
let array_helper_lines name =
  if name = array_fail_helper then
    Some
      [
        "(* A runtime error: what was printed first stays printed. *)";
        Printf.sprintf "let %s message =" name;
        "  flush stdout;";
        "  prerr_endline (\"error: \" ^ message);";
        "  exit 1";
      ]
  else if name = array_size_helper then
    Some
      [
        Printf.sprintf "let %s n =" name;
        "  if n < 0 then";
        Printf.sprintf "    %s (\"an array's size is never negative, and this one is \" ^ string_of_int n)"
          array_fail_helper;
        "  else if n > Stdlib.Sys.max_array_length then";
        Printf.sprintf "    %s (\"an array of \" ^ string_of_int n ^ \" elements is more than this machine can hold\")"
          array_fail_helper;
      ]
  else if name = array_check_helper then
    Some
      [
        Printf.sprintf "let %s a i =" name;
        "  let n = Stdlib.Array.length a in";
        "  if i < 0 || i >= n then";
        Printf.sprintf "    %s" array_fail_helper;
        "      (\"the index \" ^ string_of_int i ^ \" is outside an array of \" ^ string_of_int n";
        "       ^ (if n = 1 then \" element\" else \" elements\"))";
      ]
  else if name = array_get_helper then
    Some
      [
        Printf.sprintf "let %s a i =" name;
        Printf.sprintf "  %s a i;" array_check_helper;
        "  Stdlib.Array.unsafe_get a i";
      ]
  else if name = array_fill_helper then
    Some
      [
        Printf.sprintf "let %s n v =" name;
        Printf.sprintf "  %s n;" array_size_helper;
        "  Stdlib.Array.make n v";
      ]
  else if name = array_init_helper then
    Some
      [
        "(* Element i is f i, called for i = 0, 1, ... in that order, which";
        "   Array.init does not promise. *)";
        Printf.sprintf "let %s n f =" name;
        Printf.sprintf "  %s n;" array_size_helper;
        "  if n = 0 then [||]";
        "  else begin";
        "    let a = Stdlib.Array.make n (f 0) in";
        "    for i = 1 to n - 1 do";
        "      Stdlib.Array.unsafe_set a i (f i)";
        "    done;";
        "    a";
        "  end";
      ]
  else if name = array_unfold_helper then
    Some
      [
        "(* Each element and the next state from the state before; the";
        "   last state is dropped. *)";
        Printf.sprintf "let %s n seed f =" name;
        Printf.sprintf "  %s n;" array_size_helper;
        "  if n = 0 then [||]";
        "  else begin";
        "    let first, state = f seed in";
        "    let a = Stdlib.Array.make n first in";
        "    let s = ref state in";
        "    for i = 1 to n - 1 do";
        "      let x, next = f !s in";
        "      Stdlib.Array.unsafe_set a i x;";
        "      s := next";
        "    done;";
        "    a";
        "  end";
      ]
  else if name = dynarray_of_list_helper then
    Some
      [
        "(* A DynArray is a cell holding its storage and its length. The storage";
        "   has room for at least the length, and a slot past it is None,";
        "   so it keeps no value alive; the cell is what every holder of";
        "   the DynArray shares. *)";
        Printf.sprintf "let %s xs =" name;
        "  let items = Stdlib.Array.of_list (Stdlib.List.map Stdlib.Option.some xs) in";
        "  ref (items, Stdlib.Array.length items)";
      ]
  else if name = dynarray_length_helper then
    Some [ Printf.sprintf "let %s v = snd !v" name ]
  else if name = dynarray_item_helper then
    Some
      [
        "(* The element at i, which is below the length. *)";
        Printf.sprintf "let %s v i =" name;
        "  match Stdlib.Array.unsafe_get (fst !v) i with Some x -> x | None -> assert false";
      ]
  else if name = dynarray_check_helper then
    Some
      [
        Printf.sprintf "let %s v i =" name;
        "  let n = pyk_dynarray_length v in";
        "  if i < 0 || i >= n then";
        "    pyk_array_fail";
        "      (\"the index \" ^ string_of_int i ^ \" is outside a DynArray of \" ^ string_of_int n";
        "       ^ (if n = 1 then \" element\" else \" elements\"))";
      ]
  else if name = dynarray_get_helper then
    Some
      [
        Printf.sprintf "let %s v i =" name;
        "  pyk_dynarray_check v i;";
        "  pyk_dynarray_item v i";
      ]
  else if name = dynarray_set_helper then
    Some
      [
        Printf.sprintf "let %s v i x =" name;
        "  pyk_dynarray_check v i;";
        "  Stdlib.Array.unsafe_set (fst !v) i (Some x)";
      ]
  else if name = dynarray_room_helper then
    Some
      [
        "(* The DynArray's storage with room for one more element: doubled where";
        "   it is full. *)";
        Printf.sprintf "let %s v =" name;
        "  let items, n = !v in";
        "  if n < Stdlib.Array.length items then items";
        "  else begin";
        "    let grown = Stdlib.Array.make (max 4 (2 * n)) None in";
        "    Stdlib.Array.blit items 0 grown 0 n;";
        "    grown";
        "  end";
      ]
  else if name = dynarray_push_helper then
    Some
      [
        Printf.sprintf "let %s v x =" name;
        "  let items = pyk_dynarray_room v in";
        "  let n = snd !v in";
        "  Stdlib.Array.unsafe_set items n (Some x);";
        "  v := (items, n + 1)";
      ]
  else if name = dynarray_pop_helper then
    Some
      [
        Printf.sprintf "let %s v =" name;
        "  let items, n = !v in";
        "  if n = 0 then pyk_array_fail \"pop from an empty DynArray\";";
        "  let last = pyk_dynarray_item v (n - 1) in";
        "  Stdlib.Array.unsafe_set items (n - 1) None;";
        "  v := (items, n - 1);";
        "  last";
      ]
  else if name = dynarray_insert_helper then
    Some
      [
        Printf.sprintf "let %s v i x =" name;
        "  let n = snd !v in";
        "  if i < 0 || i > n then";
        "    pyk_array_fail";
        "      (\"insert's index \" ^ string_of_int i ^ \" is outside 0 to \" ^ string_of_int n";
        "       ^ \", the DynArray's length\");";
        "  let items = pyk_dynarray_room v in";
        "  Stdlib.Array.blit items i items (i + 1) (n - i);";
        "  Stdlib.Array.unsafe_set items i (Some x);";
        "  v := (items, n + 1)";
      ]
  else if name = dynarray_remove_helper then
    Some
      [
        Printf.sprintf "let %s v i =" name;
        "  pyk_dynarray_check v i;";
        "  let items, n = !v in";
        "  let taken = pyk_dynarray_item v i in";
        "  Stdlib.Array.blit items (i + 1) items i (n - i - 1);";
        "  Stdlib.Array.unsafe_set items (n - 1) None;";
        "  v := (items, n - 1);";
        "  taken";
      ]
  else if name = dynarray_clear_helper then
    Some [ Printf.sprintf "let %s v = v := ([||], 0)" name ]
  else if name = dynarray_to_list_helper then
    Some
      [
        "(* The elements as they are now. *)";
        Printf.sprintf "let %s v = Stdlib.List.init (snd !v) (pyk_dynarray_item v)" name;
      ]
  else if name = ptr_cell_helper then
    Some
      [
        "(* A pointer is an object naming a place: what is there now, a way";
        "   to write it, and the place itself -- the store it is in and its";
        "   slot there -- which is what two pointers are compared by. A";
        "   `var` is a ref already, so a pointer to one is to the ref, which";
        "   lives as long as anything holds it. *)";
        Printf.sprintf "let %s r =" name;
        "  object method get = !r method set v = r := v method place = (Obj.repr r, 0) end";
      ]
  else if name = ptr_elem_helper then
    Some
      [
        "(* An array's element, the index checked as the address is taken. *)";
        Printf.sprintf "let %s a i =" name;
        "  let n = Stdlib.Array.length a in";
        "  if i < 0 || i >= n then";
        "    pyk_array_fail";
        "      (\"the index \" ^ string_of_int i ^ \" is outside an array of \" ^ string_of_int n ^ \" elements\");";
        "  object";
        "    method get = Stdlib.Array.unsafe_get a i";
        "    method set v = Stdlib.Array.unsafe_set a i v";
        "    method place = (Obj.repr a, i)";
        "  end";
      ]
  else if name = ptr_view_elem_helper then
    Some
      [
        "(* A view's element, which is its array's. *)";
        Printf.sprintf "let %s (owner, offset, length) i =" name;
        "  if i < 0 || i >= length then";
        "    pyk_array_fail";
        "      (\"the index \" ^ string_of_int i ^ \" is outside a view of \" ^ string_of_int length ^ \" elements\");";
        "  pyk_ptr_elem owner (offset + i)";
      ]
  else if name = ptr_field_helper then
    Some
      [
        "(* A mutable struct's field: the struct, the field's position, and how";
        "   to read and write it. *)";
        Printf.sprintf "let %s owner slot get set =" name;
        "  object method get = get () method set v = set v method place = (Obj.repr owner, slot) end";
      ]
  else if name = ptr_same_helper then
    Some
      [
        Printf.sprintf "let %s p q =" name;
        "  let store, slot = p#place and store', slot' = q#place in";
        "  store == store' && slot = slot'";
      ]
  else if name = ptr_store_helper then
    Some
      [
        "(* What a pointer is on the printing path as: the store it is in. *)";
        Printf.sprintf "let %s p = fst p#place" name;
      ]
  else if name = equal_helper then
    Some
      [
        "(* `==` on values that can hold a pointer or a Map: structural, as";
        "   OCaml's `=` is, except that two pointers are equal where they name";
        "   one place, and two Maps where they have the same keys, each with";
        "   an equal value, in any order. A pointer is the only object a";
        "   Pyking value holds, and a Map the only block of tag 200. *)";
        Printf.sprintf "let %s a b =" name;
        "  let rec equal a b =";
        "    if Obj.is_int a || Obj.is_int b then a == b";
        "    else";
        "      let tag = Obj.tag a in";
        "      if tag <> Obj.tag b then false";
        "      else if tag = Obj.object_tag then";
        "        pyk_ptr_same (Obj.obj a : < place : Obj.t * int >) (Obj.obj b : < place : Obj.t * int >)";
        "      else if tag = Obj.double_tag then (Obj.obj a : float) = (Obj.obj b : float)";
        "      else if tag = Obj.string_tag then (Obj.obj a : string) = (Obj.obj b : string)";
        "      else if tag = Obj.double_array_tag then (Obj.obj a : float array) = (Obj.obj b : float array)";
        "      else if tag = 200 then";
        "        let table v : (Obj.t, int * Obj.t) Stdlib.Hashtbl.t = Obj.obj (Obj.field v 0) in";
        "        let ta = table a and tb = table b in";
        "        Stdlib.Hashtbl.length ta = Stdlib.Hashtbl.length tb";
        "        && Stdlib.Hashtbl.fold";
        "             (fun k (_, v) same ->";
        "               same && match Stdlib.Hashtbl.find_opt tb k with Some (_, w) -> equal v w | None -> false)";
        "             ta true";
        "      else";
        "        let n = Obj.size a in";
        "        let rec fields i = i >= n || (equal (Obj.field a i) (Obj.field b i) && fields (i + 1)) in";
        "        n = Obj.size b && fields 0";
        "  in";
        "  equal (Obj.repr a) (Obj.repr b)";
      ]
  else if name = slice_bounds_helper then
    Some
      [
        "(* A slice's end, the length where it was left out, once both";
        "   bounds are checked: 0 <= low <= high <= the length. *)";
        Printf.sprintf "let %s what length low high =" name;
        "  let high = match high with Some high -> high | None -> length in";
        "  if low < 0 || low > high || high > length then";
        "    pyk_array_fail";
        "      (\"the slice \" ^ string_of_int low ^ \":\" ^ string_of_int high ^ \" is outside \" ^ what";
        "       ^ \" of \" ^ string_of_int length ^ (if length = 1 then \" element\" else \" elements\"));";
        "  high";
      ]
  else if name = slice_helper "list" then
    Some
      [
        Printf.sprintf "let %s xs low high =" name;
        "  let high = pyk_slice_bounds \"a list\" (Stdlib.List.length xs) low high in";
        "  Stdlib.List.filteri (fun i _ -> i >= low && i < high) xs";
      ]
  else if name = slice_helper "string" then
    Some
      [
        "(* By code point. *)";
        Printf.sprintf "let %s s low high =" name;
        "  let chars = pyk_chars s in";
        "  let high = pyk_slice_bounds \"a String\" (Stdlib.List.length chars) low high in";
        "  Stdlib.String.concat \"\" (Stdlib.List.map pyk_char_text (Stdlib.List.filteri (fun i _ -> i >= low && i < high) chars))";
      ]
  else if name = slice_helper "array" then
    Some
      [
        Printf.sprintf "let %s a low high =" name;
        "  let high = pyk_slice_bounds \"an array\" (Stdlib.Array.length a) low high in";
        "  Stdlib.Array.sub a low (high - low)";
      ]
  else if name = slice_helper "dynarray" then
    Some
      [
        Printf.sprintf "let %s v low high =" name;
        "  let items, n = !v in";
        "  let high = pyk_slice_bounds \"a DynArray\" n low high in";
        "  ref (Stdlib.Array.sub items low (high - low), high - low)";
      ]
  else if name = slice_helper "view" then
    Some
      [
        "(* A view's slice is an array. *)";
        Printf.sprintf "let %s (owner, offset, length) low high =" name;
        "  let high = pyk_slice_bounds \"a view\" length low high in";
        "  Stdlib.Array.sub owner (offset + low) (high - low)";
      ]
  else if name = view_helper || name = view_of_view_helper then
    let what, whole =
      if name = view_helper then ("an array", "a") else ("a view", "(owner, offset, length)")
    in
    Some
      ((if name = view_helper then
          [
            "(* A view is its array, where it starts in it, and its length: one";
            "   made once and shared, like the array's elements. *)";
          ]
        else [])
      @ [
          Printf.sprintf "let %s %s i j =" name whole;
        ]
      @ (if name = view_helper then
           [ "  let owner, offset, length = (a, 0, Stdlib.Array.length a) in" ]
         else [])
      @ [
          "  if i < 0 || i > j || j > length then";
          "    pyk_array_fail";
          Printf.sprintf
            "      (\"the view \" ^ string_of_int i ^ \":\" ^ string_of_int j ^ \" is outside %s of \""
            what;
          "       ^ string_of_int length ^ (if length = 1 then \" element\" else \" elements\"));";
          "  (owner, offset + i, j - i)";
        ])
  else if name = view_length_helper then
    Some [ Printf.sprintf "let %s (_, _, length) = length" name ]
  else if name = view_owner_helper then
    Some [ Printf.sprintf "let %s (owner, _, _) = owner" name ]
  else if name = view_item_helper then
    Some
      [
        Printf.sprintf "let %s (owner, offset, _) k = Stdlib.Array.unsafe_get owner (offset + k)" name;
      ]
  else if name = view_check_helper then
    Some
      [
        Printf.sprintf "let %s (_, _, n) i =" name;
        "  if i < 0 || i >= n then";
        "    pyk_array_fail";
        "      (\"the index \" ^ string_of_int i ^ \" is outside a view of \" ^ string_of_int n";
        "       ^ (if n = 1 then \" element\" else \" elements\"))";
      ]
  else if name = view_get_helper then
    Some
      [
        Printf.sprintf "let %s ((owner, offset, _) as w) k =" name;
        "  pyk_view_check w k;";
        "  Stdlib.Array.unsafe_get owner (offset + k)";
      ]
  else if name = view_set_helper then
    Some
      [
        Printf.sprintf "let %s ((owner, offset, _) as w) k x =" name;
        "  pyk_view_check w k;";
        "  Stdlib.Array.unsafe_set owner (offset + k) x";
      ]
  else if name = view_to_list_helper then
    Some
      [
        Printf.sprintf "let %s (owner, offset, length) =" name;
        "  Stdlib.List.init length (fun k -> Stdlib.Array.unsafe_get owner (offset + k))";
      ]
  else if name = whole_helper then
    Some
      [
        "(* An array as copy_into takes it: all of it. *)";
        Printf.sprintf "let %s a = (a, 0, Stdlib.Array.length a)" name;
      ]
  else if name = copy_dynarray_helper then
    Some
      [
        "(* copy of a DynArray: a new cell holding a copy of its storage. *)";
        Printf.sprintf "let %s v = let (items, n) = !v in ref (Stdlib.Array.copy items, n)" name;
      ]
  else if name = copy_mutmap_helper then
    Some
      [
        "(* copy of a MutMap: a new table and counter, the same entries. *)";
        Printf.sprintf "let %s (table, counter) = (Stdlib.Hashtbl.copy table, ref !counter)" name;
      ]
  else if name = copy_view_helper then
    Some
      [
        "(* copy of a view: one with the same bounds of a copy of its array. *)";
        Printf.sprintf "let %s (owner, offset, length) = (Stdlib.Array.copy owner, offset, length)" name;
      ]
  else if name = copy_block_helper then
    Some
      [
        "(* copy of a mutable struct: a new record holding the same fields. *)";
        Printf.sprintf "let %s (v : 'a) : 'a = Obj.obj (Obj.dup (Obj.repr v))" name;
      ]
  else if name = deepcopy_helper then
    Some
      [
        "(* deepcopy: a value equal to v sharing nothing writable with it,";
        "   made by walking its blocks. Each block met is copied once -- the";
        "   table of copies is by identity, bucketed by a hash of what each";
        "   block holds, which the copy never changes -- so what v shares and";
        "   its cycles its copy shares too. Strings and boxed Floats never";
        "   change and functions are shared, so they are kept; an object is";
        "   copied with Oo.copy, which gives it an identity of its own, and";
        "   then its instance variables; an extension constructor, which";
        "   tells a class pattern what an object is, is kept. A block's last";
        "   field is followed in a loop, so a long list copies in constant";
        "   stack. *)";

        Printf.sprintf "let %s (v : 'a) : 'a =" name;
        "  let copies : (int, (Obj.t * Obj.t) list) Stdlib.Hashtbl.t = Stdlib.Hashtbl.create 64 in";
        "  (* Every object of a Pyking class says what it is (`pyk_up`); the";
        "     one object without is a pointer, which stops the copy. An";
        "     object's table holds its methods' labels after its first two";
        "     slots, one in every other slot. *)";
        "  let pyk_up = Obj.repr (CamlinternalOO.public_method_label \"pyk_up\") in";
        "  let is_class_object o =";
        "    let methods = Obj.field o 0 in";
        "    let last = Obj.size methods - 1 in";
        "    let rec go i = i <= last && (Obj.field methods i == pyk_up || go (i + 2)) in";
        "    go 3";
        "  in";
        "  let known o =";
        "    match Stdlib.Hashtbl.find_opt copies (Stdlib.Hashtbl.hash o) with";
        "    | Some bucket -> Stdlib.List.assq_opt o bucket";
        "    | None -> None";
        "  in";
        "  let remember o c =";
        "    let h = Stdlib.Hashtbl.hash o in";
        "    let bucket = match Stdlib.Hashtbl.find_opt copies h with Some b -> b | None -> [] in";
        "    Stdlib.Hashtbl.replace copies h ((o, c) :: bucket)";
        "  in";
        "  let kept o =";
        "    let tag = Obj.tag o in";
        "    tag = Obj.string_tag || tag = Obj.double_tag || tag = Obj.closure_tag || tag = Obj.infix_tag";
        "    || tag = Obj.lazy_tag || tag = Obj.forward_tag || tag = Obj.abstract_tag || tag = Obj.custom_tag";
        "    || (tag = Obj.object_tag && Obj.size o > 0 && Obj.is_block (Obj.field o 0)";
        "        && Obj.tag (Obj.field o 0) = Obj.string_tag)";
        "  in";
        "  (* The copy of o, made and remembered, its fields still o's. *)";
        "  let start o =";
        "    let c =";
        "      if Obj.tag o = Obj.object_tag then begin";
        "        if not (is_class_object o) then";
        "          pyk_array_fail \"deepcopy met a pointer, which cannot be deep-copied: the place it points at is not part of the value\";";
        "        Obj.repr (Oo.copy (Obj.obj o : < >))";
        "      end";
        "      else Obj.dup o";
        "    in";
        "    remember o c;";
        "    c";
        "  in";
        "  let rec copy o =";
        "    if Obj.is_int o || kept o then o";
        "    else";
        "      match known o with";
        "      | Some c -> c";
        "      | None ->";
        "          let c = start o in";
        "          fill o c;";
        "          c";
        "  and fill o c =";
        "    let o = ref o and c = ref c and going = ref true in";
        "    while !going do";
        "      going := false;";
        "      let tag = Obj.tag !o in";
        "      if tag <> Obj.double_array_tag then begin";
        "        let first = if tag = Obj.object_tag then 2 else 0 in";
        "        let n = Obj.size !o in";
        "        for i = first to n - 2 do";
        "          Obj.set_field !c i (copy (Obj.field !o i))";
        "        done;";
        "        if n - 1 >= first then begin";
        "          let last = Obj.field !o (n - 1) in";
        "          if Obj.is_int last || kept last || Obj.tag last = Obj.object_tag then";
        "            Obj.set_field !c (n - 1) (copy last)";
        "          else";
        "            match known last with";
        "            | Some made -> Obj.set_field !c (n - 1) made";
        "            | None ->";
        "                let made = start last in";
        "                Obj.set_field !c (n - 1) made;";
        "                o := last;";
        "                c := made;";
        "                going := true";
        "        end";
        "      end";
        "    done";
        "  in";
        "  Obj.obj (copy (Obj.repr v))";
      ]
  else if name = copy_into_helper then
    Some
      [
        "(* Stdlib.Array.blit is memmove: right where the two overlap. *)";
        Printf.sprintf "let %s (downer, doffset, dlength) (sowner, soffset, slength) =" name;
        "  if slength > dlength then";
        "    pyk_array_fail";
        "      (\"copy_into copies \" ^ string_of_int slength";
        "       ^ (if slength = 1 then \" element\" else \" elements\")";
        "       ^ \" into \" ^ string_of_int dlength);";
        "  Stdlib.Array.blit sowner soffset downer doffset slength";
      ]
  else if name = mutmap_set_helper then
    Some
      [
        "(* A MutMap is a table from each key to its stamp and its value,";
        "   beside a counter. Putting a new key in or taking one out moves";
        "   the counter on, and a new key is stamped with it, so the stamps";
        "   are the order the keys were put in, and a `for` sees the counter";
        "   move. Replacing a value keeps the stamp. *)";
        Printf.sprintf "let %s (table, counter) k v =" name;
        "  match Stdlib.Hashtbl.find_opt table k with";
        "  | Some (stamp, _) -> Stdlib.Hashtbl.replace table k (stamp, v)";
        "  | None -> incr counter; Stdlib.Hashtbl.replace table k (!counter, v)";
      ]
  else if name = mutmap_of_list_helper then
    Some
      [
        Printf.sprintf "let %s pairs =" name;
        "  let d = (Stdlib.Hashtbl.create 8, ref 0) in";
        "  Stdlib.List.iter (fun (k, v) -> pyk_mutmap_set d k v) pairs;";
        "  d";
      ]
  else if name = mutmap_items_helper then
    Some
      [
        "(* The entries, in the order their keys were put in. *)";
        Printf.sprintf "let %s (table, _) =" name;
        "  Stdlib.Hashtbl.fold (fun k (stamp, v) out -> (stamp, (k, v)) :: out) table []";
        "  |> Stdlib.List.sort (fun (a, _) (b, _) -> compare (a : int) b)";
        "  |> Stdlib.List.map snd";
      ]
  else if name = mutmap_keys_helper then
    Some [ Printf.sprintf "let %s d = Stdlib.List.map fst (pyk_mutmap_items d)" name ]
  else if name = mutmap_values_helper then
    Some [ Printf.sprintf "let %s d = Stdlib.List.map snd (pyk_mutmap_items d)" name ]
  else if name = mutmap_get_helper then
    Some
      [
        "(* k's value; show writes a key as an error names it. *)";
        Printf.sprintf "let %s show (table, _) k =" name;
        "  match Stdlib.Hashtbl.find_opt table k with";
        "  | Some (_, v) -> v";
        "  | None -> pyk_array_fail (\"the MutMap has no key \" ^ show k)";
      ]
  else if name = mutmap_has_helper then
    Some [ Printf.sprintf "let %s (table, _) k = Stdlib.Hashtbl.mem table k" name ]
  else if name = mutmap_length_helper then
    Some [ Printf.sprintf "let %s (table, _) = Stdlib.Hashtbl.length table" name ]
  else if name = mutmap_get_or_helper then
    Some
      [
        Printf.sprintf "let %s (table, _) k default =" name;
        "  match Stdlib.Hashtbl.find_opt table k with Some (_, v) -> v | None -> default";
      ]
  else if name = mutmap_remove_helper then
    Some
      [
        Printf.sprintf "let %s show (table, counter) k =" name;
        "  match Stdlib.Hashtbl.find_opt table k with";
        "  | Some (_, v) -> Stdlib.Hashtbl.remove table k; incr counter; v";
        "  | None -> pyk_array_fail (\"the MutMap has no key \" ^ show k ^ \" to remove\")";
      ]
  else if name = mutmap_discard_helper then
    Some
      [
        Printf.sprintf "let %s (table, counter) k =" name;
        "  if Stdlib.Hashtbl.mem table k then (Stdlib.Hashtbl.remove table k; incr counter)";
      ]
  else if name = mutmap_clear_helper then
    Some
      [
        Printf.sprintf "let %s (table, counter) =" name;
        "  Stdlib.Hashtbl.reset table;";
        "  incr counter";
      ]
  else if name = mutmap_walk_helper then
    Some
      [
        "(* What a `for` walks: the keys as the walk begins, and the counter";
        "   as it was then. *)";
        Printf.sprintf "let %s ((_, counter) as d) =" name;
        "  (Stdlib.Array.of_list (pyk_mutmap_keys d), counter, !counter)";
      ]
  else if name = mutmap_walk_length_helper then
    Some
      [
        "(* Asked at every advance, the last included. *)";
        Printf.sprintf "let %s (keys, counter, start) =" name;
        "  if !counter <> start then";
        "    pyk_array_fail \"the MutMap changed while a for loop was reading it\";";
        "  Stdlib.Array.length keys";
      ]
  else if name = mutmap_walk_key_helper then
    Some [ Printf.sprintf "let %s (keys, _, _) i = Stdlib.Array.unsafe_get keys i" name ]
  else if name = map_of_list_helper then
    Some
      [
        "(* A Map is a MutMap's pair that is never written, in a block of a";
        "   tag no datatype reaches, so pyk_equal tells one in any value, in";
        "   any module, and compares it by its entries. *)";
        Printf.sprintf "let %s (pairs : ('k * 'v) list) : ('k, int * 'v) Stdlib.Hashtbl.t * int ref =" name;
        "  let table, counter = pyk_mutmap_of_list pairs in";
        "  let b = Obj.new_block 200 2 in";
        "  Obj.set_field b 0 (Obj.repr table);";
        "  Obj.set_field b 1 (Obj.repr counter);";
        "  Obj.obj b";
      ]
  else if name = show_key_helper then
    Some
      [
        "(* A key of a type variable, as an error names it: OCaml keeps no";
        "   type at run time, so it is written as it is held -- an Int, a";
        "   String quoted, a tuple of those. *)";
        Printf.sprintf "let %s k =" name;
        "  let rec show v =";
        "    if Obj.is_int v then string_of_int (Obj.obj v)";
        "    else if Obj.tag v = Obj.string_tag then pyk_quote (Obj.obj v)";
        "    else if Obj.tag v = 0 then";
        "      \"(\" ^ Stdlib.String.concat \", \" (Stdlib.List.init (Obj.size v) (fun i -> show (Obj.field v i))) ^ \")\"";
        "    else \"...\"";
        "  in";
        "  show (Obj.repr k)";
      ]
  else if name = map_get_helper then
    Some
      [
        Printf.sprintf "let %s show (table, _) k =" name;
        "  match Stdlib.Hashtbl.find_opt table k with";
        "  | Some (_, v) -> v";
        "  | None -> pyk_array_fail (\"the Map has no key \" ^ show k)";
      ]
  else if name = guard_helper then
    (* The path is what formatting is inside of, innermost first: an
       array or mutable struct met again on it is a cycle, and stops there.
       One only shared is not on it, so it prints in full each time. *)
    Some
      [
        "(* show, handed the path with value on it -- or `...` where value";
        "   is already being formatted further out. *)";
        Printf.sprintf "let %s path value show =" name;
        "  let key = Obj.repr value in";
        "  if Stdlib.List.memq key path then \"...\" else show (key :: path)";
      ]
  else None

(** acc, noting that the program needs the helper `name`.
    acc -> string -> acc *)
let need acc name =
  let one acc name =
    if List.mem name acc.conversions then acc
    else { acc with conversions = acc.conversions @ [ name ] }
  in
  List.fold_left one acc (array_helper_needs name @ [ name ])

(* The conversions OCaml's own would get wrong (builtin.ml, "what a
   conversion reads"): `int_of_string` reads "0x1F" and "1_000", and
   `int_of_float` of a NaN is whatever the hardware gives. *)

let int_helper = "pyk_int_of_string"
let truncate_helper = "pyk_truncate"
let float_parse_helper = "pyk_float_of_string"
let power_helper = "pyk_ipow"

(** The text of one conversion helper. string -> string *)
let conversion_def name =
  String.concat "\n"
    (match
       match char_helper_lines name with
       | Some lines -> Some lines
       | None -> array_helper_lines name
     with
     | Some lines -> lines
     | None ->
     if name = power_helper then
       [
         "(* An Int raised to an Int at least 0, by repeated squaring. *)";
         Printf.sprintf "let rec %s base exponent =" name;
         "  if exponent <= 0 then 1";
         "  else";
         Printf.sprintf "    let half = %s (base * base) (exponent / 2) in" name;
         "    if exponent mod 2 = 1 then base * half else half";
       ]
     else if name = int_helper then
       [
         Printf.sprintf "let %s s =" name;
         "  let n = Stdlib.String.length s in";
         "  let start = if n > 0 && (s.[0] = '-' || s.[0] = '+') then 1 else 0 in";
         "  let rec digits i = i = n || (s.[i] >= '0' && s.[i] <= '9' && digits (i + 1)) in";
         "  if start = n || not (digits start) then 0";
         "  else";
         "    match int_of_string_opt s with";
         "    | Some v when v >= -2147483648 && v <= 2147483647 -> v";
         "    | Some _ | None -> 0";
       ]
     else if name = truncate_helper then
       [
         Printf.sprintf "let %s x =" name;
         "  if Stdlib.Float.is_nan x then 0";
         "  else";
         "    let t = Stdlib.Float.trunc x in";
         "    if t < -2147483648.0 || t > 2147483647.0 then 0 else int_of_float t";
       ]
     else
       [
         Printf.sprintf "let %s s =" name;
         "  let n = Stdlib.String.length s in";
         "  let rec digits i = if i < n && s.[i] >= '0' && s.[i] <= '9' then digits (i + 1) else i in";
         "  let signed i = if i < n && (s.[i] = '-' || s.[i] = '+') then i + 1 else i in";
         "  let whole = digits (signed 0) in";
         "  let fraction =";
         "    if whole < n && s.[whole] = '.' then";
         "      let e = digits (whole + 1) in";
         "      if e = whole + 1 then -1 else e";
         "    else whole";
         "  in";
         "  let exponent =";
         "    if fraction >= 0 && fraction < n && (s.[fraction] = 'e' || s.[fraction] = 'E') then";
         "      let from = signed (fraction + 1) in";
         "      let e = digits from in";
         "      if e = from then -1 else e";
         "    else fraction";
         "  in";
         "  if s = \"inf\" || s = \"+inf\" then infinity";
         "  else if s = \"-inf\" then neg_infinity";
         "  else if s = \"nan\" then nan";
         "  else if whole > signed 0 && exponent = n then float_of_string s";
         "  else nan";
       ])

let quote_helper = "pyk_quote"

let quote_helper_def =
  String.concat "\n"
    [
      Printf.sprintf "let %s text =" quote_helper;
      "  let out = Stdlib.Buffer.create (Stdlib.String.length text + 2) in";
      "  Stdlib.Buffer.add_char out '\"';";
      "  Stdlib.String.iter";
      "    (fun c ->";
      "      match c with";
      "      | '\\\\' -> Stdlib.Buffer.add_string out \"\\\\\\\\\"";
      "      | '\"' -> Stdlib.Buffer.add_string out \"\\\\\\\"\"";
      "      | '\\n' -> Stdlib.Buffer.add_string out \"\\\\n\"";
      "      | '\\t' -> Stdlib.Buffer.add_string out \"\\\\t\"";
      "      | '\\r' -> Stdlib.Buffer.add_string out \"\\\\r\"";
      "      | '\\000' -> Stdlib.Buffer.add_string out \"\\\\0\"";
      "      | c -> Stdlib.Buffer.add_char out c)";
      "    text;";
      "  Stdlib.Buffer.add_char out '\"';";
      "  Stdlib.Buffer.contents out";
    ]

(** The OCaml spelling of an arithmetic operator, which OCaml gives one
    set of for ints and another for floats. The comparisons need no such
    choice: OCaml's are polymorphic and, on two floats, IEEE's.
    ctx -> expr -> string -> string *)
let numeric ctx operand spelling =
  (* A node the tail-call pass synthesized carries no type -- it was not
     in the tree the checker walked -- and only an Int one can be, since
     that pass rewrites calls and never introduces arithmetic of its
     own. *)
  match IntMap.find_opt (expr_sym operand) ctx.tmap with
  | Some (TFloat _) -> spelling ^ "."
  | _ -> spelling

(** The datatype a canonical name denotes, where this module can see it.
    ctx -> string -> datatype? *)
let datatype_of ctx canonical = SMap.find_opt canonical ctx.datatypes

(** A mutable struct field's label in the OCaml record it is kept in: its
    own name, or its position where it has none.
    int -> string option -> string *)
let field_label index label =
  match label with Some name -> mangle_base name | None -> Printf.sprintf "f%d" index

(** The labels of the mutable struct `canonical`'s fields, in order, or None
    where it is not a mutable struct. ctx -> string -> [string]? *)
let var_struct_labels ctx canonical =
  match datatype_of ctx canonical with
  | Some (Datatype (_, _, [ (_, fields) ], true)) ->
      Some (List.mapi (fun index (label, _) -> field_label index label) fields)
  | _ -> None

(** `C { a = x; b = y }` as pattern text, with `; _` where it names only
    some of the fields. string -> [(string, string)] -> bool -> string *)
let record_pattern ctor pairs some =
  Printf.sprintf "%s { %s%s }" ctor
    (String.concat "; " (List.map (fun (label, p) -> label ^ " = " ^ p) pairs))
    (if some then "; _" else "")

(** Whether the printer of the datatype `canonical` is handed the path
    (docs/target_ocaml.md, "Var structs"): whether a value of it can hold
    a cycle -- one that leads back through an array, a DynArray, a MutMap or a
    mutable struct to where it started -- or a type variable's value, which
    may. Such a value goes on the path itself before its fields are
    formatted, as the interpreter's does, so the cycle stops at whatever
    on it repeats first. Worked out from the
    declarations of the datatype's own module alone -- a type of another
    module counts as holding a cycle -- so every module that sees the
    datatype answers the same for it. ctx -> string -> bool *)
let takes_path ctx canonical =
  let home = fst (split_canonical canonical) in
  (* `around` is what the walk is inside of, innermost first: a
     datatype's name, or None for an array. Meeting a datatype again is a
     cycle, which counts where something mutable is on it. *)
  let rec datatype around c =
    match datatype_of ctx c with
    | None -> true
    | Some (Datatype (_, _, constructors, _)) ->
        List.exists
          (fun (_, fields) -> List.exists (fun (_, t) -> reaches (Some c :: around) t) fields)
          constructors
  and reaches around t =
    match t with
    | TVar _ -> true
    | TList (_, element, _) -> reaches around element
    | TTuple (_, elements, _) -> List.exists (reaches around) elements
    | TCon _ when held_element t <> None ->
        reaches (None :: around) (Option.get (held_element t))
    | TCon (_, c, args, _) -> (
        List.exists (reaches around) args
        || fst (split_canonical c) <> home
        ||
        let rec cycle around =
          match around with
          | [] -> None
          | Some d :: _ when d = c -> Some (mutable_ d)
          | None :: rest -> Option.map (fun _ -> true) (cycle rest)
          | Some d :: rest -> Option.map (fun m -> m || mutable_ d) (cycle rest)
        in
        match cycle around with
        | Some through_mutable -> through_mutable
        | None -> datatype around c)
    | _ -> false
  and mutable_ c =
    match datatype_of ctx c with
    | None | Some (Datatype (_, _, _, true)) -> true
    | Some _ -> false
  in
  datatype [] canonical

(** Whether a value of type t can hold a value of a type `leaf` picks.
    A datatype this module cannot see counts as holding one.
    ctx -> (typ -> bool) -> typ -> bool *)
let holds_such ctx leaf t =
  let rec go seen t =
    match t with
    | TList (_, element, _) -> go seen element
    | TTuple (_, elements, _) -> List.exists (go seen) elements
    | TCon _ when leaf t -> true
    | TCon (_, c, args, _) -> (
        List.exists (go seen) args
        || (not (List.mem c seen))
           &&
           match datatype_of ctx c with
           | None -> held_element t = None
           | Some (Datatype (_, _, constructors, _)) ->
               List.exists
                 (fun (_, fields) -> List.exists (fun (_, t) -> go (c :: seen) t) fields)
                 constructors)
    | _ -> false
  in
  go [] t

(** Whether a value of type t can hold a pointer, which `==` compares by
    the place it names rather than by what is there. ctx -> typ -> bool *)
let holds_pointer ctx t = holds_such ctx (fun t -> ptr_target t <> None) t

(** Whether `==` on values of type t is pyk_equal's rather than OCaml's
    `=`: where they can hold a pointer, or a Map, which is compared by its
    entries in any order. ctx -> typ -> bool *)
let compared_by_helper ctx t = holds_pointer ctx t || holds_such ctx (fun t -> map_parts t <> None) t

(** Whether a value of type t can hold an array or a mutable struct: one a
    call can change between the moment it is worked out and the moment
    it is formatted. ctx -> typ -> bool *)
let rec holds_mutable ctx t =
  match t with
  | TVar (_, _, _, constrained) -> constrained
  | TList (_, element, _) -> holds_mutable ctx element
  | TTuple (_, elements, _) -> List.exists (holds_mutable ctx) elements
  | TCon _ when held_element t <> None -> true
  | TCon (_, c, args, _) -> (
      List.exists (holds_mutable ctx) args
      ||
      match datatype_of ctx c with
      | None | Some (Datatype (_, _, _, true)) -> true
      | Some _ -> takes_path ctx c)
  | _ -> false

(** Whether a call's callee is a builtin: the checker records a type for
    one it resolved to a definition and none for a builtin, and
    elaborate.ml gives a builtin it calls, as `items` in a conversion,
    its TBuiltin type. typ IntMap.t -> int -> bool *)
let builtin_callee tmap callee =
  match IntMap.find_opt callee tmap with None | Some (TBuiltin _) -> true | Some _ -> false

(** Whether one call can change what a caller sees: a builtin that
    changes a DynArray, a function of the program's own that is in `known`, a
    function of another module, and -- where `unknown` -- one reached
    some other way, a parameter or a name brought in by a `from` line.
    StringSet.t -> StringSet.t -> bool -> typ IntMap.t -> expr -> bool *)
let call_changes defined known unknown tmap e =
  match e with
  | ECall (_, EVar (_, name, callee), _, _) ->
      if builtin_callee tmap callee && List.mem name Builtin.names then
        List.mem name Builtin.writers
      else if StringSet.mem name defined then StringSet.mem name known
      else unknown
  | ECall (_, EQualified _, _, _) -> true
  | ECall _ -> unknown
  | _ -> false

(** The functions of a program that can change something a caller can
    see -- a `var` they did not declare themselves, an element of an
    array or a DynArray, a field of a mutable struct, a DynArray's length -- directly
    or through a call, worked out to a fixed point over the call graph;
    and whether a call that cannot be followed is taken to change
    something, which it is where the program imports a module or any of
    its own functions changes something. The same shape as
    Analyses.effects, for writes rather than output.
    Answers the names of its functions too.
    [stmt] -> typ IntMap.t -> (StringSet.t, StringSet.t, bool) *)
let changing_functions stmts tmap =
  let definitions =
    Walk.fold_stmts
      (fun found node ->
        match node with
        | Walk.NStmt (SFunctionDef (_, name, _, body, _, _, _, _, _)) -> (name, body) :: found
        | _ -> found)
      [] stmts
  in
  let defined = StringSet.of_list (List.map fst definitions) in
  let changes known unknown body =
    let locals =
      Walk.fold_stmts
        (fun found node ->
          match node with
          | Walk.NStmt (SVar (_, name, _, _, _)) -> StringSet.add name found
          | _ -> found)
        StringSet.empty body
    in
    Walk.exists_stmts
      (fun node ->
        match node with
        | Walk.NStmt (SMutate (_, name, _, _)) -> not (StringSet.mem name locals)
        | Walk.NStmt (SSetIndex _ | SSetField _ | SSetDeref _) -> true
        | Walk.NExpr e -> call_changes defined known unknown tmap e
        | _ -> false)
      body
  in
  let rec settle known unknown =
    let grown =
      List.fold_left
        (fun known (name, body) ->
          if (not (StringSet.mem name known)) && changes known unknown body then
            StringSet.add name known
          else known)
        known definitions
    in
    let unknown_now = unknown || not (StringSet.is_empty grown) in
    if StringSet.equal grown known && unknown_now = unknown then (defined, known, unknown)
    else settle grown unknown_now
  in
  settle StringSet.empty (List.exists (function SImport _ -> true | _ -> false) stmts)

(** Whether any node of e, outside the lambdas it makes, satisfies pred.
    (Walk.node -> bool) -> expr -> bool *)
let touches pred e =
  let rec go node =
    match node with
    | Walk.NExpr (ELambda _) -> false
    | node -> pred node || List.exists go (Walk.children node)
  in
  go (Walk.NExpr e)

(** Whether e's type, as this definition is translated, satisfies pred.
    ctx -> (typ -> bool) -> expr -> bool *)
let typed ctx pred e =
  match IntMap.find_opt (expr_sym e) ctx.tmap with
  | Some t -> pred (substituted ctx.specialised t)
  | None -> false

(** Whether working out e can do something another operand could see or
    be seen by (docs/target_ocaml.md, "Evaluation order"): print, change
    something through a call, or fail -- an element read of an array or a
    DynArray, or making an array of a size that may be refused.
    ctx -> expr -> bool *)
let writes ctx e =
  Analyses.may_print ctx.printing e
  || touches
       (fun node ->
         match node with
         | Walk.NExpr (EIndex (_, owner, _, _)) ->
             typed ctx (fun t -> store_element t <> None || table_parts t <> None) owner
         (* An element's address checks the index. *)
         | Walk.NExpr (EAddr (_, EIndex _, _)) -> true
         | Walk.NExpr (ECall (_, EVar (_, name, _), _, _))
           when List.mem name Builtin.member_names ->
             true
         (* A method may change its object, or anything else. *)
         | Walk.NExpr (EMethod _) -> true
         | Walk.NExpr e -> call_changes ctx.defined ctx.changing ctx.unknown_changes ctx.tmap e
         | _ -> false)
       e

(** Whether e can see what another operand does: whether it writes, or
    reads a `var`, a mutable struct's field, a DynArray's length, or anything
    `string` formats that can hold an array or a mutable struct, or calls a
    function, which may read any of those. ctx -> expr -> bool *)
let observes ctx e =
  writes ctx e
  || touches
       (fun node ->
         match node with
         | Walk.NExpr (EVar (_, name, _)) -> StringSet.mem name ctx.refs
         | Walk.NExpr (EDeref _) -> true
         (* An object's field may be one a method writes. *)
         | Walk.NExpr (EField (_, owner, _, _))
           when typed ctx (function TCon (_, c, _, _) -> Classes.find ctx.classes c <> None | _ -> false) owner ->
             true
         | Walk.NExpr (EField (_, owner, _, _)) ->
             typed ctx
               (function TCon (_, c, _, _) -> var_struct_labels ctx c <> None | _ -> false)
               owner
         | Walk.NExpr (ECall (_, EVar (_, "string", _), [ (_, value) ], _)) ->
             holds_mutable ctx (type_of ctx value)
         | Walk.NExpr (ECall (_, EVar (_, name, callee), args, _))
           when List.mem name Builtin.pure_names && builtin_callee ctx.tmap callee -> (
             (* A builtin -- the checker gave a program's own function of
                the name a type, and none to the builtin. `len`, `get`,
                `has`, `keys`, ... read a DynArray or a MutMap. *)
             match args with
             | (_, first) :: _ ->
                 dynarray_element (type_of ctx first) <> None || table_parts (type_of ctx first) <> None
             | [] -> false)
         | Walk.NExpr (ECall (_, EVar _, _, _)) -> true
         | Walk.NExpr (ECall _) -> true
         | _ -> false)
       e

(* Where a refusal that belongs to no node in the source points. *)
let builtin_info = { file = "<ocaml>"; row1 = 1; col1 = 0; row2 = 1; col2 = 0 }

(** One type as OCaml source text. `name` is what a refusal names. A
    function type is curried, which is how this backend compiles a Pyking
    function of several parameters. typ -> string -> bool -> string *)
let rec type_text type_ name top =
  match type_ with
  | TInt _ -> "int"
  | TFloat _ -> "float"
  | TString _ -> "string"
  | TChar _ -> "int"
  | TBool _ -> "bool"
  | TList (_, element, _) -> Printf.sprintf "%s list" (type_text element name false)
  | TTuple (_, [], _) -> "unit"
  | TTuple (_, elements, _) ->
      let inner =
        String.concat " * " (List.map (fun e -> type_text e name false) elements)
      in
      if top then inner else Printf.sprintf "(%s)" inner
  | TFunction (_, params, result, _, _, _, _) ->
      let params = if params = [] then [ TTuple (builtin_info, [], 0) ] else params in
      let arrow =
        String.concat " -> "
          (List.map (fun p -> type_text p name false) params
          @ [ type_text result name true ])
      in
      if top then arrow else Printf.sprintf "(%s)" arrow
  (* OCaml generalises a `val` of its own accord, so the quantifier is
     left off and the variables written as they are. *)
  | TForall (_, _, inner, _) -> type_text inner name top
  | TVar (_, variable, _, _) -> Printf.sprintf "'%s" variable
  | TCon (_, _, [ element ], _) when Typesystem.array_element type_ <> None ->
      Printf.sprintf "%s array" (type_text element name false)
  (* A DynArray: its cell, which an importer names the same way, since it is
     built from Stdlib's types alone. *)
  | TCon (_, _, [ element ], _) when dynarray_element type_ <> None ->
      Printf.sprintf "(%s option array * int) ref" (type_text element name false)
  (* A pointer: the object naming its place. *)
  | TCon (_, _, [ target ], _) when ptr_target type_ <> None ->
      let shown = type_text target name false in
      Printf.sprintf "< get : %s; place : Obj.t * int; set : %s -> unit >" shown shown
  (* A view: its array, where it starts, and its length. *)
  | TCon (_, _, [ element ], _) when slice_element type_ <> None ->
      Printf.sprintf "(%s array * int * int)" (type_text element name false)
  (* A MutMap: its table and its counter, Stdlib's types again. *)
  | TCon (_, _, [ key; value ], _) when table_parts type_ <> None ->
      let pair =
        Printf.sprintf "(%s, int * %s) Stdlib.Hashtbl.t * int ref" (type_text key name true)
          (type_text value name false)
      in
      (* A pair, so parenthesised where it is one part of something. *)
      if top then pair else "(" ^ pair ^ ")"
  | TCon (_, canonical, [], _) -> datatype_name canonical
  | TCon (_, canonical, [ one ], _) ->
      Printf.sprintf "%s %s" (type_text one name false) (datatype_name canonical)
  | TCon (_, canonical, args, _) ->
      Printf.sprintf "(%s) %s"
        (String.concat ", " (List.map (fun a -> type_text a name true) args))
        (datatype_name canonical)
  | type_ ->
      unsupported builtin_info
        (Printf.sprintf
           "'%s' is exported at a type this backend cannot write in an OCaml \
            interface: %s"
           name (name_of type_))


(** A function of a class's, by the class's canonical name: another
    module's is reached through that module, `Shapes.rect__new` (PYKING.md,
    "Classes across modules"). (string -> string) -> string -> string *)
let class_function f cls =
  match split_canonical cls with
  | Some m, n -> ocaml_module m ^ "." ^ f n
  | None, n -> f n

(** The function holding a class's method body. string -> string -> string *)
let method_function cls m = class_function (fun n -> String.uncapitalize_ascii n ^ "__" ^ m) cls

(** The function computing an object's fields, its parents' first, from
    what its constructor is given. string -> string *)
let init_function cls = class_function (fun n -> String.uncapitalize_ascii n ^ "__init") cls

(** The function building an object of a class. string -> string *)
let new_function cls = class_function (fun n -> String.uncapitalize_ascii n ^ "__new") cls

(** The name of the special call standing for an object being built: its
    arguments are the fields' values, then the methods' functions.
    string -> string *)
let object_marker = "__pyk_object__"

(** The special call standing for a value written as it is inside
    another, a String quoted: what a generic object prints its fields of
    a type parameter with. string *)
let inner_marker = "__pyk_inner__"

(** The constructor of the variant an object is seen as each class it
    is through: an exception, since `exn` is the one extensible type every
    module of a program shares, so an object of another module's class is
    seen as each class of every module it is. string -> string *)
let up_constructor cls = class_function (fun n -> "Pyk_obj_" ^ n) cls

(** A class's own type, at its own parameters. Classes.cls -> typ *)
let class_type_of c = TCon (no_info, c.Classes.name, List.map (fun p -> TVar (no_info, p, 0, true)) c.Classes.params, 0)


(** Translates one expression. ctx -> acc -> expr -> (oexpr, acc) *)
let rec expr ctx acc e =
  match e with
  | ECall (info, EVar (_, marker, _), args, _)
    when String.length marker > String.length object_marker
         && String.sub marker 0 (String.length object_marker) = object_marker ->
      object_value ctx acc info (String.sub marker (String.length object_marker) (String.length marker - String.length object_marker)) (arg_exprs args)
  | ECall (info, EVar (_, marker, _), [ (_, arg) ], _) when marker = inner_marker ->
      let o, acc = expr ctx acc arg in
      string_of ctx acc (type_of ctx arg) o info false
  | EMethod (_, obj, name, args, _) -> (
      let o_obj, acc = expr ctx acc obj in
      match args with
      | [] -> (OSend (o_obj, name), acc)
      | _ ->
          let pieces, pin, acc = in_order ctx acc (arg_exprs args) in
          (pin (OApp (OSend (o_obj, name), pieces)), acc))
  | EUpcast (_, inner, t, _) ->
      let o, acc = expr ctx acc inner in
      (OCoerce (o, type_text t "" true), acc)
  | ESuper (info, _, _, _, _) ->
      (* lower_classes has made every `super` call a call of the method's function *)
      unsupported info "a `super` call outside a method"
  | EField (_, record, field, _) when (match type_of ctx record with TCon (_, n, _, _) -> Classes.find ctx.classes n <> None | _ -> false) ->
      let o, acc = expr ctx acc record in
      (OSend (o, field), acc)
  | EInt (_, value, _) -> (OInt value, acc)
  | EFloat (_, value, _) -> (OFloat value, acc)
  | EString (_, value, _) -> (OStr value, acc)
  (* A Char is its code point. *)
  | EChar (_, value, _) -> (OInt value, acc)
  | EBool (_, value, _) -> (OBool value, acc)
  | EVar (_, name, _) ->
      (* A name this module *declared* rather than defined is the host's,
         and lives in the implementation beside this file -- the two
         halves are one module, so it is written unqualified here and
         reached through `<Module>_external` in the output. *)
      if List.mem name ctx.own_external then
        (OVar (reached (ctx.own_module ^ "_external") name), acc)
        (* A `var` is a cell, so reading it is a dereference. *)
      else if StringSet.mem name ctx.refs then (ODeref (mangle ctx name), acc)
      else (
        match SMap.find_opt name ctx.poly_params with
        | Some field -> (OField (OVar (mangle ctx name), field), acc)
        | None -> (OVar (mangle ctx name), acc))
  | EQualified (_, alias, field, _) ->
      (* A public name of another module, which OCaml reaches the same
         way: through the module that holds it. *)
      let module_ = List.assoc alias ctx.modules in
      (OVar (reached (Module.reached_module ctx.external_fields module_ field) field), acc)
  | EIf (_, cond, then_expr, else_expr, _) ->
      let o_cond, acc = expr ctx acc cond in
      let o_then, acc = expr ctx acc then_expr in
      let o_else, acc = expr ctx acc else_expr in
      (OIf (o_cond, o_then, Some o_else), acc)
  (* The empty tuple is unit, in Pyking as in OCaml. *)
  | ETuple (_, [], _) -> (OUnit, acc)
  | ETuple (_, elements, _) ->
      let pieces, sequence, acc = in_order ctx acc elements in
      (sequence (OTuple pieces), acc)
  (* The checker records a type for a callee it resolved to a definition
     and none for a builtin, which is how a program's own `debug` is told
     from the builtin. *)
  | ECall (_, EVar (_, name, callee), args, _)
    when Builtin.crosses_host name && builtin_callee ctx.tmap callee ->
      print_call ctx acc e (arg_exprs args)
  | ECall (_, EVar (_, name, callee), args, _)
    when List.mem name Builtin.pure_names
         (* `same` is a newer builtin than many a program's own `same`,
            which the checker gave a type and which is called as any
            definition is. *)
         && not (List.mem name Builtin.yielding && not (builtin_callee ctx.tmap callee)) ->
      builtin_call ctx acc e name (arg_exprs args)
  (* The four ways to make an array (docs/target_ocaml.md, "Arrays"):
     the arguments are worked out left to right like any call's, then
     the size is checked, then anything is called. *)
  | ECall (_, EVar (_, name, _), args, _) when List.mem name Builtin.member_names ->
      let pieces, sequence, acc = in_order ctx acc (arg_exprs args) in
      let helper, acc =
        match name with
        | "list__array" -> ("Stdlib.Array.of_list", acc)
        | "fill__array" -> (array_fill_helper, need acc array_fill_helper)
        | "init__array_init" -> (array_init_helper, need acc array_init_helper)
        | "unfold__array_init" -> (array_unfold_helper, need acc array_unfold_helper)
        | "list__dynarray" -> (dynarray_of_list_helper, need acc dynarray_of_list_helper)
        | "empty__dynarray" -> ("ref", acc)
        | "list__mutmap" -> (mutmap_of_list_helper, need acc mutmap_of_list_helper)
        | "empty__mutmap" -> ("Stdlib.Hashtbl.create", acc)
        | "list__map" | "empty__map" -> (map_of_list_helper, need acc map_of_list_helper)
        | _ ->
            unsupported (expr_info e)
              (Printf.sprintf "the builtin `%s` is not supported yet" name)
      in
      let made =
        if name = "empty__dynarray" then OApp (OVar "ref", [ OTuple [ OVar "[||]"; OInt 0 ] ])
        else if name = "empty__mutmap" then
          OTuple [ OApp (OVar "Stdlib.Hashtbl.create", [ OInt 8 ]); OApp (OVar "ref", [ OInt 0 ]) ]
        else if name = "empty__map" then OApp (OVar helper, [ OList [] ])
        else sequence (OApp (OVar helper, pieces))
      in
      (* `array([])` says nothing of its element type to OCaml, which
         would leave a top-level one with a type it refuses to
         generalise: the checker's type is written on it instead. *)
      let made =
        match (name, arg_exprs args) with
        | ("list__array" | "list__dynarray" | "list__mutmap" | "list__map"), [ EList (_, [], _) ]
        | ("empty__dynarray" | "empty__mutmap" | "empty__map"), [] ->
            (* Only a type written the same in every module, with no
               variable left in it, is written. *)
            let rec plain t =
              match t with
              | TInt _ | TFloat _ | TString _ | TChar _ | TBool _ -> true
              | TList (_, element, _) -> plain element
              | TTuple (_, elements, _) -> List.for_all plain elements
              | t -> (
                  match (store_element t, table_parts t) with
                  | Some element, _ -> plain element
                  | None, Some (key, value) -> plain key && plain value
                  | None, None -> false)
            in
            if plain (type_of ctx e) then OTyped (made, type_of ctx e) else made
        | _ -> made
      in
      (made, acc)
  | ECall (_, func, args, _) ->
      let pieces, sequence, acc =
        in_order ctx acc (func :: arg_exprs args)
      in
      (* A call with no arguments passes unit, since that is what
         `function_binding` gave the definition to take. *)
      let func_piece = List.hd pieces in
      let arg_pieces = List.tl pieces in
      (* An argument for a polymorphic parameter goes in its record. *)
      let wanted =
        match IntMap.find_opt (expr_sym func) ctx.tmap with
        | Some (TFunction (_, ps, _, _, _, _, _))
        | Some (TForall (_, _, TFunction (_, ps, _, _, _, _, _), _)) -> ps
        | _ -> []
      in
      let arg_pieces =
        List.mapi
          (fun i piece ->
            match List.nth_opt wanted i with
            | Some (TForall _ as p) -> (
                match List.assoc_opt (poly_key p) ctx.polys with
                | Some field -> ORecord (field, piece)
                | None -> piece)
            | _ -> piece)
          arg_pieces
      in
      ( sequence
          (OApp (func_piece, if arg_pieces = [] then [ OUnit ] else arg_pieces)),
        acc )
  | EAdd (_, left, right, _) -> binary ctx acc (numeric ctx left "+") left right
  | EList (_, elements, _) ->
      let pieces, sequence, acc = in_order ctx acc elements in
      (sequence (OList pieces), acc)
  | ENeg (_, operand, _) ->
      let o_operand, acc = expr ctx acc operand in
      (ONeg (numeric ctx operand "-", o_operand), acc)
  | EListComp (_, element, clauses_list, _) -> clauses ctx acc clauses_list element
  | EConcat (_, left, right, _) -> (
      (* OCaml joins lists with `@` and strings with `^`; the checker has
         already said which this is. *)
      match type_of ctx e with
      | TList _ -> binary ctx acc "@" left right
      | _ -> binary ctx acc "^" left right)
  | ELet (_, target, _, value, body, _) ->
      let value, acc = expr ctx acc value in
      let inner, acc = expr ctx acc body in
      (OLet ([ { bound = target_pattern ctx target; params = []; value } ], inner, false), acc)
  | ELambda (_, params, body, _) ->
      (* OCaml has no nullary function, so `() => e` takes unit -- the
         same rule a `def` with no parameters follows. *)
      let o_params =
        match params with
        | [] -> [ OPatTuple [] ]
        | params ->
            List.map
              (fun (Param (_, n, _, _, _)) -> OPatName (mangle ctx n))
              params
      in
      let value, acc = expr ctx acc body in
      (OLambda (o_params, value), acc)
  | ESub (_, left, right, _) -> binary ctx acc (numeric ctx left "-") left right
  | EMul (_, left, right, _) -> binary ctx acc (numeric ctx left "*") left right
  (* OCaml's `/` on ints truncates toward zero, which is Pyking's own
     rule, and `/.` on floats is IEEE's, which is Pyking's other one. *)
  | EDiv (_, left, right, _) -> binary ctx acc (numeric ctx left "/") left right
  | ELessThan (_, left, right, _) -> binary ctx acc "<" left right
  | ELessThanEq (_, left, right, _) -> binary ctx acc "<=" left right
  | EGreatThan (_, left, right, _) -> binary ctx acc ">" left right
  | EGreatThanEq (_, left, right, _) -> binary ctx acc ">=" left right
  (* OCaml's `=` is structural equality, which is what Pyking's `==`
     means for every type it compares. *)
  | EEq (_, left, right, _) -> equality ctx acc left right
  | EBinary (_, op, left, right, _) -> (
      let float = match IntMap.find_opt (expr_sym left) ctx.tmap with Some (TFloat _) -> true | _ -> false in
      match op with
      (* OCaml's `&&` and `||` decide whether the right operand runs, as
         Pyking's `and` and `or` do, so each side is translated on its
         own rather than pinned in order. *)
      | BAnd _ | BOr _ ->
          let a, acc = expr ctx acc left in
          let b, acc = expr ctx acc right in
          (OBin ((match op with BAnd _ -> "&&" | _ -> "||"), a, b), acc)
      (* `<>` is structural, as `=` is, and IEEE's on two floats. *)
      | BNeq when compared_by_helper ctx (type_of ctx left) ->
          let same, acc = equality ctx acc left right in
          (OApp (OVar "not", [ same ]), acc)
      | BNeq | BBoolXor -> binary ctx acc "<>" left right
      | BMod when float ->
          let pieces, sequence, acc = in_order ctx acc [ left; right ] in
          (sequence (OApp (OVar "Stdlib.Float.rem", pieces)), acc)
      (* `mod` truncates toward zero, as Pyking's `%` does. *)
      | BMod -> binary ctx acc "mod" left right
      | BPow when float -> binary ctx acc "**" left right
      | BPow ->
          let pieces, sequence, acc = in_order ctx acc [ left; right ] in
          let acc =
            if List.mem power_helper acc.conversions then acc
            else { acc with conversions = acc.conversions @ [ power_helper ] }
          in
          (sequence (OApp (OVar power_helper, pieces)), acc)
      | BBitAnd _ -> binary ctx acc "land" left right
      | BBitOr _ -> binary ctx acc "lor" left right
      | BXor -> binary ctx acc "lxor" left right
      | BShiftLeft -> binary ctx acc "lsl" left right
      | BShiftRight -> binary ctx acc "asr" left right)
  | EUnary (_, op, operand, _) ->
      let o_operand, acc = expr ctx acc operand in
      (OApp (OVar (match op with UNot _ -> "not" | UBitNot _ -> "lnot"), [ o_operand ]), acc)
  (* Pointers (docs/target_ocaml.md, "Pointers"). *)
  | EDeref (_, pointer, _) ->
      let o, acc = expr ctx acc pointer in
      (OSend (o, "get"), acc)
  | EAddr (info, place, _) -> (
      match place with
      | EVar (_, name, _) when StringSet.mem name ctx.refs ->
          (* The `var`'s ref itself, not what is in it. *)
          (OApp (OVar ptr_cell_helper, [ OVar (mangle ctx name) ]), need acc ptr_cell_helper)
      | EIndex (_, owner, index, _) ->
          let helper =
            if slice_element (type_of ctx owner) <> None then ptr_view_elem_helper
            else ptr_elem_helper
          in
          let pieces, pin, acc = in_order ctx acc [ owner; index ] in
          (pin (OApp (OVar helper, pieces)), need acc helper)
      | EField (_, owner, field, _) -> (
          match type_of ctx owner with
          | TCon (_, canonical, _, _) -> (
              match datatype_of ctx canonical with
              | Some (Datatype (_, _, [ (cname, fields) ], true)) ->
                  let o_owner, acc = expr ctx acc owner in
                  let held, acc =
                    match o_owner with
                    | OVar _ -> (o_owner, acc)
                    | _ ->
                        let name, acc = fresh_name ctx acc in
                        (OVar name, acc)
                  in
                  let index =
                    Option.get (List.find_index (fun (label, _) -> label = Some field) fields)
                  in
                  let label = field_label index (Some field) in
                  let ctor = constructor_name canonical cname in
                  let read, acc = fresh_name ctx acc in
                  let record, acc = fresh_name ctx acc in
                  let value, acc = fresh_name ctx acc in
                  let get =
                    OLambda
                      ( [],
                        OMatch
                          ( held,
                            [
                              ( record_pattern ctor [ (label, read) ] (List.length fields > 1),
                                None,
                                OVar read );
                            ] ) )
                  in
                  let set =
                    OLambda
                      ( [ OPatName value ],
                        OMatch
                          ( held,
                            [ (ctor ^ " " ^ record, None, OSetField (OVar record, label, OVar value)) ]
                          ) )
                  in
                  let made = OApp (OVar ptr_field_helper, [ held; OInt index; get; set ]) in
                  let made =
                    if held == o_owner then made
                    else
                      OLet
                        ( [ { bound = OPatName (match held with OVar n -> n | _ -> ""); params = []; value = o_owner } ],
                          made,
                          false )
                  in
                  (made, need acc ptr_field_helper)
              | _ -> unsupported info "the address of a field of a value that is not a mutable struct")
          | _ -> unsupported info "the address of a field of a value whose type is not settled")
      | EDeref (_, pointer, _) -> expr ctx acc pointer
      | _ -> unsupported info "the address of something that is not a place")
  | ESlice (info, sequence, low, high, _) ->
      (* `s[i:j]` (docs/target_ocaml.md, "Slices and views"): the
         sequence, then the bounds, worked out in that order, then the
         helper that checks them and copies. *)
      let t = type_of ctx sequence in
      let kind =
        if is_list t then "list"
        else if is_string t then "string"
        else if Typesystem.array_element t <> None then "array"
        else if dynarray_element t <> None then "dynarray"
        else if slice_element t <> None then "view"
        else unsupported info (Printf.sprintf "a slice of a value of type %s" (name_of t))
      in
      let given = sequence :: (Option.to_list low @ Option.to_list high) in
      let pieces, pin, acc = in_order ctx acc given in
      let o_sequence = List.hd pieces in
      let rest = List.tl pieces in
      let o_low, o_high =
        match (low, high, rest) with
        | Some _, Some _, [ l; h ] -> (l, OApp (OVar "Some", [ h ]))
        | Some _, None, [ l ] -> (l, OVar "None")
        | None, Some _, [ h ] -> (OInt 0, OApp (OVar "Some", [ h ]))
        | _ -> (OInt 0, OVar "None")
      in
      let helper = slice_helper kind in
      (pin (OApp (OVar helper, [ o_sequence; o_low; o_high ])), need acc helper)
  | EIndex (_, list, index, _) ->
      let pieces, sequence, acc = in_order ctx acc [ list; index ] in
      if is_string (type_of ctx list) then
        (* A String's i-th code point. *)
        (sequence (OApp (OVar char_get_helper, pieces)), need acc char_get_helper)
      else if Typesystem.array_element (type_of ctx list) <> None then
        (* Checked, so a bad index stops with Pyking's message. *)
        (sequence (OApp (OVar array_get_helper, pieces)), need acc array_get_helper)
      else if dynarray_element (type_of ctx list) <> None then
        (* Checked against the length the DynArray has now. *)
        (sequence (OApp (OVar dynarray_get_helper, pieces)), need acc dynarray_get_helper)
      else if slice_element (type_of ctx list) <> None then
        (sequence (OApp (OVar view_get_helper, pieces)), need acc view_get_helper)
      else if table_parts (type_of ctx list) <> None then
        (* The helper says which kind of map has no such key. *)
        let helper = if map_parts (type_of ctx list) <> None then map_get_helper else mutmap_get_helper in
        let show, acc = key_printer ctx acc (type_of ctx index) in
        (sequence (OApp (OVar helper, show :: pieces)), need acc helper)
      else (sequence (OApp (OVar "Stdlib.List.nth", pieces)), acc)
  | EConstruct (_, _, name, args, _) -> (
      let canonical =
        match type_of ctx e with TCon (_, c, _, _) -> c | _ -> name
      in
      let pieces, sequence, acc = in_order ctx acc (arg_exprs args) in
      let ctor = OVar (constructor_name canonical name) in
      match (var_struct_labels ctx canonical, pieces) with
      | Some labels, _ ->
          (* A mutable struct is a record of mutable fields, and making one
             allocates the object every holder of it shares. *)
          ( sequence
              (OBuild (constructor_name canonical name, List.combine labels pieces)),
            acc )
      | None, pieces ->
      match pieces with
      | [] -> (ctor, acc)
      | [ one ] -> (sequence (OApp (ctor, [ one ])), acc)
      | many -> (sequence (OApp (ctor, [ OTuple many ])), acc))
  | EField (_, record, field, _) -> (
      (* OCaml reads a field by matching: one arm per constructor, each
         taking the field from where that constructor keeps it. *)
      match type_of ctx record with
      | TCon (_, canonical, _, _) -> (
          match SMap.find_opt canonical ctx.datatypes with
          | Some (Datatype (_, _, [ (cname, fields) ], true)) ->
              (* A mutable struct's field, read where it is now:
                 `let Point { x = tmp1; _ } = p in tmp1`. *)
              let o_record, acc = expr ctx acc record in
              let name, acc = fresh_name ctx acc in
              let index =
                Option.get
                  (List.find_index (fun (label, _) -> label = Some field) fields)
              in
              let text =
                record_pattern
                  (constructor_name canonical cname)
                  [ (field_label index (Some field), name) ]
                  (List.length fields > 1)
              in
              (OMatch (o_record, [ (text, None, OVar name) ]), acc)
          | Some (Datatype (_, _, constructors, _)) ->
              let o_record, acc = expr ctx acc record in
              let name, acc = fresh_name ctx acc in
              let arms =
                List.map
                  (fun (cname, fields) ->
                    let parts =
                      List.map
                        (fun (label, _) -> if label = Some field then name else "_")
                        fields
                    in
                    let text =
                      match parts with
                      | [] -> constructor_name canonical cname
                      | [ one ] -> constructor_name canonical cname ^ " " ^ one
                      | many ->
                          Printf.sprintf "%s (%s)" (constructor_name canonical cname)
                            (String.concat ", " many)
                    in
                    (text, None, OVar name))
                  constructors
              in
              (OMatch (o_record, arms), acc)
          | None -> unsupported (expr_info e) "a field of a datatype this module cannot see")
      | _ -> unsupported (expr_info e) "a field of a value whose type is not settled")
  | ETry (i, _, _) | ECoalesce (i, _, _, _) ->
      (* lower_try.ml makes both a `match` before elaborate.ml, so no
         backend is ever given one. *)
      raise (Invalid_argument (Printf.sprintf "%s:%d:%d: '?' or '??' reached %s" i.file i.row1 i.col1 "the OCaml backend"))

(** An object of class `cls`: its fields, the values the constructor
    worked out, then each method handing the object, seen as the class
    whose body it is, to the function holding that body; what it prints
    as; and every class it is. ctx -> acc -> info -> string -> [expr] ->
    (oexpr, acc) *)
and object_value ctx acc info cls args =
  let table = ctx.classes in
  let fields = Classes.all_fields table cls in
  let c = Option.get (Classes.find table cls) in
  let values = List.filteri (fun i _ -> i < List.length fields) args in
  let impls = List.filteri (fun i _ -> i >= List.length fields && i < List.length args - List.length c.Classes.params) args in
  let ctx = { ctx with shows = List.map (fun p -> (p, OVar ("pyk_show_" ^ p))) c.Classes.params; shows_path = false } in
  let o_values, acc =
    List.fold_left
      (fun (out, acc) e ->
        let o, acc = expr ctx acc e in
        (out @ [ o ], acc))
      ([], acc) values
  in
  let o_fields = List.map2 (fun f o -> ("pyk_v_" ^ f.Classes.f_name, f.Classes.f_var, o)) fields o_values in
  let getters =
    List.concat_map
      (fun f ->
        [ (f.Classes.f_name, [], OVar ("pyk_v_" ^ f.Classes.f_name)) ]
        @ if f.Classes.f_var then [ ("set_" ^ f.Classes.f_name, [ "v" ], OBin ("<-", OVar ("pyk_v_" ^ f.Classes.f_name), OVar "v")) ] else [])
      fields
  in
  let names = List.filter (fun m -> Classes.resolve table cls m <> None) (Classes.method_names table cls) in
  (* `_` for each parameter: a variable named here would be the one a
     polymorphic constructor's annotation quantifies. *)
  let type_named name =
    let c = Option.get (Classes.find table name) in
    match c.Classes.params with
    | [] -> datatype_name name
    | [ _ ] -> "_ " ^ datatype_name name
    | ps -> "(" ^ String.concat ", " (List.map (fun _ -> "_") ps) ^ ") " ^ datatype_name name
  in
  let methods, acc =
    List.fold_left2
      (fun (out, acc) m impl ->
        let owner = Option.get (Classes.resolve table cls m) in
        let declaring = Option.get (Classes.declaring table cls m) in
        let arity =
          match Classes.own_method table declaring m with Some x -> List.length x.Classes.m_params | None -> 0
        in
        let params = List.init arity (fun i -> Printf.sprintf "p%d" (i + 1)) in
        let o_impl, acc = expr ctx acc impl in
        let self = OCoerce (OVar "self", type_named owner) in
        (out @ [ (m, params, OApp (o_impl, self :: List.map (fun p -> OVar p) params)) ], acc))
      ([], acc) names impls
  in
  let shown, acc =
    if Classes.resolve table cls "show" <> None && Classes.has_method table cls "show" then (OSend (OVar "self", "show"), acc)
    else
      match c.Classes.header with
      | [] -> (OStr cls, acc)
      | header ->
          let parts, acc =
            List.fold_left
              (fun (out, acc) (h, hs) ->
                (* a private field is written `_` *)
                if List.mem h (Classes.private_header c) then (out @ [ OStr "_" ], acc)
                else
                  let t = Option.value (IntMap.find_opt hs ctx.tmap) ~default:(TUnknown (info, 0)) in
                  let text, acc = string_of ctx acc t (OSend (OVar "self", h)) info false in
                  (out @ [ text ], acc))
              ([], acc) header
          in
          let joined =
            List.fold_left
              (fun so_far part -> match so_far with None -> Some part | Some so_far -> Some (OBin ("^", OBin ("^", so_far, OStr ", "), part)))
              None parts
          in
          (OBin ("^", OBin ("^", OStr (cls ^ "("), Option.get joined), OStr ")"), acc)
  in
  let ups =
    List.map
      (fun name ->
        let k = Option.get (Classes.find table name) in
        let seen = OCoerce (OVar "self", type_named name) in
        OApp (OVar (up_constructor name), [ (if k.Classes.params = [] then seen else OApp (OVar "Obj.repr", [ OVar "self" ])) ]))
      (Classes.supers table cls)
  in
  ( OObject
      ( o_fields,
        getters @ methods
        @ List.map (fun p -> ("pyk_show_" ^ p, [], OVar ("pyk_show_" ^ p))) c.Classes.params
        @ [ ("pyk_up", [], OList ups); ("pyk_show", [], shown) ] ),
    acc )

(** A function writing a MutMap's key as an error message names it: as
    it is written inside a value, a String quoted.
    ctx -> acc -> typ -> (oexpr, acc) *)
and key_printer ctx acc key_type =
  (* What string_of cannot print, a type variable no printer was handed
     for, is written as it is held (docs/target_ocaml.md, "Maps"). *)
  let rec printable t =
    match t with
    | TVar (_, variable, _, true) -> List.mem_assoc variable ctx.shows
    | TList (_, element, _) -> printable element
    | TTuple (_, elements, _) -> List.for_all printable elements
    | TCon (_, _, args, _) -> List.for_all printable args
    | _ -> true
  in
  if not (printable key_type) then
    (OVar show_key_helper, need { acc with needs_quote = true } show_key_helper)
  else
  let name, acc = fresh_name ctx acc in
  let shown, acc = string_of { ctx with path = OList [] } acc key_type (OVar name) no_info false in
  (OFun [ (name, shown) ], acc)

(** A `for`'s sequence as the list it walks: a String's Chars, or the
    list itself. ctx -> acc -> expr -> oexpr -> (oexpr, acc) *)
and walked_chars ctx acc sequence o_sequence =
  if is_string (type_of ctx sequence) then
    (OApp (OVar chars_helper, [ o_sequence ]), need acc chars_helper)
  else (o_sequence, acc)

(** `left == right`: OCaml's structural `=`, but where the values can
    hold a pointer, two pointers are equal where they name one place
    (docs/target_ocaml.md, "Pointers"). ctx -> acc -> expr -> expr ->
    (oexpr, acc) *)
and equality ctx acc left right =
  let t = type_of ctx left in
  if not (compared_by_helper ctx t) then binary ctx acc "=" left right
  else
    let helper = if ptr_target t <> None then ptr_same_helper else equal_helper in
    let pieces, sequence, acc = in_order ctx acc [ left; right ] in
    (sequence (OApp (OVar helper, pieces)), need acc helper)

(** One binary operator application.
    ctx -> acc -> string -> expr -> expr -> (oexpr, acc) *)
and binary ctx acc op left right =
  let pieces, sequence, acc = in_order ctx acc [ left; right ] in
  match pieces with
  | [ a; b ] -> (sequence (OBin (op, a, b)), acc)
  | _ -> (OUnit, acc)

(** exprs translated, plus a wrapper pinning down their evaluation order
    where two or more can print (docs/target_ocaml.md, "Evaluation
    order"). ctx -> acc -> [expr] -> ([oexpr], oexpr -> oexpr, acc) *)
and in_order ctx acc exprs =
  let translated, acc =
    List.fold_left
      (fun (out, acc) e ->
        let o, acc = expr ctx acc e in
        (out @ [ o ], acc))
      ([], acc) exprs
  in
  (* Where one of them can print, change something, or fail, every one
     that can see that -- or be seen by it -- is pinned
     (docs/target_ocaml.md, "Evaluation order"). *)
  let effectful =
    if not (List.exists (writes ctx) exprs) then []
    else
      List.concat (List.mapi (fun index e -> if observes ctx e then [ index ] else []) exprs)
  in
  if List.length effectful < 2 then (translated, (fun result -> result), acc)
  else
    (* The last one may stay where it is: nothing after it can be pulled
       ahead of something that no longer has anything to say. *)
    let earlier =
      List.filteri (fun i _ -> i < List.length effectful - 1) effectful
    in
    let bindings, replacements, acc =
      List.fold_left
        (fun (bindings, replacements, acc) index ->
          let name, acc = fresh_name ctx acc in
          ( bindings
            @ [
                {
                  bound = OPatName name;
                  params = [];
                  value = List.nth translated index;
                };
              ],
            replacements @ [ (index, name) ],
            acc ))
        ([], [], acc) earlier
    in
    let translated =
      List.mapi
        (fun index t ->
          match List.assoc_opt index replacements with
          | Some name -> OVar name
          | None -> t)
        translated
    in
    let sequence result =
      List.fold_left
        (fun result binding -> OLet ([ binding ], result, false))
        result (List.rev bindings)
    in
    (translated, sequence, acc)

(** An output call -- print, printsl, eprint, eprintsl or debug: the
    arguments formatted per builtin.ml and written, to standard error
    for eprint, eprintsl and debug, and ending the line for all but
    printsl and eprintsl.
    ctx -> acc -> expr -> [expr] -> (oexpr, acc) *)
and print_call ctx acc call args =
  let name = match call with ECall (_, EVar (_, name, _), _, _) -> name | _ -> "print" in
  let to_stderr = Builtin.writes_error name in
  let newline, endline =
    match (to_stderr, Builtin.ends_line name) with
    | true, true -> ("prerr_newline", "prerr_endline")
    | false, true -> ("print_newline", "print_endline")
    | true, false -> ("", "prerr_string")
    | false, false -> ("", "print_string")
  in
  if args = [] then ((if newline = "" then OUnit else OApp (OVar newline, [ OUnit ])), acc)
  else
    (* Every argument is worked out before any is formatted: where one
       can hold an array or a mutable struct and another makes a call, which
       could change it, each is held in turn, left to right, and the
       line is made from what was held. *)
    let late =
      List.length args > 1
      && List.exists (fun a -> holds_mutable ctx (type_of ctx a)) args
      && List.exists (writes ctx) args
    in
    let ordered, sequence, acc =
      if not late then in_order ctx acc args
      else
        let bindings, ordered, acc =
          List.fold_left
            (fun (bindings, ordered, acc) a ->
              let o, acc = expr ctx acc a in
              match o with
              | OVar _ | OInt _ | OFloat _ | OStr _ | OBool _ | OUnit ->
                  (bindings, ordered @ [ o ], acc)
              | _ ->
                  let name, acc = fresh_name ctx acc in
                  ( bindings @ [ { bound = OPatName name; params = []; value = o } ],
                    ordered @ [ OVar name ],
                    acc ))
            ([], [], acc) args
        in
        ( ordered,
          (fun result ->
            List.fold_right (fun b result -> OLet ([ b ], result, false)) bindings result),
          acc )
    in
    let pieces, acc =
      List.fold_left2
        (fun (out, acc) a t ->
          let piece, acc = as_string ctx acc a (Some t) in
          (out @ [ piece ], acc))
        ([], acc) args ordered
    in
    let separated =
      match pieces with
      | [] -> []
      | first :: rest ->
          first :: List.concat_map (fun piece -> [ OStr " "; piece ]) rest
    in
    (* `^` is right-associative, so a chain nested to the right prints as
       `a ^ " " ^ b` with no parentheses at all. *)
    let text =
      match List.rev separated with
      | [] -> OStr ""
      | last :: earlier ->
          List.fold_left (fun text piece -> OBin ("^", piece, text)) last earlier
    in
    (sequence (OApp (OVar endline, [ text ])), acc)

(** One printed argument, as an OCaml string expression. `translated` is
    arg's OCaml form when the caller already produced it.
    ctx -> acc -> expr -> oexpr option -> (oexpr, acc) *)
and as_string ctx acc arg translated =
  let translated, acc =
    match translated with
    | Some t -> (t, acc)
    | None -> expr ctx acc arg
  in
  string_of ctx acc (type_of ctx arg) translated (expr_info arg) true

(** A value of this type as a string, per builtin.ml's rules.
    `top` says the value is being printed on its own rather than from
    inside a tuple, which is the one thing that changes: a string prints
    bare there and quoted here.
    ctx -> acc -> typ -> oexpr -> info -> bool -> (oexpr, acc) *)
and string_of ctx acc type_ translated info top =
  if is_string type_ then
    if top then (translated, acc)
    else
      ( OApp (OVar quote_helper, [ translated ]),
        { acc with needs_quote = true } )
  else if is_char type_ then
    (* Bare on its own, between single quotes inside a value. *)
    let helper = if top then char_text_helper else char_quote_helper in
    (OApp (OVar helper, [ translated ]), need acc helper)
  else if is_int type_ then (OApp (OVar "string_of_int", [ translated ]), acc)
  else if is_float type_ then
    ( OApp (OVar float_helper, [ translated ]),
      { acc with needs_float = true } )
  else if is_bool type_ then (OApp (OVar "string_of_bool", [ translated ]), acc)
  else if is_unit type_ then
    (* Unit prints as `()`, and the expression still has to run:
       `(e; "()")` does both. *)
    if translated = OUnit then (OStr "()", acc)
    else (OSeq (translated, OStr "()"), acc)
  else
    match type_ with
    | TList (_, element, _) -> list_string ctx acc element translated info
    | TTuple (_, elements, _) -> tuple_string ctx acc elements translated info
    | TVar (_, _, _, false) ->
        (* Nothing ever constrained this type, so no value of it was
           made and this formatter is never reached. Answering without
           naming a type leaves the generated OCaml as polymorphic as
           the Pyking it came from. *)
        (OSeq (OIgnore translated, OStr ""), acc)
    | TVar (_, variable, _, true) when List.mem_assoc variable ctx.shows ->
        let path = if ctx.shows_path then [ ctx.path ] else [] in
        (OApp (List.assoc variable ctx.shows, path @ [ translated ]), acc)
    | TCon _ when ptr_target type_ <> None ->
        (* What it points at now, never an address: `Ptr(12)`. On the
           path it is the store it points into. *)
        let target = Option.get (ptr_target type_) in
        let held, acc =
          match translated with
          | OVar name when name <> "path" -> (None, acc)
          | _ ->
              let name, acc = fresh_name ctx acc in
              (Some name, acc)
        in
        let pointer = match held with Some name -> OVar name | None -> translated in
        let shown, acc =
          string_of { ctx with path = OVar "path" } acc target (OSend (pointer, "get")) info false
        in
        let written = OBin ("^", OStr "Ptr(", OBin ("^", shown, OStr ")")) in
        let made, acc =
          if not (StringSet.mem "path" (free shown)) then (written, acc)
          else
            ( OApp
                ( OVar guard_helper,
                  [
                    ctx.path;
                    OApp (OVar ptr_store_helper, [ pointer ]);
                    OLambda ([ OPatName "path" ], written);
                  ] ),
              need (need acc guard_helper) ptr_store_helper )
        in
        ( (match held with
          | None -> made
          | Some name ->
              OLet ([ { bound = OPatName name; params = []; value = translated } ], made, false)),
          acc )
    | TCon _ when held_element type_ <> None ->
        (* What makes one: `array([`, `dynarray([`, `map([` or `mutmap([`,
           and the elements -- a map's entries, as `(key, value)` tuples --
           as a list writes them. *)
        let element = Option.get (held_element type_) in
        let opening, lister, acc =
          if dynarray_element type_ <> None then ("dynarray([", dynarray_to_list_helper, need acc dynarray_to_list_helper)
          else if map_parts type_ <> None then ("map([", mutmap_items_helper, need acc mutmap_items_helper)
          else if mutmap_parts type_ <> None then
            ("mutmap([", mutmap_items_helper, need acc mutmap_items_helper)
          else if slice_element type_ <> None then
            ("view([", view_to_list_helper, need acc view_to_list_helper)
          else ("array([", "Stdlib.Array.to_list", acc)
        in
        let is_view = slice_element type_ <> None in
        let name, acc = fresh_name ctx acc in
        let shown, acc =
          string_of { ctx with path = OVar "path" } acc element (OVar name) info false
        in
        let written array =
          let listed = OApp (OVar lister, [ array ]) in
          let mapped = OApp (OVar "Stdlib.List.map", [ OFun [ (name, shown) ]; listed ]) in
          let joined = OApp (OVar "Stdlib.String.concat", [ OStr ", "; mapped ]) in
          OBin ("^", OStr opening, OBin ("^", joined, OStr "])"))
        in
        if not (StringSet.mem "path" (free shown)) then (written translated, acc)
        else
          (* An element that can hold this array again: the array goes on
             the path, so it prints `...` where it repeats
             (docs/target_ocaml.md, "Var structs"). *)
          let held, acc =
            match translated with
            | OVar held when held <> "path" -> (None, acc)
            | _ ->
                let held, acc = fresh_name ctx acc in
                (Some held, acc)
          in
          let array = match held with Some held -> OVar held | None -> translated in
          (* A view is on the path as the array it is a view of. *)
          let key, acc =
            if is_view then (OApp (OVar view_owner_helper, [ array ]), need acc view_owner_helper)
            else (array, acc)
          in
          let guarded =
            OApp
              ( OVar guard_helper,
                [ ctx.path; key; OLambda ([ OPatName "path" ], written array) ] )
          in
          ( (match held with
            | None -> guarded
            | Some held ->
                OLet ([ { bound = OPatName held; params = []; value = translated } ], guarded, false)),
            need acc guard_helper )
    | TCon (_, canonical, _, _) when Classes.find ctx.classes canonical <> None -> (OSend (translated, "pyk_show"), acc)
    | TCon (_, canonical, args, _) ->
        (* A datatype's values print through the printer written beside
           its declaration, handed one printer per type it is applied to
           -- and the path, where the printer takes it, which those
           printers then take too. *)
        let takes = takes_path ctx canonical in
        let inner = if takes then { ctx with path = OVar "path" } else ctx in
        let printers, acc =
          List.fold_left
            (fun (out, acc) arg ->
              let name, acc = fresh_name ctx acc in
              let shown, acc = string_of inner acc arg (OVar name) info false in
              let printer =
                if takes then
                  (* An object prints itself (`#pyk_show`), so its printer
                     is handed a path it does not read. *)
                  let path = if StringSet.mem "path" (free shown) then "path" else "_path" in
                  OLambda ([ OPatName path; OPatName name ], shown)
                else OFun [ (name, shown) ]
              in
              (out @ [ printer ], acc))
            ([], acc) args
        in
        let path = if takes then [ ctx.path ] else [] in
        (OApp (OVar (printer_name canonical), printers @ path @ [ translated ]), acc)
    | type_ ->
        unsupported info
          (Printf.sprintf "printing a value of type %s" (name_of type_))

(** A list as a string, in Pyking's own notation. The element formatter
    is built from the element's type the same way `tuple_string` builds a
    tuple's, so a list of anything printable prints -- including a list
    of lists. ctx -> acc -> typ -> oexpr -> info -> (oexpr, acc) *)
and list_string ctx acc element_type translated info =
  let name, acc = fresh_name ctx acc in
  let element, acc = string_of ctx acc element_type (OVar name) info false in
  let mapped = OApp (OVar "Stdlib.List.map", [ OFun [ (name, element) ]; translated ]) in
  let joined = OApp (OVar "Stdlib.String.concat", [ OStr ", "; mapped ]) in
  (OBin ("^", OStr "[", OBin ("^", joined, OStr "]")), acc)

(** A tuple as a string, in Pyking's own notation. OCaml has no printer
    of its own to reach for, so this takes the tuple apart and formats
    each element by its type -- which is what makes a nested one work as
    well. ctx -> acc -> [typ] -> oexpr -> info -> (oexpr, acc) *)
and tuple_string ctx acc element_types translated info =
  let names, acc =
    List.fold_left
      (fun (names, acc) _ ->
        let name, acc = fresh_name ctx acc in
        (names @ [ name ], acc))
      ([], acc) element_types
  in
  let pieces, acc =
    List.fold_left2
      (fun (out, acc) element name ->
        let piece, acc = string_of ctx acc element (OVar name) info false in
        (out @ [ piece ], acc))
      ([], acc) element_types names
  in
  (* A singleton keeps the comma that tells it from a parenthesized
     value, exactly as the source form does. *)
  let closing = if List.length pieces = 1 then ",)" else ")" in
  let text =
    match pieces with
    | [] -> OStr ""
    | first :: rest ->
        List.fold_left
          (fun text piece -> OBin ("^", text, OBin ("^", OStr ", ", piece)))
          first rest
  in
  let text = OBin ("^", OStr "(", OBin ("^", text, OStr closing)) in
  ( OLet
      ( [
          {
            bound = OPatTuple (List.map (fun n -> OPatName n) names);
            params = [];
            value = translated;
          };
        ],
        text,
        false ),
    acc )

(** Translates a call to string, len, range or a conversion.
    ctx -> acc -> expr -> string -> [expr] -> (oexpr, acc) *)
and builtin_call ctx acc call name args =
  match (name, args) with
  | "string", [ value ] -> as_string ctx acc value None
  | (("int" | "float" | "bool") as name), [ value ] -> (
      let type_ = type_of ctx value in
      let o_value, acc = expr ctx acc value in
      let helper helper_name =
        ( OApp (OVar helper_name, [ o_value ]),
          if List.mem helper_name acc.conversions then acc
          else { acc with conversions = acc.conversions @ [ helper_name ] } )
      in
      match (name, type_) with
      | "int", TString _ -> helper int_helper
      (* Truncating toward zero is OCaml's own rounding, and Pyking's; the
         helper is for the Floats with no Int to answer. *)
      | "int", TFloat _ -> helper truncate_helper
      | "int", TBool _ -> (OIf (o_value, OInt 1, Some (OInt 0)), acc)
      | "float", TString _ -> helper float_parse_helper
      | "float", TInt _ -> (OApp (OVar "float_of_int", [ o_value ]), acc)
      | "float", TBool _ -> (OIf (o_value, OFloat 1.0, Some (OFloat 0.0)), acc)
      | "bool", TString _ -> (OBin ("=", o_value, OStr "true"), acc)
      (* A Char is its code point already. *)
      | "int", TChar _ -> (o_value, acc)
      | "float", TChar _ -> (OApp (OVar "float_of_int", [ o_value ]), acc)
      | "bool", TChar _ -> (OBin ("<>", o_value, OInt 0), acc)
      | "bool", TInt _ -> (OBin ("=", o_value, OInt 1), acc)
      | "bool", TFloat _ -> (OBin ("=", o_value, OFloat 1.0), acc)
      | ("int" | "float" | "bool"), (TInt _ | TFloat _ | TBool _) -> (o_value, acc)
      | _ ->
          unsupported (expr_info call)
            (Printf.sprintf "`%s` of a value of type %s" name (name_of type_)))
  | "len", [ value ] -> (
      let type_ = type_of ctx value in
      let o_value, acc = expr ctx acc value in
      if is_string type_ then
        (OApp (OVar char_length_helper, [ o_value ]), need acc char_length_helper)
      else if is_list type_ then
        (OApp (OVar "Stdlib.List.length", [ o_value ]), acc)
      else if Typesystem.array_element type_ <> None then
        (OApp (OVar "Stdlib.Array.length", [ o_value ]), acc)
      else if dynarray_element type_ <> None then
        (OApp (OVar dynarray_length_helper, [ o_value ]), need acc dynarray_length_helper)
      else if table_parts type_ <> None then
        (OApp (OVar mutmap_length_helper, [ o_value ]), need acc mutmap_length_helper)
      else if slice_element type_ <> None then
        (OApp (OVar view_length_helper, [ o_value ]), need acc view_length_helper)
      else
        unsupported (expr_info call)
          (Printf.sprintf "`len` of a value of type %s" (name_of type_)))
  | "char", [ value ] -> (
      let type_ = type_of ctx value in
      let o_value, acc = expr ctx acc value in
      match type_ with
      | TInt _ ->
          (OApp (OVar char_of_int_helper, [ o_value ]), need acc char_of_int_helper)
      | TString _ ->
          ( OApp (OVar char_of_string_helper, [ o_value ]),
            need acc char_of_string_helper )
      | TChar _ -> (o_value, acc)
      | _ ->
          unsupported (expr_info call)
            (Printf.sprintf "`char` of a value of type %s" (name_of type_)))
  (* One array under two names: identity, which OCaml's `==` is. Two
     objects may be seen at different types -- a Square and the Shape it
     is -- which `==` would refuse, so they are compared as what they
     are underneath, which an upcast never changes. *)
  | "same", [ left; right ]
    when (match (type_of ctx left, type_of ctx right) with
          | TCon (_, a, _, _), TCon (_, b, _, _) -> a <> b && Classes.find ctx.classes a <> None
          | _ -> false) ->
      let pieces, pin, acc = in_order ctx acc [ left; right ] in
      (match pieces with
      | [ o_left; o_right ] -> (pin (OBin ("==", OApp (OVar "Obj.repr", [ o_left ]), OApp (OVar "Obj.repr", [ o_right ]))), acc)
      | _ -> binary ctx acc "==" left right)
  | "same", [ left; right ] -> binary ctx acc "==" left right
  (* A shallow copy, made for the type at the call; a deep one, by a walk
     over the value (PYKING.md, "Copying"). *)
  | "copy", [ value ] -> (
      let type_ = type_of ctx value in
      let o_value, acc = expr ctx acc value in
      let helper h = (OApp (OVar h, [ o_value ]), need acc h) in
      match type_ with
      | TCon (_, "Array", _, _) -> (OApp (OVar "Stdlib.Array.copy", [ o_value ]), acc)
      | t when dynarray_element t <> None -> helper copy_dynarray_helper
      | t when mutmap_parts t <> None -> helper copy_mutmap_helper
      | t when slice_element t <> None -> helper copy_view_helper
      | TCon (_, c, _, _) when Classes.find ctx.classes c <> None -> (OApp (OVar "Oo.copy", [ o_value ]), acc)
      | TCon (_, c, _, _) -> (
          match datatype_of ctx c with
          | Some (Datatype (_, _, _, true)) -> helper copy_block_helper
          | _ -> (o_value, acc))
      | _ -> (o_value, acc))
  | "deepcopy", [ value ] ->
      let o_value, acc = expr ctx acc value in
      (OApp (OVar deepcopy_helper, [ o_value ]), need acc deepcopy_helper)
  (* What changes a DynArray (docs/target_ocaml.md, "DynArrays"): its arguments
     worked out left to right, then the helper. *)
  | ("push" | "pop" | "insert" | "remove" | "clear"), first :: _
    when dynarray_element (type_of ctx first) <> None ->
      let helper = "pyk_dynarray_" ^ name in
      let pieces, pin, acc = in_order ctx acc args in
      (pin (OApp (OVar helper, pieces)), need acc helper)
  (* A view of an array or of a view, and copy_into
     (docs/target_ocaml.md, "Slices and views"). *)
  | "view", [ first; _; _ ] ->
      let helper =
        if slice_element (type_of ctx first) <> None then view_of_view_helper else view_helper
      in
      let pieces, pin, acc = in_order ctx acc args in
      (pin (OApp (OVar helper, pieces)), need acc helper)
  | "copy_into", [ dst; src ] ->
      let pieces, pin, acc = in_order ctx acc args in
      let run e o acc =
        if slice_element (type_of ctx e) <> None then (o, acc)
        else (OApp (OVar whole_helper, [ o ]), need acc whole_helper)
      in
      let o_dst, o_src =
        match pieces with [ d; s ] -> (d, s) | _ -> (OUnit, OUnit)
      in
      let o_dst, acc = run dst o_dst acc in
      let o_src, acc = run src o_src acc in
      (pin (OApp (OVar copy_into_helper, [ o_dst; o_src ])), need acc copy_into_helper)
  (* What reads or changes a MutMap, and what reads a Map
     (docs/target_ocaml.md, "MutMaps"). *)
  | ("remove" | "discard" | "clear" | "get" | "has" | "keys" | "values" | "items"), first :: _
    when table_parts (type_of ctx first) <> None -> (
      let key_type = fst (Option.get (table_parts (type_of ctx first))) in
      let pieces, pin, acc = in_order ctx acc args in
      match (name, pieces) with
      | "remove", _ ->
          let show, acc = key_printer ctx acc key_type in
          (pin (OApp (OVar mutmap_remove_helper, show :: pieces)), need acc mutmap_remove_helper)
      | "get", _ ->
          (* The default is an argument, worked out before the look-up. *)
          (pin (OApp (OVar mutmap_get_or_helper, pieces)), need acc mutmap_get_or_helper)
      | _ ->
          let helper = "pyk_mutmap_" ^ name in
          (pin (OApp (OVar helper, pieces)), need acc helper))
  (* A runtime error, as an index outside an array is; pyk_array_fail
     answers any type, as `panic` does. *)
  | "panic", [ message ] ->
      let o_message, acc = expr ctx acc message in
      (OApp (OVar array_fail_helper, [ o_message ]), need acc array_fail_helper)
  | "range", [ count ] ->
      (* `List.init` refuses a negative length where `range` answers with
         nothing, so the count is floored here. *)
      let o_count, acc = expr ctx acc count in
      ( OApp
          (OVar "Stdlib.List.init", [ OApp (OVar "max", [ OInt 0; o_count ]); OVar "Stdlib.Fun.id" ]),
        acc )
  | "range", ([ _; _ ] | [ _; _; _ ]) ->
      let ordered, pin, acc = in_order ctx acc args in
      let start, stop, step =
        match ordered with
        | [ start; stop ] -> (start, stop, OInt 1)
        | [ start; stop; step ] -> (start, stop, step)
        | _ -> (OUnit, OUnit, OUnit)
      in
      ( pin (OApp (OVar range_helper, [ start; stop; step ])),
        { acc with needs_range = true } )
  | _ ->
      unsupported (expr_info call)
        (Printf.sprintf "the builtin `%s` is not supported yet" name)

(** One Pyking pattern as OCaml pattern text, plus the two things OCaml
    cannot say there: the conditions the arm has to test with `when`,
    and the bindings its body has to open with. OCaml's own patterns
    line up with Pyking's for everything else, so that part is a
    spelling change rather than a translation: `..` is `_`, `..name` is
    `name`, and a list is written with `::` where a rest marker splits
    it. `used` is what the arm reads; a name it does not is written
    `_name`, the same convention an unread `let` binding follows, since
    this target is built warning-free.
    ctx -> acc -> pattern -> StringSet.t option
    -> ((string, [oexpr], [(string, oexpr)]), acc) *)
and matcher ctx acc p used =
  let plain text = ((text, [], []), acc) in
  (* An object is matched by the class it is (`pyk_up`): the subject is
     bound, the class tested in the guard, and its header's fields read
     through the class it was found to be. *)
  let object_view subject cls =
    let k = Option.get (Classes.find ctx.classes cls) in
    let found =
      OApp
        ( OVar "Stdlib.List.find_map",
          [ OFun [ (up_constructor cls ^ " x", OApp (OVar "Some", [ OVar "x" ])); ("_", OVar "None") ]; OSend (subject, "pyk_up") ] )
    in
    let test =
      OApp (OVar "Stdlib.List.exists", [ OFun [ (up_constructor cls ^ " _", OBool true); ("_", OBool false) ]; OSend (subject, "pyk_up") ])
    in
    let viewed = OApp (OVar "Stdlib.Option.get", [ found ]) in
    let viewed = if k.Classes.params = [] then viewed else OApp (OVar "Obj.obj", [ viewed ]) in
    (test, viewed)
  in
  match p with
  | PConstructor (_, None, name, fields, _, _) when Classes.find ctx.classes name <> None ->
      let k = Option.get (Classes.find ctx.classes name) in
      let bound, acc = fresh_name ctx acc in
      let test, viewed = object_view (OVar bound) name in
      let guards, extracts =
        List.fold_left2
          (fun (guards, extracts) sub (h, _) ->
            let read = OSend (viewed, h) in
            match sub with
            | PWildcard _ -> (guards, extracts)
            | PCapture (_, n, _) -> (guards, extracts @ [ (unread (mangle ctx n) used, read) ])
            | PInt (_, v, _) | PChar (_, v, _) -> (guards @ [ OBin ("=", read, OInt v) ], extracts)
            | PString (_, v, _) -> (guards @ [ OBin ("=", read, OStr v) ], extracts)
            | PBool (_, v, _) -> (guards @ [ OBin ("=", read, OBool v) ], extracts)
            | other -> unsupported (pattern_info other) "a pattern other than a name or a literal inside a class pattern")
          ([], []) fields k.Classes.header
      in
      ((bound, test :: guards, extracts), acc)
  | PTyped (_, n, t, _) ->
      let cls = match t with TCon (_, c, _, _) -> c | _ -> "" in
      let bound, acc = fresh_name ctx acc in
      let test, viewed = object_view (OVar bound) cls in
      ((bound, [ test ], [ (unread (mangle ctx n) used, viewed) ]), acc)
  | PWildcard _ -> plain "_"
  | PCapture (_, name, _) -> plain (unread (mangle ctx name) used)
  | PInt (_, value, _) ->
      plain
        (if value >= 0 then string_of_int value
         else Printf.sprintf "(%d)" value)
  | PString (_, value, _) -> plain (quote value)
  | PChar (_, value, _) -> plain (string_of_int value)
  | PBool (_, value, _) -> plain (if value then "true" else "false")
  | PTuple (_, elements, _) ->
      let parts, guards, extracts, acc =
        List.fold_left
          (fun (parts, guards, extracts, acc) element ->
            let (text, element_guards, element_extracts), acc =
              matcher ctx acc element used
            in
            ( parts @ [ text ],
              guards @ element_guards,
              extracts @ element_extracts,
              acc ))
          ([], [], [], acc) elements
      in
      ( ( Printf.sprintf "(%s)" (String.concat ", " parts),
          guards,
          extracts ),
        acc )
  | PText (_, prefix, middle, suffix, _) ->
      (* OCaml's patterns do not split a string, so the whole subject is
         bound and taken apart by the guard and the body: the length
         test comes first, which is what makes the `String.sub`s below
         it safe. *)
      let name, acc = fresh_name ctx acc in
      let subject = OVar name in
      let length = OApp (OVar "Stdlib.String.length", [ subject ]) in
      let front = String.length prefix and back = String.length suffix in
      let guards =
        [ OBin (">=", length, OInt (front + back)) ]
        @ (if front = 0 then []
           else
             [ OBin
                 ( "=",
                   OApp (OVar "Stdlib.String.sub", [ subject; OInt 0; OInt front ]),
                   OStr prefix ) ])
        @
        if back = 0 then []
        else
          [ OBin
              ( "=",
                OApp
                  ( OVar "Stdlib.String.sub",
                    [ subject; OBin ("-", length, OInt back); OInt back ] ),
                OStr suffix ) ]
      in
      let extracts =
        match middle with
        | None -> []
        | Some middle ->
            [ ( unread (mangle ctx middle) used,
                OApp
                  ( OVar "Stdlib.String.sub",
                    [
                      subject;
                      OInt front;
                      OBin ("-", OBin ("-", length, OInt back), OInt front);
                    ] ) );
            ]
      in
      ((name, guards, extracts), acc)
  | PList (_, prefix, rest, suffix, _) -> (
      match rest with
      | None ->
          let parts, guards, extracts, acc =
            List.fold_left
              (fun (parts, guards, extracts, acc) element ->
                let (text, element_guards, element_extracts), acc =
                  matcher ctx acc element used
                in
                ( parts @ [ text ],
                  guards @ element_guards,
                  extracts @ element_extracts,
                  acc ))
              ([], [], [], acc) prefix
          in
          ( ( Printf.sprintf "[%s]" (String.concat "; " parts),
              guards,
              extracts ),
            acc )
      | Some (ListRest (_, rest_name, _)) when suffix = [] ->
          let tail =
            match rest_name with
            | None -> "_"
            | Some name -> unread (mangle ctx name) used
          in
          let heads, guards, extracts, acc =
            List.fold_left
              (fun (heads, guards, extracts, acc) element ->
                let (text, element_guards, element_extracts), acc =
                  matcher ctx acc element used
                in
                ( heads @ [ text ],
                  guards @ element_guards,
                  extracts @ element_extracts,
                  acc ))
              ([], [], [], acc) prefix
          in
          let heads = String.concat "" (List.map (fun t -> t ^ " :: ") heads) in
          ( ( (if heads <> "" then Printf.sprintf "(%s%s)" heads tail else tail),
              guards,
              extracts ),
            acc )
      | Some (ListRest (_, rest_name, _)) ->
          (* Elements after `..`: OCaml matches a list from the front
             only, so the whole subject is bound and every element is
             taken by position, which needs a pattern a `let` can
             take. *)
          let bindable element =
            match element with
            | PWildcard _ | PCapture _ -> true
            | _ -> false
          in
          List.iter
            (fun element ->
              if not (bindable element) then
                unsupported (pattern_info element)
                  "an element of a list pattern with elements after `..`: \
                   this backend binds those by position, so each one has to \
                   be a plain name")
            (prefix @ suffix);
          let name, acc = fresh_name ctx acc in
          let subject = OVar name in
          let count = OApp (OVar "Stdlib.List.length", [ subject ]) in
          let front = List.length prefix and back = List.length suffix in
          let at index element extracts =
            match element with
            | PCapture (_, bound, _) ->
                extracts
                @ [
                    ( unread (mangle ctx bound) used,
                      OApp (OVar "Stdlib.List.nth", [ subject; index ]) );
                  ]
            | _ -> extracts
          in
          let extracts =
            List.fold_left
              (fun extracts (index, element) -> at index element extracts)
              []
              (List.mapi (fun i element -> (OInt i, element)) prefix)
          in
          let extracts =
            List.fold_left
              (fun extracts (index, element) -> at index element extracts)
              extracts
              (List.mapi
                 (fun i element ->
                   (OBin ("-", count, OInt (back - i)), element))
                 suffix)
          in
          let extracts =
            match rest_name with
            | None -> extracts
            | Some bound ->
                extracts
                @ [
                    ( unread (mangle ctx bound) used,
                      if ctx.slices then
                        OApp
                          ( OVar "Stdlib.List.take",
                            [
                              OBin ("-", OBin ("-", count, OInt front), OInt back);
                              OApp (OVar "Stdlib.List.drop", [ OInt front; subject ]);
                            ] )
                      else
                        (* The elements from `front` up to `back` from the
                           end, with what OCaml 4.14 has. *)
                        OApp
                          ( OVar "Stdlib.List.filteri",
                            [
                              OLambda
                                ( [ OPatName "i"; OPatName "_" ],
                                  OBin
                                    ( "&&",
                                      OBin (">=", OVar "i", OInt front),
                                      OBin ("<", OVar "i", OBin ("-", count, OInt back)) ) );
                              subject;
                            ] ) );
                  ]
          in
          ((name, [ OBin (">=", count, OInt (front + back)) ], extracts), acc))
  | PConstructor (_, _, name, fields, _, sym) ->
      let canonical =
        match IntMap.find_opt sym ctx.tmap with
        | Some (TCon (_, c, _, _)) -> c
        | _ -> name
      in
      let parts, guards, extracts, acc =
        List.fold_left
          (fun (parts, guards, extracts, acc) element ->
            let (text, element_guards, element_extracts), acc =
              matcher ctx acc element used
            in
            ( parts @ [ text ],
              guards @ element_guards,
              extracts @ element_extracts,
              acc ))
          ([], [], [], acc) fields
      in
      let ctor = constructor_name canonical name in
      let text =
        match (var_struct_labels ctx canonical, parts) with
        (* A mutable struct's fields are matched as they are now. *)
        | Some labels, _ -> record_pattern ctor (List.combine labels parts) false
        | None, parts ->
        match parts with
        | [] -> ctor
        | [ one ] -> Printf.sprintf "%s (%s)" ctor one
        | many -> Printf.sprintf "%s (%s)" ctor (String.concat ", " many)
      in
      ((text, guards, extracts), acc)
  | POr (info, alternatives, _) ->
      let parts, acc =
        List.fold_left
          (fun (parts, acc) one ->
            let (text, guards, extracts), acc = matcher ctx acc one used in
            if guards <> [] || extracts <> [] then
              unsupported info
                "an alternative of '|' that splits a string or a list from \
                 its end: this backend tests those in the arm's `when`, which \
                 an alternative of its own has none of";
            (parts @ [ text ], acc))
          ([], acc) alternatives
      in
      ((Printf.sprintf "(%s)" (String.concat " | " parts), [], []), acc)
  | PAs (_, inner, name, _) ->
      let (text, guards, extracts), acc = matcher ctx acc inner used in
      ( (Printf.sprintf "(%s as %s)" text (unread (mangle ctx name) used), guards, extracts),
        acc )

(** One `case` as an OCaml arm: its pattern, what it has to test with
    `when`, and its body with the bindings the pattern could not make
    itself opened in front of it.
    ctx -> acc -> pattern -> oexpr -> ((string, oexpr?, oexpr), acc) *)
and arm_for ?guard ctx acc p body =
  let used =
    match guard with
    | None -> free body
    | Some g -> StringSet.union (free body) (free g)
  in
  let (text, guards, extracts), acc = matcher ctx acc p (Some used) in
  (* The case's own guard comes after the pattern's tests, and may name
     what the pattern's bindings make, so they are made around it too. *)
  let guards =
    match guard with
    | None -> guards
    | Some g ->
        guards
        @ [
            List.fold_left
              (fun g (name, value) ->
                OLet ([ { bound = OPatName name; params = []; value } ], g, false))
              g (List.rev extracts);
          ]
  in
  let body =
    List.fold_left
      (fun body (name, value) ->
        OLet ([ { bound = OPatName name; params = []; value } ], body, false))
      body (List.rev extracts)
  in
  let guard =
    match guards with
    | [] -> None
    | first :: rest ->
        Some (List.fold_left (fun found one -> OBin ("&&", found, one)) first rest)
  in
  ((text, guard, body), acc)

(** Whether any arm tests something OCaml's own pattern matching cannot
    see, which is what makes a catch-all necessary however well the
    clauses cover. [(string, oexpr?, oexpr)] -> bool *)
and any_guard arms = List.exists (fun (_, guard, _) -> guard <> None) arms

(** The patterns of the arms OCaml can see: a `when` makes an arm
    invisible to its exhaustiveness check, so those are the only ones a
    catch-all has to be decided from.
    [match_case] -> [(string, oexpr?, oexpr)] -> [pattern] *)
and unguarded_patterns cases arms =
  List.filteri
    (fun index _ ->
      match List.nth_opt arms index with Some (_, None, _) -> true | _ -> false)
    (List.map (fun (MatchCase (_, p, _, _, _)) -> p) cases)

(** The fold for the clauses that are left: `[expr for p in seq if c
    ...]` as nested folds. Each `for` becomes a `List.concat_map` over
    its sequence, each `if` a guard, and a pattern that does not match
    filters the element out -- which is what Pyking's own comprehension
    does. ctx -> acc -> [comp_clause] -> expr -> (oexpr, acc) *)
and clauses ctx acc clause_list element =
  match clause_list with
  | [] ->
      let o_element, acc = expr ctx acc element in
      (OList [ o_element ], acc)
  | CompFor (_, p, sequence, _) :: rest ->
      let inner, acc = clauses ctx acc rest element in
      let (text, guard, inner), acc = arm_for ctx acc p inner in
      let arms = [ (text, guard, inner) ] in
      let arms =
        if guard = None && Exhaustive.covers (datatype_of ctx)
             (IntMap.find_opt (pattern_sym p) ctx.tmap) [ p ]
        then arms
        else arms @ [ ("_", None, OList []) ]
      in
      let o_sequence, acc = expr ctx acc sequence in
      let o_sequence, acc = walked_chars ctx acc sequence o_sequence in
      (* A comprehension over an array walks the elements it holds when
         the walk begins, as interpreter.ml's does. *)
      let o_sequence, acc =
        if Typesystem.array_element (type_of ctx sequence) <> None then
          (OApp (OVar "Stdlib.Array.to_list", [ o_sequence ]), acc)
        else if dynarray_element (type_of ctx sequence) <> None then
          (OApp (OVar dynarray_to_list_helper, [ o_sequence ]), need acc dynarray_to_list_helper)
        else if slice_element (type_of ctx sequence) <> None then
          (OApp (OVar view_to_list_helper, [ o_sequence ]), need acc view_to_list_helper)
        else if table_parts (type_of ctx sequence) <> None then
          (* A MutMap's keys as they are. *)
          (OApp (OVar mutmap_keys_helper, [ o_sequence ]), need acc mutmap_keys_helper)
        else (o_sequence, acc)
      in
      (* A `function` takes no `when`, so a guarded pattern is matched
         inside the body instead. *)
      let taking, acc =
        match arms with
        | [ (text, None, inner) ] -> ([ (text, inner) ], acc)
        | _ when not (any_guard arms) ->
            (List.map (fun (text, _, inner) -> (text, inner)) arms, acc)
        | _ ->
            let name, acc = fresh_name ctx acc in
            ([ (name, OMatch (OVar name, arms)) ], acc)
      in
      (OApp (OVar "Stdlib.List.concat_map", [ OFun taking; o_sequence ]), acc)
  | CompIf (_, condition, _) :: rest ->
      let o_condition, acc = expr ctx acc condition in
      let inner, acc = clauses ctx acc rest element in
      (OIf (o_condition, inner, Some (OList [])), acc)

(** A match's clauses as (pattern, body) pairs. The body is translated
    first, so the pattern can tell which of the names it binds the arm
    actually reads. ctx -> acc -> [match_case] -> ([(string, oexpr)], acc) *)
and arms ?(where = Tail) ctx acc cases =
  List.fold_left
    (fun (built, acc) (MatchCase (_, p, guard, case_body, _)) ->
      let o_body, acc = block ctx acc case_body where in
      let guard, acc = case_guard_of ctx acc guard in
      let arm, acc = arm_for ?guard ctx acc p o_body in
      (built @ [ arm ], acc))
    ([], acc) cases

(** A case's guard, where it has one. ctx -> acc -> expr? -> (oexpr?, acc) *)
and case_guard_of ctx acc guard =
  match guard with
  | None -> (None, acc)
  | Some g ->
      let o, acc = expr ctx acc g in
      (Some o, acc)

(** Whether the arms OCaml's own check can see -- the ones with no
    `when` -- match every value of the subject's type, which is what
    decides whether OCaml needs a catch-all it would otherwise refuse
    to do without. ctx -> expr -> [match_case] -> [(string, oexpr?,
    oexpr)] -> bool *)
and visibly_covers ctx subject cases o_arms =
  Exhaustive.covers (datatype_of ctx)
    (IntMap.find_opt (expr_sym subject) ctx.tmap)
    (unguarded_patterns cases o_arms)

(** A `match` whose value is taken. OCaml requires every value to exist,
    so the clauses must cover -- which typesystem.ml has already required
    of a value-form match. ctx -> acc -> stmt -> (oexpr, acc) *)
and match_value ?(where = Tail) ctx acc stmt =
  match stmt with
  | SMatch (_, subject, cases, _) ->
      let o_subject, acc = expr ctx acc subject in
      let o_arms, acc = arms ~where ctx acc cases in
      (* A `when` hides coverage from OCaml, which then wants an arm for
         what the checker already proved cannot arrive. *)
      let o_arms =
        if visibly_covers ctx subject cases o_arms then o_arms
        else o_arms @ [ ("_", None, OApp (OVar "assert", [ OBool false ])) ]
      in
      (OMatch (o_subject, o_arms), acc)
  | _ -> (OUnit, acc)

(** A `match` run for what it does. A Pyking `match` may match nothing
    and do nothing, so a catch-all arm is added unless the clauses
    already cover. ctx -> acc -> stmt -> (oexpr, acc) *)
and match_effects ctx acc stmt =
  match stmt with
  | SMatch (_, subject, cases, _) ->
      let o_arms, acc =
        List.fold_left
          (fun (built, acc) (MatchCase (_, p, guard, case_body, _)) ->
            let o_body, acc = effects ctx acc case_body in
            let guard, acc = case_guard_of ctx acc guard in
            let arm, acc = arm_for ?guard ctx acc p o_body in
            (built @ [ arm ], acc))
          ([], acc) cases
      in
      let o_arms =
        if visibly_covers ctx subject cases o_arms then o_arms
        else o_arms @ [ ("_", None, OApp (OVar "assert", [ OBool false ])) ]
      in
      let o_subject, acc = expr ctx acc subject in
      (OMatch (o_subject, o_arms), acc)
  | _ -> (OUnit, acc)

(** A function body: a block whose last statement is its value.
    ctx -> acc -> [stmt] -> (oexpr, acc) *)
and body ctx acc stmts = block ctx acc stmts Tail

(** A block run only for what it does -- the top level's statements, or a
    branch that produces nothing. ctx -> acc -> [stmt] -> (oexpr, acc) *)
and effects ctx acc stmts = block ctx acc stmts Effect

(** A statement sequence as one expression. `where` says whether the last
    statement supplies a value, the block runs for effect, or it is a
    loop body whose value is the next accumulator.
    ctx -> acc -> [stmt] -> position -> (oexpr, acc) *)
and block ctx acc stmts where =
  let stmts = regroup stmts in
  match stmts with
  | [] -> (OUnit, acc)
  | first :: rest -> (
      (* A guard (docs/target_ocaml.md, "A return that is neither in tail
         position nor a guard"): an `if` a branch of which always leaves
         -- by `return`, `break` or `continue` -- becomes an `if` whose
         other branch is the rest of the block. Nothing is duplicated,
         since a branch that leaves needs no continuation and a branch
         that does not is the only one carrying it. *)
      let guarded =
        match (rest, first) with
        | _ :: _, SIf (_, cond, then_body, else_body, _) ->
            let then_exits = definitely_exits then_body in
            let else_exits =
              match else_body with
              | None -> false
              | Some else_body -> definitely_exits else_body
            in
            if then_exits || else_exits then
              Some (cond, then_body, Option.value else_body ~default:[], then_exits, else_exits)
            else None
        | _ -> None
      in
      match guarded with
      | Some (cond, then_body, else_body, then_exits, else_exits) ->
          let o_cond, acc = expr ctx acc cond in
          let o_then, acc =
            block ctx acc (if then_exits then then_body else then_body @ rest) where
          in
          let o_else, acc =
            block ctx acc (if else_exits then else_body else else_body @ rest) where
          in
          (OIf (o_cond, o_then, Some o_else), acc)
      | None ->
          if rest = [] then last ctx acc first where
          else (
            match first with
            | SVar (_, name, e, _, _) ->
                (* A `var` is a `ref`, and its scope is the rest of this
                   block -- which is exactly what `let ... in` gives
                   it. *)
                let value, acc = expr ctx acc e in
                let inner_ctx = { ctx with refs = StringSet.add name ctx.refs } in
                let o_body, acc = block inner_ctx acc rest where in
                ( OLet
                    ( [
                        {
                          bound = OPatName (mangle ctx name);
                          params = [];
                          value = ORef value;
                        };
                      ],
                      o_body,
                      false ),
                  acc )
            | SMutate _ ->
                let head, acc = discard ctx acc first in
                let tail, acc = block ctx acc rest where in
                (OSeq (head, tail), acc)
            | SLet _ | SLetStmt _ ->
                let b, acc = binding ctx acc first in
                let o_body, acc = block ctx acc rest where in
                (OLet ([ b ], o_body, false), acc)
            | SFunctionDef _ ->
                let run = function_run stmts 0 in
                let after =
                  List.filteri (fun i _ -> i >= List.length run) stmts
                in
                let o_body, acc = block ctx acc after where in
                let later = later_functions ctx after in
                let built, acc = groups ctx acc run later in
                (* Innermost group last, so the `let`s nest in source
                   order. *)
                ( List.fold_left
                    (fun o_body (bindings, recursive) ->
                      OLet (bindings, o_body, recursive))
                    o_body (List.rev built),
                  acc )
            | SReturn _ | SReturnStmt _ ->
                (* Everything after it is unreachable, so the escape is
                   the whole of what this block is worth. *)
                escaping ctx acc first
            | SBreak _ | SContinue _ ->
                unsupported (stmt_info first) no_early_exit
            | _ ->
                let head, acc = discard ctx acc first in
                let tail, acc = block ctx acc rest where in
                (OSeq (head, tail), acc)))

(** The final statement of a block.
    ctx -> acc -> stmt -> position -> (oexpr, acc) *)
and last ctx acc statement where =
  match where with
  | InLoop loop -> loop_last ctx acc statement loop
  | _ -> (
      let tail = where = Tail in
      (* A value-form branch's last statement is that branch's value, as
         a function body's is the function's -- but a `return` there
         still leaves the function. *)
      let valued = tail || where = Value in
      match statement with
      | SExprStmt (_, e, _) when valued -> expr ctx acc e
      | SReturn (_, e, _) when tail -> expr ctx acc e
      | SReturnStmt (_, stmt, _) when tail -> value_stmt ~where:Tail ctx acc stmt
      (* Run for what it does, a block's last statement is not the
         function's: a `return` there leaves the function early. *)
      | SReturn _ | SReturnStmt _ -> escaping ctx acc statement
      | SIf (_, cond, then_body, else_body, _) -> (
          let o_cond, acc = expr ctx acc cond in
          match else_body with
          | None ->
              (* An `if` with no `else` supplies unit whatever its one
                 branch ends in, so the branch runs for what it does
                 (PYKING.md, "Type checking"). *)
              let o_then, acc = effects ctx acc then_body in
              (OIf (o_cond, o_then, None), acc)
          | Some else_body ->
              let o_then, acc = block ctx acc then_body where in
              let o_else, acc = block ctx acc else_body where in
              (OIf (o_cond, o_then, Some o_else), acc))
      (* Every `match` matches every value (exhaustive.ml), so one in
         tail position is worth what its arms are. *)
      | SMatch _ when valued -> match_value ~where ctx acc statement
      | SMatch _ -> match_effects ctx acc statement
      | SLoop _ when tail ->
          (* A loop is an expression here, so a function ending in one
             needs nothing said about it -- and a `return` inside it
             returns from the function, since the loop's value *is* the
             function's. *)
          loop ctx acc statement true
      | SLoop _ when valued ->
          (* A branch's value, and not the function's: a `return` inside
             leaves by the escape. *)
          loop ctx acc statement false
      | SVar (_, name, e, _, _) ->
          (* As for `=` below: the cell is unreachable from outside the
             block, so the block supplies unit. *)
          let value, acc = expr ctx acc e in
          ( OLet
              ( [
                  {
                    bound = OPatName (mangle ctx name);
                    params = [];
                    value = ORef value;
                  };
                ],
                OUnit,
                false ),
            acc )
      | SMutate _ | SSetIndex _ | SSetField _ | SSetDeref _ ->
          (* A mutation is worth unit, which is what a block run for what
             it does supplies anyway. *)
          discard ctx acc statement
      | SLet _ | SLetStmt _ ->
          (* A block ending in a binding supplies unit; the binding
             itself is unreachable from outside the block. *)
          let b, acc = binding ctx acc statement in
          (OLet ([ b ], OUnit, false), acc)
      | SFunctionDef _ -> (
          let built, acc = groups ctx acc [ statement ] StringSet.empty in
          match built with
          | [ (bindings, recursive) ] -> (OLet (bindings, OUnit, recursive), acc)
          | _ -> (OUnit, acc))
      | statement when valued ->
          unsupported (stmt_info statement)
            (Printf.sprintf "%s as the value of %s"
               (stmt_kind_name statement)
               (if tail then "a function" else "a branch"))
      | statement -> discard ctx acc statement)

(** A loop, as a local recursive function applied at once
    (docs/target_ocaml.md, "loop"): the accumulator is the function's
    parameter, going round is a tail call, and breaking is the value the
    call returns. OCaml optimises the tail call, so this runs in constant
    space -- which is why this backend needs no imperative loop at all.
    ctx -> acc -> stmt -> bool -> (oexpr, acc) *)
and loop ctx acc s returning =
  match s with
  | SLoop (_, target, init, _, iterate, loop_body, _) ->
      let name, acc = fresh_name ctx acc in
      (* The accumulator is worked out before a `for`'s sequence, which
         is the order interpreter.ml uses. *)
      let carried =
        match (target, init) with Some _, Some init -> [ init ] | _ -> []
      in
      let walked =
        match iterate with
        | Some (ForIn (_, _, sequence, _)) -> [ sequence ]
        | _ -> []
      in
      let ordered, pin, acc = in_order ctx acc (carried @ walked) in
      let o_init, o_sequence =
        match (carried, ordered) with
        | [], [ sequence ] -> (OUnit, Some sequence)
        | _, [ o_init ] -> (o_init, None)
        | _, [ o_init; sequence ] -> (o_init, Some sequence)
        | _ -> (OUnit, None)
      in
      let o_sequence, acc =
        match (o_sequence, walked) with
        | Some o, [ sequence ] ->
            let o, acc = walked_chars ctx acc sequence o in
            (* A MutMap is walked through its keys as the walk begins and
               the counter it had then (docs/target_ocaml.md, "MutMaps"). *)
            if table_parts (type_of ctx sequence) <> None then
              (Some (OApp (OVar mutmap_walk_helper, [ o ])), need acc mutmap_walk_helper)
            else (Some o, acc)
        | _ -> (o_sequence, acc)
      in
      (* An array is walked by index rather than as a list, so that each
         element is read as its turn is reached and a write ahead of the
         walk is seen (docs/target_ocaml.md, "Arrays"). The array is held
         under a name of its own, which the turns read. *)
      let walked_array, acc =
        match walked with
        | [ sequence ]
          when store_element (type_of ctx sequence) <> None
               || table_parts (type_of ctx sequence) <> None -> (
            (* One a plain name holds is read through that name, unless
               the loop binds the same name over it. *)
            let shadowed plain =
              match (target, iterate) with
              | _, Some (ForIn (_, element_target, _, _)) when mangle ctx (loop_name element_target) = plain -> true
              | Some target, _ -> List.mem plain (pattern_names (target_pattern ctx target))
              | None, _ -> false
            in
            match o_sequence with
            | Some (OVar plain) when not (shadowed plain) -> (Some plain, acc)
            | _ ->
                let held, acc = fresh_name ctx acc in
                (Some held, acc))
        | _ -> (None, acc)
      in
      let parameter, accumulator, acc =
        match target with
        | None ->
            (* Nothing is carried, so the parameter is unit and the
               accumulator a `break` yields is unit too. *)
            let unused, acc = fresh_name ctx acc in
            (OPatName unused, OUnit, acc)
        | Some target ->
            (target_pattern ctx target, target_expr ctx target, acc)
      in
      (* A `for` carries what is left of the sequence as a second
         parameter, so the name has to exist before the body is
         translated: that is what `again` passes to the next turn. *)
      let remaining, acc =
        match iterate with
        | Some (ForIn _) ->
            let remaining, acc = fresh_name ctx acc in
            (Some remaining, acc)
        | _ -> (None, acc)
      in
      let this =
        {
          loop_name = name;
          loop_accumulator = accumulator;
          carries = target <> None;
          returning;
          walking =
            Option.map
              (fun remaining ->
                if walked_array = None then OVar remaining
                else OBin ("+", OVar remaining, OInt 1))
              remaining;
        }
      in
      let inner_ctx = { ctx with loops = ctx.loops @ [ this ] } in
      let o_body, acc = block inner_ctx acc loop_body (InLoop this) in
      let read = free o_body in
      let params, value, acc =
        match (iterate, remaining) with
        | Some (ForIn (_, element_target, _, _)), Some index when walked_array <> None ->
            let element = loop_name element_target in
            (* The second parameter is the index of the turn, and walking
               off the end is leaving the loop. *)
            let held = OVar (Option.get walked_array) in
            (* A DynArray is walked while the index is below the length it has
               at that turn, so what is pushed during the walk is walked
               too (docs/target_ocaml.md, "DynArrays"). *)
            let walked_type =
              match walked with [ sequence ] -> Some (type_of ctx sequence) | _ -> None
            in
            let is t pred = match t with Some t -> pred t <> None | None -> false in
            let length, reader, acc =
              if is walked_type dynarray_element then
                (dynarray_length_helper, dynarray_item_helper, need (need acc dynarray_length_helper) dynarray_item_helper)
              else if is walked_type slice_element then
                (view_length_helper, view_item_helper, need (need acc view_length_helper) view_item_helper)
              else if is walked_type table_parts then
                (* The counter is asked at every advance. *)
                ( mutmap_walk_length_helper,
                  mutmap_walk_key_helper,
                  need (need acc mutmap_walk_length_helper) mutmap_walk_key_helper )
              else ("Stdlib.Array.length", "Stdlib.Array.unsafe_get", acc)
            in
            ( [ parameter; OPatName index ],
              OIf
                ( OBin (">=", OVar index, OApp (OVar length, [ held ])),
                  accumulator,
                  Some
                    (OLet
                       ( [
                           {
                             bound = OPatName (unread (mangle ctx element) (Some read));
                             params = [];
                             value = OApp (OVar reader, [ held; OVar index ]);
                           };
                         ],
                         o_body,
                         false )) ),
              acc )
        | Some (ForIn (_, element_target, _, _)), Some remaining ->
            let element = loop_name element_target in
            (* Running out of sequence is leaving the loop, so the empty
               arm is worth what a `break` is worth. *)
            let sequence, acc = fresh_name ctx acc in
            let walking =
              Printf.sprintf "%s :: %s"
                (unread (mangle ctx element) (Some read))
                (unread remaining (Some read))
            in
            ( [ parameter; OPatName sequence ],
              OMatch
                ( OVar sequence,
                  [ ("[]", None, accumulator); (walking, None, o_body) ] ),
              acc )
        | Some (WhileTest (_, condition, _)), _ ->
            (* The test is asked with the accumulator in scope, and a
               turn that is not taken leaves the loop with it. *)
            let o_condition, acc = expr inner_ctx acc condition in
            ([ parameter ], OIf (o_condition, o_body, Some accumulator), acc)
        | _ -> ([ parameter ], o_body, acc)
      in
      let b = { bound = OPatName name; params; value } in
      (* `rec` only where the body actually goes round again: an
         unnecessary one is a warning, and the harness builds with
         warnings as errors. *)
      let recursive = StringSet.mem name (free_in_binding b) in
      (match (walked_array, o_sequence) with
      | Some held, Some sequence ->
          (* The accumulator is worked out before the array, so one that
             is more than a name is held first. *)
          let o_init, init_binding, acc =
            match o_init with
            | OVar _ | OUnit | OInt _ | OFloat _ | OStr _ | OBool _ -> (o_init, [], acc)
            | _ ->
                let first, acc = fresh_name ctx acc in
                (OVar first, [ { bound = OPatName first; params = []; value = o_init } ], acc)
          in
          let looped = OLet ([ b ], OApp (OVar name, [ o_init; OInt 0 ]), recursive) in
          let started =
            if sequence = OVar held then looped
            else
              OLet ([ { bound = OPatName held; params = []; value = sequence } ], looped, false)
          in
          ( pin
              (List.fold_right
                 (fun binding inner -> OLet ([ binding ], inner, false))
                 init_binding started),
            acc )
      | _ ->
          let arguments =
            match o_sequence with
            | None -> [ o_init ]
            | Some sequence -> [ o_init; sequence ]
          in
          (pin (OLet ([ b ], OApp (OVar name, arguments), recursive)), acc))
  | _ -> (OUnit, acc)

(** A `return` that leaves the function from somewhere OCaml has no exit
    from: its value goes in the escape's cell and the exception carries
    control out. Raises Needs_escape where no escape is in scope yet.
    ctx -> acc -> stmt -> (oexpr, acc) *)
and escaping ctx acc statement =
  match ctx.escape with
  | None -> raise Needs_escape
  | Some (exc, cell) ->
      let value, acc =
        match statement with
        | SReturn (_, e, _) -> expr ctx acc e
        | SReturnStmt (_, inner, _) -> value_stmt ctx acc inner
        | _ -> (OUnit, acc)
      in
      ( OSeq
          ( OAssign (cell, OApp (OVar "Some", [ value ])),
            OApp (OVar "raise", [ OVar exc ]) ),
        acc )

(** The tail call that starts loop's next turn. oloop -> oexpr -> oexpr *)
and again this value =
  match this.walking with
  | None -> OApp (OVar this.loop_name, [ value ])
  | Some rest -> OApp (OVar this.loop_name, [ value; rest ])

(** The last statement of a loop body: what it produces is the
    accumulator the next turn carries, so it ends in either a call going
    round or the value the loop stops with.
    ctx -> acc -> stmt -> oloop -> (oexpr, acc) *)
and loop_last ctx acc statement this =
  match statement with
  | SReturn (_, e, _) when this.returning ->
      (* The loop is the function's value, so leaving the loop with this
         and leaving the function with it are one and the same. *)
      expr ctx acc e
  | SReturnStmt (_, inner, _) when this.returning -> value_stmt ~where:Tail ctx acc inner
  | SReturn _ | SReturnStmt _ ->
      (* The loop's value is wanted where it stands, so leaving the loop
         and leaving the function are two acts: the second is the
         escape, which `function_binding` puts in scope. *)
      escaping ctx acc statement
  | SLoop _ ->
      (* A loop as the last statement of a loop body: its value is what
         the turn outside goes round with. *)
      let inner, acc = loop ctx acc statement false in
      (again this inner, acc)
  (* A `break` leaves with the accumulator this turn started with, which
     is what the loop is worth (PYKING.md, "Leaving a loop") -- or with
     the value written after it, and a `continue` goes round with that
     value in the same way. *)
  | SBreak (_, None, _) -> (this.loop_accumulator, acc)
  | SBreak (_, Some e, _) -> expr ctx acc e
  | SContinue (_, None, _) -> (again this this.loop_accumulator, acc)
  | SContinue (_, Some e, _) ->
      let value, acc = expr ctx acc e in
      (again this value, acc)
  | SIf (_, cond, then_body, else_body, _) -> (
      match else_body with
      | Some else_body ->
          let o_cond, acc = expr ctx acc cond in
          let o_then, acc = block ctx acc then_body (InLoop this) in
          let o_else, acc = block ctx acc else_body (InLoop this) in
          (OIf (o_cond, o_then, Some o_else), acc)
      | None ->
          if this.carries then
            unsupported (stmt_info statement)
              "an `if` with no `else` as the last statement of a loop body: \
               one way through it would say nothing about what the next turn \
               carries";
          (* A loop carrying nothing: the branch runs for what it does,
             and the loop goes round either way. *)
          let o_cond, acc = expr ctx acc cond in
          let o_then, acc = effects ctx acc then_body in
          (OSeq (OIf (o_cond, o_then, None), again this OUnit), acc))
  | SMatch (_, subject, cases, _) ->
      (* Each arm is a path of its own, and a subject no arm takes goes
         round again -- which only a loop carrying nothing can do. *)
      let o_subject, acc = expr ctx acc subject in
      let o_arms, acc =
        List.fold_left
          (fun (built, acc) (MatchCase (_, p, guard, case_body, _)) ->
            let o_body, acc = block ctx acc case_body (InLoop this) in
            let guard, acc = case_guard_of ctx acc guard in
            let arm, acc = arm_for ?guard ctx acc p o_body in
            (built @ [ arm ], acc))
          ([], acc) cases
      in
      let o_arms =
        if visibly_covers ctx subject cases o_arms then o_arms
        else
          (* Every value is matched, but a `when` hides that from OCaml. *)
          o_arms @ [ ("_", None, OApp (OVar "assert", [ OBool false ])) ]
      in
      (OMatch (o_subject, o_arms), acc)
  | SExprStmt (_, e, _) when this.carries ->
      let o, acc = expr ctx acc e in
      (again this o, acc)
  | statement when not this.carries ->
      (* Nothing is carried, so the turn's last statement is run the way
         any block run for what it does runs its last one. *)
      let head, acc = last ctx acc statement Effect in
      (OSeq (head, again this OUnit), acc)
  | statement ->
      unsupported (stmt_info statement)
        (Printf.sprintf
           "%s as the last statement of a loop body: every turn has to say \
            what the next one carries"
           (stmt_kind_name statement))

(** A statement in value form: `x = if c: ...`, `return if c: ...`, or a
    loop, whose value is the accumulator it stopped with.
    ctx -> acc -> stmt -> (oexpr, acc) *)
and value_stmt ?(where = Value) ctx acc stmt =
  match stmt with
  | SLoop _ -> loop ctx acc stmt (where = Tail)
  | SIf (_, cond, then_body, else_body, _) -> (
      match else_body with
      | None -> unsupported (stmt_info stmt) "a value-form `if` with no `else`"
      | Some else_body ->
          let o_cond, acc = expr ctx acc cond in
          let o_then, acc = block ctx acc then_body where in
          let o_else, acc = block ctx acc else_body where in
          (OIf (o_cond, o_then, Some o_else), acc))
  | SMatch _ -> match_value ~where ctx acc stmt
  | stmt ->
      unsupported (stmt_info stmt)
        (Printf.sprintf "%s in value position" (stmt_kind_name stmt))

(** A statement run for its effect, its value thrown away.
    ctx -> acc -> stmt -> (oexpr, acc) *)
and discard ctx acc statement =
  match statement with
  | SExprStmt (_, e, _) ->
      let translated, acc = expr ctx acc e in
      if is_unit (type_of ctx e) then (translated, acc)
      else (OIgnore translated, acc)
  | SIf (_, cond, then_body, else_body, _) ->
      let o_cond, acc = expr ctx acc cond in
      let o_then, acc = effects ctx acc then_body in
      let o_else, acc =
        match else_body with
        | None -> (None, acc)
        | Some else_body ->
            let o, acc = effects ctx acc else_body in
            (Some o, acc)
      in
      (OIf (o_cond, o_then, o_else), acc)
  | SMatch _ -> match_effects ctx acc statement
  | SLoop (_, target, _, _, _, _, _) ->
      let translated, acc = loop ctx acc statement false in
      if target = None then (translated, acc) else (OIgnore translated, acc)
  | SMutate (_, name, e, _) ->
      let value, acc = expr ctx acc e in
      (OAssign (mangle ctx name, value), acc)
  | SSetDeref (_, pointer, value, _) ->
      (* `*p := v`: the pointer, then the value, then the write -- the
         pointer held first where it is more than a plain name, since
         OCaml works out a call's argument before what it calls. *)
      let o_pointer, acc = expr ctx acc pointer in
      let o_value, acc = expr ctx acc value in
      (match o_pointer with
      | OVar _ -> (OApp (OSend (o_pointer, "set"), [ o_value ]), acc)
      | _ ->
          let name, acc = fresh_name ctx acc in
          ( OLet
              ( [ { bound = OPatName name; params = []; value = o_pointer } ],
                OApp (OSend (OVar name, "set"), [ o_value ]),
                false ),
            acc ))
  | SSetField (info, owner, field, value, _) -> (
      (* `p.x := v` (docs/target_ocaml.md, "Var structs"): the struct is
         taken out of `p` first, then the value is worked out, then it is
         written -- into the struct taken, whatever the value did to the
         name it came from. `let Point tmp1 = p in tmp1.x <- v` says that
         order, since OCaml runs a `let`'s value before its body. *)
      match type_of ctx owner with
      | TCon (_, canonical, _, _) when Classes.find ctx.classes canonical <> None ->
          (* An object's field, through its setter: the owner first, then
             the value. *)
          let o_owner, acc = expr ctx acc owner in
          let o_value, acc = expr ctx acc value in
          let name, acc = fresh_name ctx acc in
          (OLet ([ { bound = OPatName name; params = []; value = o_owner } ], OApp (OSend (OVar name, "set_" ^ field), [ o_value ]), false), acc)
      | TCon (_, canonical, _, _) -> (
          match datatype_of ctx canonical with
          | Some (Datatype (_, _, [ (cname, fields) ], true)) ->
              let o_owner, acc = expr ctx acc owner in
              let o_value, acc = expr ctx acc value in
              let name, acc = fresh_name ctx acc in
              let index =
                Option.get
                  (List.find_index (fun (label, _) -> label = Some field) fields)
              in
              ( OMatch
                  ( o_owner,
                    [
                      ( constructor_name canonical cname ^ " " ^ name,
                        None,
                        OSetField (OVar name, field_label index (Some field), o_value) );
                    ] ),
                acc )
          | _ -> unsupported info "a field written in a value that is not a mutable struct")
      | _ -> unsupported info "a field written in a value whose type is not settled")
  | SSetIndex (_, owner, index, value, _) ->
      (* `a[i] := v` (docs/target_ocaml.md, "Arrays"): the array and the
         index are held first, the index is checked, and only then is the
         value worked out -- and written into the array held, whatever
         the value did to the name it came from. *)
      let o_owner, acc = expr ctx acc owner in
      let o_index, acc = expr ctx acc index in
      let o_value, acc = expr ctx acc value in
      let held o acc =
        match o with
        | OVar _ | OInt _ | OStr _ | OBool _ | OUnit -> (o, [], acc)
        | _ ->
            let name, acc = fresh_name ctx acc in
            (OVar name, [ { bound = OPatName name; params = []; value = o } ], acc)
      in
      let o_owner, owner_binding, acc = held o_owner acc in
      let o_index, index_binding, acc = held o_index acc in
      (* A DynArray's index is checked again as it is written: working out
         the value may have shrunk the DynArray. *)
      let check, set =
        if dynarray_element (type_of ctx owner) <> None then (dynarray_check_helper, dynarray_set_helper)
        else if slice_element (type_of ctx owner) <> None then (view_check_helper, view_set_helper)
        else (array_check_helper, "Stdlib.Array.unsafe_set")
      in
      let is_mutmap = mutmap_parts (type_of ctx owner) <> None in
      let write =
        if is_mutmap then
          (* `d[k] := v` checks nothing: it puts the entry in, or
             replaces the key's value where it has one. *)
          OApp (OVar mutmap_set_helper, [ o_owner; o_index; o_value ])
        else
          OSeq
            ( OApp (OVar check, [ o_owner; o_index ]),
              OApp (OVar set, [ o_owner; o_index; o_value ]) )
      in
      let acc = if is_mutmap then need acc mutmap_set_helper else need acc check in
      ( List.fold_right
          (fun b inner -> OLet ([ b ], inner, false))
          (owner_binding @ index_binding)
          write,
        if set = dynarray_set_helper || set = view_set_helper then need acc set else acc )
  | SBreak _ | SContinue _ -> unsupported (stmt_info statement) no_early_exit
  | statement ->
      unsupported (stmt_info statement)
        (Printf.sprintf "%s in this position" (stmt_kind_name statement))

(** A `=` binding, as one OCaml binding.
    ctx -> acc -> stmt -> (obinding, acc) *)
and binding ctx acc statement =
  match statement with
  | SLet (_, target, e, _, _, _, _) ->
      let value, acc = expr ctx acc e in
      ({ bound = target_pattern ctx target; params = []; value }, acc)
  | SLetStmt (_, target, stmt, _, _, _) ->
      let value, acc = value_stmt ctx acc stmt in
      ({ bound = target_pattern ctx target; params = []; value }, acc)
  | statement ->
      unsupported (stmt_info statement)
        (Printf.sprintf "%s as a binding" (stmt_kind_name statement))

(** ctx with a def's parameters in scope: each polymorphic one under the
    record field it is read through, the rest no longer one.
    ctx -> stmt -> ctx *)
and with_parameters ctx func =
  let declared =
    match IntMap.find_opt (stmt_sym func) ctx.tmap with
    | Some (TForall (_, _, TFunction (_, params, _, _, _, _, _), _)) -> params
    | Some (TFunction (_, params, _, _, _, _, _)) -> params
    | _ -> []
  in
  let func_params =
    match func with
    | SFunctionDef (_, _, params, _, _, _, _, _, _) -> params
    | _ -> []
  in
  let poly_params =
    List.fold_left
      (fun map (i, Param (_, name, _, _, _)) ->
        match List.nth_opt declared i with
        | Some (TForall _ as p) -> (
            match List.assoc_opt (poly_key p) ctx.polys with
            | Some field -> SMap.add name field map
            | None -> SMap.remove name map)
        | _ -> SMap.remove name map)
      ctx.poly_params
      (List.mapi (fun i p -> (i, p)) func_params)
  in
  { ctx with poly_params }

(** One def, as an obinding. ctx -> acc -> stmt -> (obinding, acc) *)
and function_binding ctx acc func =
  let ctx = with_parameters ctx func in
  let ctx =
    {
      ctx with
      (* A `return` leaves the def it is written in, never the one
         around it: a nested def starts with no escape in scope, and
         gets its own where its body needs one. *)
      escape = None;
      specialised =
        Option.value
          (IntMap.find_opt (stmt_sym func) ctx.specialisations)
          ~default:[];
    }
  in
  match func with
  | SFunctionDef (_, name, params, func_body, _, _, _, _, _) ->
      (* OCaml has no nullary function, so a `def f():` takes unit -- the
         empty tuple pattern, which prints as `()`. Without it the
         binding would be a value, evaluated where it is written rather
         than where it is called, and a body that never returns would
         hang the program at start-up. *)
      let o_params =
        match params with
        | [] -> [ OPatTuple [] ]
        | params -> List.map (fun (Param (_, n, _, _, _)) -> OPatName (mangle ctx n)) params
      in
      let value, acc =
        try body ctx acc func_body
        with Needs_escape ->
          (* Translated again with an escape in scope: nothing was
             changed by the attempt that asked for one, so this starts
             from the same place it did. *)
          let exc, acc = fresh_name ctx acc in
          let cell, acc = fresh_name ctx acc in
          let bound, acc = fresh_name ctx acc in
          let exc = String.capitalize_ascii exc in
          let value, acc =
            body { ctx with escape = Some (exc, cell) } acc func_body
          in
          (OEscape (exc, cell, bound, value), acc)
      in
      ({ bound = OPatName (mangle ctx name); params = o_params; value }, acc)
  | _ -> ({ bound = OPatName ""; params = []; value = OUnit }, acc)

(** A run of consecutive defs, translated and split into the smallest
    groups that still see each other, each as (bindings, recursive)
    (docs/target_ocaml.md, "A def naming one written further down, with
    something in between").
    ctx -> acc -> [stmt] -> StringSet.t -> ([([obinding], bool)], acc) *)
and groups ctx acc run later =
  let bindings, acc =
    List.fold_left
      (fun (out, acc) f ->
        let b, acc = function_binding ctx acc f in
        (out @ [ b ], acc))
      ([], acc) run
  in
  let free_sets = List.map free_in_binding bindings in
  check_no_split_group run free_sets later;
  let count = List.length bindings in
  let slice low high list =
    List.filteri (fun i _ -> i >= low && i < high) list
  in
  let names_of bs =
    union_all (List.map (fun b -> StringSet.of_list (pattern_names b.bound)) bs)
  in
  let rec go start built =
    if start >= count then List.rev built
    else
      let rec widen end_ =
        if end_ >= count then end_
        else
          let reaching = union_all (slice start end_ free_sets) in
          if
            StringSet.is_empty
              (StringSet.inter reaching (names_of (slice end_ count bindings)))
          then end_
          else widen (end_ + 1)
      in
      let end_ = widen (start + 1) in
      let group = slice start end_ bindings in
      let names = names_of group in
      let recursive =
        not
          (StringSet.is_empty
             (StringSet.inter names (union_all (slice start end_ free_sets))))
      in
      go end_ ((group, recursive) :: built)
  in
  (go 0 [], acc)

(** The top level, as a list of OCaml items: each Pyking binding becomes
    a top-level let, and each run of non-binding statements one
    `let () = ...`. ctx -> acc -> [stmt] -> ([oitem], acc) *)
and items ctx acc stmts =
  let stmts = regroup stmts in
  let count = List.length stmts in
  let rec go index ctx acc built =
    if index >= count then (List.rev built, acc)
    else
      match List.nth stmts index with
      | SFunctionDef _ ->
          let run = function_run stmts index in
          let after =
            List.filteri (fun i _ -> i >= index + List.length run) stmts
          in
          let later = later_functions ctx after in
          let made, acc = groups ctx acc run later in
          go
            (index + List.length run)
            ctx acc
            (List.rev_append
               (List.map (fun (bindings, recursive) -> OItemLet (bindings, recursive)) made)
               built)
      | SVar (_, name, e, _, _) ->
          (* A top-level `var` is a top-level `ref`, in scope for
             everything after it, which is what the items are. *)
          let value, acc = expr ctx acc e in
          let item =
            OItemLet
              ( [
                  {
                    bound = OPatName (mangle ctx name);
                    params = [];
                    value = ORef value;
                  };
                ],
                false )
          in
          go (index + 1)
            { ctx with refs = StringSet.add name ctx.refs }
            acc (item :: built)
      | (SLet _ | SLetStmt _) as statement ->
          let b, acc = binding ctx acc statement in
          go (index + 1) ctx acc (OItemLet ([ b ], false) :: built)
      | SImport _ | SDatatype _ ->
          (* Nothing is emitted for an import or a datatype here: a
             datatype's declaration is written above every item, and for
             an import, a qualified name is written
             `Module.name` where it is used, and a name a `from` line
             brought in reads as that same thing. What makes the module's
             own top level run first is the order the files are linked
             in. *)
          go (index + 1) ctx acc built
      | _ ->
          (* A run of statements with nothing to bind: one `let () =`. *)
          let rec take i run =
            if i >= count then (List.rev run, i)
            else
              match List.nth stmts i with
              | SLet _ | SLetStmt _ | SVar _ | SFunctionDef _ | SImport _
              | SDatatype _ ->
                  (List.rev run, i)
              | statement -> take (i + 1) (statement :: run)
          in
          let run, next = take index [] in
          let o, acc = effects ctx acc run in
          go next ctx acc (OItemUnit o :: built)
  in
  go 0 ctx acc []

(* --- unused names ---

   Renames every unread name to _name in advance, the way an OCaml
   programmer would, rather than leaving a warning a reader cannot act
   on. See docs/target_ocaml.md, "What the compiler would have said". *)

(** e with every unread let binding renamed _name. oexpr -> oexpr *)
let rec polish e =
  match e with
  | OInt _ | OFloat _ | OStr _ | OBool _ | OUnit | OVar _ | ODeref _ -> e
  | OIgnore inner -> OIgnore (polish inner)
  | OTyped (inner, t) -> OTyped (polish inner, t)
  | OField (inner, field) -> OField (polish inner, field)
  | ORecord (field, inner) -> ORecord (field, polish inner)
  | OBuild (ctor, fields) -> OBuild (ctor, List.map (fun (f, e) -> (f, polish e)) fields)
  | OSetField (owner, field, value) -> OSetField (polish owner, field, polish value)
  | OSend (e, name) -> OSend (polish e, name)
  | OCoerce (e, t) -> OCoerce (polish e, t)
  | OObject (fields, methods) ->
      OObject (List.map (fun (n, m, e) -> (n, m, polish e)) fields, List.map (fun (n, ps, e) -> (n, ps, polish e)) methods)
  | ORef value -> ORef (polish value)
  | OAssign (name, value) -> OAssign (name, polish value)
  | OApp (func, args) -> OApp (polish func, List.map polish args)
  | OBin (op, left, right) -> OBin (op, polish left, polish right)
  | OIf (cond, then_, else_) ->
      OIf (polish cond, polish then_, Option.map polish else_)
  | OTuple elements -> OTuple (List.map polish elements)
  | OList elements -> OList (List.map polish elements)
  | ONeg (spelling, operand) -> ONeg (spelling, polish operand)
  | OMatch (subject, made) ->
      OMatch
        ( polish subject,
          List.map
            (fun (p, guard, b) -> (p, Option.map polish guard, polish b))
            made )
  | OFun made -> OFun (List.map (fun (p, b) -> (p, polish b)) made)
  | OLambda (params, body) ->
      let body = polish body in
      let used = free body in
      OLambda (List.map (fun p -> pattern_polished p used) params, body)
  | OSeq (first, rest) -> OSeq (polish first, polish rest)
  | OEscape (exc, cell, bound, inner) -> OEscape (exc, cell, bound, polish inner)
  | OLet (bindings, body, recursive) ->
      let bindings = List.map polish_binding bindings in
      let body = polish body in
      (* A binding a sibling reads is read, even if the body does not --
         which is how one half of a mutually recursive pair earns its
         name. *)
      let used = free body in
      let used =
        if recursive then
          StringSet.union used (union_all (List.map free_in_binding bindings))
        else used
      in
      let bindings =
        List.map
          (fun b -> { b with bound = pattern_polished b.bound used })
          bindings
      in
      OLet (bindings, body, recursive)

(** binding with its unread parameters renamed and its value polished.
    obinding -> obinding *)
and polish_binding binding =
  let value = polish binding.value in
  let used = free value in
  { binding with params = List.map (fun p -> pattern_polished p used) binding.params; value }

(** Every name item reads from outside itself. oitem -> StringSet.t *)
let free_in_item item =
  match item with
  | OItemLet (bindings, recursive) ->
      let found = union_all (List.map free_in_binding bindings) in
      if recursive then
        StringSet.diff found
          (union_all
             (List.map (fun b -> StringSet.of_list (pattern_names b.bound)) bindings))
      else found
  | OItemUnit e -> free e

(** The names item binds. oitem -> StringSet.t *)
let item_names item =
  match item with
  | OItemLet (bindings, _) ->
      union_all
        (List.map (fun b -> StringSet.of_list (pattern_names b.bound)) bindings)
  | OItemUnit _ -> StringSet.empty

(** binding, renamed _name if no item in later reads it before one
    rebinds it -- and, where the module has an interface saying it is not
    exported either, if nothing reads it at all. `reads` are items whose
    reads keep the binding alive but whose bindings are not a rebinding
    of it: its own group.
    obinding -> [oitem] -> [oitem] -> bool -> obinding *)
let rename_dead binding reads later dead_if_unread =
  let binding = polish_binding binding in
  let names = StringSet.of_list (pattern_names binding.bound) in
  let renamed =
    { binding with bound = pattern_polished binding.bound StringSet.empty }
  in
  let alive =
    List.exists
      (fun item -> not (StringSet.is_empty (StringSet.inter names (free_in_item item))))
      reads
  in
  if alive then binding
  else
    let rec go later =
      match later with
      | [] -> if dead_if_unread then renamed else binding
      | item :: rest ->
          if not (StringSet.is_empty (StringSet.inter names (free_in_item item)))
          then binding
          else if not (StringSet.is_empty (StringSet.inter names (item_names item)))
          then renamed
          else go rest
    in
    go later

(** What else in a binding's own group could read it: its siblings, and
    its own value where the group is recursive -- a `let rec f` whose
    only reader is itself keeps its name, since renaming it would leave
    the call inside it naming nothing. Not recursive as an item, so that
    a name bound here shows as read rather than as bound.
    oitem -> obinding -> bool -> [oitem] *)
let rest_of item binding recursive =
  match item with
  | OItemLet (bindings, _) ->
      let others =
        if recursive then bindings else List.filter (fun b -> b != binding) bindings
      in
      if others = [] then [] else [ OItemLet (others, false) ]
  | _ -> []

(** The top level, polished, read back to front since a binding's
    liveness depends only on what comes after it. `keep` names the
    bindings the module exports, which are read by whoever imports it and
    so are never dead. `interfaced` says the module has an `.mli` beside
    it, which makes a binding this module neither exports nor reads dead
    rather than merely quiet -- without one, every top-level binding is
    exported and none of them is.
    [oitem] -> StringSet.t -> bool -> [oitem] *)
let polish_items all keep interfaced =
  List.mapi
    (fun index item ->
      match item with
      | OItemLet (bindings, recursive) ->
          let later = List.filteri (fun i _ -> i > index) all in
          OItemLet
            ( List.map
                (fun b ->
                  if
                    not
                      (StringSet.is_empty
                         (StringSet.inter (StringSet.of_list (pattern_names b.bound)) keep))
                  then polish_binding b
                  else rename_dead b (rest_of item b recursive) later interfaced)
                bindings,
              recursive )
      | OItemUnit e -> OItemUnit (polish e))
    all

(* --- printer: OCaml AST -> OCaml source text ---

   Precedence, loosest to tightest. Only what this backend emits is
   listed; a child printed where a tighter level is required gets
   parentheses, which is the whole of the rule. *)

let p_seq = 1
let p_let = 2
let p_if = 3
let p_or = 4
let p_and = 5
let p_cmp = 6
let p_concat = 7
let p_add = 8
let p_mul = 9
let p_pow = 10
let p_app = 11
let p_atom = 12

let op_level op =
  match op with
  | "||" -> p_or
  | "&&" -> p_and
  | "=" | "<>" | "<" | "<=" | ">" | ">=" -> p_cmp
  (* `@` joins lists and `^` joins strings; both associate to the right
     at the same level in OCaml. *)
  | "^" | "@" -> p_concat
  | "+" | "-" | "+." | "-." -> p_add
  | "*" | "/" | "*." | "/." | "mod" | "land" | "lor" | "lxor" -> p_mul
  | "**" | "lsl" | "asr" -> p_pow
  | _ -> p_cmp

(** Whether an operator associates to the right in OCaml, so that a
    left operand at its own level needs parentheses. string -> bool *)
let right_associative op = op = "**" || op = "lsl" || op = "asr"

(** The record a polymorphic parameter type is passed as: one field, by
    the record's own name, polymorphic in the parameter's variables.
    string -> typ -> string *)
let poly_declaration field forall =
  let shaped, holes = poly_shape forall in
  let count = match forall with TForall (_, vs, _, _) -> List.length vs | _ -> 0 in
  let params =
    match List.init holes (fun i -> Printf.sprintf "'h%d" i) with
    | [] -> ""
    | [ one ] -> one ^ " "
    | many -> "(" ^ String.concat ", " many ^ ") "
  in
  Printf.sprintf "type %s%s = { %s : %s. %s }" params field field
    (String.concat " " (List.init count (fun i -> Printf.sprintf "'b%d" i)))
    (type_text shaped field true)

(** A public name's type, as a `.mli` writes it. The whole of what OCaml
    is told about a module from outside, so a type OCaml cannot be given
    here is refused rather than guessed at. typ -> string -> string *)
let interface_type type_ name = type_text type_ name true

(** text with level's worth of indent prefixed to each non-blank line.
    string -> int -> string *)
let indent text level =
  let pad = String.concat "" (List.init level (fun _ -> "  ")) in
  String.concat "\n"
    (List.map
       (fun line -> if line = "" then line else pad ^ line)
       (String.split_on_char '\n' text))

let has_newline text = String.contains text '\n'

let left_trim text =
  let length = String.length text in
  let rec start i = if i < length && text.[i] = ' ' then start (i + 1) else i in
  let i = start 0 in
  String.sub text i (length - i)

(** Whether a text holds a word, separated from what is around it by
    spaces. string -> string -> bool *)
let contains_word text word = List.mem word (String.split_on_char ' ' text)

(** e as OCaml source text, parenthesized if it binds looser than need.
    oexpr -> int -> int -> string *)
let rec pprint e need level =
  let text, level_of = pprint_bare e level in
  if level_of < need then "(" ^ text ^ ")" else text

(** (text, precedence) for e, unparenthesized. oexpr -> int
    -> (string, int) *)
and pprint_bare e level =
  match e with
  (* A negative literal has to be parenthesized wherever it is used, so
     it is given the loosest level and the rule above does the rest. *)
  | OInt value -> (string_of_int value, if value >= 0 then p_atom else p_cmp)
  | OFloat value ->
      (* OCaml reads back every text Builtin.float_text writes but three:
         its own spellings for the two infinities and a NaN. *)
      let text =
        if value <> value then "Stdlib.nan"
        else if value = infinity then "Stdlib.infinity"
        else if value = neg_infinity then "Stdlib.neg_infinity"
        else Builtin.float_text value
      in
      (text, if value >= 0.0 then p_atom else p_cmp)
  | OStr value -> (quote value, p_atom)
  | OBool value -> ((if value then "true" else "false"), p_atom)
  | OUnit -> ("()", p_atom)
  | OVar name -> (name, p_atom)
  (* `!` is a prefix operator and binds tighter than anything else, so a
     dereference is an atom wherever it stands. *)
  | ODeref name -> ("!" ^ name, p_atom)
  | ORef value -> (Printf.sprintf "ref %s" (pprint value p_atom level), p_app)
  | OAssign (name, value) ->
      (Printf.sprintf "%s := %s" name (pprint value (p_let + 1) level), p_let)
  (* Always parenthesized, so it is an atom wherever it stands. *)
  | OTuple elements ->
      (* A `,` binds tighter than every form that extends to the right,
         so `if c then a else b, x` is one `if` yielding a pair. *)
      ( Printf.sprintf "(%s)"
          (String.concat ", "
             (List.map (fun el -> pprint el (p_if + 1) level) elements)),
        p_atom )
  | OList elements ->
      (* A `let`, `match` or sequence runs past the `;` that separates
         two elements; an `if` stops at it, so it needs no parentheses. *)
      ( Printf.sprintf "[%s]"
          (String.concat "; "
             (List.map (fun el -> pprint el p_if level) elements)),
        p_atom )
  | ONeg (spelling, operand) ->
      (* OCaml's unary minus on an application needs no parentheses
         (`-f x` is `-(f x)`), but on anything looser it does. *)
      let inner = pprint operand p_app level in
      (* A symbol straight after this one would lex as a single operator
         -- `--`, or `-!` before a dereference -- whatever the precedence
         says, so an operand that starts with one is parenthesized to
         break them apart. *)
      if String.length inner > 0 && String.contains "!$%&*+-./:<=>?@^|~" inner.[0]
      then
        (Printf.sprintf "%s(%s)" spelling inner, p_app)
      else (Printf.sprintf "%s%s" spelling inner, p_app)
  | OMatch (subject, [ (p, None, b) ]) ->
      (* One arm with no guard: every match is exhaustive, so its pattern
         cannot fail, and a `let` says so. *)
      let p =
        if String.contains p '|' || contains_word p "as" then "(" ^ p ^ ")" else p
      in
      ( Printf.sprintf "let %s = %s in %s" p
          (pprint subject (p_seq + 1) level)
          (pprint b (p_seq + 1) level),
        p_seq )
  | OMatch (subject, made) ->
      let pad = String.concat "" (List.init level (fun _ -> "  ")) in
      let head = Printf.sprintf "match %s with" (pprint subject (p_seq + 1) level) in
      ( String.concat "\n"
          (head
          :: List.map
               (fun (p, guard, b) ->
                 let tested =
                   match guard with
                   | None -> p
                   | Some guard ->
                       Printf.sprintf "%s when %s" p
                         (pprint guard (p_seq + 1) (level + 1))
                 in
                 Printf.sprintf "%s  | %s -> %s" pad tested
                   (pprint b (p_seq + 1) (level + 1)))
               made),
        p_seq )
  | OLambda (params, body) ->
      ( Printf.sprintf "fun %s -> %s"
          (String.concat " "
             (List.map pattern_text
                (match params with [] -> [ OPatTuple [] ] | params -> params)))
          (pprint body (p_seq + 1) level),
        p_seq )
  | OFun made ->
      ( Printf.sprintf "function %s"
          (String.concat " "
             (List.map
                (fun (p, b) ->
                  Printf.sprintf "| %s -> %s" p (pprint b (p_seq + 1) level))
                made)),
        p_seq )
  | OIgnore inner ->
      (Printf.sprintf "ignore %s" (pprint inner p_atom level), p_app)
  | OTyped (inner, t) ->
      ( Printf.sprintf "(%s : %s)" (pprint inner (p_seq + 1) level) (type_text t "" true),
        p_atom )
  | OField (inner, field) ->
      (Printf.sprintf "%s.%s" (pprint inner p_atom level) field, p_atom)
  | ORecord (field, inner) ->
      (Printf.sprintf "{ %s = %s }" field (pprint inner (p_seq + 1) level), p_atom)
  | OBuild (ctor, fields) ->
      (* A field's value runs to the `;` after it, as a list element's
         does. *)
      ( Printf.sprintf "%s { %s }" ctor
          (String.concat "; "
             (List.map
                (fun (f, e) -> Printf.sprintf "%s = %s" f (pprint e p_if level))
                fields)),
        p_app )
  (* `#` binds tighter than application. *)
  | OSend (e, name) -> (Printf.sprintf "%s#%s" (pprint e p_atom level) (method_label name), p_atom)
  | OCoerce (e, t) -> (Printf.sprintf "(%s :> %s)" (pprint e p_app level) t, p_atom)
  | OObject (fields, methods) ->
      let pad = String.make (2 * (level + 1)) ' ' in
      let field (n, mutable_, e) =
        Printf.sprintf "%sval %s%s = %s" pad (if mutable_ then "mutable " else "") n (pprint e p_app (level + 1))
      in
      let method_ (n, params, e) =
        Printf.sprintf "%smethod %s%s =\n%s  %s" pad (method_label n)
          (String.concat "" (List.map (fun p -> " " ^ p) params))
          pad (pprint e p_seq (level + 2))
      in
      ( "(object (self)\n" ^ String.concat "\n" (List.map field fields @ List.map method_ methods) ^ "\n"
        ^ String.make (2 * level) ' ' ^ "end)",
        p_atom )
  | OSetField (owner, field, value) ->
      ( Printf.sprintf "%s.%s <- %s" (pprint owner p_atom level) field
          (pprint value (p_let + 1) level),
        p_let )
  | OEscape (exc, cell, bound, inner) ->
      (* The exception carries nothing, so OCaml needs no type written
         for it: the value travels in the cell, whose type it infers
         from what is put there. *)
      let pad = String.concat "" (List.init level (fun _ -> "  ")) in
      let recovered =
        Printf.sprintf
          "with %s -> (match !%s with Some %s -> %s | None -> assert false)"
          exc cell bound bound
      in
      ( String.concat ""
          [
            Printf.sprintf "let %s = ref None in\n" cell;
            Printf.sprintf "%slet exception %s in\n" pad exc;
            Printf.sprintf "%stry\n" pad;
            indent (left_trim (pprint inner p_seq (level + 1))) (level + 1);
            "\n";
            pad;
            recovered;
          ],
        p_seq )
  | OApp (func, args) ->
      (* Application associates to the left in OCaml, so a call of a call
         needs no parentheses: `compose f g 5` *is* `(compose f g) 5`,
         and that is how it is written. *)
      ( String.concat " "
          (pprint func p_app level :: List.map (fun a -> pprint a p_atom level) args),
        p_app )
  | OBin (op, left, right) ->
      let level_ = op_level op in
      (* Arithmetic and comparison associate to the left in OCaml, so
         only the right side of one of those needs parentheses. `^` needs
         neither: it associates to the right *and* joining strings is
         associative, so a chain of them prints flat however the
         translation happened to nest it. *)
      let right_need = if op = "^" || right_associative op then level_ else level_ + 1 in
      let left_need = if right_associative op then level_ + 1 else level_ in
      ( Printf.sprintf "%s %s %s" (pprint left left_need level) op
          (pprint right right_need level),
        level_ )
  | OIf (cond, then_, else_) -> (pprint_if cond then_ else_ level, p_if)
  | OLet (bindings, body, recursive) ->
      let keyword = if recursive then "let rec" else "let" in
      let lines =
        List.mapi
          (fun index binding ->
            pprint_binding binding (if index = 0 then keyword else "and") 0)
          bindings
      in
      let head = String.concat "\n" lines ^ " in" in
      let body_text = pprint body p_seq level in
      (* A short binding of a plain value reads as one line -- `let x = e
         in body` -- while a function definition keeps its body
         underneath, which is where a reader looks for it. *)
      let one_line = Printf.sprintf "%s %s" head body_text in
      (* A body ending in a `match` or a `function` would take the arms
         written after the whole `let` as its own -- a `let` in a match
         arm, which a class pattern's fields are read by -- so such a
         `let` is as loose as the `match` it ends in. *)
      let rec open_ended e =
        match e with
        | OMatch _ | OFun _ -> true
        | OLet (_, b, _) -> open_ended b
        | OSeq (_, rest) -> open_ended rest
        | _ -> false
      in
      let precedence = if open_ended body then p_seq else p_let in
      if
        List.length bindings = 1
        && (List.hd bindings).params = []
        && (not (has_newline one_line))
        && String.length one_line + (2 * level) <= 66
      then (one_line, precedence)
      else (Printf.sprintf "%s\n%s" head body_text, precedence)
  | OSeq (first, rest) ->
      let head = pprint first (p_seq + 1) level in
      let tail = pprint rest p_seq level in
      let one_line = Printf.sprintf "%s; %s" head tail in
      if (not (has_newline one_line)) && String.length one_line + (2 * level) <= 66
      then (one_line, p_seq)
      else (Printf.sprintf "%s;\n%s" head tail, p_seq)

(** "keyword name params =" with its value, indented to level.
    obinding -> string -> int -> string *)
and pprint_binding binding keyword level =
  let pad = String.concat "" (List.init level (fun _ -> "  ")) in
  let head =
    String.concat " "
      ((keyword :: pattern_text (distinct binding.bound)
        :: List.map pattern_text binding.params))
    ^ " ="
  in
  let value = pprint binding.value p_seq (level + 1) in
  if
    (not (has_newline value))
    && String.length pad + String.length head + 1 + String.length value <= 72
  then Printf.sprintf "%s%s %s" pad head (left_trim value)
  else Printf.sprintf "%s%s\n%s" pad head (indent value (level + 1))

(** One arm of an if: "head body" if it fits on a line, else body
    indented underneath. string -> string -> int -> string *)
and pprint_arm head body level =
  if
    (not (has_newline body))
    && String.length head + 1 + String.length body + (2 * level) <= 70
  then Printf.sprintf "%s %s" head body
  else Printf.sprintf "%s\n%s" head (indent body 1)

(** if c then a else b, one line if it fits, else one arm per line as a
    flat else-if chain. oexpr -> oexpr -> oexpr option -> int -> string *)
and pprint_if cond then_ else_ level =
  let condition = pprint cond p_cmp level in
  let then_text = pprint then_ (p_if + 1) level in
  let one_line =
    match else_ with
    | Some else_ ->
        Printf.sprintf "if %s then %s else %s" condition then_text
          (pprint else_ p_if level)
    | None -> Printf.sprintf "if %s then %s" condition then_text
  in
  if (not (has_newline one_line)) && String.length one_line + (2 * level) <= 70
  then one_line
  else
    (* Too long for one line: flatten the `else if` chain and give each
       arm a line of its own. *)
    let rec flatten cond then_ else_ made =
      let made = made @ [ (cond, then_) ] in
      match else_ with
      | Some (OIf (c, t, e)) -> flatten c t e made
      | else_ -> (made, else_)
    in
    let made, final = flatten cond then_ else_ [] in
    let lines =
      List.mapi
        (fun index (arm_cond, arm_then) ->
          let head =
            Printf.sprintf "%s %s then"
              (if index = 0 then "if" else "else if")
              (pprint arm_cond p_cmp level)
          in
          pprint_arm head (pprint arm_then (p_if + 1) level) level)
        made
    in
    let lines =
      match final with
      | None -> lines
      | Some final -> lines @ [ pprint_arm "else" (pprint final p_if level) level ]
    in
    String.concat "\n" lines

(** item as OCaml source text. oitem -> string *)
let pprint_item item =
  match item with
  | OItemLet (bindings, recursive) ->
      let keyword = if recursive then "let rec" else "let" in
      String.concat "\n"
        (List.mapi
           (fun index binding ->
             pprint_binding binding (if index = 0 then keyword else "and") 0)
           bindings)
  | OItemUnit e ->
      pprint_binding { bound = OPatName "()"; params = []; value = e } "let" 0

(** The interface a module the program imports is seen through: one `val`
    per name it exports, and nothing else, which is what makes everything
    else in the file private. oprogram -> string -> string *)
let pprint_ocaml_interface program source =
  let parts =
    [
      Printf.sprintf
        "(* Generated from %s by the Pyking compiler. Do not edit. *)" source;
      Printf.sprintf "(* What the module '%s' exports; everything else in"
        program.program_name;
      "   the file beside this one is private to it. *)";
    ]
  in
  String.concat "\n"
    (parts
    @ List.concat_map (fun t -> [ ""; t ]) program.types
    @ List.concat_map
        (fun (name, type_text) -> [ ""; Printf.sprintf "val %s : %s" name type_text ])
        (program.printer_interface @ program.interface))
  ^ "\n"

(** The whole module: a header, the prelude if needed, and the top-level
    items. oprogram -> string -> string -> string *)
let pprint_ocaml_program program target source =
  let parts =
    [
      Printf.sprintf
        "(* Generated from %s by the Pyking compiler. Do not edit. *)" source;
    ]
  in
  let parts =
    parts
    @
    if program.main then
      [
        Printf.sprintf "(* Target: %s. Compile with:  ocamlopt <this file>" target;
        "   or run it directly with:      ocaml <this file> *)";
      ]
    else
      [
        Printf.sprintf
          "(* Target: %s. The module '%s' of the program; compile it\n   \
           before the ones that import it. *)"
          target program.program_name;
      ]
  in

  (* A wildcard over a datatype is what Pyking writes for "every other
     constructor", which OCaml calls fragile. *)
  let parts =
    parts @ if program.fragile then [ ""; "[@@@warning \"-fragile-match\"]" ] else []
  in
  let parts =
    parts @ if program.needs_list_printer then [ ""; list_printer_def ] else []
  in
  let parts = parts @ if program.needs_quote then [ ""; quote_helper_def ] else [] in
  let parts = parts @ if program.needs_range then [ ""; range_helper_def ] else [] in
  let parts =
    parts @ if program.needs_float then [ ""; float_helper_def ] else []
  in
  let parts =
    parts @ List.concat_map (fun name -> [ ""; conversion_def name ]) program.conversions
  in
  let parts = parts @ List.concat_map (fun t -> [ ""; t ]) program.types in
  let parts =
    parts @ List.concat_map (fun item -> [ ""; pprint_item item ]) program.printers
  in
  let parts =
    parts @ List.concat_map (fun item -> [ ""; pprint_item item ]) program.items
  in
  String.concat "\n" parts ^ "\n"

(** A type with the datatypes of module `own` named as that module names
    them: a module's signature calls them `own.Name`, and its own file
    calls them `Name`. string -> typ -> typ *)
let rec unqualified own type_ =
  let go = unqualified own in
  match type_ with
  | TCon (i, n, args, s) ->
      let prefix = own ^ "." in
      let n =
        if String.length n > String.length prefix
           && String.sub n 0 (String.length prefix) = prefix
        then String.sub n (String.length prefix) (String.length n - String.length prefix)
        else n
      in
      TCon (i, n, List.map go args, s)
  | TList (i, e, s) -> TList (i, go e, s)
  | TTuple (i, es, s) -> TTuple (i, List.map go es, s)
  | TFunction (i, ps, r, s, tm, d, ips) ->
      TFunction (i, List.map go ps, go r, s, tm, d, List.map (fun (IParam (n, t)) -> IParam (n, go t)) ips)
  | TForall (i, vs, b, s) -> TForall (i, vs, go b, s)
  | t -> t

(** A datatype's type parameters as OCaml writes them in front of its
    name. [string] -> string *)
let type_parameters params =
  match params with
  | [] -> ""
  | [ one ] -> "'" ^ one ^ " "
  | many -> "(" ^ String.concat ", " (List.map (fun p -> "'" ^ p) many) ^ ") "

(** The module's datatypes as one OCaml type declaration, in which each
    may name the others; empty where it declares none.
    [datatype] -> [string] *)
let datatype_declarations datatypes =
  match datatypes with
  | [] -> []
  | _ ->
      [
        String.concat "\n"
          (List.mapi
             (fun index (Datatype (name, params, constructors, writable)) ->
               let head =
                 Printf.sprintf "%s %s%s =" (if index = 0 then "type" else "and")
                   (type_parameters params) (type_base name)
               in
               String.concat "\n"
                 (head
                 :: List.map
                      (fun (cname, fields) ->
                        match fields with
                        | _ when writable ->
                            (* A mutable struct: one constructor over a record
                               of mutable fields, which OCaml allocates
                               once and shares by reference. *)
                            Printf.sprintf "  | %s of { %s }" (constructor_base cname)
                              (String.concat "; "
                                 (List.mapi
                                    (fun i (label, t) ->
                                      Printf.sprintf "mutable %s : %s" (field_label i label)
                                        (type_text t cname false))
                                    fields))
                        | [] -> "  | " ^ constructor_base cname
                        | _ ->
                            Printf.sprintf "  | %s of %s" (constructor_base cname)
                              (String.concat " * "
                                 (List.map (fun (_, t) -> type_text t cname false) fields)))
                      constructors))
             datatypes);
      ]

(** One printer per datatype the module declares, writing a value the way
    Pyking prints it: the constructor and every field by position, with a
    printer for each type parameter handed in front of the value. Answers
    the items, what the interface says of each, and the accumulator.
    ctx -> acc -> [datatype] -> ([oitem], [(string, string)], acc) *)
let datatype_printers ctx acc datatypes =
  let rec mentions name t =
    match t with
    | TVar (_, v, _, _) -> v = name
    | TList (_, e, _) -> mentions name e
    | TTuple (_, es, _) | TCon (_, _, es, _) -> List.exists (mentions name) es
    | TFunction (_, ps, r, _, _, _, _) -> List.exists (mentions name) (r :: ps)
    | _ -> false
  in
  let rec names_own t =
    match t with
    | TCon (_, c, es, _) ->
        List.exists (fun (Datatype (n, _, _, _)) -> n = c) datatypes
        || List.exists names_own es
    | TList (_, e, _) -> names_own e
    | TTuple (_, es, _) -> List.exists names_own es
    | _ -> false
  in
  let bindings, interface, acc =
    List.fold_left
      (fun (bindings, interface, acc) (Datatype (name, params, constructors, writable)) ->
        let all_fields = List.concat_map snd constructors in
        let show_param p =
          if List.exists (fun (_, t) -> mentions p t) all_fields then "show_" ^ p
          else "_show_" ^ p
        in
        let takes = takes_path ctx name in
        let ctx =
          {
            ctx with
            shows = List.map (fun p -> (p, OVar ("show_" ^ p))) params;
            shows_path = takes;
            path = (if takes then OVar "path" else OList []);
          }
        in
        let arms, acc =
          List.fold_left
            (fun (arms, acc) (cname, fields) ->
              let ctor = constructor_base cname in
              match fields with
              | [] -> (arms @ [ (ctor, None, OStr cname) ], acc)
              | _ ->
                  let names = List.mapi (fun i _ -> Printf.sprintf "f%d" i) fields in
                  let pieces, acc =
                    List.fold_left2
                      (fun (out, acc) (_, t) n ->
                        let piece, acc = string_of ctx acc t (OVar n) builtin_info false in
                        (out @ [ piece ], acc))
                      ([], acc) fields names
                  in
                  let joined =
                    List.fold_left
                      (fun text piece -> OBin ("^", text, OBin ("^", OStr ", ", piece)))
                      (List.hd pieces) (List.tl pieces)
                  in
                  let text =
                    OBin ("^", OStr (cname ^ "("), OBin ("^", joined, OStr ")"))
                  in
                  let pattern =
                    match names with
                    | _ when writable ->
                        record_pattern ctor
                          (List.combine
                             (List.mapi (fun i (label, _) -> field_label i label) fields)
                             names)
                          false
                    | [ one ] -> Printf.sprintf "%s %s" ctor one
                    | many -> Printf.sprintf "%s (%s)" ctor (String.concat ", " many)
                  in
                  (arms @ [ (pattern, None, text) ], acc))
            ([], acc) constructors
        in
        let body = OMatch (OVar "value", arms) in
        let reads_path = StringSet.mem "path" (free body) in
        (* A value whose fields can lead back to it goes on the path
           while they are formatted, and is `...` where it is met again
           -- a mutable struct, or an immutable value a cycle passes through. *)
        let body, acc =
          if reads_path then
            ( OApp (OVar guard_helper, [ OVar "path"; OVar "value"; OLambda ([ OPatName "path" ], body) ]),
              need acc guard_helper )
          else (body, acc)
        in
        let printer = "pyk_show_" ^ type_base name in
        let path_param = if not takes then [] else if reads_path then [ OPatName "path" ] else [ OPatName "_path" ] in
        let binding =
          {
            bound = OPatName printer;
            params =
              List.map (fun p -> OPatName (show_param p)) params @ path_param @ [ OPatName "value" ];
            value = body;
          }
        in
        let path_type = if takes then "Obj.t list -> " else "" in
        let shown =
          String.concat ""
            (List.map (fun p -> Printf.sprintf "(%s'%s -> string) -> " path_type p) params)
          ^ Printf.sprintf "%s%s%s -> string" path_type (type_parameters params) (type_base name)
        in
        (bindings @ [ binding ], interface @ [ (printer, shown) ], acc))
      ([], [], acc) datatypes
  in
  let recursive =
    List.exists
      (fun (Datatype (_, _, constructors, _)) ->
        List.exists (fun (_, fields) -> List.exists (fun (_, t) -> names_own t) fields) constructors)
      datatypes
  in
  (* In a recursive group a printer is monomorphic in the others, so
     one datatype's printer handed another's at one type would be fixed
     at that type for good. A generic one is written with its type, which
     lets OCaml use it at every type, inside the group and after it:
     `let rec pyk_show_opt : 'a. (Obj.t list -> 'a -> string) -> ... =
     fun show_a path value -> ...`. *)
  let bindings =
    if not recursive then bindings
    else
      List.map2
        (fun binding (Datatype (_, params, _, _)) ->
          if params = [] then binding
          else
            let printer = match binding.bound with OPatName n -> n | _ -> "" in
            let shown = List.assoc printer interface in
            {
              bound =
                OPatName
                  (Printf.sprintf "%s : %s. %s" printer
                     (String.concat " " (List.map (fun p -> "'" ^ p) params))
                     shown);
              params = [];
              value = OLambda (binding.params, binding.value);
            })
        bindings datatypes
  in
  ((if bindings = [] then [] else [ OItemLet (bindings, recursive) ]), interface, acc)

(** Translates one module of a program to an oprogram, reading the types
    the checker worked out rather than inferring any. pyk.ml runs the
    checker and hands the table here, so a program that does not check
    has been refused before this is called. `context` says what is true
    of the module only as part of a program.
    [stmt] -> typ IntMap.t -> Module.context -> oprogram *)

(* --- classes ---
   A Pyking class is an OCaml class type, and its objects immediate
   objects built by a function -- not an OCaml `class`, which could not
   be recursive with the functions its methods call and that build its
   objects. Each method with a body is a function taking `self` at the
   type of the class declaring it, and the object's methods hand
   themselves to those, so dispatch is OCaml's own. Every object also
   says what it prints as (`pyk_show`) and every class it is
   (`pyk_up`, through an extensible variant), which is what a class
   pattern tests (docs/target_ocaml.md, "Classes"). *)

(** The program with each class made the defs it stands for, and the
    expressions only a class has made calls: making an object a call of
    its class's constructor function, and `super.m(...)` a call of the
    function holding the body the checker chose. The types of what is
    built here are added to tmap. [stmt] -> typ IntMap.t -> ([stmt], typ IntMap.t) *)
let lower_classes table stmts tmap =
  if not (List.exists (function SClass _ -> true | _ -> false) stmts) && Classes.SMap.for_all (fun n _ -> Classes.is_foreign n) table
     && not (Walk.exists_stmts (function Walk.NExpr (EConstruct (_, _, n, _, _) | ESuper (_, n, _, _, _)) -> Classes.find table n <> None | _ -> false) stmts)
  then (stmts, tmap)
  else if Classes.SMap.is_empty table then (stmts, tmap)
  else
    let tmap = ref tmap in
    let next = ref (Analyses.highest_sym stmts + 1) in
    let sym t =
      let s = !next in
      incr next;
      tmap := IntMap.add s t !tmap;
      s
    in
    let type_at s = Option.value (IntMap.find_opt s !tmap) ~default:(TUnknown (no_info, 0)) in
    let var i n t = EVar (i, n, sym t) in
    let call i name ft args rt = ECall (i, var i name ft, List.map (fun a -> (None, a)) args, sym rt) in
    let rewrite e =
      match e with
      | EConstruct (i, None, name, args, s) when Classes.find table name <> None ->
          let c = Option.get (Classes.find table name) in
          (* A generic class's object prints its fields of a type
             parameter with what it was handed: one printer per
             parameter, from the types this construction makes it at. *)
          let printers =
            match type_at s with
            | TCon (_, _, targs, _) when c.Classes.params <> [] && List.length targs = List.length c.Classes.params ->
                List.map
                  (fun t ->
                    let x = Param (i, "pyk_x", Some t, None, sym t) in
                    let shown =
                      match t with
                      | TVar (_, v, _, _) ->
                          (* a parameter of the class whose method this is:
                             the printer its own object was handed *)
                          EMethod (i, var i "self" (TUnknown (i, 0)), "pyk_show_" ^ v, [ (None, var i "pyk_x" t) ], sym (TString (i, 0)))
                      | _ -> ECall (i, var i inner_marker (TFunction (i, [ t ], TString (i, 0), 0, 0, None, [])), [ (None, var i "pyk_x" t) ], sym (TString (i, 0)))
                    in
                    (None, ELambda (i, [ x ], shown, sym (TFunction (i, [ t ], TString (i, 0), 0, 0, None, [])))))
                  targs
            | _ -> []
          in
          let ft = TFunction (i, List.map (fun (_, hs) -> type_at hs) c.Classes.header, type_at s, 0, 0, None, []) in
          ECall (i, var i (new_function name) ft, printers @ args, s)
      | ESuper (i, owner, m, args, s) ->
          let owner_c = Option.get (Classes.find table owner) in
          let self_t = class_type_of owner_c in
          let self = EUpcast (i, var i "self" self_t, self_t, sym self_t) in
          let ft = TFunction (i, self_t :: List.map (fun (_, a) -> type_at (expr_sym a)) args, type_at s, 0, 0, None, []) in
          ECall (i, var i (method_function owner m) ft, (None, self) :: args, s)
      | e -> e
    in
    let stmts = Walk.map_stmts rewrite stmts in
    let defs info c =
      let k = Option.get (Classes.find table c.c_name) in
      let self_t = class_type_of k in
      let param i n t = Param (i, n, None, None, sym t) in
      let impls =
        List.filter_map
          (fun (MethodDecl (mi, m, params, _, body, _, _, ms)) ->
            match body with
            | None -> None
            | Some body ->
                let ps, r = match type_at ms with TFunction (_, ps, r, _, _, _, _) -> (ps, r) | _ -> ([], TTuple (mi, [], 0)) in
                let ft = TFunction (mi, self_t :: ps, r, 0, 0, None, []) in
                Some
                  (SFunctionDef
                     ( mi,
                       method_function c.c_name m,
                       param mi "self" self_t :: List.map (fun (Param (pi, pn, pt, _, psym)) -> Param (pi, pn, pt, None, psym)) params,
                       body,
                       None,
                       sym ft,
                       false,
                       [],
                       false )))
          c.c_methods
      in
      if c.c_kind = ClassInterface then impls
      else
        let fields = Classes.all_fields table c.c_name in
        let field_types = List.map (fun f -> type_at f.Classes.f_sym) fields in
        let header_types = List.map (fun (_, hs) -> type_at hs) k.Classes.header in
        let tuple_t = TTuple (info, field_types, 0) in
        let names = List.map (fun f -> "pyk_f_" ^ f.Classes.f_name) fields in
        let header = List.map2 (fun (n, _) t -> param info n t) k.Classes.header header_types in
        (* the fields' values: the parent's, from its own init function,
           then this class's header fields, then its body's *)
        let parent_part, parent_names =
          match k.Classes.parent with
          | None -> ([], [])
          | Some p ->
              let pfields = Classes.all_fields table p in
              let pnames = List.map (fun f -> "pyk_p_" ^ f.Classes.f_name) pfields in
              let ptypes = List.map (fun f -> type_at f.Classes.f_sym) pfields in
              let pt = TTuple (info, ptypes, 0) in
              let pk = Option.get (Classes.find table p) in
              let pft = TFunction (info, List.map (fun (_, hs) -> type_at hs) pk.Classes.header, pt, 0, 0, None, []) in
              ( [
                  SLet
                    ( info,
                      TargetTuple (info, List.map2 (fun n t -> TargetName (info, n, sym t)) pnames ptypes, sym pt),
                      ECall (info, var info (init_function p) pft, k.Classes.parent_args, sym pt),
                      None,
                      sym pt,
                      false,
                      false );
                ],
                List.map2 (fun n t -> var info n t) pnames ptypes )
        in
        let own =
          List.map
            (fun f ->
              match f.Classes.f_init with
              | Some e -> e
              | None -> var info f.Classes.f_name (type_at f.Classes.f_sym))
            k.Classes.fields
        in
        let init =
          SFunctionDef
            ( info,
              init_function c.c_name,
              header,
              parent_part @ [ SExprStmt (info, ETuple (info, parent_names @ own, sym tuple_t), sym tuple_t) ],
              None,
              sym (TFunction (info, header_types, tuple_t, 0, 0, None, [])),
              false,
              [],
              false )
        in
        let impl_refs =
          List.filter_map
            (fun m ->
              match Classes.resolve table c.c_name m with
              | Some owner ->
                  let oc = Option.get (Classes.find table owner) in
                  let ot = class_type_of oc in
                  let mt =
                    match Classes.own_method table owner m with
                    | Some x -> (match type_at x.Classes.m_sym with TFunction (_, ps, r, _, _, _, _) -> TFunction (info, ot :: ps, r, 0, 0, None, []) | t -> t)
                    | None -> TUnknown (info, 0)
                  in
                  Some (var info (method_function owner m) mt)
              | None -> None)
            (Classes.method_names table c.c_name)
        in
        let new_ =
          if c.c_kind = ClassAbstract then []
          else
            [
              SFunctionDef
                ( info,
                  new_function c.c_name,
                  List.map (fun p -> param info ("pyk_show_" ^ p) (TFunction (info, [ TVar (info, p, 0, true) ], TString (info, 0), 0, 0, None, []))) k.Classes.params
                  @ List.map2 (fun (n, _) t -> param info n t) k.Classes.header header_types,
                  [
                    SLet
                      ( info,
                        TargetTuple (info, List.map2 (fun n t -> TargetName (info, n, sym t)) names field_types, sym tuple_t),
                        call info (init_function c.c_name) (TFunction (info, header_types, tuple_t, 0, 0, None, []))
                          (List.map2 (fun (n, _) t -> var info n t) k.Classes.header header_types)
                          tuple_t,
                        None,
                        sym tuple_t,
                        false,
                        false );
                    SExprStmt
                      ( info,
                        call info (object_marker ^ c.c_name) (TUnknown (info, 0))
                          (List.map2 (fun n t -> var info n t) names field_types @ impl_refs
                          @ List.map (fun p -> var info ("pyk_show_" ^ p) (TFunction (info, [ TVar (info, p, 0, true) ], TString (info, 0), 0, 0, None, []))) k.Classes.params)
                          self_t,
                        sym self_t );
                  ],
                  None,
                  sym (TFunction (info, header_types, self_t, 0, 0, None, [])),
                  false,
                  [],
                  false );
            ]
        in
        (init :: new_) @ impls
    in
    let stmts = List.concat_map (function SClass (i, c, _) -> defs i c | st -> [ st ]) stmts in
    (stmts, !tmap)

(** The class types of a program's classes and interfaces, the variant
    their objects are seen through, and its constructors: what goes with
    the type declarations. Each class is a `class type`, or with
    `objects` an object type `< ... >` that can share one recursive
    `type` group with the datatypes, which is what a struct or a
    datatype holding an object of a class that names it back needs.
    Answers the declarations, each without its `class type`/`and`, and
    the variant's constructors.
    Classes.table -> typ IntMap.t -> [stmt] -> bool -> ([string], [string]) *)
let class_parts table tmap stmts objects =
  if Classes.SMap.is_empty table then ([], [])
  else
    let type_at s = Option.value (IntMap.find_opt s tmap) ~default:(TUnknown (no_info, 0)) in
    let order = Classes.ordered table stmts in
    let params c =
      match c.Classes.params with
      | [] -> ""
      | ps -> "[" ^ String.concat ", " (List.map (fun p -> "'" ^ p) ps) ^ "] "
    in
    let method_type ps r =
      if ps = [] then type_text r "" true
      else String.concat " -> " (List.map (fun p -> type_text p "" false) ps @ [ type_text r "" true ])
    in
    (* What a supertype's parameters are, seen from `name`: the
       arguments the checker recorded where the header names it, through
       each class or interface between. *)
    let rec seen_as name target =
      let c = Option.get (Classes.find table name) in
      if name = target then Some (List.map (fun p -> TVar (no_info, p, 0, true)) c.Classes.params)
      else
        let direct =
          (match c.Classes.parent with Some p -> [ (p, c.Classes.parent_sym) ] | None -> []) @ c.Classes.interfaces
        in
        List.find_map
          (fun (n, s) ->
            match (type_at s, Classes.find table n) with
            | TCon (_, _, args, _), Some k when List.length args = List.length k.Classes.params -> (
                match seen_as n target with
                | Some inner -> Some (List.map (fun t -> substituted (List.combine k.Classes.params args) t) inner)
                | None -> None)
            | _ -> None)
          direct
    in
    let at_owner name owner t =
      match (Classes.find table owner, seen_as name owner) with
      | Some k, Some args when k.Classes.params <> [] && List.length args = List.length k.Classes.params ->
          substituted (List.combine k.Classes.params args) t
      | _ -> t
    in
    let one name =
      let c = Option.get (Classes.find table name) in
      (* OCaml's class types are regular: one naming its own class at
         other arguments than its parameters cannot be written. *)
      let own_args = List.map (fun p -> TVar (no_info, p, 0, true)) c.Classes.params in
      List.iter
        (fun m ->
          match IntMap.find_opt m.Classes.m_sym tmap with
          | Some t when
              Walk.exists
                (function
                  | Walk.NType (TCon (_, n, args, _)) -> n = name && List.map name_of args <> List.map name_of own_args
                  | _ -> false)
                (Walk.NType t) ->
              unsupported m.Classes.m_info
                (Printf.sprintf
                   "the method '%s' gives '%s' at other type arguments than its own, which an OCaml class type cannot say"
                   m.Classes.m_name name)
          | _ -> ())
        c.Classes.methods;
      let fields = Classes.all_fields table name in
      let methods = Classes.method_names table name in
      let lines =
        List.concat_map
          (fun f ->
            let t = type_text (at_owner name f.Classes.f_owner (type_at f.Classes.f_sym)) "" true in
            [ Printf.sprintf "  method %s : %s" (method_label f.Classes.f_name) t ]
            @ if f.Classes.f_var then [ Printf.sprintf "  method set_%s : %s -> unit" f.Classes.f_name t ] else [])
          fields
        @ List.map
            (fun m ->
              let declaring = Option.get (Classes.declaring table name m) in
              let x = Option.get (Classes.own_method table declaring m) in
              match at_owner name declaring (type_at x.Classes.m_sym) with
              | TFunction (_, ps, r, _, _, _, _) -> Printf.sprintf "  method %s : %s" (method_label m) (method_type ps r)
              | _ -> Printf.sprintf "  method %s : unit" (method_label m))
            methods
        @ (if c.Classes.kind = ClassInterface then []
           else List.map (fun p -> Printf.sprintf "  method pyk_show_%s : '%s -> string" p p) c.Classes.params)
        @ [ "  method pyk_up : exn list"; "  method pyk_show : string" ]
      in
      if objects then
        let strip line = String.sub line 9 (String.length line - 9) (* "  method " *) in
        let type_params =
          match c.Classes.params with
          | [] -> ""
          | [ p ] -> "'" ^ p ^ " "
          | ps -> "(" ^ String.concat ", " (List.map (fun p -> "'" ^ p) ps) ^ ") "
        in
        Printf.sprintf "%s%s = <\n%s\n>" type_params (datatype_name name)
          (String.concat ";\n" (List.map (fun l -> "  " ^ strip l) lines))
      else Printf.sprintf "%s%s = object\n%s\nend" (params c) (datatype_name name) (String.concat "\n" lines)
    in
    if order = [] then ([], [])
    else
    let decls = List.map one order in
    let ups =
      List.map
        (fun name ->
          let c = Option.get (Classes.find table name) in
          if c.Classes.params = [] then Printf.sprintf "exception %s of %s" (up_constructor name) (datatype_name name)
          else Printf.sprintf "exception %s of Obj.t" (up_constructor name))
        order
    in
    (decls, ups)

(** The class types and the variant's constructors, declared on their
    own. Classes.table -> typ IntMap.t -> [stmt] -> [string] *)
let class_declarations table tmap stmts =
  match class_parts table tmap stmts false with
  | [], ups -> ups
  | decls, ups -> ("class type " ^ String.concat "\nand " decls) :: ups

let translate_program stmts tmap (context : Module.context) target =
  let classes, tmap = Classes.program stmts tmap context.sigmaps in
  let class_types = class_declarations classes tmap stmts in
  let class_objects = lazy (class_parts classes tmap stmts true) in
  (* What another module needs of a public class: its constructor, the
     function setting up its fields, which a class extending it calls,
     and each method body, which such a class's objects run. *)
  let class_functions =
    List.concat_map
      (function
        | SClass (_, c, _) when c.c_public ->
            (if c.c_kind = ClassInterface then [] else [ init_function c.c_name ])
            @ (if c.c_kind = ClassPlain then [ new_function c.c_name ] else [])
            @ List.filter_map
                (fun (MethodDecl (_, m, _, _, body, _, _, _)) -> if body = None then None else Some (method_function c.c_name m))
                c.c_methods
        | _ -> [])
      stmts
  in
  let stmts, tmap = lower_classes classes stmts tmap in
  let own_sigmap =
    match List.assoc_opt context.context_name context.sigmaps with
    | Some sigmap -> sigmap
    | None -> []
  in
  (* Only what this file defines. A module is up to two files, and the
     names its declaration half offers are the implementation's: an
     importer reaches those through `<Module>_external`, so naming them
     in this interface would promise something this file never binds. *)
  let own_external =
    Option.value
      (List.assoc_opt context.context_name context.external_fields)
      ~default:[]
  in
  let exported =
    if context.main then []
    else
      (* The sigmap names what the *source* exports; what this file
         exports is the plain name the overloading pass gave it
         (docs/overloading.md). *)
      List.filter_map
        (fun (name, type_, _) ->
          match type_ with
          (* A datatype is declared in the interface rather than named as
             a value, and so is a class, whose functions are named below. *)
          | TData _ | TClass _ -> None
          | _ ->
              if List.mem name own_external then None
              else Some (Names.renamed name))
        own_sigmap
  in
  (* The datatypes this module declares, as the checker recorded them, and
     every one the modules it imports export. *)
  let own_datatypes =
    List.filter_map
      (function
        | SDatatype (_, _, _, _, sym, _, _) -> (
            match IntMap.find_opt sym tmap with
            | Some (TData (_, d, _)) -> Some d
            | _ -> None)
        | _ -> None)
      stmts
  in
  let datatypes =
    List.fold_left
      (fun map (_, sigmap) ->
        List.fold_left
          (fun map (_, t, _) ->
            match t with
            | TData (_, (Datatype (c, _, _, _) as d), _) -> SMap.add c d map
            | _ -> map)
          map sigmap)
      SMap.empty context.sigmaps
  in
  let datatypes =
    List.fold_left
      (fun map (Datatype (c, _, _, _) as d) -> SMap.add c d map)
      datatypes own_datatypes
  in
  let defined, changing, unknown_changes = changing_functions stmts tmap in
  let names = plan_names stmts exported in
  let names =
    List.fold_left
      (fun names (local, reached) -> SMap.add local reached names)
      names (imported_names context.external_fields stmts)
  in
  (* Every polymorphic parameter type the program mentions, each given
     the record it is passed as. *)
  let poly_types =
    IntMap.fold (fun _ t found -> found @ param_foralls t) tmap []
  in
  let polys =
    List.fold_left
      (fun polys p ->
        let key = poly_key p in
        if List.mem_assoc key polys then polys
        else polys @ [ (key, (Printf.sprintf "pyk_poly%d" (List.length polys + 1), p)) ])
      [] poly_types
  in
  let ctx =
    {
      tmap;
      polys = List.map (fun (key, (field, _)) -> (key, field)) polys;
      poly_params = SMap.empty;
      printing = Analyses.effects stmts;
      defined;
      changing;
      unknown_changes;
      prefix = unused_prefix stmts;
      refs = StringSet.empty;
      escape = None;
      specialisations = specialisations stmts tmap;
      specialised = [];
      loops = [];
      modules =
        List.filter_map
          (fun statement ->
            match statement with
            | SImport (_, module_, name, false, _, _) -> Some (name, module_)
            | _ -> None)
          stmts;
      external_fields = context.external_fields;
      own_module = context.context_name;
      own_external =
        Option.value
          (List.assoc_opt context.context_name context.external_fields)
          ~default:[];
      names;
      datatypes;
      shows = [];
      shows_path = false;
      path = OList [];
      slices = Targets.version target <> "4.14";
      classes;
    }
  in
  let acc =
    {
      temporaries = 0;
      needs_quote = false;
      needs_list_printer = false;
      needs_float = false;
      needs_range = false;
      conversions = [];
    }
  in
  let built, acc = items ctx acc stmts in
  (* A generic class's constructor is used at other type arguments in the
     group it is in -- a method making a `Pair(b, a)` -- which OCaml takes
     only from a binding whose type is written polymorphic. *)
  let built =
    (* the type each such function is written at: a constructor takes a
       printer per parameter, then its header; a method's function its
       object at the class's own type, then the method's parameters *)
    let poly name =
      Classes.SMap.fold
        (fun cname c found ->
          if c.Classes.params = [] then found
          else if c.Classes.kind = ClassPlain && mangle ctx (new_function cname) = name then
            let printers = List.map (fun p -> Printf.sprintf "('%s -> string)" p) c.Classes.params in
            let header = List.map (fun (_, hs) -> type_text (Option.value (IntMap.find_opt hs tmap) ~default:(TUnknown (no_info, 0))) "" false) c.Classes.header in
            Some (c, printers @ header @ [ type_text (class_type_of c) "" false ])
          else
            match List.find_opt (fun m -> m.Classes.m_body <> None && mangle ctx (method_function cname m.Classes.m_name) = name) c.Classes.methods with
            | Some m -> (
                match IntMap.find_opt m.Classes.m_sym tmap with
                | Some (TFunction (_, ps, r, _, _, _, _)) ->
                    Some (c, (type_text (class_type_of c) "" false :: List.map (fun p -> type_text p "" false) ps) @ [ type_text r "" false ])
                | _ -> found)
            | None -> found)
        classes None
    in
    List.map
      (function
        | OItemLet (bindings, recursive) ->
            OItemLet
              ( List.map
                  (fun b ->
                    match b.bound with
                    | OPatName name when poly name <> None && b.params <> [] ->
                        let c, parts = Option.get (poly name) in
                        let quantified = String.concat " " (List.map (fun p -> "'" ^ p) c.Classes.params) in
                        let annotation = Printf.sprintf "%s : %s. %s" name quantified (String.concat " -> " parts) in
                        { bound = OPatName annotation; params = []; value = OLambda (b.params, b.value) }
                    | _ -> b)
                  bindings,
                recursive )
        | item -> item)
      built
  in
  let printers, printer_interface, acc = datatype_printers ctx acc own_datatypes in
  let keep =
    List.fold_left
      (fun set name -> StringSet.add (public_name name) set)
      StringSet.empty (exported @ if context.main then [] else class_functions)
  in
  (* Each of those at the type its def was given, for the interface; a
     generic class's constructor takes a printer per type parameter
     first, which its def's recorded type leaves out. *)
  let class_interface =
    if context.main then []
    else
      List.filter_map
        (fun name ->
          match
            Classes.SMap.fold
              (fun cname c found ->
                if found = None && c.Classes.params <> [] && (not (Classes.is_foreign cname)) && c.Classes.kind = ClassPlain
                   && new_function cname = name
                then Some c
                else found)
              classes None
          with
          | Some c ->
              let printers = List.map (fun p -> Printf.sprintf "('%s -> string)" p) c.Classes.params in
              let header =
                List.map (fun (_, hs) -> type_text (Option.value (IntMap.find_opt hs tmap) ~default:(TUnknown (no_info, 0))) "" false) c.Classes.header
              in
              Some (mangle ctx name, String.concat " -> " (printers @ header @ [ type_text (class_type_of c) "" false ]))
          | None ->
          List.find_map
            (function
              | SFunctionDef (_, n, _, _, _, sym, _, _, _) when n = name -> (
                  match IntMap.find_opt sym tmap with
                  | Some t -> Some (mangle ctx name, interface_type (unqualified context.context_name t) name)
                  | None -> None)
              | _ -> None)
            stmts)
        class_functions
  in
  {
    items = polish_items built keep ((not context.main) && context.separate);
    needs_list_printer = acc.needs_list_printer;
    needs_quote = acc.needs_quote;
    needs_float = acc.needs_float;
    needs_range = acc.needs_range;
    conversions = acc.conversions;
    program_name = context.context_name;
    main = context.main;
    types =
      (* After the datatypes, which is where a class naming a datatype
         needs them; where a datatype names a class, the classes are
         object types in the datatypes' own recursive group, so either
         may name the other (`struct Holder(s: Shape)` beside a class
         holding a Holder). *)
      (let datatypes = datatype_declarations own_datatypes in
       let names_class =
         Walk.exists_stmts
           (function
             | Walk.NConstructor (Constructor (_, _, fields, _)) ->
                 List.exists
                   (fun (Field (_, _, t, _, _)) ->
                     match t with
                     | Some t -> Walk.exists (function Walk.NType (TCon (_, n, _, _)) -> Classes.find classes n <> None | _ -> false) (Walk.NType t)
                     | None -> false)
                   fields
             | _ -> false)
           stmts
       in
       match (names_class, datatypes, Lazy.force class_objects) with
       | true, [ group ], (decls, ups) when decls <> [] ->
           (group ^ "\nand " ^ String.concat "\nand " decls) :: ups
       | _ -> datatypes @ class_types)
      @ List.map (fun (_, (field, p)) -> poly_declaration field p) polys;
    printers;
    printer_interface;
    fragile =
      own_datatypes <> []
      || Walk.exists_stmts
           (function Walk.NPattern (PConstructor _) -> true | _ -> false)
           stmts;
    interface =
      List.map
        (fun name ->
          ( public_name name,
            interface_type
              (List.find_map
                 (fun (n, t, _) ->
                   if Names.renamed n = name then
                     Some
                       (unqualified context.context_name
                          (Typesystem.without_implicits t))
                   else None)
                 own_sigmap
              |> Option.get)
              name ))
        exported
      @ class_interface;
  }
