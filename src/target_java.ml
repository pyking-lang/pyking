(** The Java code-generation backend, serving java8, java17 and java21.
    Like target_ocaml.ml it infers no types of its own: every type it
    writes is read out of the checker's tmap, so Pyking's polymorphism is
    Java's generics, a list is a `java.util.List`, a tuple a class of the
    shared runtime, an array the runtime's `PykArray`, a datatype a class
    per constructor, and a function value a `java.util.function`
    interface. The three versions are three
    shapes of output: plain classes and casts for java8, records, sealed
    interfaces and `instanceof` patterns for java17, and records with a
    pattern `switch` for every `match` on java21.
    See docs/target_java.md.

    Data structures:
      Unsupported -- a construct this backend cannot compile.
      shape -- which of the three outputs is being written.
      jexpr / jstmt -- the Java AST: an expression is its text, its
        precedence and whether its static type is boxed.
      binding / scope -- what a Pyking name stands for in Java.
      state -- what the translation of one module accumulates.
      jprogram -- a translated module.

    Functions:
      translate_program stmts tmap context version -- one module.
      default_class_name stem -- the Java class name for a source stem.
      pprint_java_program program version class_name source -- the
        compilation unit.
      runtime_source programs version -- the shared PykRuntime.java. *)

open Lexer
open Syntax

(** Raised for a Pyking construct this backend cannot compile; carries
    the source position, like the other stages' errors. *)
exception Unsupported of info * string

(** Raises Unsupported at info with message. info -> string -> 'a *)
let unsupported info message = raise (Unsupported (info, message))

module SMap = Map.Make (String)

(* --- versions --- *)

type shape = Java8 | Java17 | Java21

(** The shape a target's output takes. string -> shape *)
let shape_of version =
  match version with "java8" -> Java8 | "java17" -> Java17 | _ -> Java21

(** The `--release` a target compiles with. string -> string *)
let release_of version =
  match version with "java8" -> "8" | "java17" -> "17" | _ -> "21"

let default_class_name = Module.class_name

(* The class every module of a program shares: tuples, the value
   printer, the conversions. *)
let runtime_class = "PykRuntime"
let runtime_file = runtime_class ^ ".java"

(* --- Java expressions ---
   Text with the precedence of its outermost operator, and whether its
   static type is a boxed one: `==` on two Integers compares objects, so
   a boxed operand is unboxed first. *)

type jexpr = { text : string; prec : int; boxed : bool }

let p_lambda = 1
let p_cond = 3
let p_or = 4
let p_and = 5
let p_bit_or = 6
let p_xor = 7
let p_bit_and = 8
let p_eq = 9
let p_rel = 10
let p_shift = 11
let p_add = 12
let p_mul = 13
let p_unary = 14
let p_atom = 16

let mk ?(boxed = false) prec text = { text; prec; boxed }
let atom ?(boxed = false) text = mk ~boxed p_atom text

(** e's text, parenthesized where its precedence is below prec.
    int -> jexpr -> string *)
let at prec e = if e.prec < prec then "(" ^ e.text ^ ")" else e.text

(** A left-associative binary operation. int -> string -> jexpr -> jexpr
    -> jexpr *)
let binary prec op l r = mk prec (at prec l ^ " " ^ op ^ " " ^ at (prec + 1) r)

(** The conjunction of conditions, or "true" for none. [jexpr] -> jexpr *)
let conjunction conds =
  match conds with
  | [] -> atom "true"
  | first :: rest -> List.fold_left (fun acc c -> binary p_and "&&" acc c) first rest

let null_expr = atom ~boxed:true "null"

(* --- Java statements --- *)

type jstmt =
  | JLine of string (* one simple statement, with its `;` *)
  | JIf of string * jstmt list * jstmt list option
  | JWhile of string * string option * jstmt list
      (* label (printed only if a break names it), condition (None is
         `true`), body *)
  | JFor of string * string * jstmt list (* label, `T x : xs`, body *)
  | JBlock of string option * jstmt list (* [label:] { ... } *)
  | JSwitch of string * (string * jstmt list) list
      (* selector, then each arm's label and body *)
  | JReturn of string option
  | JThrow
  | JBreak of string option
  | JContinue

(** Whether an unlabeled break in stmts leaves the statement holding
    them (one inside a nested loop or switch leaves that instead).
    [jstmt] -> bool *)
let rec breaks_plain stmts =
  List.exists
    (fun s ->
      match s with
      | JBreak None -> true
      | JIf (_, t, e) -> breaks_plain t || (match e with Some e -> breaks_plain e | None -> false)
      | JBlock (_, b) -> breaks_plain b
      | _ -> false)
    stmts

(** Whether a break naming label is anywhere in stmts. string -> [jstmt]
    -> bool *)
let rec breaks_label label stmts =
  List.exists
    (fun s ->
      match s with
      | JBreak (Some l) -> l = label
      | JIf (_, t, e) ->
          breaks_label label t
          || (match e with Some e -> breaks_label label e | None -> false)
      | JBlock (_, b) | JWhile (_, _, b) | JFor (_, _, b) -> breaks_label label b
      | JSwitch (_, arms) -> List.exists (fun (_, b) -> breaks_label label b) arms
      | _ -> false)
    stmts

(** Whether s can complete normally, as javac decides it (JLS 14.22).
    jstmt -> bool *)
let rec completes s =
  match s with
  | JLine _ -> true
  | JIf (_, _, None) -> true
  | JIf (_, t, Some e) -> block_completes t || block_completes e
  | JWhile (label, None, body) -> breaks_plain body || breaks_label label body
  | JWhile (_, Some _, _) | JFor _ -> true
  | JBlock (label, body) ->
      block_completes body
      || (match label with Some l -> breaks_label l body | None -> false)
  | JSwitch (_, arms) ->
      List.exists (fun (_, b) -> block_completes b || breaks_plain b) arms
  | JReturn _ | JThrow | JBreak _ | JContinue -> false

and block_completes stmts = List.for_all completes stmts

(** stmts up to and including the first that cannot complete: javac
    refuses a statement it can prove unreachable. [jstmt] -> [jstmt] *)
let rec reachable stmts =
  match stmts with
  | [] -> []
  | s :: rest -> if completes s then s :: reachable rest else [ s ]

(* --- names --- *)

let java_keywords =
  StringSet.of_list
    (String.split_on_char ' '
       "abstract assert boolean break byte case catch char class const \
        continue default do double else enum extends final finally float for \
        goto if implements import instanceof int interface long native new \
        package private protected public return short static strictfp super \
        switch synchronized this throw throws transient try void volatile \
        while true false null var yield record sealed permits when exports \
        module open requires _")

(* The java.lang names this backend writes unqualified, which a class of
   the program's own must not take. *)
let java_lang =
  StringSet.of_list
    (String.split_on_char ' '
       "String Integer Double Boolean Object Void System Math \
        IllegalStateException Override Long StringBuilder Character Thread \
        Runnable PykRuntime Error Exception Iterable Number Comparable Record \
        Enum Class Throwable RuntimeException SuppressWarnings")

(** name as a legal Java identifier. string -> string *)
let java_ident name = if StringSet.mem name java_keywords then name ^ "$" else name

(** What a datatype's constructor is called in Java, in the module whose
    class is module_class. string -> string -> string *)
let ctor_class module_class name =
  if StringSet.mem name java_lang || name = module_class then name ^ "_" else name

(** What a datatype's own type is called in Java: its name, unless one of
    its constructors already is -- and its constructor's class, where it
    has only the one. string -> datatype -> string *)
let type_class module_class (Datatype (canonical, _, ctors, _)) =
  match ctors with
  | [ (c, _) ] -> ctor_class module_class c
  | _ ->
  let name =
    match String.rindex_opt canonical '.' with
    | Some at -> String.sub canonical (at + 1) (String.length canonical - at - 1)
    | None -> canonical
  in
  let base = ctor_class module_class name in
  if List.exists (fun (c, _) -> ctor_class module_class c = base) ctors then base ^ "$T"
  else base

(** The Java name of a constructor's field: its own, or `f$k` for the k-th
    field where it has none. string option -> int -> string *)
let rec field_name label index =
  match label with
  | Some l when String.length l > 0 && l.[0] <> '#' ->
      if
        StringSet.mem l java_keywords
        || List.mem l [ "pykTag"; "pykFields"; "hashCode"; "toString"; "equals"; "getClass"; "notify"; "wait"; "clone"; "finalize" ]
      then l ^ "$"
      else l
  | _ -> Printf.sprintf "f$%d" index

(** A method's Java name: its own, unless Java or Object has taken it.
    string -> string *)
and method_ident name = field_name (Some name) 0

(** A canonical datatype name split into its module, where it is
    another's, and its own name. string -> (string?, string) *)
let split_canonical canonical =
  match String.rindex_opt canonical '.' with
  | Some at ->
      ( Some (String.sub canonical 0 at),
        String.sub canonical (at + 1) (String.length canonical - at - 1) )
  | None -> (None, canonical)

(* --- polymorphic parameters ---
   A parameter of a type `all a. ...` is an interface with one generic
   method, shared by the whole program through the runtime; two
   parameter types of one shape share it. *)

(** Every type variable named in a type. typ -> [string] *)
let rec type_vars type_ =
  match type_ with
  | TVar (_, v, _, _) -> [ v ]
  | TList (_, e, _) -> type_vars e
  | TTuple (_, es, _) | TCon (_, _, es, _) -> List.concat_map type_vars es
  | TFunction (_, ps, r, _, _, _, _) -> List.concat_map type_vars ps @ type_vars r
  | TForall (_, _, b, _) -> type_vars b
  | _ -> []

let no_info = { file = "<java>"; row1 = 1; col1 = 0; row2 = 1; col2 = 0 }

(** A polymorphic parameter type's body with its own variables renamed
    `b0`, `b1`, ... and every part naming none of them a hole `h0`, `h1`,
    ...; answers that body, the holes in order and how many variables it
    binds. typ -> (typ, [typ], int) *)
let poly_split forall =
  let index v bound =
    let rec go i = function [] -> 0 | x :: rest -> if x = v then i else go (i + 1) rest in
    go 0 bound
  in
  let rec shape bound holes t =
    if not (List.exists (fun v -> List.mem v bound) (type_vars t)) then
      (TVar (no_info, Printf.sprintf "h%d" (List.length holes), 0, true), holes @ [ t ])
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
      | t -> (t, holes)
  and shape_all bound holes ts =
    List.fold_left
      (fun (out, holes) t ->
        let t, holes = shape bound holes t in
        (out @ [ t ], holes))
      ([], holes) ts
  in
  match forall with
  | TForall (_, vs, body, _) ->
      let shaped, holes = shape vs [] body in
      (shaped, holes, List.length vs)
  | t -> (t, [], 0)

(** The runtime interface a polymorphic parameter type is passed as.
    typ -> string *)
let poly_name forall =
  let shaped, _, count = poly_split forall in
  let key = Printf.sprintf "%d.%s" count (pprint_type default_config shaped) in
  "Poly$" ^ String.sub (Digest.to_hex (Digest.string key)) 0 8

(* --- what a translation reads --- *)

type ctx = {
  tmap : typ IntMap.t;
  shape : shape;
  context : Module.context;
  own_class : string;
  (* Every datatype this module can see, by canonical name. *)
  datatypes : datatype SMap.t;
  (* What each name a module was imported under names. *)
  modules : (string * string) list;
  (* The simple names a type parameter must not take. *)
  class_names : StringSet.t;
  (* Translating the top level, which declares no type variables: every
     one is written Object. *)
  erase : bool;
  (* The `var`s whose address `&` takes anywhere in the module: held in a
     cell of the boxed type, which a pointer is to. *)
  addressed : StringSet.t;
  (* The module's classes and interfaces (PYKING.md, "Classes and
     interfaces"), each a nested class of the module's own. *)
  classes : Classes.table;
}

(** A type variable's Java name. ctx -> string -> string *)
let tvar ctx v =
  let c = String.capitalize_ascii v in
  if StringSet.mem c ctx.class_names || StringSet.mem c java_lang then "T$" ^ v else c

(** How the class of another module is written. string -> string *)
let module_class name = default_class_name name

(** A class or interface as written here: this module's own by its name,
    another module's as a member of that module's class, `Shapes.Rect`
    (PYKING.md, "Classes across modules"). ctx -> string -> string *)
let class_ref ctx canonical =
  match split_canonical canonical with
  | Some m, n -> module_class m ^ "." ^ ctor_class (module_class m) n
  | None, n -> ctor_class ctx.own_class n

(** A datatype's type as written here. ctx -> string -> string *)
let datatype_ref ctx canonical =
  match (SMap.find_opt canonical ctx.datatypes, split_canonical canonical) with
  | Some d, (Some m, _) -> module_class m ^ "." ^ type_class (module_class m) d
  | Some d, (None, _) -> type_class ctx.own_class d
  | None, (Some m, n) -> module_class m ^ "." ^ n
  | None, (None, n) -> n

(** A constructor's class as written here. ctx -> string -> string -> string *)
let ctor_ref ctx canonical name =
  match split_canonical canonical with
  | Some m, _ -> module_class m ^ "." ^ ctor_class (module_class m) name
  | None, _ -> ctor_class ctx.own_class name

(* The stores an element is read from and written to by index: an
   array, a DynArray and a view (`Slice(T)`) -- each a class of the runtime
   extending its `PykStore`. *)
type store = SArray | SDynArray | SView

(** A store type's kind and element type, or None for any other type.
    typ -> (store * typ) option *)
let store_of t =
  match t with
  | TCon (_, _, [ e ], _) when Typesystem.array_element t <> None -> Some (SArray, e)
  | TCon (_, _, [ e ], _) when Typesystem.dynarray_element t <> None -> Some (SDynArray, e)
  | TCon (_, "Slice", [ e ], _) -> Some (SView, e)
  | _ -> None

(** What a pointer type points at, or None for any other type.
    typ -> typ option *)
let ptr_target t = match t with TCon (_, "Ptr", [ e ], _) -> Some e | _ -> None

(** The key and value types of a Map type (map_parts, which
    its interface keeps to itself), or None. typ -> (typ * typ) option *)
let map_parts t = match t with TCon (_, "Map", [ k; v ], _) -> Some (k, v) | _ -> None

(** The key and value types of a Map or a MutMap type: what the
    builtins reading one take. typ -> (typ * typ) option *)
let table_parts t = match Typesystem.mutmap_parts t with Some parts -> Some parts | None -> map_parts t

(** The runtime class of a store. store -> string *)
let store_class = function SArray -> "PykArray" | SDynArray -> "PykDynArray" | SView -> "PykView"

(** A Pyking type as Java writes it; `boxed` where Java needs a reference
    type, as a type argument does. ctx -> bool? -> typ -> string *)
let rec jt ctx ?(boxed = false) ?(erase = false) t =
  let erase = erase || ctx.erase in
  let jt ctx ?(boxed = false) t = jt ctx ~boxed ~erase t in
  let targs ctx ts = String.concat ", " (List.map (jt ctx ~boxed:true) ts) in
  let fn_type ctx ps r = fn_type_with (fun t -> jt ctx ~boxed:true t) ps r in
  match t with
  | TInt _ -> if boxed then "Integer" else "int"
  | TFloat _ -> if boxed then "Double" else "double"
  | TBool _ -> if boxed then "Boolean" else "boolean"
  | TString _ -> "String"
  | TChar _ -> runtime_class ^ ".PykChar"
  | TTuple (_, [], _) -> "Void"
  | TTuple (_, es, _) -> Printf.sprintf "%s.T%d<%s>" runtime_class (List.length es) (targs ctx es)
  | TList (_, e, _) -> "java.util.List<" ^ jt ctx ~boxed:true e ^ ">"
  | TFunction (_, ps, r, _, _, _, imps) -> fn_type ctx (ps @ List.map (fun (IParam (_, t)) -> t) imps) r
  | TVar (_, v, _, _) -> if erase || (String.length v > 0 && (v.[0] = '?' || v.[0] = '_')) then "Object" else tvar ctx v
  | TCon _ when store_of t <> None ->
      let kind, e = Option.get (store_of t) in
      runtime_class ^ "." ^ store_class kind ^ "<" ^ jt ctx ~boxed:true e ^ ">"
  | TCon _ when ptr_target t <> None -> runtime_class ^ ".PykPtr<" ^ jt ctx ~boxed:true (Option.get (ptr_target t)) ^ ">"
  | TCon _ when Typesystem.mutmap_parts t <> None ->
      let k, v = Option.get (Typesystem.mutmap_parts t) in
      runtime_class ^ ".PykMutMap<" ^ jt ctx ~boxed:true k ^ ", " ^ jt ctx ~boxed:true v ^ ">"
  | TCon _ when map_parts t <> None ->
      let k, v = Option.get (map_parts t) in
      runtime_class ^ ".PykMap<" ^ jt ctx ~boxed:true k ^ ", " ^ jt ctx ~boxed:true v ^ ">"
  | TCon (_, canonical, args, _) when Classes.find ctx.classes canonical <> None ->
      class_ref ctx canonical ^ if args = [] then "" else "<" ^ targs ctx args ^ ">"
  | TCon (_, canonical, args, _) ->
      datatype_ref ctx canonical ^ if args = [] then "" else "<" ^ targs ctx args ^ ">"
  | TForall _ as p ->
      let _, holes, _ = poly_split p in
      runtime_class ^ "." ^ poly_name p
      ^ if holes = [] then "" else "<" ^ targs ctx holes ^ ">"
  | _ -> "Object"

and targs ctx ts = String.concat ", " (List.map (jt ctx ~boxed:true) ts)

(** A function type's interface, each type written by write:
    java.util.function's for up to two parameters, the runtime's beyond.
    (typ -> string) -> [typ] -> typ -> string *)
and fn_type_with write ps r =
  let r = write r in
  match ps with
  | [] -> "java.util.function.Supplier<" ^ r ^ ">"
  | [ a ] -> "java.util.function.Function<" ^ write a ^ ", " ^ r ^ ">"
  | [ a; b ] -> "java.util.function.BiFunction<" ^ write a ^ ", " ^ write b ^ ", " ^ r ^ ">"
  | ps -> Printf.sprintf "%s.Fn%d<%s, %s>" runtime_class (List.length ps) (String.concat ", " (List.map write ps)) r

(** The method a function value is called through. int -> string *)
let apply_method arity = if arity = 0 then "get" else "apply"

let is_unit t = match t with TTuple (_, [], _) -> true | _ -> false
let is_scalar t = match t with TInt _ | TFloat _ | TBool _ -> true | _ -> false

(** A def's function type, its own type variables and its implicit
    parameters made ordinary. typ -> ([string], [typ], typ) *)
let function_parts t =
  let vars, t =
    match t with TForall (_, vs, body, _) -> (vs, body) | t -> ([], t)
  in
  match Typesystem.without_implicits t with
  | TFunction (_, ps, r, _, _, _, _) -> (vars, ps, r)
  | _ -> (vars, [], t)

(** Every type variable of a type that a method must declare.
    typ -> [string] *)
let declared_vars t =
  List.filter (fun v -> String.length v > 0 && v.[0] <> '?' && v.[0] <> '_') (type_vars t)

(** Whether nothing has worked a type out: a def nothing calls, whose
    body the checker never reached. typ -> bool *)
let rec has_unknown t =
  match t with
  | TUnknown _ -> true
  | TList (_, e, _) -> has_unknown e
  | TTuple (_, es, _) | TCon (_, _, es, _) -> List.exists has_unknown es
  | TFunction (_, ps, r, _, _, _, _) -> List.exists has_unknown ps || has_unknown r
  | TForall (_, _, b, _) -> has_unknown b
  | _ -> false

(** Whether a def is dead: nothing in its block reaches it but defs that
    are dead themselves. The checker works out a def's types the first
    time something calls it, so it never reached one of these, and
    nothing needs one. stmt -> [stmt] -> bool *)
let unreferenced def block =
  let names_in stmts =
    Walk.fold_stmts
      (fun found node -> match node with Walk.NExpr (EVar (_, n, _)) -> StringSet.add n found | _ -> found)
      StringSet.empty stmts
  in
  let defs =
    List.filter_map
      (fun s -> match s with SFunctionDef (_, n, _, _, _, _, false, _, _) -> Some (n, s) | _ -> None)
      block
  in
  let roots =
    List.fold_left
      (fun found s ->
        match s with
        | SFunctionDef (_, _, _, _, _, _, false, _, _) -> found
        | s -> StringSet.union found (names_in [ s ]))
      StringSet.empty block
  in
  let rec grow live =
    let more =
      List.fold_left
        (fun live (n, s) -> if StringSet.mem n live then StringSet.union live (names_in [ s ]) else live)
        live defs
    in
    if StringSet.equal more live then live else grow more
  in
  match def with
  | SFunctionDef (_, name, _, _, _, _, false, _, _) -> not (StringSet.mem name (grow roots))
  | _ -> false

(** names once each, in order. [string] -> [string] *)
let distinct names =
  List.fold_left (fun out n -> if List.mem n out then out else out @ [ n ]) [] names

(* --- what a Pyking name stands for --- *)

type meth = {
  jname : string; (* the method, qualified where it is another class's *)
  lifted : bool; (* a nested def, taking what it captures first *)
  void : bool;
  mtype : typ; (* its function type, as declared *)
  external_ : bool; (* the host's: callbacks cross as java.util.function *)
}

type kind =
  | BLocal (* a final local or a parameter *)
  | BMutable (* a local that is reassigned: a `var` or an accumulator *)
  | BCell (* a `var` a closure captures: a one-element array *)
  | BStatic (* a static field *)
  | BErased (* a static field whose type has variables Java cannot give it *)
  | BMethod of meth
  | BExpr (* a name a pattern bound to a place in a value *)

type binding = { value : jexpr; kind : kind; btype : typ; jname_ : string }

type loopinfo = {
  label : string;
  slots : (string * typ) list; (* the Java locals the next turn's values go in *)
}

type scope = {
  names : binding SMap.t;
  loops : loopinfo list; (* innermost last *)
  in_switch : bool; (* a `break` here would leave a switch, not the loop *)
  tvars : string list; (* the type variables in scope, as Pyking names *)
  cells : StringSet.t; (* `var`s a closure captures, so held in a cell *)
  block : stmt list; (* the block being translated, for a def nothing names *)
}

(* A lifted method's captures: what its own body reads from around it,
   and the other lifted methods it reaches, whose captures are its too.
   Worked out once the whole module is translated. *)
type capture = {
  direct : (string * string) list; (* name, Java type *)
  reaches : string list;
  inside : string; (* the method it was written in *)
}

type jmethod = {
  m_name : string;
  m_public : bool;
  m_tparams : string list;
  m_result : string; (* `void` or a type *)
  m_params : (string * string) list; (* type, name *)
  m_captures : bool; (* lifted: its captures go first *)
  m_body : jstmt list;
}

type state = {
  taken : StringSet.t; (* Java names in use in the method family *)
  counter : int;
  lifted : jmethod list;
  captures : (string * capture) list;
  tuples : int list;
  fns : int list;
  polys : (string * string) list; (* interface name, its declaration *)
  current : string; (* the method being translated *)
  methods_taken : StringSet.t;
}

(** A name nothing in the method family has taken, from base.
    state -> string -> (string, state) *)
let fresh st base =
  let base = java_ident base in
  let rec go candidate n =
    if StringSet.mem candidate st.taken then go (Printf.sprintf "%s%d" base n) (n + 1)
    else candidate
  in
  let name = go base 2 in
  (name, { st with taken = StringSet.add name st.taken })

(** A generated name: prefix$n. state -> string -> (string, state) *)
let temp st prefix =
  let name = Printf.sprintf "%s$%d" prefix (st.counter + 1) in
  (name, { st with counter = st.counter + 1; taken = StringSet.add name st.taken })

let need_tuple st n = if List.mem n st.tuples then st else { st with tuples = st.tuples @ [ n ] }
let need_fn st n = if n < 3 || List.mem n st.fns then st else { st with fns = st.fns @ [ n ] }

(** state noting every runtime class a type's text names.
    state -> typ -> state *)
let rec need_type st t =
  match t with
  | TTuple (_, es, _) ->
      let st = if es = [] then st else need_tuple st (List.length es) in
      List.fold_left need_type st es
  | TList (_, e, _) -> need_type st e
  | TFunction (_, ps, r, _, _, _, _) ->
      List.fold_left need_type (need_fn st (List.length ps)) (r :: ps)
  | TCon (_, _, es, _) -> List.fold_left need_type st es
  | _ -> st

let bind_value scope name b = { scope with names = SMap.add name b scope.names }

(** The binding of a name, or a refusal naming it. scope -> info ->
    string -> binding *)
let lookup scope info name =
  match SMap.find_opt name scope.names with
  | Some b -> b
  | None -> unsupported info (Printf.sprintf "'%s' is not a name this backend knows" name)

(** state unchanged: a capture's type is read off its binding.
    state -> string -> string -> state *)
let note_local st _name _type_text = st

(** Binds a Pyking name to a new final local of type t. ctx -> state ->
    scope -> string -> typ -> (string, scope, state) *)
let new_local ctx st scope name t =
  let jname, st = fresh st name in
  let st = note_local st jname (jt ctx t) in
  (jname, bind_value scope name { value = atom jname; kind = BLocal; btype = t; jname_ = jname }, st)

(* --- types of expressions --- *)

(** The type the checker worked out for e, or one read off its shape for
    a node the tail-call pass built. ctx -> scope -> expr -> typ *)
let rec type_of ctx scope e =
  match IntMap.find_opt (expr_sym e) ctx.tmap with
  | Some t -> t
  | None -> (
      match e with
      | EInt (i, _, _) -> TInt (i, 0)
      | EFloat (i, _, _) -> TFloat (i, 0)
      | EString (i, _, _) -> TString (i, 0)
      | EChar (i, _, _) -> TChar (i, 0)
      | EBool (i, _, _) | EEq (i, _, _, _) | ELessThan (i, _, _, _)
      | ELessThanEq (i, _, _, _) | EGreatThan (i, _, _, _) | EGreatThanEq (i, _, _, _)
      | EBinary (i, (BNeq | BAnd _ | BOr _ | BBoolXor), _, _, _) | EUnary (i, UNot _, _, _) ->
          TBool (i, 0)
      | EBinary (_, _, l, _, _) | EUnary (_, _, l, _) -> type_of ctx scope l
      | EVar (i, name, _) -> (
          match SMap.find_opt name scope.names with
          | Some b -> b.btype
          | None -> TUnknown (i, 0))
      | ETuple (i, es, _) -> TTuple (i, List.map (type_of ctx scope) es, 0)
      | EList (i, e :: _, _) -> TList (i, type_of ctx scope e, 0)
      | EAdd (_, l, _, _) | ESub (_, l, _, _) | EMul (_, l, _, _) | EDiv (_, l, _, _)
      | ENeg (_, l, _) | EConcat (_, l, _, _) ->
          type_of ctx scope l
      | EIf (_, _, t, _, _) -> type_of ctx scope t
      | ECall (i, f, _, _) -> (
          match type_of ctx scope f with
          | TFunction (_, _, r, _, _, _, _) -> r
          | TForall (_, _, TFunction (_, _, r, _, _, _, _), _) -> r
          | _ -> TUnknown (i, 0))
      | e -> TUnknown (expr_info e, 0))

(* --- the shared runtime's pieces a translation names --- *)

let rt name = runtime_class ^ "." ^ name

(** A tuple's i-th element. ctx -> jexpr -> int -> jexpr *)
let tuple_get ctx s i =
  match ctx.shape with
  | Java8 -> atom ~boxed:true (Printf.sprintf "%s.a%d" (at p_atom s) i)
  | _ -> atom ~boxed:true (Printf.sprintf "%s.a%d()" (at p_atom s) i)

(** A constructor's field. ctx -> jexpr -> string -> jexpr *)
let field_get ctx s name =
  match ctx.shape with
  | Java8 -> atom ~boxed:true (Printf.sprintf "%s.%s" (at p_atom s) name)
  | _ -> atom ~boxed:true (Printf.sprintf "%s.%s()" (at p_atom s) name)

(** v unboxed where its static type is a boxed one and t is a scalar:
    what `==` needs. ctx -> typ -> jexpr -> jexpr *)
let unboxed ctx t v =
  if v.boxed && is_scalar t then mk p_unary (Printf.sprintf "(%s) %s" (jt ctx t) (at p_unary v))
  else v

(** `a == b` at type t. ctx -> typ -> jexpr -> jexpr -> jexpr *)
let equal ctx t a b =
  match t with
  | TString _ -> atom (Printf.sprintf "%s.equals(%s)" (at p_atom a) b.text)
  | t when is_scalar t -> binary p_eq "==" (unboxed ctx t a) (unboxed ctx t b)
  | TList _ | TTuple (_, _ :: _, _) | TCon _ ->
      (* Structurally, part by part, a Float inside by IEEE's `==`. *)
      atom (Printf.sprintf "%s.equal(%s, %s)" runtime_class a.text b.text)
  | _ -> atom (Printf.sprintf "java.util.Objects.equals(%s, %s)" a.text b.text)

(** A Java string literal. string -> string *)
let quote s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (fun c ->
      match c with
      | '\\' -> Buffer.add_string b "\\\\"
      | '"' -> Buffer.add_string b "\\\""
      | '\n' -> Buffer.add_string b "\\n"
      | '\t' -> Buffer.add_string b "\\t"
      | '\r' -> Buffer.add_string b "\\r"
      | c when Char.code c < 32 -> Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

(** A Char literal: the runtime's PykChar of a code point. int -> jexpr *)
let char_literal v = atom (Printf.sprintf "%s.chr(%d)" runtime_class v)

(** A Char's code point, as an int. jexpr -> jexpr *)
let char_code (v : jexpr) =
  if v.boxed then atom (Printf.sprintf "((%s.PykChar) %s).code" runtime_class (at p_unary v))
  else atom (at p_atom v ^ ".code")

(** A sequence a `for` walks: a String's Chars as a list of them, a
    list, a store or a map as itself -- a store is an Iterable whose
    iterator reads each element as it is reached, a map one over its
    keys. typ -> jexpr -> jexpr *)
let walked t (seq : jexpr) =
  match t with
  | TString _ -> atom (Printf.sprintf "%s.chars(%s)" runtime_class seq.text)
  | _ -> seq

(** A sequence a comprehension walks: as `walked`, but a store's
    elements and a map's keys as a list of them as they are when it
    starts. typ -> jexpr -> jexpr *)
let listed t (seq : jexpr) =
  if store_of t <> None then atom (at p_atom seq ^ ".toList()")
  else if table_parts t <> None then atom (at p_atom seq ^ ".keys()")
  else walked t seq

(** The type of a sequence's items: a String's are Chars. typ -> typ *)
let item_type t =
  match t with
  | TList (_, el, _) -> el
  | TCon _ when store_of t <> None -> snd (Option.get (store_of t))
  | TCon _ when table_parts t <> None -> fst (Option.get (table_parts t))
  | TString (i, _) -> TChar (i, 0)
  | _ -> TUnknown (no_info, 0)

(** A Float literal. float -> jexpr *)
let float_literal v =
  if v <> v then atom "Double.NaN"
  else if v = infinity then atom "Double.POSITIVE_INFINITY"
  else if v = neg_infinity then atom "Double.NEGATIVE_INFINITY"
  else
    let text = Builtin.float_text v in
    let text =
      if String.contains text '.' || String.contains text 'e' || String.contains text 'n' then text
      else text ^ ".0"
    in
    if v < 0.0 then mk p_unary text else atom text

(** What print writes for v, a value of type t. ctx -> typ -> jexpr ->
    jexpr *)
let printed _ctx t v =
  match t with
  | TString _ -> if v.boxed then mk p_unary ("(String) " ^ at p_unary v) else v
  | TChar _ -> atom (Printf.sprintf "String.valueOf((Object) %s)" (at p_unary v))
  | TFloat _ -> atom (Printf.sprintf "%s(%s)" (rt "floatStr") (if v.boxed then "(double) " ^ at p_unary v else v.text))
  | TInt _ | TBool _ ->
      atom (Printf.sprintf "String.valueOf(%s)" (if v.boxed then "(Object) " ^ at p_unary v else v.text))
  | _ -> atom (Printf.sprintf "%s(%s)" (rt "str") v.text)

(* --- capture markers ---
   A lifted method's captures are known only once the module is
   translated, so a call names them by a marker `expand_captures`
   replaces: \001A:name:k\001 for the arguments (k: whether arguments
   follow), \001P:name:k\001 for the parameters. *)

let capture_args name more = Printf.sprintf "\001A:%s:%d\001" name (if more then 1 else 0)
let capture_params name more = Printf.sprintf "\001P:%s:%d\001" name (if more then 1 else 0)

(* --- free names, for what a nested def captures --- *)

(** Every name read or written anywhere in stmts. [stmt] -> StringSet.t *)
let mentioned stmts =
  Walk.fold_stmts
    (fun found node ->
      match node with
      | Walk.NExpr (EVar (_, n, _)) -> StringSet.add n found
      | Walk.NStmt (SMutate (_, n, _, _)) -> StringSet.add n found
      | _ -> found)
    StringSet.empty stmts

(** Every name `&` takes the address of in stmts. [stmt] -> StringSet.t *)
let addressed_vars stmts =
  Walk.fold_stmts
    (fun found node -> match node with Walk.NExpr (EAddr (_, EVar (_, n, _), _)) -> StringSet.add n found | _ -> found)
    StringSet.empty stmts

(** The `var`s of a body that something it writes as a closure -- a
    nested def, a lambda, a comprehension -- mentions, or whose address
    `&` takes: those live in a cell, a new one each time the `var` is
    declared. [stmt] -> StringSet.t *)
let captured_vars body =
  let vars =
    Walk.fold_stmts
      (fun found node ->
        match node with Walk.NStmt (SVar (_, n, _, _, _)) -> StringSet.add n found | _ -> found)
      StringSet.empty body
  in
  if StringSet.is_empty vars then vars
  else
    let inner =
      Walk.fold_stmts
        (fun found node ->
          match node with
          | Walk.NStmt (SFunctionDef (_, _, _, b, _, _, _, _, _)) ->
              StringSet.union found (mentioned b)
          | Walk.NExpr (ELambda (_, _, b, _)) ->
              StringSet.union found (mentioned [ SExprStmt (no_info, b, 0) ])
          | Walk.NExpr (ELet (_, _, _, _, b, _)) ->
              (* The body is inside a lambda (`let`); the value is not. *)
              StringSet.union found (mentioned [ SExprStmt (no_info, b, 0) ])
          | Walk.NExpr (EListComp (_, b, clauses, _)) ->
              let found = StringSet.union found (mentioned [ SExprStmt (no_info, b, 0) ]) in
              List.fold_left
                (fun found c ->
                  match c with
                  | CompIf (_, e, _) | CompFor (_, _, e, _) ->
                      StringSet.union found (mentioned [ SExprStmt (no_info, e, 0) ]))
                found clauses
          | _ -> found)
        (addressed_vars body) body
    in
    StringSet.inter vars inner

(** Whether stmts write a closure anywhere: a def, a lambda, a
    comprehension. A loop whose body does gives every turn its own final
    accumulator. [stmt] -> bool *)
let writes_closure stmts =
  Walk.exists_stmts
    (fun node ->
      match node with
      | Walk.NStmt (SFunctionDef _) | Walk.NExpr (ELambda _) | Walk.NExpr (EListComp _)
      | Walk.NExpr (ELet _) -> true
      | _ -> false)
    stmts

(* --- the datatype a type names --- *)

(** The datatype of a type, its parameters bound to the type's
    arguments. ctx -> info -> typ -> (datatype, [(string, typ)]) *)
let datatype_of ctx info t =
  match t with
  | TCon (_, canonical, args, _) -> (
      match SMap.find_opt canonical ctx.datatypes with
      | Some (Datatype (_, params, _, _) as d) ->
          let bound = if List.length params = List.length args then List.combine params args else [] in
          (d, bound)
      | None -> unsupported info (Printf.sprintf "the datatype %s is not one this module can see" canonical))
  | _ -> unsupported info "a constructor pattern on a value that is not a datatype"

(** t with each variable `bound` names replaced. [(string, typ)] -> typ
    -> typ *)
let rec substitute bound t =
  match t with
  | TVar (_, v, _, _) -> ( match List.assoc_opt v bound with Some t -> t | None -> t)
  | TList (i, e, s) -> TList (i, substitute bound e, s)
  | TTuple (i, es, s) -> TTuple (i, List.map (substitute bound) es, s)
  | TCon (i, c, es, s) -> TCon (i, c, List.map (substitute bound) es, s)
  | TFunction (i, ps, r, a, b, c, d) ->
      TFunction (i, List.map (substitute bound) ps, substitute bound r, a, b, c, d)
  | TForall (i, vs, body, s) ->
      TForall (i, vs, substitute (List.filter (fun (v, _) -> not (List.mem v vs)) bound) body, s)
  | t -> t

(** What each variable of a declared type stands for, read off a type of
    the same shape. [(string, typ)] -> typ -> typ -> [(string, typ)] *)
let rec matching bound declared actual =
  match (declared, actual) with
  | TVar (_, v, _, _), t when not (List.mem_assoc v bound) -> (
      match t with TVar (_, w, _, _) when w = v -> bound | TUnknown _ -> bound | t -> (v, t) :: bound)
  | TList (_, a, _), TList (_, b, _) -> matching bound a b
  | (TTuple (_, xs, _), TTuple (_, ys, _) | TCon (_, _, xs, _), TCon (_, _, ys, _))
    when List.length xs = List.length ys ->
      List.fold_left2 matching bound xs ys
  | TFunction (_, ps, r, _, _, _, _), TFunction (_, qs, q, _, _, _, _)
    when List.length ps = List.length qs ->
      List.fold_left2 matching (matching bound r q) ps qs
  | TForall (_, vs, b, _), TForall (_, _, c, _) ->
      let inner = matching (List.map (fun v -> (v, TVar (no_info, v, 0, true))) vs @ bound) b c in
      List.filter (fun (v, _) -> not (List.mem v vs)) inner
  | _ -> bound

(** A constructor's fields: each Java name and its type at this
    instance. ctx -> info -> typ -> string -> [(string, typ)] *)
let ctor_fields ctx info t name =
  let Datatype (_, _, ctors, _), bound = datatype_of ctx info t in
  match List.assoc_opt name ctors with
  | Some fields -> List.mapi (fun i (label, ft) -> (field_name label i, substitute bound ft)) fields
  | None -> unsupported info (Printf.sprintf "no constructor %s" name)

(** Whether a type is a datatype of one constructor, whose class is the
    type itself. ctx -> info -> typ -> bool *)
let sole_constructor ctx info t =
  match t with
  | TCon _ ->
      let Datatype (_, _, ctors, _), _ = datatype_of ctx info t in
      List.length ctors = 1
  | _ -> false

(** Whether a type is a `mutable struct`'s: a class of its own with fields
    written in place, read as `s.field` rather than through a record's
    accessor. ctx -> typ -> bool *)
let writable ctx t =
  match t with
  | TCon (_, canonical, _, _) -> (
      match SMap.find_opt canonical ctx.datatypes with Some (Datatype (_, _, _, w)) -> w | None -> false)
  | _ -> false

(** A mutable struct's field, read where it is: a public field of its class.
    jexpr -> string -> jexpr *)
let struct_field (s : jexpr) name = atom ~boxed:true (Printf.sprintf "%s.%s" (at p_atom s) name)

(* --- patterns ---
   A pattern is the tests that decide it and the names it binds, each to
   a place in the subject -- an expression that can be read twice, since
   the subject is held in a name of its own. `binding` says whether a
   constructor test may introduce a pattern variable (java17's
   `instanceof Leaf l`), which it may not inside an or-pattern, where it
   would not be definitely matched. *)

let rec pattern ctx st p (s : jexpr) (t : typ) binding =
  let info = pattern_info p in
  match p with
  | PWildcard _ -> ([], [], st)
  | PCapture (_, name, _) -> ([], [ (name, s, t) ], st)
  | PInt (_, v, _) ->
      ([ equal ctx (TInt (info, 0)) s (if v < 0 then mk p_unary (string_of_int v) else atom (string_of_int v)) ], [], st)
  | PBool (_, v, _) ->
      let s = unboxed ctx (TBool (info, 0)) s in
      ([ (if v then s else mk p_unary ("!" ^ at p_unary s)) ], [], st)
  | PString (_, v, _) -> ([ atom (Printf.sprintf "%s.equals(%s)" (quote v) s.text) ], [], st)
  | PChar (_, v, _) -> ([ equal ctx (TChar (info, 0)) s (char_literal v) ], [], st)
  | PTuple (_, ps, _) ->
      let types = match t with TTuple (_, ts, _) -> ts | _ -> List.map (fun _ -> t) ps in
      parts ctx st ps (List.mapi (fun i _ -> tuple_get ctx s i) ps) types binding
  | PList (_, prefix, rest, suffix, _) ->
      let element = match t with TList (_, e, _) -> e | _ -> t in
      let size = atom (at p_atom s ^ ".size()") in
      let n = List.length prefix and m = List.length suffix in
      let size_test =
        match rest with
        | None -> binary p_eq "==" size (atom (string_of_int n))
        | Some _ -> binary p_rel ">=" size (atom (string_of_int (n + m)))
      in
      let places =
        List.mapi (fun i _ -> atom ~boxed:true (Printf.sprintf "%s.get(%d)" (at p_atom s) i)) prefix
        @ List.mapi
            (fun i _ -> atom ~boxed:true (Printf.sprintf "%s.get(%s.size() - %d)" (at p_atom s) (at p_atom s) (m - i)))
            suffix
      in
      let conds, binds, st =
        parts ctx st (prefix @ suffix) places (List.map (fun _ -> element) (prefix @ suffix)) binding
      in
      let binds =
        match rest with
        | Some (ListRest (_, Some name, _)) ->
            binds
            @ [ ( name,
                  atom (Printf.sprintf "%s.subList(%d, %s.size() - %d)" (at p_atom s) n (at p_atom s) m),
                  t ) ]
        | _ -> binds
      in
      (size_test :: conds, binds, st)
  | PText (_, prefix, name, suffix, _) ->
      let conds =
        (if prefix = "" then [] else [ atom (Printf.sprintf "%s.startsWith(%s)" (at p_atom s) (quote prefix)) ])
        @ (if suffix = "" then [] else [ atom (Printf.sprintf "%s.endsWith(%s)" (at p_atom s) (quote suffix)) ])
        @
        if prefix <> "" && suffix <> "" then
          [ binary p_rel ">=" (atom (at p_atom s ^ ".length()")) (atom (string_of_int (Builtin.utf16_length prefix + Builtin.utf16_length suffix))) ]
        else []
      in
      let binds =
        match name with
        | None -> []
        | Some name ->
            [ ( name,
                atom
                  (Printf.sprintf "%s.substring(%d, %s.length() - %d)" (at p_atom s) (Builtin.utf16_length prefix)
                     (at p_atom s) (Builtin.utf16_length suffix)),
                t ) ]
      in
      (conds, binds, st)
  | PConstructor (_, None, name, fields, _, _) when Classes.find ctx.classes name <> None ->
      (* An object of that class or one below it: an `instanceof`, and
         its header's fields read through a cast. *)
      let c = Option.get (Classes.find ctx.classes name) in
      let cls = class_ref ctx name in
      let same = match t with TCon (_, n, args, _) when n = name -> Some args | _ -> None in
      let typed = match same with Some (_ :: _ as args) -> cls ^ "<" ^ targs ctx args ^ ">" | _ -> cls in
      let mapping = match same with Some args when List.length args = List.length c.Classes.params -> List.combine c.Classes.params args | _ -> [] in
      let types =
        List.map
          (fun (_, sym) ->
            let declared = Option.value (IntMap.find_opt sym ctx.tmap) ~default:(TUnknown (info, 0)) in
            if mapping = [] && c.Classes.params <> [] then TUnknown (info, 0) else substitute mapping declared)
          c.Classes.header
      in
      let cast = atom (Printf.sprintf "((%s) %s)" typed (at p_unary s)) in
      let places = List.map (fun (h, _) -> struct_field cast (field_name (Some h) 0)) c.Classes.header in
      let test = mk p_rel (Printf.sprintf "%s instanceof %s" (at p_rel s) cls) in
      let conds, binds, st = parts ctx st fields places types binding in
      (test :: conds, binds, st)
  | PTyped (_, name, target, _) ->
      let cls = match target with TCon (_, n, _, _) -> class_ref ctx n | _ -> "Object" in
      let test = mk p_rel (Printf.sprintf "%s instanceof %s" (at p_rel s) cls) in
      ([ test ], [ (name, atom (Printf.sprintf "((%s) %s)" cls (at p_unary s)), target) ], st)
  | PConstructor (_, _, name, fields, _, _) -> (
      let canonical = match t with TCon (_, c, _, _) -> c | _ -> "" in
      let args = match t with TCon (_, _, a, _) -> a | _ -> [] in
      let cls = ctor_ref ctx canonical name in
      let typed = cls ^ if args = [] then "" else "<" ^ targs ctx args ^ ">" in
      let declared = ctor_fields ctx info t name in
      let fields_of holder =
        List.map (fun (fname, _) -> if writable ctx t then struct_field holder fname else field_get ctx holder fname) declared
      in
      let types = List.map snd declared in
      match (ctx.shape, binding) with
      | _ when sole_constructor ctx info t ->
          (* Its datatype's only constructor: nothing to test. *)
          parts ctx st fields (fields_of s) types binding
      | (Java17 | Java21), true ->
          let held, st = temp st "t" in
          let test = mk p_rel (Printf.sprintf "%s instanceof %s %s" (at p_rel s) typed held) in
          let conds, binds, st = parts ctx st fields (fields_of (atom held)) types binding in
          (test :: conds, binds, st)
      | _ ->
          let test = mk p_rel (Printf.sprintf "%s instanceof %s" (at p_rel s) cls) in
          let cast = atom (Printf.sprintf "((%s) %s)" typed (at p_unary s)) in
          let conds, binds, st = parts ctx st fields (fields_of cast) types binding in
          (test :: conds, binds, st))
  | PAs (_, inner, name, _) ->
      let conds, binds, st = pattern ctx st inner s t binding in
      (conds, binds @ [ (name, s, t) ], st)
  | POr (_, alternatives, _) ->
      let names = match alternatives with first :: _ -> List.map fst (Analyses.pattern_bindings first) | [] -> [] in
      let each, st =
        List.fold_left
          (fun (out, st) alt ->
            let conds, binds, st = pattern ctx st alt s t false in
            (out @ [ (conds, binds) ], st))
          ([], st) alternatives
      in
      let cond =
        if List.exists (fun (c, _) -> c = []) each then []
        else
          match List.map (fun (c, _) -> conjunction c) each with
          | first :: rest -> [ List.fold_left (fun acc c -> binary p_or "||" acc c) first rest ]
          | [] -> []
      in
      let binds =
        List.map
          (fun name ->
            let value_in binds = List.find_map (fun (n, v, ty) -> if n = name then Some (v, ty) else None) binds in
            let rec chosen = function
              | [] -> (null_expr, t)
              | [ (_, binds) ] -> Option.value (value_in binds) ~default:(null_expr, t)
              | ([], binds) :: _ -> Option.value (value_in binds) ~default:(null_expr, t)
              | (conds, binds) :: rest ->
                  let v, ty = Option.value (value_in binds) ~default:(null_expr, t) in
                  let other, _ = chosen rest in
                  ( mk ~boxed:true p_cond
                      (Printf.sprintf "%s ? %s : %s" (at (p_cond + 1) (conjunction conds)) (at p_cond v) (at p_cond other)),
                    ty )
            in
            let v, ty = chosen each in
            (name, v, ty))
          names
      in
      (cond, binds, st)

(** Each sub-pattern against its place, tests and bindings joined.
    ctx -> state -> [pattern] -> [jexpr] -> [typ] -> bool
    -> ([jexpr], [(string, jexpr, typ)], state) *)
and parts ctx st ps places types binding =
  let rec go ps places types conds binds st =
    match (ps, places, types) with
    | p :: ps, place :: places, ty :: types ->
        let c, b, st = pattern ctx st p place ty binding in
        go ps places types (conds @ c) (binds @ b) st
    | _ -> (conds, binds, st)
  in
  go ps places types [] [] st

(* --- the program's own java.lang printing --- *)

(** The local declaration's type: `var` from java17 on where it says
    what the value is, the type spelled out otherwise. ctx -> typ ->
    jexpr -> string *)
let local_type ctx t (v : jexpr) =
  match (ctx.shape, t) with
  | Java8, _ -> jt ctx t
  | _, (TTuple (_, [], _) | TFunction _ | TForall _) -> jt ctx t
  | _, t when is_scalar t && v.boxed -> jt ctx t
  | _, (TList _ | TTuple _ | TCon (_, _, _ :: _, _) | TVar _ | TUnknown _) -> jt ctx t
  | _, _ -> if v.text = "null" then jt ctx t else "var"

(** `final T name = v;`. ctx -> string -> typ -> jexpr -> jstmt *)
let declare ctx name t v = JLine (Printf.sprintf "final %s %s = %s;" (local_type ctx t v) name v.text)

(** The pattern's bindings as finals, each name bound in scope.
    ctx -> state -> scope -> [(string, jexpr, typ)] -> ([jstmt], scope, state) *)
let bind_all ctx st scope binds =
  List.fold_left
    (fun (out, scope, st) (name, v, t) ->
      let jname, scope, st = new_local ctx st scope name t in
      (out @ [ declare ctx jname t v ], scope, st))
    ([], scope, st) binds

(** The pattern's bindings as places, with no locals: what a guard on
    java21 reads. scope -> [(string, jexpr, typ)] -> scope *)
let bind_places scope binds =
  List.fold_left
    (fun scope (name, v, t) -> bind_value scope name { value = v; kind = BExpr; btype = t; jname_ = "" })
    scope binds

(* --- expressions --- *)

(** Translates one expression. ctx -> state -> scope -> expr -> (jexpr, state) *)
let rec expr ctx st scope e =
  match e with
  | EInt (_, v, _) -> ((if v < 0 then mk p_unary (string_of_int v) else atom (string_of_int v)), st)
  | EFloat (_, v, _) -> (float_literal v, st)
  | EString (_, s, _) -> (atom (quote s), st)
  | EChar (_, v, _) -> (char_literal v, st)
  | EBool (_, b, _) -> (atom (if b then "true" else "false"), st)
  | ETuple (_, [], _) -> (null_expr, st)
  | ETuple (_, es, _) ->
      let t = type_of ctx scope e in
      let st = need_type st t in
      let values, st = exprs ctx st scope es in
      ( atom
          (Printf.sprintf "new %s.T%d<>(%s)" runtime_class (List.length es)
             (String.concat ", " (List.map (fun v -> v.text) values))),
        st )
  | EList (_, es, _) ->
      let t = type_of ctx scope e in
      let st = need_type st t in
      let values, st = exprs ctx st scope es in
      (* Java infers the element type, from the elements or from where
         the list goes -- but an empty list among the elements, which
         `Arrays.asList` would infer from nothing, is given its element
         type, where that is a type with no variables. *)
      if es = [] then (atom "java.util.Collections.emptyList()", st)
      else
        let values =
          match t with
          | TList (_, TList (_, inner, _), _) when settled ctx inner && type_vars inner = [] ->
              List.map2
                (fun e (v : jexpr) ->
                  match e with
                  | EList (_, [], _) -> atom (Printf.sprintf "java.util.Collections.<%s>emptyList()" (jt ctx ~boxed:true inner))
                  | _ -> v)
                es values
          | _ -> values
        in
        (* A function among the elements is a lambda, which Java cannot
           infer a list's element type from: it is cast to its interface. *)
        let values =
          match t with
          | TList (_, el, _) ->
              List.map
                (fun (v : jexpr) ->
                  if v.prec <> p_lambda then v
                  else if settled ctx el then typed_value ctx el v
                  else
                    let el = match el with TForall (_, _, body, _) -> body | el -> el in
                    atom (Printf.sprintf "((%s) %s)" (jt { ctx with erase = true } el) (at p_unary v)))
                values
          | _ -> values
        in
        (* `Arrays.asList(null)` takes the one `null` -- the unit `()` --
           for its whole varargs array, and fails at run time; cast, it
           is the one element it is. *)
        let values =
          match (values, t) with
          | [ v ], TList (_, el, _) when v.text = "null" ->
              [ atom (Printf.sprintf "(%s) null" (jt { ctx with erase = true } ~boxed:true el)) ]
          | _ -> values
        in
        ( atom
            (Printf.sprintf "java.util.Arrays.asList(%s)"
               (String.concat ", " (List.map (fun (v : jexpr) -> v.text) values))),
          st )
  | EVar (_, name, _) -> variable ctx st scope e name
  | EQualified (_, alias, field, _) -> qualified ctx st scope e alias field
  | EIf (_, c, a, b, _) ->
      let c, st = expr ctx st scope c in
      let a, st = expr ctx st scope a in
      let b, st = expr ctx st scope b in
      ( mk ~boxed:(a.boxed || b.boxed) p_cond
          (Printf.sprintf "%s ? %s : %s" (at (p_cond + 1) c) (at p_cond a) (at p_cond b)),
        st )
  | ENeg (_, operand, _) ->
      let v, st = expr ctx st scope operand in
      let text = at p_unary v in
      (mk p_unary ("-" ^ if String.length text > 0 && text.[0] = '-' then "(" ^ text ^ ")" else text), st)
  | EAdd (_, l, r, _) -> arithmetic ctx st scope p_add "+" l r
  | ESub (_, l, r, _) -> arithmetic ctx st scope p_add "-" l r
  | EMul (_, l, r, _) -> arithmetic ctx st scope p_mul "*" l r
  | EDiv (_, l, r, _) -> arithmetic ctx st scope p_mul "/" l r
  | EConcat (_, l, r, _) -> (
      let a, st = expr ctx st scope l in
      let b, st = expr ctx st scope r in
      match type_of ctx scope e with
      | TList _ -> (atom (Printf.sprintf "%s(%s, %s)" (rt "concat") a.text b.text), st)
      | _ -> (binary p_add "+" a b, st))
  | EEq (_, l, r, _) ->
      let a, st = expr ctx st scope l in
      let b, st = expr ctx st scope r in
      (equal ctx (type_of ctx scope l) a b, st)
  | EBinary (_, op, l, r, _) -> (
      let float = match type_of ctx scope l with TFloat _ -> true | _ -> false in
      match op with
      | BAnd _ -> arithmetic ctx st scope p_and "&&" l r
      | BOr _ -> arithmetic ctx st scope p_or "||" l r
      | BNeq ->
          let a, st = expr ctx st scope l in
          let b, st = expr ctx st scope r in
          (mk p_unary ("!" ^ at p_unary (equal ctx (type_of ctx scope l) a b)), st)
      (* Java's `%` truncates toward zero on an int and is fmod on a
         double, which are Pyking's two remainders. *)
      | BMod -> arithmetic ctx st scope p_mul "%" l r
      | BPow ->
          let a, st = expr ctx st scope l in
          let b, st = expr ctx st scope r in
          ( atom
              (Printf.sprintf "%s(%s, %s)" (if float then "Math.pow" else rt "ipow") a.text b.text),
            st )
      | BBitAnd _ -> arithmetic ctx st scope p_bit_and "&" l r
      | BBitOr _ -> arithmetic ctx st scope p_bit_or "|" l r
      | BXor | BBoolXor -> arithmetic ctx st scope p_xor "^" l r
      | BShiftLeft -> arithmetic ctx st scope p_shift "<<" l r
      | BShiftRight -> arithmetic ctx st scope p_shift ">>" l r)
  | EUnary (_, op, operand, _) ->
      let v, st = expr ctx st scope operand in
      let spelling = match op with UNot _ -> "!" | UBitNot _ -> "~" in
      (mk p_unary (spelling ^ at p_unary v), st)
  | EAddr (info, place, _) -> address ctx st scope e info place
  | EDeref (_, pointer, _) ->
      let p, st = expr ctx st scope pointer in
      (method_call p "get" [], st)
  | ESlice (_, sequence, low, high, _) ->
      (* `seq[low:high]`: Java works out the sequence, then the bounds,
         then calls the copy, which checks them; a left-out `high` is
         `null`, the length the copy finds. *)
      let v, st = expr ctx st scope sequence in
      let bound st b default = match b with Some b -> expr ctx st scope b | None -> (atom default, st) in
      let l, st = bound st low "0" in
      let h, st = bound st high "null" in
      let t = type_of ctx scope sequence in
      if store_of t <> None then (method_call v "slice" [ l; h ], st)
      else (atom (Printf.sprintf "%s(%s, %s, %s)" (rt "slice") v.text l.text h.text), st)
  | EIndex (_, l, index, _) -> (
      let a, st = expr ctx st scope l in
      let i, st = expr ctx st scope index in
      match type_of ctx scope l with
      | TString _ -> (atom (Printf.sprintf "%s(%s, %s)" (rt "charAt") a.text i.text), st)
      | _ -> (atom ~boxed:true (Printf.sprintf "%s.get(%s)" (at p_atom a) i.text), st))
  | ELessThan (_, l, r, _) -> comparison ctx st scope "<" l r
  | ELessThanEq (_, l, r, _) -> comparison ctx st scope "<=" l r
  | EGreatThan (_, l, r, _) -> comparison ctx st scope ">" l r
  | EGreatThanEq (_, l, r, _) -> comparison ctx st scope ">=" l r
  | ECall (_, EVar (_, name, callee), args, _)
    when Builtin.crosses_host name && not (IntMap.mem callee ctx.tmap) ->
      let line, st = print_text ctx st scope (arg_exprs args) in
      ( atom
          (Printf.sprintf "%s(%s)"
             (rt
                (match (Builtin.writes_error name, Builtin.ends_line name) with
                | false, true -> "printLine"
                | false, false -> "printSame"
                | true, true -> "debugLine"
                | true, false -> "errorSame"))
             line.text),
        st )
  | ECall (_, EVar (_, name, _), args, _)
    when List.mem name Builtin.pure_names && not (SMap.mem name scope.names) ->
      builtin ctx st scope e name (arg_exprs args)
  | ECall (_, EVar (_, name, _), args, _)
    when List.mem name Builtin.member_names && not (SMap.mem name scope.names) ->
      make_array ctx st scope e name (arg_exprs args)
  | ECall (_, func, args, _) -> call ctx st scope e func (arg_exprs args)
  | EConstruct (_, None, name, args, _) when Classes.find ctx.classes name <> None ->
      (* An object, by its class's constructor. *)
      let c = Option.get (Classes.find ctx.classes name) in
      let t = type_of ctx scope e in
      let st = need_type st t in
      let values, st = exprs ctx st scope (arg_exprs args) in
      let values = List.map2 (fun a v -> typed_value ctx (type_of ctx scope a) v) (arg_exprs args) values in
      ( atom
          (Printf.sprintf "new %s%s(%s)" (class_ref ctx name)
             (if c.Classes.params = [] then "" else "<>")
             (String.concat ", " (List.map (fun v -> v.text) values))),
        st )
  | EMethod (_, obj, name, args, _) ->
      let recv, st = expr ctx st scope obj in
      let values, st = exprs ctx st scope (arg_exprs args) in
      let values = List.map2 (fun a v -> typed_value ctx (type_of ctx scope a) v) (arg_exprs args) values in
      let text = Printf.sprintf "%s.%s(%s)" (at p_atom recv) (method_ident name) (String.concat ", " (List.map (fun v -> v.text) values)) in
      object_result ctx scope e (class_of ctx scope obj) name text st
  | ESuper (_, owner, name, args, _) ->
      (* The body the checker chose: the parent's, through `super`, or an
         interface's default, through `Interface.super`. *)
      let values, st = exprs ctx st scope (arg_exprs args) in
      let values = List.map2 (fun a v -> typed_value ctx (type_of ctx scope a) v) (arg_exprs args) values in
      let target =
        match Classes.find ctx.classes owner with
        | Some { Classes.kind = ClassInterface; _ } -> class_ref ctx owner ^ ".super"
        | _ -> "super"
      in
      let text = Printf.sprintf "%s.%s(%s)" target (method_ident name) (String.concat ", " (List.map (fun v -> v.text) values)) in
      object_result ctx scope e (Some owner) name text st
  | EUpcast (_, inner, t, _) ->
      (* Java has the same subtyping; the cast says which type a list or
         a call has to infer. *)
      let v, st = expr ctx st scope inner in
      (atom (Printf.sprintf "((%s) %s)" (jt ctx ~boxed:true t) (at p_unary v)), st)
  | EField (_, record, name, _) when class_of ctx scope record <> None ->
      let v, st = expr ctx st scope record in
      let cls = Option.get (class_of ctx scope record) in
      let boxed =
        match Option.map (fun f -> IntMap.find_opt f.Classes.f_sym ctx.tmap) (Classes.field_of ctx.classes cls name) with
        | Some (Some (TVar _)) -> true
        | _ -> false
      in
      (atom ~boxed (Printf.sprintf "%s.%s" (at p_atom v) (field_name (Some name) 0)), st)
  | EConstruct (_, _, name, args, _) ->
      let t = type_of ctx scope e in
      let canonical, targs_ = match t with TCon (_, c, a, _) -> (c, a) | _ -> ("", []) in
      let st = need_type st t in
      let values, st = exprs ctx st scope (arg_exprs args) in
      (* A constructor's factory answers the datatype's own type, which is
         what Java has to infer a call's type variables from. A datatype
         of one constructor is its class, built with `new`. *)
      let cls = ctor_ref ctx canonical name in
      let arguments = String.concat ", " (List.map (fun v -> v.text) values) in
      if sole_constructor ctx (expr_info e) t then
        (atom (Printf.sprintf "new %s%s(%s)" cls (if targs_ = [] then "" else "<>") arguments), st)
      else (atom (Printf.sprintf "%s(%s)" cls arguments), st)
  | EField (_, record, name, _) ->
      let v, st = expr ctx st scope record in
      if writable ctx (type_of ctx scope record) then (struct_field v (field_name (Some name) 0), st)
      else (atom ~boxed:true (Printf.sprintf "%s.%s()" (at p_atom v) (field_name (Some name) 0)), st)
  | ELambda (_, params, body, _) -> lambda ctx st scope e params body
  | ELet (_, target, _, value, body, _) ->
      (* `PykRuntime.let(value, name -> body)`: the value is evaluated
         before the lambda holding the body runs. A tuple is held in a
         name of its own and each part bound by a `let` inside it. *)
      let v, st = expr ctx st scope value in
      let result = jt ctx ~boxed:true (type_of ctx scope body) in
      let rec bound st inner target text t rest =
        let jname, st =
          match target with TargetName (_, name, _) -> fresh st name | TargetTuple _ -> temp st "t"
        in
        let st = need_type st t in
        let r, st =
          match target with
          | TargetName (_, name, _) ->
              rest st
                (bind_value inner name { value = atom ~boxed:true jname; kind = BLocal; btype = t; jname_ = jname })
          | TargetTuple (_, targets, _) ->
              let types =
                match t with TTuple (_, ts, _) -> ts | _ -> List.map (fun _ -> TUnknown (no_info, 0)) targets
              in
              let rec parts st inner i targets types =
                match (targets, types) with
                | target :: targets, ty :: types ->
                    bound st inner target (tuple_get ctx (atom jname) i).text ty (fun st inner ->
                        parts st inner (i + 1) targets types)
                | _ -> rest st inner
              in
              parts st inner 0 targets types
        in
        (* The generic `let` answers its result boxed, which an `==` on
           a Float or an Int must unbox to compare values, not
           references: so the result says so. *)
        ( atom ~boxed:true
            (Printf.sprintf "%s.<%s, %s>let(%s, %s -> %s)" runtime_class (jt ctx ~boxed:true t) result text jname r.text),
          st )
      in
      bound st scope target v.text (type_of ctx scope value) (fun st inner -> expr ctx st inner body)
  | EListComp (_, element, clauses, _) -> comprehension ctx st scope e element clauses
  | ETry (i, _, _) | ECoalesce (i, _, _, _) ->
      (* lower_try.ml makes both a `match` before elaborate.ml, so no
         backend is ever given one. *)
      raise (Invalid_argument (Printf.sprintf "%s:%d:%d: '?' or '??' reached %s" i.file i.row1 i.col1 "the Java backend"))

and exprs ctx st scope es =
  List.fold_left
    (fun (out, st) e ->
      let v, st = expr ctx st scope e in
      (out @ [ v ], st))
    ([], st) es

and arithmetic ctx st scope prec op l r =
  let a, st = expr ctx st scope l in
  let b, st = expr ctx st scope r in
  (binary prec op a b, st)

and comparison ctx st scope op l r =
  let a, st = expr ctx st scope l in
  let b, st = expr ctx st scope r in
  match type_of ctx scope l with
  | TChar _ -> (binary p_rel op (char_code a) (char_code b), st)
  | _ -> (binary p_rel op a b, st)

(** A name read as a value. ctx -> state -> scope -> expr -> string ->
    (jexpr, state) *)
and variable ctx st scope e name =
  let info = expr_info e in
  let b = lookup scope info name in
  match b.kind with
  | BMethod m -> (function_value ctx st scope e m, st)
  | BErased ->
      let t, ctx = match type_of ctx scope e with TForall (_, _, body, _) -> (body, { ctx with erase = true }) | t -> (t, ctx) in
      (atom ~boxed:true (Printf.sprintf "((%s) (Object) %s)" (jt ctx ~boxed:true t) b.value.text), st)
  | _ -> (b.value, st)

(** A def used as a value: a lambda calling its method, of the interface
    its type at this use says. ctx -> state -> scope -> expr -> meth ->
    jexpr *)
and function_value ctx st scope e m =
  let t = type_of ctx scope e in
  let _, ps, _ = function_parts (match t with TFunction _ | TForall _ -> t | _ -> m.mtype) in
  let params = List.mapi (fun i _ -> Printf.sprintf "p$%d" (i + 1)) ps in
  let args = String.concat ", " params in
  let call =
    if m.lifted then Printf.sprintf "%s(%s%s)" m.jname (capture_args m.jname (params <> [])) args
    else Printf.sprintf "%s(%s)" m.jname args
  in
  let head = match params with [ p ] -> p | ps -> "(" ^ String.concat ", " ps ^ ")" in
  ignore st;
  if m.void then mk p_lambda (Printf.sprintf "%s -> { %s; return null; }" head call)
  else mk p_lambda (Printf.sprintf "%s -> %s" head call)

(** `m.field` of another module. ctx -> state -> scope -> expr -> string
    -> string -> (jexpr, state) *)
and qualified ctx st scope e alias field =
  match qualified_method ctx alias field with
  | Some m -> (function_value ctx st scope e m, st)
  | None ->
      let module_ = Option.value (List.assoc_opt alias ctx.modules) ~default:alias in
      let reached = Module.reached_module ctx.context.external_fields module_ field in
      (atom (Printf.sprintf "%s.%s" (module_class reached) (java_ident field)), st)

(** The method `alias.field` names, where it is a function.
    ctx -> string -> string -> meth? *)
and qualified_method ctx alias field =
  let module_ = Option.value (List.assoc_opt alias ctx.modules) ~default:alias in
  let sigmap = Option.value (List.assoc_opt module_ ctx.context.sigmaps) ~default:[] in
  match List.find_map (fun (n, t, _) -> if n = field then Some t else None) sigmap with
  | Some ((TFunction _ | TForall (_, _, TFunction _, _)) as t) ->
      let reached = Module.reached_module ctx.context.external_fields module_ field in
      let _, _, r = function_parts t in
      Some
        {
          jname = module_class reached ^ "." ^ java_ident field;
          lifted = false;
          void = is_unit r;
          mtype = t;
          external_ = reached <> module_ || List.mem module_ ctx.context.externals;
        }
  | _ -> None

(** A call. ctx -> state -> scope -> expr -> expr -> [expr] -> (jexpr, state) *)
and call ctx st scope e func args =
  let info = expr_info e in
  let meth =
    match func with
    | EVar (_, name, _) -> (
        match SMap.find_opt name scope.names with Some { kind = BMethod m; _ } -> Some m | _ -> None)
    | EQualified (_, alias, field, _) -> qualified_method ctx alias field
    | _ -> None
  in
  let result = type_of ctx scope e in
  match meth with
  | Some m ->
      let _, ps, r = function_parts m.mtype in
      (* The parameters as this call instantiates them, where the checker
         recorded that. *)
      let ps =
        match type_of ctx scope func with
        | (TFunction _ as t) when not (has_unknown t) ->
            let _, used, _ = function_parts t in
            if List.length used = List.length ps then used else ps
        | _ -> ps
      in
      (* Where the recorded parameters still name the definition's own
         variables, what this call makes them is read off its result and
         its arguments. *)
      let ps =
        if not (List.exists (fun p -> declared_vars p <> []) ps) || List.length ps <> List.length args then ps
        else
          let bound = matching [] r (type_of ctx scope e) in
          let bound =
            List.fold_left2
              (fun bound p a -> match p with TForall _ -> bound | p -> matching bound p (type_of ctx scope a))
              bound ps args
          in
          List.map (substitute bound) ps
      in
      let values, st = arguments ctx st scope m ps args in
      let texts = List.map (fun v -> v.text) values in
      let text =
        if m.lifted then Printf.sprintf "%s(%s%s)" m.jname (capture_args m.jname (texts <> [])) (String.concat ", " texts)
        else Printf.sprintf "%s(%s)" m.jname (String.concat ", " texts)
      in
      if m.void then (atom (Printf.sprintf "%s(() -> %s)" (rt "unit") text), st)
      else if has_unknown r then
        (* A nested def's type may hold its enclosing function's variable
           as one the checker left open: written Object there, and given
           back the type it has at this call. *)
        (atom ~boxed:true (Printf.sprintf "((%s) (Object) %s)" (jt ctx ~boxed:true result) text), st)
      else
        (* A result of a type variable is boxed whatever it is at this
           call. *)
        let boxed = match r with TVar _ -> true | _ -> false in
        (atom ~boxed text, st)
  | None ->
      let f, st = expr ctx st scope func in
      let ft = type_of ctx scope func in
      (* A lambda has no type of its own until something gives it one. *)
      let f = match func with ELambda _ -> atom (Printf.sprintf "((%s) %s)" (jt ctx ft) (at p_unary f)) | _ -> f in
      let ps = match ft with TFunction _ | TForall (_, _, TFunction _, _) -> (let _, ps, _ = function_parts ft in ps) | _ -> List.map (fun _ -> TUnknown (info, 0)) args in
      let values, st =
        List.fold_left2
          (fun (out, st) a p ->
            let v, st = poly_argument ctx st scope a p in
            (* The value's interface writes its variables Object, so an
               argument it takes as a PykArray<Object> -- an array
               of Ints, here -- is cast through Object to that. *)
            let erased =
              match func with
              | EVar (_, name, _) -> (
                  match SMap.find_opt name scope.names with Some { kind = BErased; _ } -> true | _ -> false)
              | _ -> false
            in
            let v =
              match (ft, p) with
              | TForall _, (TFunction _ | TList _ | TCon _ | TTuple _) when erased && v.prec <> p_lambda ->
                  let want = jt { ctx with erase = true } ~boxed:true p in
                  if String.contains want '<' && want <> jt ctx ~boxed:true (type_of ctx scope a) then
                    atom ~boxed:true (Printf.sprintf "((%s) (Object) %s)" want (at p_unary v))
                  else v
              | _ -> v
            in
            (out @ [ v ], st))
          ([], st) args
          (if List.length ps = List.length args then ps else List.map (fun _ -> TUnknown (info, 0)) args)
      in
      ignore result;
      ( atom ~boxed:true
          (Printf.sprintf "%s.%s(%s)" (at p_atom f) (apply_method (List.length args))
             (String.concat ", " (List.map (fun v -> v.text) values))),
        st )

(** The arguments of a call to a method, each as its parameter wants it:
    a polymorphic one in its interface, a callback for the host as the
    host's own interface. ctx -> state -> scope -> meth -> [typ] ->
    [expr] -> ([jexpr], state) *)
and arguments ctx st scope m ps args =
  List.fold_left
    (fun (out, st) (i, a) ->
      let p = List.nth_opt ps i in
      let v, st =
        match p with
        | Some (TFunction (_, fps, fr, _, _, _, _)) when m.external_ -> callback ctx st scope a fps fr
        | Some p -> poly_argument ctx st scope a p
        | None -> expr ctx st scope a
      in
      (* A lambda handed to a generic method has no type Java can infer
         where nothing else fixes the method's variables -- its result
         called at once, `twice(n -> n * 3).apply(2)`, makes them Object
         -- so it is cast to the type it has at this call. *)
      let v =
        match m.mtype with
        | TForall _ -> typed_value ctx (type_of ctx scope a) v
        | _ -> v
      in
      (out @ [ v ], st))
    ([], st)
    (List.mapi (fun i a -> (i, a)) args)

(** A function value handed to the host, which takes java.util.function's
    own interfaces: `Runnable` and `Consumer` for one answering unit.
    ctx -> state -> scope -> expr -> [typ] -> typ -> (jexpr, state) *)
and callback ctx st scope a ps r =
  let params = List.mapi (fun i _ -> Printf.sprintf "c$%d" (i + 1)) ps in
  let head = match params with [ p ] -> p | ps -> "(" ^ String.concat ", " ps ^ ")" in
  match a with
  | EVar (_, name, _) when (match SMap.find_opt name scope.names with Some { kind = BMethod _; _ } -> true | _ -> false) -> (
      match SMap.find_opt name scope.names with
      | Some { kind = BMethod m; _ } ->
          let call =
            if m.lifted then Printf.sprintf "%s(%s%s)" m.jname (capture_args m.jname (params <> [])) (String.concat ", " params)
            else Printf.sprintf "%s(%s)" m.jname (String.concat ", " params)
          in
          (mk p_lambda (Printf.sprintf "%s -> %s" head call), st)
      | _ -> expr ctx st scope a)
  | ELambda (_, lparams, body, _) when is_unit r ->
      (* The host's interface answers nothing, so neither does the
         lambda. *)
      let names, inner, st =
        List.fold_left2
          (fun (names, inner, st) (Param (_, n, _, _, _)) pt ->
            let jname, st = fresh st n in
            (names @ [ jname ], bind_value inner n { value = atom ~boxed:true jname; kind = BLocal; btype = pt; jname_ = jname }, st))
          ([], scope, st) lparams
          (if List.length ps = List.length lparams then ps else List.map (fun _ -> TUnknown (no_info, 0)) lparams)
      in
      let head = match names with [ n ] -> n | ns -> "(" ^ String.concat ", " ns ^ ")" in
      let body_stmts, st = effect_of ctx st inner body in
      (mk p_lambda (Printf.sprintf "%s -> { %s }" head (flat body_stmts)), st)
  | ELambda _ -> expr ctx st scope a
  | _ ->
      let v, st = expr ctx st scope a in
      (atom (Printf.sprintf "%s::%s" (at p_atom v) (apply_method (List.length ps))), st)

(** An argument for a parameter of type p: wrapped in its interface where
    p is polymorphic. ctx -> state -> scope -> expr -> typ -> (jexpr, state) *)
and poly_argument ctx st scope a p =
  match p with
  | TForall _ -> poly_wrap ctx st scope a p
  | _ -> expr ctx st scope a

(** A polymorphic function handed to a parameter of type p: an object of
    p's interface whose one generic method calls it.
    ctx -> state -> scope -> expr -> typ -> (jexpr, state) *)
and poly_wrap ctx st scope a p =
  let ctx = { ctx with erase = false } in
  let info = expr_info a in
  let iface = poly_name p in
  let shaped, holes, count = poly_split p in
  let st = { st with polys = (if List.mem_assoc iface st.polys then st.polys else st.polys @ [ (iface, poly_declaration ctx p) ]) } in
  let st = List.fold_left need_type st holes in
  let hole_bound = List.mapi (fun i h -> (Printf.sprintf "h%d" i, h)) holes in
  let ps, r = match shaped with TFunction (_, ps, r, _, _, _, _) -> (ps, r) | _ -> unsupported info "a polymorphic parameter that is not a function" in
  let ps = List.map (substitute hole_bound) ps and r = substitute hole_bound r in
  let bvars = List.init count (fun i -> Printf.sprintf "B%d" i) in
  let params = List.mapi (fun i _ -> Printf.sprintf "q$%d" (i + 1)) ps in
  let typed = List.map2 (fun t n -> jt ctx ~boxed:true t ^ " " ^ n) ps params in
  let args = String.concat ", " params in
  let target =
    match a with
    | EVar (_, name, _) -> (
        match SMap.find_opt name scope.names with
        | Some { kind = BMethod m; _ } ->
            if m.lifted then Printf.sprintf "%s(%s%s)" m.jname (capture_args m.jname (params <> [])) args
            else Printf.sprintf "%s(%s)" m.jname args
        | Some b -> (
            match b.btype with
            | TForall _ when poly_name b.btype = iface -> ""
            | _ -> Printf.sprintf "%s.%s(%s)" (at p_atom b.value) (apply_method (List.length ps)) args)
        | None -> unsupported info (Printf.sprintf "'%s' is not a name this backend knows" name))
    | EQualified (_, alias, field, _) -> (
        match qualified_method ctx alias field with
        | Some m -> Printf.sprintf "%s(%s)" m.jname args
        | None -> unsupported info "a polymorphic argument that is not a function")
    | _ -> unsupported info "a polymorphic argument that is not a function's own name"
  in
  if target = "" then
    match a with EVar (_, name, _) -> ((lookup scope info name).value, st) | _ -> (null_expr, st)
  else
    let tparams = String.concat ", " bvars in
    let hole_args = if holes = [] then "" else "<" ^ targs ctx holes ^ ">" in
    ( atom
        (Printf.sprintf "new %s%s() { public <%s> %s apply(%s) { return %s; } }" (rt iface) hole_args tparams
           (jt ctx ~boxed:true r) (String.concat ", " typed) target),
      st )

(** The declaration of the runtime interface a polymorphic parameter type
    is passed as. ctx -> typ -> string *)
and poly_declaration ctx p =
  let ctx = { ctx with erase = false } in
  let iface = poly_name p in
  let shaped, holes, count = poly_split p in
  let ps, r = match shaped with TFunction (_, ps, r, _, _, _, _) -> (ps, r) | _ -> ([], shaped) in
  let plain = { ctx with class_names = StringSet.empty } in
  let hparams = List.mapi (fun i _ -> Printf.sprintf "H%d" i) holes in
  let bvars = List.init count (fun i -> Printf.sprintf "B%d" i) in
  Printf.sprintf "    public interface %s%s {\n        <%s> %s apply(%s);\n    }" iface
    (if hparams = [] then "" else "<" ^ String.concat ", " hparams ^ ">")
    (String.concat ", " bvars) (jt plain ~boxed:true r)
    (String.concat ", " (List.mapi (fun i t -> jt plain ~boxed:true t ^ Printf.sprintf " q$%d" (i + 1)) ps))

(** A builtin's call. ctx -> state -> scope -> expr -> string -> [expr]
    -> (jexpr, state) *)
and builtin ctx st scope e name args =
  let info = expr_info e in
  let values, st = exprs ctx st scope args in
  let arg_type i = type_of ctx scope (List.nth args i) in
  let one () = List.hd values in
  let helper h = atom (Printf.sprintf "%s(%s)" (rt h) (one ()).text) in
  match (name, values) with
  | "range", _ -> (atom (Printf.sprintf "%s(%s)" (rt "range") (String.concat ", " (List.map (fun v -> v.text) values))), st)
  | "len", [ v ] -> (
      match arg_type 0 with
      | TString _ -> (helper "len", st)
      | _ -> (atom (at p_atom v ^ ".size()"), st))
  | "string", [ v ] -> (printed ctx (arg_type 0) v, st)
  (* A DynArray's, a MutMap's and a view's own methods; one answering nothing
     answers a Void, as a call where a value is wanted must. *)
  | ("push" | "insert" | "get"), first :: rest ->
      let last = List.length rest - 1 in
      let element = item_type (arg_type 0) in
      let element = match table_parts (arg_type 0) with Some (_, value) -> value | None -> element in
      let rest = List.mapi (fun i v -> if i = last then typed_value ctx element v else v) rest in
      (method_call first name rest, st)
  | "has", [ d; k ] -> (atom (Printf.sprintf "%s.has(%s)" (at p_atom d) k.text), st)
  | ("pop" | "remove" | "clear" | "view" | "discard" | "keys" | "values"), first :: rest ->
      (method_call first name rest, st)
  | "items", [ d ] -> (method_call d name [], need_tuple st 2)
  | "panic", [ m ] ->
      (* Never answers: a generic method that throws, told the type
         wanted where the checker settled it to one without variables,
         which a statement's may be out of scope. *)
      let t = type_of ctx scope e in
      let explicit = if settled ctx t && type_vars t = [] && not (is_unit t) then "<" ^ jt ctx ~boxed:true t ^ ">" else "" in
      (atom ~boxed:true (Printf.sprintf "%s.%spanic(%s)" runtime_class explicit m.text), st)
  | "copy_into", [ dst; src ] -> (atom (Printf.sprintf "%s(%s, %s)" (rt "copyInto") dst.text src.text), st)
  | ("copy" | "deepcopy"), [ v ] -> (atom (Printf.sprintf "%s(%s)" (rt name) v.text), st)
  | "same", [ a; b ] ->
      (* Two arrays, or two mutable structs, are the same when they are one
         object. *)
      (binary p_eq "==" (mk p_unary ("(Object) " ^ at p_unary a)) (mk p_unary ("(Object) " ^ at p_unary b)), st)
  | "int", [ v ] -> (
      match arg_type 0 with
      | TInt _ -> (v, st)
      | TFloat _ -> (helper "truncate", st)
      | TBool _ -> (mk p_cond (Printf.sprintf "%s ? 1 : 0" (at (p_cond + 1) v)), st)
      | TString _ -> (helper "intOfString", st)
      | TChar _ -> (char_code v, st)
      | _ -> unsupported info "`int` of this type")
  | "float", [ v ] -> (
      match arg_type 0 with
      | TFloat _ -> (v, st)
      | TInt _ -> (mk p_unary (Printf.sprintf "(double) %s" (at p_unary (unboxed ctx (TInt (info, 0)) v))), st)
      | TBool _ -> (mk p_cond (Printf.sprintf "%s ? 1.0 : 0.0" (at (p_cond + 1) v)), st)
      | TString _ -> (helper "floatOfString", st)
      | TChar _ -> (mk p_unary (Printf.sprintf "(double) %s" (at p_unary (char_code v))), st)
      | _ -> unsupported info "`float` of this type")
  | "bool", [ v ] -> (
      match arg_type 0 with
      | TBool _ -> (v, st)
      | TInt _ -> (equal ctx (TInt (info, 0)) v (atom "1"), st)
      | TFloat _ -> (equal ctx (TFloat (info, 0)) v (atom "1.0"), st)
      | TString _ -> (atom (Printf.sprintf "%s.equals(%s)" (quote "true") v.text), st)
      | TChar _ -> (binary p_eq "!=" (char_code v) (atom "0"), st)
      | _ -> unsupported info "`bool` of this type")
  | "char", [ v ] -> (
      match arg_type 0 with
      | TChar _ -> (v, st)
      | TInt _ -> (helper "charOfInt", st)
      | TString _ -> (helper "charOfString", st)
      | _ -> unsupported info "`char` of this type")
  | _ -> unsupported info (Printf.sprintf "the builtin `%s` with these arguments" name)

(** `&place`: a pointer to a `var`'s cell, to an array's or a view's
    element (its index checked now), or to a mutable struct's field; `&*p`
    is p. The pointed-at type is given where Java cannot infer it.
    ctx -> state -> scope -> expr -> info -> expr -> (jexpr, state) *)
and address ctx st scope e info place =
  let explicit =
    match ptr_target (type_of ctx scope e) with
    | Some t when settled ctx t -> "<" ^ jt ctx ~boxed:true t ^ ">"
    | _ -> ""
  in
  match place with
  | EDeref (_, p, _) -> expr ctx st scope p
  | EVar (_, name, _) -> (
      let b = lookup scope info name in
      match b.kind with
      | BCell ->
          let cell = String.sub b.value.text 0 (String.length b.value.text - 3) in
          (atom (Printf.sprintf "%s.%spointer(%s, 0)" runtime_class explicit cell), st)
      | _ -> unsupported info (Printf.sprintf "the address of '%s', which is not held in a cell" name))
  | EIndex (_, owner, index, _) ->
      let o, st = expr ctx st scope owner in
      let i, st = expr ctx st scope index in
      (method_call o "pointer" [ i ], st)
  | EField (_, owner, field, _) ->
      let o, st = expr ctx st scope owner in
      let slot =
        match datatype_of ctx info (type_of ctx scope owner) with
        | Datatype (_, _, [ (_, fields) ], _), _ ->
            let rec find i = function
              | (label, _) :: rest -> if label = Some field then i else find (i + 1) rest
              | [] -> unsupported info (Printf.sprintf "no field %s" field)
            in
            find 0 fields
        | _ -> unsupported info "the address of a field of a value that is no mutable struct"
      in
      (atom (Printf.sprintf "%s.%spointer(%s, %d)" runtime_class explicit o.text slot), st)
  | _ -> unsupported info "the address of this expression"

(** The class an expression's object is, where it is one: its type's.
    ctx -> scope -> expr -> string? *)
and class_of ctx scope e =
  match type_of ctx scope e with
  | TCon (_, name, _, _) when Classes.find ctx.classes name <> None -> Some name
  | _ -> None

(** A method call's value: boxed where the method answers a type
    variable, and a unit where it answers nothing, as a static method's
    is. ctx -> scope -> expr -> string? -> string -> string -> state ->
    (jexpr, state) *)
and object_result ctx scope e cls name text st =
  let t = type_of ctx scope e in
  if is_unit t then (atom (Printf.sprintf "%s(() -> %s)" (rt "unit") text), st)
  else
    let declared =
      match cls with
      | Some c -> (
          match Classes.declaring ctx.classes c name with
          | Some owner -> (
              match Classes.own_method ctx.classes owner name with
              | Some m -> IntMap.find_opt m.Classes.m_sym ctx.tmap
              | None -> None)
          | None -> None)
      | None -> None
    in
    let boxed = match declared with Some (TFunction (_, _, TVar _, _, _, _, _)) -> true | _ -> false in
    (atom ~boxed text, st)

(** `receiver.name(args)`, its result boxed as a generic method's is.
    jexpr -> string -> [jexpr] -> jexpr *)
and method_call receiver name args =
  atom ~boxed:true
    (Printf.sprintf "%s.%s(%s)" (at p_atom receiver) name (String.concat ", " (List.map (fun (v : jexpr) -> v.text) args)))

(** A call making an array, a DynArray or a MutMap -- `list__array`,
    `fill__array`, `init__array_init` or `unfold__array_init`, the members
    of the builtin `array`, `empty__dynarray` or `list__dynarray`, `dynarray`'s, and
    `empty__mutmap` or `list__mutmap`, `mutmap`'s, and `empty__map` or
    `list__map`, `map`'s -- as the runtime's factory
    for it. The element type (a MutMap's key and value types) is
    given explicitly where the checker settled it, which also gives a
    lambda argument its interface; a lambda is cast to its own type
    besides, for where Java has to infer.
    ctx -> state -> scope -> expr -> string -> [expr] -> (jexpr, state) *)
and make_array ctx st scope e name args =
  let info = expr_info e in
  let values, st = exprs ctx st scope args in
  let values = List.map2 (fun a v -> typed_value ctx (type_of ctx scope a) v) args values in
  let factory =
    match name with
    | "list__array" -> "arrayOfList"
    | "fill__array" -> "arrayFill"
    | "init__array_init" -> "arrayInit"
    | "unfold__array_init" -> "arrayUnfold"
    | "empty__dynarray" -> "dynarrayEmpty"
    | "list__dynarray" -> "dynarrayOfList"
    | "empty__mutmap" -> "mutmapEmpty"
    | "list__mutmap" -> "mutmapOfList"
    | "empty__map" -> "mapEmpty"
    | "list__map" -> "mapOfList"
    | _ -> unsupported info (Printf.sprintf "the builtin `%s`" name)
  in
  let t = type_of ctx scope e in
  let st = need_type st t in
  let st = if List.mem name [ "unfold__array_init"; "list__mutmap"; "list__map" ] then need_tuple st 2 else st in
  let explicit =
    match (Option.map snd (store_of t), table_parts t) with
    | _, Some (k, v) when settled ctx k && settled ctx v -> Printf.sprintf "<%s, %s>" (jt ctx ~boxed:true k) (jt ctx ~boxed:true v)
    | Some el, _ when settled ctx el ->
        if name = "unfold__array_init" then
          match List.map (type_of ctx scope) args with
          | [ _; seed; _ ] when settled ctx seed -> Printf.sprintf "<%s, %s>" (jt ctx ~boxed:true el) (jt ctx ~boxed:true seed)
          | _ -> ""
        else "<" ^ jt ctx ~boxed:true el ^ ">"
    | _ -> ""
  in
  ( atom
      (Printf.sprintf "%s.%s%s(%s)" runtime_class explicit factory
         (String.concat ", " (List.map (fun v -> v.text) values))),
    st )

(** v, a value of type t, as an expression Java knows the type of: a
    lambda cast to its interface, everything else as it is.
    ctx -> typ -> jexpr -> jexpr *)
and typed_value ctx t v =
  if v.prec = p_lambda && settled ctx t then
    atom (Printf.sprintf "((%s) %s)" (jt ctx t) (at p_unary v))
  else v

(** Whether a type is one Java can be told: nothing in it left open, and
    no variable where the top level erases them.
    ctx -> typ -> bool *)
and settled ctx t =
  (not (has_unknown t))
  && List.for_all (fun v -> String.length v > 0 && v.[0] <> '?' && v.[0] <> '_') (type_vars t)
  && not (ctx.erase && type_vars t <> [])

(** The line a print writes: its arguments' texts, a space between.
    Every argument is worked out before any is written, so a call among
    them that changes an array or a mutable struct an earlier one holds is
    seen in what is printed: where that can happen, the arguments go to
    the runtime's `line`, which Java hands them evaluated.
    ctx -> state -> scope -> [expr] -> (jexpr, state) *)
and print_text ctx st scope args =
  let values, st = exprs ctx st scope args in
  let texts = List.map2 (fun a v -> printed ctx (type_of ctx scope a) v) args values in
  (* A value that cannot change once made: written at once, it reads the
     same as written last. *)
  let rec fixed t =
    match t with
    | TInt _ | TFloat _ | TBool _ | TString _ | TChar _ -> true
    | TList (_, e, _) -> fixed e
    | TTuple (_, es, _) -> List.for_all fixed es
    | _ -> false
  in
  let calls a = Walk.exists (function Walk.NExpr (ECall _) -> true | _ -> false) (Walk.NExpr a) in
  let rec racing = function
    | a :: rest -> ((not (fixed (type_of ctx scope a))) && List.exists calls rest) || racing rest
    | [] -> false
  in
  match texts with
  | [] -> (atom (quote ""), st)
  | [ one ] -> (one, st)
  | _ when racing args -> (atom (Printf.sprintf "%s(%s)" (rt "line") (String.concat ", " (List.map (fun v -> v.text) values))), st)
  | first :: rest ->
      (List.fold_left (fun acc t -> binary p_add "+" (binary p_add "+" acc (atom (quote " "))) t) first rest, st)

(** `(x, y) => e` as a Java lambda. ctx -> state -> scope -> expr ->
    [param] -> expr -> (jexpr, state) *)
and lambda ctx st scope e params body =
  let t = type_of ctx scope e in
  let _, ps, r = function_parts t in
  let ps = if List.length ps = List.length params then ps else List.map (fun _ -> TUnknown (expr_info e, 0)) params in
  let names, inner, st =
    List.fold_left2
      (fun (names, inner, st) (Param (_, n, _, _, _)) pt ->
        let jname, st = fresh st n in
        (names @ [ jname ], bind_value inner n { value = atom ~boxed:true jname; kind = BLocal; btype = pt; jname_ = jname }, st))
      ([], scope, st) params ps
  in
  let head = match names with [ n ] -> n | ns -> "(" ^ String.concat ", " ns ^ ")" in
  if is_unit r then
    let stmts, st = effect_of ctx st inner body in
    (mk p_lambda (Printf.sprintf "%s -> { %s return null; }" head (flat stmts)), st)
  else
    let v, st = expr ctx st inner body in
    (mk p_lambda (Printf.sprintf "%s -> %s" head v.text), st)

(** An expression evaluated for its effect_of alone, as statements.
    ctx -> state -> scope -> expr -> ([jstmt], state) *)
and effect_of ctx st scope e =
  match e with
  | ETuple (_, [], _) -> ([], st)
  | EIf (_, c, a, b, _) ->
      (* An `if` evaluated for its effect is an if statement, so neither
         branch is a lambda reading the method's variables. *)
      let cv, st = expr ctx st scope c in
      let thens, st = effect_of ctx st scope a in
      let elses, st = effect_of ctx st scope b in
      ([ JIf (cv.text, thens, if elses = [] then None else Some elses) ], st)
  | ECall (_, EVar (_, name, callee), args, _)
    when Builtin.crosses_host name && not (IntMap.mem callee ctx.tmap) ->
      let line, st = print_text ctx st scope (arg_exprs args) in
      ( [ JLine
            (Printf.sprintf "System.%s.%s(%s);"
               (if Builtin.writes_error name then "err" else "out")
               (if Builtin.ends_line name then "println" else "print")
               (if args = [] && Builtin.ends_line name then "" else line.text)) ],
        st )
  | ECall (_, EVar (_, name, _), _, _)
    when List.mem name [ "push"; "pop"; "insert"; "remove"; "clear"; "discard"; "copy_into" ] && not (SMap.mem name scope.names) ->
      (* A builtin changing a store or a MutMap: its method call is the
         statement. *)
      let v, st = expr ctx st scope e in
      ([ JLine (v.text ^ ";") ], st)
  | EMethod _ | ESuper _ | ECall (_, _, _, _) when (match e with ECall (_, EVar (_, n, _), _, _) -> not (List.mem n Builtin.pure_names && not (SMap.mem n scope.names)) | _ -> true) -> (
      let v, st = expr ctx st scope e in
      (* A call to a method answering nothing is the statement itself. *)
      let prefix = rt "unit" ^ "(() -> " in
      if String.length v.text > String.length prefix && String.sub v.text 0 (String.length prefix) = prefix then
        ([ JLine (String.sub v.text (String.length prefix) (String.length v.text - String.length prefix - 1) ^ ";") ], st)
      else ([ JLine (v.text ^ ";") ], st))
  | e ->
      if
        Walk.exists (fun n -> match n with Walk.NExpr (ECall _) -> true | _ -> false) (Walk.NExpr e)
      then
        let v, st = expr ctx st scope e in
        ([ JLine (Printf.sprintf "%s(%s);" (rt "ignore") v.text) ], st)
      else ([], st)

(** `[e for p in xs if c]`: each `for` a flatMap over its sequence, its
    pattern's test and every `if` after it deciding whether a turn gives
    anything. ctx -> state -> scope -> expr -> expr -> [comp_clause] ->
    (jexpr, state) *)
and comprehension ctx st scope e element clauses =
  let t = type_of ctx scope e in
  let st = need_type st t in
  let empty = Printf.sprintf "%s.empty()" runtime_class in
  let rec build st scope clauses =
    match clauses with
    | [] ->
        let v, st = expr ctx st scope element in
        (Printf.sprintf "%s.single(%s)" runtime_class v.text, st)
    | CompFor (_, p, sequence, _) :: rest ->
        let seq, st = expr ctx st scope sequence in
        let seq_t = type_of ctx scope sequence in
        let seq = listed seq_t seq in
        let element_t = item_type seq_t in
        let item, st = temp st "i" in
        let conds, binds, st = pattern ctx st p (atom ~boxed:true item) element_t true in
        let decls, inner, st = bind_all ctx st scope binds in
        let guards, rest = take_ifs rest in
        let guard_texts, st =
          List.fold_left
            (fun (out, st) g ->
              let v, st = expr ctx st inner g in
              (out @ [ v ], st))
            ([], st) guards
        in
        let body, st = build st inner rest in
        let inner_stmts =
          decls
          @ [ (if guard_texts = [] then JReturn (Some body)
               else JIf ((conjunction guard_texts).text, [ JReturn (Some body) ], None)) ]
        in
        let block =
          if conds = [] then inner_stmts else [ JIf ((conjunction conds).text, inner_stmts, None) ]
        in
        let block = reachable (block @ [ JReturn (Some empty) ]) in
        ( Printf.sprintf "%s.flatMap(%s, %s -> { %s })" runtime_class seq.text item (flat block),
          st )
    | CompIf (_, c, _) :: rest ->
        let v, st = expr ctx st scope c in
        let body, st = build st scope rest in
        (Printf.sprintf "(%s ? %s : %s)" (at (p_cond + 1) v) body empty, st)
  in
  let text, st = build st scope clauses in
  (atom text, st)

and take_ifs clauses =
  match clauses with
  | CompIf (_, c, _) :: rest ->
      let more, rest = take_ifs rest in
      (c :: more, rest)
  | rest -> ([], rest)

(** Statements on one line, for a lambda's body. [jstmt] -> string *)
and flat stmts = String.concat " " (List.map flat_stmt stmts)

and flat_stmt s =
  match s with
  | JLine l -> l
  | JIf (c, t, None) -> Printf.sprintf "if (%s) { %s }" c (flat t)
  | JIf (c, t, Some e) -> Printf.sprintf "if (%s) { %s } else { %s }" c (flat t) (flat e)
  | JReturn None -> "return;"
  | JReturn (Some v) -> Printf.sprintf "return %s;" v
  | JThrow -> "throw new IllegalStateException();"
  | JBlock (None, b) -> "{ " ^ flat b ^ " }"
  | JBlock (Some l, b) -> l ^ ": { " ^ flat b ^ " }"
  | JWhile (l, c, b) -> Printf.sprintf "%s: while (%s) { %s }" l (Option.value c ~default:"true") (flat b)
  | JFor (l, h, b) -> Printf.sprintf "%s: for (%s) { %s }" l h (flat b)
  | JSwitch (sel, arms) ->
      Printf.sprintf "switch (%s) { %s }" sel
        (String.concat " " (List.map (fun (lab, b) -> Printf.sprintf "%s -> { %s }" lab (flat b)) arms))
  | JBreak None -> "break;"
  | JBreak (Some l) -> "break " ^ l ^ ";"
  | JContinue -> "continue;"

(* --- statements --- *)

(* What becomes of the value a block ends in. *)
type finish =
  | Return (* a method's: `return v;` *)
  | ReturnVoid (* a method answering nothing *)
  | Assign of string (* a value-form binding's local *)
  | Discard (* a block whose value nobody reads *)
  | Turn of loopinfo (* the next turn of a loop *)

(** The statements a block's last value is finished with.
    ctx -> state -> finish -> typ -> jexpr -> ([jstmt], state) *)
let finished ctx st fin t v =
  ignore ctx;
  match fin with
  | Return -> ([ JReturn (Some v.text) ], st)
  | ReturnVoid | Discard -> ([], st)
  | Assign name -> ([ JLine (Printf.sprintf "%s = %s;" name v.text) ], st)
  | Turn l -> (
      match l.slots with
      | [] -> ([], st)
      | [ (name, _) ] -> ([ JLine (Printf.sprintf "%s = %s;" name v.text) ], st)
      | slots ->
          let held, st = temp st "next" in
          let decl = JLine (Printf.sprintf "final %s %s = %s;" (jt ctx t) held v.text) in
          ( decl
            :: List.mapi
                 (fun i (name, _) -> JLine (Printf.sprintf "%s = %s;" name (tuple_get ctx (atom held) i).text))
                 slots,
            st ))

(** A sequence of statements, each `def` in it declared first.
    ctx -> state -> scope -> [stmt] -> ([jstmt], scope, state) *)
let rec stmts ctx st scope statements =
  let scope = { scope with block = statements } in
  let scope, st = declare_defs ctx st scope statements in
  let out, scope, st =
    List.fold_left
      (fun (out, scope, st) s ->
        let translated, scope, st = stmt ctx st scope s in
        (out @ translated, scope, st))
      ([], scope, st) statements
  in
  (reachable out, scope, st)

(** A block whose last statement's value is finished by fin.
    ctx -> state -> scope -> finish -> [stmt] -> ([jstmt], state) *)
and tail_block ctx st scope fin statements =
  match statements with
  | [] -> finished ctx st fin (TTuple (no_info, [], 0)) null_expr |> fun (s, st) -> (s, st)
  | _ ->
      let scope = { scope with block = statements } in
      let scope, st = declare_defs ctx st scope statements in
      let count = List.length statements in
      let front = List.filteri (fun i _ -> i < count - 1) statements in
      let out, scope, st =
        List.fold_left
          (fun (out, scope, st) s ->
            let translated, scope, st = stmt ctx st scope s in
            (out @ translated, scope, st))
          ([], scope, st) front
      in
      let last, st = tail ctx st scope fin (List.nth statements (count - 1)) in
      (reachable (out @ last), st)

(** The last statement of a block, its value finished by fin.
    ctx -> state -> scope -> finish -> stmt -> ([jstmt], state) *)
and tail ctx st scope fin s =
  match s with
  | SExprStmt (_, e, _) -> (
      let t = type_of ctx scope e in
      match fin with
      | ReturnVoid | Discard | Turn { slots = []; _ } -> effect_then ctx st scope e []
      | _ when is_unit t ->
          let after, st = finished ctx st fin t null_expr in
          effect_then ctx st scope e after
      | _ ->
          let v, st = expr ctx st scope e in
          finished ctx st fin t v)
  | SIf (_, c, then_body, else_body, _) -> (
      let cond, st = expr ctx st scope c in
      match else_body with
      | Some else_body ->
          let t_stmts, st = tail_block ctx st scope fin then_body in
          let e_stmts, st = tail_block ctx st scope fin else_body in
          ([ JIf (cond.text, t_stmts, Some e_stmts) ], st)
      | None ->
          (* No `else`: the statement supplies unit whichever way it
             goes. *)
          let plain, _, st = stmts ctx st scope then_body in
          let after, st = finished ctx st fin (TTuple (no_info, [], 0)) null_expr in
          (JIf (cond.text, plain, None) :: after, st))
  | SMatch (_, subject, cases, _) -> match_stmt ctx st scope subject cases fin
  | SLoop _ -> (
      let loop_stmts, value, t, st = loop ctx st scope s in
      let rest, st =
        match (value, fin) with
        | _, (ReturnVoid | Discard) -> ([], st)
        | Some v, _ -> finished ctx st fin t v
        | None, _ -> finished ctx st fin (TTuple (no_info, [], 0)) null_expr
      in
      if block_completes loop_stmts then (loop_stmts @ rest, st) else (loop_stmts, st))
  | SReturn _ | SReturnStmt _ | SBreak _ | SContinue _ ->
      let translated, _, st = stmt ctx st scope s in
      (translated, st)
  | s -> (
      let translated, _, st = stmt ctx st scope s in
      match fin with
      | Return | Assign _ | Turn _ ->
          let unit_fin, st = finished ctx st fin (TTuple (no_info, [], 0)) null_expr in
          (translated @ unit_fin, st)
      | _ -> (translated, st))

and effect_then ctx st scope e after =
  let s, st = effect_of ctx st scope e in
  (s @ after, st)

(** Translates one statement. ctx -> state -> scope -> stmt ->
    ([jstmt], scope, state) *)
and stmt ctx st scope s =
  match s with
  | SLet (_, target, e, _, _, _, _) ->
      let v, st = expr ctx st scope e in
      let t = type_of ctx scope e in
      destructure ctx st scope target v t
  | SLetStmt (_, target, inner, _, _, _) -> (
      let t =
        match IntMap.find_opt (stmt_sym s) ctx.tmap with
        | Some t -> t
        | None -> (match inner with SLoop _ -> TUnknown (no_info, 0) | _ -> TUnknown (no_info, 0))
      in
      match inner with
      | SLoop _ ->
          let loop_stmts, value, lt, st = loop ctx st scope inner in
          let v = Option.value value ~default:null_expr in
          let decls, scope, st = destructure ctx st scope target v (match t with TUnknown _ -> lt | t -> t) in
          (loop_stmts @ decls, scope, st)
      | _ -> (
          let t = match t with TUnknown _ -> target_type ctx scope target | t -> t in
          match target with
          | TargetName (_, name, _) ->
              let jname, st = fresh st name in
              let st = note_local st jname (jt ctx t) in
              let body, st = tail ctx st scope (Assign jname) inner in
              let scope =
                bind_value scope name { value = atom jname; kind = BLocal; btype = t; jname_ = jname }
              in
              (JLine (Printf.sprintf "final %s %s;" (jt ctx t) jname) :: body, scope, st)
          | target ->
              let held, st = temp st "v" in
              let body, st = tail ctx st scope (Assign held) inner in
              let decls, scope, st = destructure ctx st scope target (atom held) t in
              ((JLine (Printf.sprintf "final %s %s;" (jt ctx t) held) :: body) @ decls, scope, st)))
  | SVar (_, name, e, _, _) ->
      let v, st = expr ctx st scope e in
      let t = type_of ctx scope e in
      let jname, st = fresh st name in
      if StringSet.mem name scope.cells then
        (* A cell a pointer may point into holds the boxed type. *)
        let boxed = StringSet.mem name ctx.addressed in
        let cell_type = jt ctx ~boxed t in
        let st = note_local st jname (cell_type ^ "[]") in
        let created =
          if String.contains cell_type '<' then Printf.sprintf "%s.cell(%s)" runtime_class v.text
          else Printf.sprintf "{ %s }" v.text
        in
        ( [ JLine (Printf.sprintf "final %s[] %s = %s;" cell_type jname created) ],
          bind_value scope name { value = atom ~boxed (jname ^ "[0]"); kind = BCell; btype = t; jname_ = jname },
          st )
      else
        let st = note_local st jname (jt ctx t) in
        ( [ JLine (Printf.sprintf "%s %s = %s;" (jt ctx t) jname v.text) ],
          bind_value scope name { value = atom jname; kind = BMutable; btype = t; jname_ = jname },
          st )
  | SMutateTuple _ -> after_desugar "target_java"
  | SSetDeref (_, pointer, value, _) ->
      (* `*p := v`: Java works out the pointer, then the value, then
         writes. *)
      let p, st = expr ctx st scope pointer in
      let v, st = expr ctx st scope value in
      let v = match ptr_target (type_of ctx scope pointer) with Some t -> typed_value ctx t v | None -> v in
      ([ JLine (Printf.sprintf "%s.set(%s);" (at p_atom p) v.text) ], scope, st)
  | SSetField (info, owner, field, value, _) ->
      (* `owner.field := value` as Java's own field assignment, which
         works out the owner first, then the value, and writes into the
         object the owner was. *)
      let o, st = expr ctx st scope owner in
      let v, st = expr ctx st scope value in
      let t = type_of ctx scope owner in
      let name = field_name (Some field) 0 in
      let v =
        match t with
        | TCon (_, c, _, _) when Classes.find ctx.classes c <> None -> typed_value ctx (type_of ctx scope value) v
        | _ ->
        match datatype_of ctx info t with
        | Datatype (_, _, [ (ctor, _) ], _), _ -> (
            match List.assoc_opt name (ctor_fields ctx info t ctor) with Some ft -> typed_value ctx ft v | None -> v)
        | _ -> v
      in
      ([ JLine (Printf.sprintf "%s = %s;" (struct_field o name).text v.text) ], scope, st)
  | SSetIndex (_, owner, index, value, _) when Typesystem.mutmap_parts (type_of ctx scope owner) <> None ->
      (* `d[k] := v`: Java works out the MutMap, then the key, then the
         value, and only then calls `put` -- Pyking's order, with nothing
         to check first. *)
      let o, st = expr ctx st scope owner in
      let k, st = expr ctx st scope index in
      let v, st = expr ctx st scope value in
      let v = typed_value ctx (snd (Option.get (Typesystem.mutmap_parts (type_of ctx scope owner)))) v in
      ([ JLine (Printf.sprintf "%s.put(%s, %s);" (at p_atom o) k.text v.text) ], scope, st)
  | SSetIndex (_, owner, index, value, _) ->
      (* `owner[index] := value`: the store and the index held first, the
         index checked, and only then the value worked out and written --
         into the store held, whatever the value rebinds, and checked
         again there, since working the value out may have shrunk a DynArray.
         Java's own `a[i] = v` would work v out before it checks. *)
      let kind, element =
        match store_of (type_of ctx scope owner) with
        | Some (kind, el) -> (kind, el)
        | None -> (SArray, type_of ctx scope value)
      in
      let o, st = expr ctx st scope owner in
      let i, st = expr ctx st scope index in
      let held, st = temp st (match kind with SArray -> "array" | SDynArray -> "dynarray" | SView -> "view") in
      let place, st = temp st "index" in
      let v, st = expr ctx st scope value in
      let v = typed_value ctx element v in
      ( [
          JLine (Printf.sprintf "final %s.%s<?> %s = %s;" runtime_class (store_class kind) held o.text);
          JLine (Printf.sprintf "final int %s = %s;" place i.text);
          JLine (Printf.sprintf "%s.check(%s);" held place);
          JLine (Printf.sprintf "%s.set(%s, %s);" held place v.text);
        ],
        scope,
        st )
  | SMutate (info, name, e, _) ->
      let v, st = expr ctx st scope e in
      let b = lookup scope info name in
      ([ JLine (Printf.sprintf "%s = %s;" b.value.text v.text) ], scope, st)
  | SReturn (_, e, _) ->
      let t = type_of ctx scope e in
      if is_unit t && current_void ctx st then
        let s, st = effect_of ctx st scope e in
        (s @ [ JReturn None ], scope, st)
      else
        let v, st = expr ctx st scope e in
        ([ JReturn (Some v.text) ], scope, st)
  | SReturnStmt (_, inner, _) ->
      let fin = if current_void ctx st then ReturnVoid else Return in
      let body, st = tail ctx st scope fin inner in
      let body = if fin = ReturnVoid && block_completes body then body @ [ JReturn None ] else body in
      (body, scope, st)
  | SExprStmt (_, e, _) ->
      let s, st = effect_of ctx st scope e in
      (s, scope, st)
  | SLoop _ ->
      let loop_stmts, _, _, st = loop ctx st scope s in
      (loop_stmts, scope, st)
  | SBreak (_, value, _) -> (
      (* The loop is worth what its locals hold, so a value written is
         put there first. *)
      let given, st = jump_value ctx st scope value in
      match List.rev scope.loops with
      | l :: _ when scope.in_switch -> (given @ [ JBreak (Some l.label) ], scope, st)
      | _ -> (given @ [ JBreak None ], scope, st))
  | SContinue (_, value, _) ->
      (* The next turn starts from those same locals. *)
      let given, st = jump_value ctx st scope value in
      (given @ [ JContinue ], scope, st)
  | SIf (_, c, then_body, else_body, _) ->
      let cond, st = expr ctx st scope c in
      let t_stmts, _, st = stmts ctx st scope then_body in
      let e_stmts, st =
        match else_body with
        | None -> (None, st)
        | Some b ->
            let e_stmts, _, st = stmts ctx st scope b in
            (Some e_stmts, st)
      in
      ([ JIf (cond.text, t_stmts, e_stmts) ], scope, st)
  | SMatch (_, subject, cases, _) ->
      let out, st = match_stmt ctx st scope subject cases Discard in
      (out, scope, st)
  | SFunctionDef _ ->
      let st = lift ctx st scope s in
      ([], scope, st)
  | SFunctionSig _ | SImport _ | SDatatype _ | SClass _ -> ([], scope, st)

(** Whether the method being translated answers nothing.
    ctx -> state -> bool *)
and current_void _ctx st = String.length st.current > 0 && st.current.[0] = '!'

(** The type an assignment target binds, from the names the checker
    recorded. ctx -> scope -> assign_target -> typ *)
and target_type ctx scope target =
  match target with
  | TargetName (i, _, sym) -> (
      match IntMap.find_opt sym ctx.tmap with Some t -> t | None -> TUnknown (i, 0))
  | TargetTuple (i, ts, _) -> TTuple (i, List.map (target_type ctx scope) ts, 0)

(** A target bound to v, a value of type t. ctx -> state -> scope ->
    assign_target -> jexpr -> typ -> ([jstmt], scope, state) *)
and destructure ctx st scope target v t =
  match target with
  | TargetName (_, name, _) ->
      let jname, scope, st = new_local ctx st scope name t in
      ([ declare ctx jname t v ], scope, st)
  | TargetTuple (_, targets, _) ->
      let held, st = temp st "t" in
      let st = need_type st t in
      let types = match t with TTuple (_, ts, _) -> ts | _ -> List.map (fun _ -> TUnknown (no_info, 0)) targets in
      let first = declare ctx held t v in
      let out, scope, st =
        List.fold_left
          (fun (out, scope, st) (i, (target, ty)) ->
            let s, scope, st = destructure ctx st scope target (tuple_get ctx (atom held) i) ty in
            (out @ s, scope, st))
          ([ first ], scope, st)
          (List.mapi (fun i x -> (i, x)) (List.combine targets types))
      in
      (out, scope, st)

(** A `match`, its every case's body finished by fin: an if/else chain on
    java8 and java17, a labelled block where a case has a guard, and a
    pattern switch on java21.
    ctx -> state -> scope -> expr -> [match_case] -> finish -> ([jstmt], state) *)
and match_stmt ctx st scope subject cases fin =
  let v, st = expr ctx st scope subject in
  let t = type_of ctx scope subject in
  let st = need_type st t in
  let held, st = temp st "s" in
  let boxed_type = if ctx.shape = Java21 then jt ctx ~boxed:true t else jt ctx t in
  let hold = JLine (Printf.sprintf "final %s %s = %s;" boxed_type held v.text) in
  let s = atom ~boxed:(ctx.shape = Java21) held in
  let objects = match t with TCon (_, n, _, _) -> Classes.find ctx.classes n <> None | _ -> false in
  match ctx.shape with
  | Java21 when not objects -> switch_stmt ctx st scope s t cases fin hold
  | _ ->
      let count = List.length cases in
      let guarded = List.exists (fun c -> case_guard c <> None) cases in
      let arm st i (MatchCase (_, p, guard, body, _)) =
        let last = i = count - 1 in
        let conds, binds, st = pattern ctx st p s t (not last) in
        let decls, inner, st = bind_all ctx st scope binds in
        let body, st = tail_block ctx st inner fin body in
        (last, conds, decls, guard, inner, body, st)
      in
      if not guarded then
        let arms, st =
          List.fold_left
            (fun (out, st) (i, c) ->
              let last, conds, decls, _, _, body, st = arm st i c in
              (out @ [ (last, conds, decls @ body) ], st))
            ([], st)
            (List.mapi (fun i c -> (i, c)) cases)
        in
        let chain =
          List.fold_right
            (fun (last, conds, body) chain ->
              match (last, chain) with
              | true, _ -> Some body
              | false, None -> Some [ JIf ((conjunction conds).text, body, None) ]
              | false, Some rest -> Some [ JIf ((conjunction conds).text, body, Some rest) ])
            arms None
        in
        (hold :: Option.value chain ~default:[], st)
      else
        let label, st = temp st "match" in
        let arms, st =
          List.fold_left
            (fun (out, st) (i, c) ->
              let last, conds, decls, guard, inner, body, st = arm st i c in
              let leave = if block_completes body then body @ [ JBreak (Some label) ] else body in
              let guarded, st =
                match guard with
                | None -> (decls @ leave, st)
                | Some g ->
                    let gv, st = expr ctx st inner g in
                    (decls @ [ JIf (gv.text, leave, None) ], st)
              in
              let one = if last && guard = None then JBlock (None, guarded) else JIf ((conjunction conds).text, guarded, None) in
              (out @ [ one ], st))
            ([], st)
            (List.mapi (fun i c -> (i, c)) cases)
        in
        let arms = if block_completes arms then arms @ [ JThrow ] else arms in
        ([ hold; JBlock (Some label, reachable arms) ], st)

(** A `match` as a java21 pattern switch: a record pattern for a case
    that takes a constructor or a tuple apart, a type pattern otherwise,
    and every other test in its `when`.
    ctx -> state -> scope -> jexpr -> typ -> [match_case] -> finish -> jstmt
    -> ([jstmt], state) *)
and switch_stmt ctx st scope s t cases fin hold =
  (* A guard may read only final locals: a reassigned one it reads is
     copied into one first. *)
  let guarded = List.concat_map (fun c -> match case_guard c with Some g -> [ SExprStmt (no_info, g, 0) ] | None -> []) cases in
  let read = mentioned guarded in
  let copies, scope, st =
    StringSet.fold
      (fun n (copies, scope, st) ->
        match SMap.find_opt n scope.names with
        | Some ({ kind = BMutable; _ } as b) ->
            let jname, st = fresh st n in
            ( copies @ [ JLine (Printf.sprintf "final %s %s = %s;" (jt ctx b.btype) jname b.value.text) ],
              bind_value scope n { b with value = atom jname; kind = BLocal; jname_ = jname },
              st )
        | _ -> (copies, scope, st))
      read ([], scope, st)
  in
  let hold = match copies with [] -> hold | _ -> JBlock (None, []) |> fun _ -> hold in
  let in_switch = { scope with in_switch = true } in
  let arms, total, st =
    List.fold_left
      (fun (out, total, st) (MatchCase (_, p, guard, body, _)) ->
        let label_pattern, conds, binds, st = switch_pattern ctx st p s t true in
        let guard_conds, st =
          match guard with
          | None -> ([], st)
          | Some g ->
              let gv, st = expr ctx st (bind_places in_switch binds) g in
              ([ gv ], st)
        in
        let all = conds @ guard_conds in
        (* javac misreads a guard that opens with a parenthesis. *)
        let guard_text =
          let text = (conjunction all).text in
          if String.length text > 0 && text.[0] = '(' then Printf.sprintf "%s(%s)" (rt "truth") text else text
        in
        let label = "case " ^ label_pattern ^ if all = [] then "" else " when " ^ guard_text in
        let decls, inner, st = bind_all ctx st in_switch binds in
        let body, st = tail_block ctx st inner fin body in
        let is_total = all = [] && String.length label_pattern > 0 && is_type_pattern label_pattern in
        (out @ [ (label, decls @ body) ], total || is_total, st))
      ([], false, st) cases
  in
  let arms = if total then arms else arms @ [ ("default", [ JThrow ]) ] in
  ((hold :: copies) @ [ JSwitch (s.text, arms) ], st)

and is_type_pattern label = not (String.contains label '(')

(** One case's pattern as a switch label: the pattern text, the tests
    left for its `when`, and its bindings.
    ctx -> state -> pattern -> jexpr -> typ -> bool
    -> (string, [jexpr], [(string, jexpr, typ)], state) *)
and switch_pattern ctx st p s t top =
  match p with
  (* A mutable struct is a class, not a record: no record pattern takes it
     apart, so its case is a type pattern whose fields the `when` and the
     body read. *)
  | PConstructor (_, _, name, fields, _, _) when not (writable ctx t) ->
      let info = pattern_info p in
      let canonical, args = match t with TCon (_, c, a, _) -> (c, a) | _ -> ("", []) in
      let cls = ctor_ref ctx canonical name ^ if args = [] then "" else "<" ^ targs ctx args ^ ">" in
      let declared = ctor_fields ctx info t name in
      let subs, conds, binds, st = switch_parts ctx st fields (List.map snd declared) in
      (Printf.sprintf "%s(%s)" cls (String.concat ", " subs), conds, binds, st)
  | PTuple (_, ps, _) ->
      let types = match t with TTuple (_, ts, _) -> ts | _ -> [] in
      let subs, conds, binds, st = switch_parts ctx st ps types in
      (Printf.sprintf "%s.T%d<%s>(%s)" runtime_class (List.length ps) (targs ctx types) (String.concat ", " subs), conds, binds, st)
  | PAs (_, inner, name, _) when top ->
      let label, conds, binds, st = switch_pattern ctx st inner s t top in
      (label, conds, binds @ [ (name, s, t) ], st)
  | p ->
      let held, st = temp st "t" in
      let conds, binds, st = pattern ctx st p (atom ~boxed:true held) t false in
      (jt ctx ~boxed:true t ^ " " ^ held, conds, binds, st)

(** The components of a record pattern: a nested record pattern where a
    sub-pattern takes a constructor (but a mutable struct's) or a tuple apart,
    `var` with its tests in the `when` otherwise.
    ctx -> state -> [pattern] -> [typ]
    -> ([string], [jexpr], [(string, jexpr, typ)], state) *)
and switch_parts ctx st ps types =
  List.fold_left
    (fun (subs, conds, binds, st) (p, ty) ->
      (* A mutable struct's fields are read off a `var`, as switch_pattern
         says. *)
      let nested = match p with PConstructor _ -> not (writable ctx ty) | PTuple _ -> true | _ -> false in
      match p with
      | p when nested ->
          let label, c, b, st = switch_pattern ctx st p null_expr ty false in
          (subs @ [ label ], conds @ c, binds @ b, st)
      | p ->
          let held, st = temp st "t" in
          let c, b, st = pattern ctx st p (atom ~boxed:true held) ty false in
          (subs @ [ "var " ^ held ], conds @ c, binds @ b, st))
    ([], [], [], st)
    (List.combine ps (if List.length types = List.length ps then types else List.map (fun _ -> TUnknown (no_info, 0)) ps))

(** A loop: its statements, the expression holding its value afterwards
    and that value's type.
    ctx -> state -> scope -> stmt -> ([jstmt], jexpr?, typ, state) *)
and loop ctx st scope s =
  match s with
  | SLoop (info, target, init, _, iterate, body, _) ->
      let label, st = temp st "loop" in
      let carrier = writes_closure body in
      (* The accumulator, worked out before a `for`'s sequence. *)
      let slot_names = match target with Some t -> target_names t | None -> [] in
      let acc_t =
        match (target, init) with
        | Some target, Some init -> (
            match type_of ctx scope init with TUnknown _ -> target_type ctx scope target | t -> t)
        | _ -> TTuple (info, [], 0)
      in
      let st = need_type st acc_t in
      let slot_types =
        match (slot_names, acc_t) with
        | [ _ ], t -> [ t ]
        | names, TTuple (_, ts, _) when List.length ts = List.length names -> ts
        | names, _ -> List.map (fun _ -> TUnknown (info, 0)) names
      in
      let init_values, st =
        match (init, slot_names) with
        | Some (ETuple (_, es, _)), names when List.length es = List.length names && List.length names > 1 -> exprs ctx st scope es
        | Some e, [ _ ] ->
            let v, st = expr ctx st scope e in
            ([ v ], st)
        | Some e, names ->
            let v, st = expr ctx st scope e in
            (List.mapi (fun i _ -> tuple_get ctx v i) names, st)
        | None, _ -> ([], st)
      in
      (* Each slot's local: the one every turn writes, and -- where the
         body writes a closure -- the final one each turn reads. *)
      let slots, setup, st =
        List.fold_left
          (fun (slots, setup, st) ((name, ty), v) ->
            let outer, st = fresh st (if carrier then name ^ "$c" else name) in
            let st = note_local st outer (jt ctx ty) in
            (slots @ [ (outer, ty, name) ], setup @ [ JLine (Printf.sprintf "%s %s = %s;" (jt ctx ty) outer v.text) ], st))
          ([], [], st)
          (List.combine (List.combine slot_names slot_types) init_values)
      in
      let this = { label; slots = List.map (fun (o, ty, _) -> (o, ty)) slots } in
      let inner = { scope with loops = scope.loops @ [ this ]; in_switch = false } in
      let inner, turn_decls, st =
        List.fold_left
          (fun (inner, decls, st) (outer, ty, name) ->
            if carrier then
              let jname, inner, st = new_local ctx st inner name ty in
              (inner, decls @ [ JLine (Printf.sprintf "final %s %s = %s;" (jt ctx ty) jname outer) ], st)
            else
              (bind_value inner name { value = atom outer; kind = BMutable; btype = ty; jname_ = outer }, decls, st))
          (inner, [], st) slots
      in
      let value =
        match slots with
        | [] -> None
        | [ (outer, _, _) ] -> Some (atom outer)
        | slots ->
            Some
              (atom
                 (Printf.sprintf "new %s.T%d<%s>(%s)" runtime_class (List.length slots)
                    (targs ctx (List.map (fun (_, ty, _) -> ty) slots))
                    (String.concat ", " (List.map (fun (o, _, _) -> o) slots))))
      in
      let fin = Turn this in
      let st = if List.length slots > 1 then need_tuple st (List.length slots) else st in
      (match iterate with
      | Some (ForIn (_, element_target, sequence, _)) ->
          let element = loop_name element_target in
          let seq, st = expr ctx st scope sequence in
          let seq_t = type_of ctx scope sequence in
          let seq = walked seq_t seq in
          let element_t = match item_type seq_t with TUnknown _ -> TUnknown (info, 0) | t -> t in
          let jname, inner, st = new_local ctx st inner element element_t in
          let body_stmts, st = tail_block ctx st inner fin body in
          ( setup @ [ JFor (label, Printf.sprintf "final %s %s : %s" (jt ctx element_t) jname seq.text, turn_decls @ body_stmts) ],
            value,
            acc_t,
            st )
      | Some (WhileTest (_, condition, _)) ->
          let test_scope =
            List.fold_left
              (fun inner (outer, ty, name) -> bind_value inner name { value = atom outer; kind = BMutable; btype = ty; jname_ = outer })
              inner slots
          in
          let c, st = expr ctx st test_scope condition in
          (* javac reads a constant condition as one it knows, and refuses
             the body of `while (false)`. *)
          let constant =
            not
              (Walk.exists
                 (fun n ->
                   match n with
                   | Walk.NExpr (EVar _ | ECall _ | EQualified _ | EField _) -> true
                   | _ -> false)
                 (Walk.NExpr condition))
          in
          let c = if constant then atom (Printf.sprintf "%s(%s)" (rt "truth") c.text) else c in
          let body_stmts, st = tail_block ctx st inner fin body in
          (setup @ [ JWhile (label, Some c.text, turn_decls @ body_stmts) ], value, acc_t, st)
      | None ->
          let body_stmts, st = tail_block ctx st inner fin body in
          (setup @ [ JWhile (label, None, turn_decls @ body_stmts) ], value, acc_t, st))
  | _ -> ([], None, TTuple (no_info, [], 0), st)

(** The statements a `break x`/`continue x` puts x into the innermost
    loop's locals with, as the end of a turn would. Nothing for a bare
    one. ctx -> state -> scope -> expr option -> ([jstmt], state) *)
and jump_value ctx st scope value =
  match (value, List.rev scope.loops) with
  | Some e, l :: _ ->
      let t =
        match type_of ctx scope e with
        | TUnknown _ when List.length l.slots > 1 ->
            TTuple (no_info, List.map snd l.slots, 0)
        | t -> t
      in
      if is_unit t then
        let effects, st = effect_of ctx st scope e in
        let after, st = finished ctx st (Turn l) t null_expr in
        (effects @ after, st)
      else
        let v, st = expr ctx st scope e in
        finished ctx st (Turn l) t v
  | _ -> ([], st)

(** The names a loop's accumulator binds, in order. assign_target ->
    [string] *)
and target_names target =
  match target with
  | TargetName (_, n, _) -> [ n ]
  | TargetTuple (_, ts, _) -> List.concat_map target_names ts

(** Every def of a block bound before any statement of it is translated:
    a def is visible throughout its block. A nested one is a lifted
    method. ctx -> state -> scope -> [stmt] -> (scope, state) *)
and declare_defs ctx st scope statements =
  List.fold_left
    (fun (scope, st) s ->
      match s with
      | SFunctionDef (_, name, _, _, _, sym, _, _, _) ->
          let t = Option.value (IntMap.find_opt sym ctx.tmap) ~default:(TUnknown (no_info, 0)) in
          let _, _, r = function_parts t in
          let base = (if st.current = "" then "main" else String.map (fun c -> if c = '!' then '_' else c) st.current) ^ "$" ^ name in
          let base = if String.length base > 0 && base.[0] = '_' then String.sub base 1 (String.length base - 1) else base in
          let rec go candidate n =
            if StringSet.mem candidate st.methods_taken then go (Printf.sprintf "%s%d" base n) (n + 1) else candidate
          in
          let jname = go base 2 in
          let st = { st with methods_taken = StringSet.add jname st.methods_taken } in
          ( bind_value scope name
              {
                value = atom jname;
                kind = BMethod { jname; lifted = true; void = is_unit r; mtype = t; external_ = false };
                btype = t;
                jname_ = jname;
              },
            st )
      | _ -> (scope, st))
    (scope, st) statements

(** A nested def as a static method of its own, taking what it captures
    before its parameters. ctx -> state -> scope -> stmt -> state *)
and lift ctx st scope s =
  match s with
  | SFunctionDef (_, name, params, body, _, _, _, _, _) -> (
      match SMap.find_opt name scope.names with
      | Some { kind = BMethod _; _ } when unreferenced s scope.block -> st
      | Some { kind = BMethod m; _ } ->
          let free = mentioned body in
          let direct, reaches =
            StringSet.fold
              (fun n (direct, reaches) ->
                match SMap.find_opt n scope.names with
                | Some { kind = BCell; jname_; btype; value; _ } when jname_ <> "" ->
                    (direct @ [ (jname_, jt ctx ~boxed:value.boxed btype ^ "[]") ], reaches)
                | Some { kind = BLocal | BMutable; jname_; btype; _ } when jname_ <> "" ->
                    (direct @ [ (jname_, jt ctx btype) ], reaches)
                | Some { kind = BMethod { lifted = true; jname; _ }; _ } when jname <> m.jname -> (direct, reaches @ [ jname ])
                | _ -> (direct, reaches))
              free ([], [])
          in
          let inside =
            if String.length st.current > 0 && st.current.[0] = '!' then
              String.sub st.current 1 (String.length st.current - 1)
            else st.current
          in
          let st = { st with captures = st.captures @ [ (m.jname, { direct; reaches; inside }) ] } in
          (* Inside, a captured local is a parameter of the same name. *)
          let inner =
            {
              scope with
              loops = [];
              in_switch = false;
              cells = StringSet.union scope.cells (captured_vars body);
              names =
                SMap.map
                  (fun b ->
                    match b.kind with
                    | BMutable -> { b with kind = BLocal }
                    | _ -> b)
                  scope.names;
            }
          in
          let saved = st.current in
          let st = { st with current = (if m.void then "!" else "") ^ m.jname } in
          let jm, st = method_of ctx st inner m.jname params body m.mtype false true in
          let st = { st with current = saved; lifted = st.lifted @ [ jm ] } in
          st
      | _ -> st)
  | _ -> st

(** One method: its parameters bound and its body finished by returning.
    ctx -> state -> scope -> string -> [param] -> [stmt] -> typ -> bool
    -> bool -> (jmethod, state) *)
and method_of ctx st scope jname params body t public lifted =
  let vars, ps, r = function_parts t in
  let ps = if List.length ps = List.length params then ps else List.map (fun _ -> TUnknown (no_info, 0)) params in
  let st = List.fold_left need_type st (r :: ps) in
  let scope = { scope with tvars = distinct (scope.tvars @ vars); cells = StringSet.union scope.cells (captured_vars body) } in
  let jparams, scope, st =
    List.fold_left2
      (fun (out, scope, st) (Param (_, n, _, _, _)) pt ->
        let pname, st = fresh st n in
        let st = note_local st pname (jt ctx pt) in
        (out @ [ (jt ctx pt, pname) ], bind_value scope n { value = atom pname; kind = BLocal; btype = pt; jname_ = pname }, st))
      ([], scope, st) params ps
  in
  let void = is_unit r in
  let fin = if void then ReturnVoid else Return in
  let body_stmts, st = tail_block ctx st scope fin body in
  let body_stmts =
    if (not void) && block_completes body_stmts then body_stmts @ [ JThrow ] else body_stmts
  in
  let tparams =
    distinct (List.concat_map declared_vars (r :: ps) @ (if lifted then scope.tvars else vars))
  in
  ( {
      m_name = jname;
      m_public = public;
      m_tparams = List.map (tvar ctx) tparams;
      m_result = (if void then "void" else jt ctx r);
      m_params = jparams;
      m_captures = lifted;
      m_body = body_stmts;
    },
    st )

(* --- a module --- *)

type jdatatype = {
  d_type : string;
  d_params : string list;
  d_shared : (string * string) list; (* field, type *)
  d_ctors : (string * string * (string * string) list) list; (* class, Pyking name, fields *)
  d_writable : bool; (* a mutable struct: one constructor, fields written in place *)
  d_public : bool;
  d_copies : bool; (* whether the program copies, so its classes say how *)
}

type jprogram = {
  classes_ : string list; (* each class and interface, as written *)
  class_name_ : string;
  program_name : string;
  main : bool;
  starts : string list;
  statics : (bool * string * string) list; (* public, type, name *)
  methods : jmethod list;
  main_body : jstmt list;
  datatypes_ : jdatatype list;
  shape_ : shape;
  tuples_ : int list;
  fns_ : int list;
  polys_ : (string * string) list;
  capture_table : (string * capture) list;
  takes_args : bool;
  copies_ : bool; (* whether the program copies (PYKING.md, "Copying") *)
}

(** A datatype of this module as the classes it is declared as.
    ctx -> datatype -> bool -> jdatatype *)
let jdatatype ctx (Datatype (_, params, ctors, writable) as d) public =
  let plain = { ctx with class_names = StringSet.remove "" ctx.class_names } in
  let bound = List.map (fun p -> (p, TVar (no_info, p, 0, true))) params in
  let fields_of fs = List.mapi (fun i (label, t) -> (field_name label i, jt plain ~boxed:false (substitute bound t))) fs in
  let all = List.map (fun (_, fs) -> fields_of fs) ctors in
  let shared =
    match all with
    | first :: rest ->
        List.filter
          (fun (n, ty) -> (not (String.length n > 1 && n.[0] = 'f' && n.[1] = '$')) && List.for_all (fun fs -> List.mem (n, ty) fs) rest)
          first
    | [] -> []
  in
  {
    d_type = type_class ctx.own_class d;
    d_params = List.map (tvar ctx) params;
    d_shared = shared;
    d_ctors = List.map2 (fun (c, _) fs -> (ctor_class ctx.own_class c, c, fs)) ctors all;
    d_public = public;
    d_writable = writable;
    d_copies = ctx.context.copies;
  }

(** A top-level binding: a static field for each name, assigned in the
    top level's own method. ctx -> state -> scope -> statics ->
    assign_target -> jexpr -> typ -> bool
    -> ([jstmt], statics, scope, state) *)
let rec static_bindings ctx st scope statics target v t public =
  let t = match t with TForall (_, _, body, _) -> body | t -> t in
  match target with
  | TargetName (_, name, _) ->
      let jname, st =
        if public then (java_ident name, { st with taken = StringSet.add (java_ident name) st.taken }) else fresh st name
      in
      let erased = declared_vars t <> [] in
      let type_text = if erased then "Object" else jt ctx t in
      (* A value whose type has variables is held as Object, built at its
         type with the variables erased. *)
      let v = if erased then mk p_unary (Printf.sprintf "(%s) %s" (jt ctx ~erase:true t) (at p_unary v)) else v in
      ( [ JLine (Printf.sprintf "%s = %s;" jname v.text) ],
        statics @ [ (public, type_text, jname) ],
        bind_value scope name
          { value = atom ~boxed:erased jname; kind = (if erased then BErased else BStatic); btype = t; jname_ = "" },
        st )
  | TargetTuple (_, targets, _) ->
      let held, st = temp st "t" in
      let st = need_type st t in
      let types = match t with TTuple (_, ts, _) -> ts | _ -> List.map (fun _ -> TUnknown (no_info, 0)) targets in
      List.fold_left
        (fun (out, statics, scope, st) (i, (target, ty)) ->
          let s, statics, scope, st = static_bindings ctx st scope statics target (tuple_get ctx (atom held) i) ty public in
          (out @ s, statics, scope, st))
        ([ JLine (Printf.sprintf "final %s %s = %s;" (jt ctx t) held v.text) ], statics, scope, st)
        (List.mapi (fun i x -> (i, x)) (List.combine targets types))

(** The labels a break names in stmts. [jstmt] -> [string] *)
let rec labels_used stmts =
  List.concat_map
    (fun s ->
      match s with
      | JBreak (Some l) -> [ l ]
      | JIf (_, t, e) -> labels_used t @ (match e with Some e -> labels_used e | None -> [])
      | JBlock (_, b) | JWhile (_, _, b) | JFor (_, _, b) -> labels_used b
      | JSwitch (_, arms) -> List.concat_map (fun (_, b) -> labels_used b) arms
      | _ -> [])
    stmts

(** s as Java source, indented to level. [string] -> int -> jstmt -> string *)
let rec pprint_stmt used level s =
  let pad = String.make (4 * level) ' ' in
  let block body = String.concat "\n" (List.map (pprint_stmt used (level + 1)) body) in
  let labelled l = if List.mem l used then l ^ ": " else "" in
  match s with
  | JLine l -> pad ^ l
  | JIf (c, t, e) ->
      let rec ladder text e =
        match e with
        | None -> text ^ "\n" ^ pad ^ "}"
        | Some [ JIf (c2, t2, e2) ] -> ladder (text ^ "\n" ^ pad ^ "} else if (" ^ c2 ^ ") {\n" ^ block t2) e2
        | Some body -> text ^ "\n" ^ pad ^ "} else {\n" ^ block body ^ "\n" ^ pad ^ "}"
      in
      ladder (pad ^ "if (" ^ c ^ ") {\n" ^ block t) e
  | JWhile (l, c, body) ->
      Printf.sprintf "%s%swhile (%s) {\n%s\n%s}" pad (labelled l) (Option.value c ~default:"true") (block body) pad
  | JFor (l, h, body) -> Printf.sprintf "%s%sfor (%s) {\n%s\n%s}" pad (labelled l) h (block body) pad
  | JBlock (None, body) -> Printf.sprintf "%s{\n%s\n%s}" pad (block body) pad
  | JBlock (Some l, body) -> Printf.sprintf "%s%s: {\n%s\n%s}" pad l (block body) pad
  | JSwitch (sel, arms) ->
      let arm (label, body) =
        Printf.sprintf "%s    %s -> {\n%s\n%s    }" pad label
          (String.concat "\n" (List.map (pprint_stmt used (level + 2)) body))
          pad
      in
      Printf.sprintf "%sswitch (%s) {\n%s\n%s}" pad sel (String.concat "\n" (List.map arm arms)) pad
  | JReturn None -> pad ^ "return;"
  | JReturn (Some v) -> pad ^ "return " ^ v ^ ";"
  | JThrow -> pad ^ "throw new IllegalStateException();"
  | JBreak None -> pad ^ "break;"
  | JBreak (Some l) -> pad ^ "break " ^ l ^ ";"
  | JContinue -> pad ^ "continue;"

(** Where a class comes in the order written, parents first.
    [string] -> string -> int *)
let rank order name =
  let rec find k = function [] -> k | x :: more -> if x = name then k else find (k + 1) more in
  find 0 order

(** A class or interface as a nested class of the module's: its fields,
    a constructor setting up the parent's part first, each method an
    instance method taking its object as `self`, and what printing reads
    of it (`PykRuntime.Obj`). An interface is a Java interface, a body it
    gives a `default` method (docs/target_java.md, "Classes").
    ctx -> state -> scope -> info -> class_decl -> (string, state) *)
let render_class ctx st scope info c =
  let table = ctx.classes in
  let k = Option.get (Classes.find table c.c_name) in
  let cls = ctor_class ctx.own_class c.c_name in
  let tparams = List.map (tvar ctx) c.c_params in
  let generic = if tparams = [] then "" else "<" ^ String.concat ", " tparams ^ ">" in
  let rigid p = TVar (no_info, p, 0, true) in
  let self_t = TCon (info, c.c_name, List.map rigid c.c_params, 0) in
  let scope = { scope with tvars = c.c_params; cells = StringSet.empty } in
  let type_at sym = Option.value (IntMap.find_opt sym ctx.tmap) ~default:(TUnknown (no_info, 0)) in
  let fname n = field_name (Some n) 0 in
  let interface = c.c_kind = ClassInterface in
  let st = List.fold_left (fun st f -> need_type st (type_at f.Classes.f_sym)) st k.Classes.fields in
  let parent = match k.Classes.parent with Some _ -> " extends " ^ jt ctx ~boxed:true (type_at k.Classes.parent_sym) | None -> "" in
  let ifaces = List.map (fun (_, s) -> jt ctx ~boxed:true (type_at s)) k.Classes.interfaces in
  let ifaces = if k.Classes.parent = None then ifaces @ [ runtime_class ^ ".Obj" ] else ifaces in
  let head =
    if interface then Printf.sprintf "    %sinterface %s%s extends %s {" (if c.c_public then "public " else "") cls generic (String.concat ", " ifaces)
    else
      Printf.sprintf "    %sstatic %sclass %s%s%s%s {"
        (if c.c_public then "public " else "")
        (if c.c_kind = ClassAbstract then "abstract "
         else if Classes.extended table c.c_name || c.c_public then ""
         else "final ")
        cls generic parent
        (if ifaces = [] then "" else " implements " ^ String.concat ", " ifaces)
  in
  let fields =
    List.map
      (fun f ->
        Printf.sprintf "        %s %s%s %s;" (if f.Classes.f_private then "private" else "public")
          (if f.Classes.f_var then "" else "final ")
          (jt ctx (type_at f.Classes.f_sym)) (fname f.Classes.f_name))
      k.Classes.fields
  in
  let constructor, st =
    if interface then ([], st)
    else
      let params, cscope, st =
        List.fold_left
          (fun (out, cscope, st) (n, sym) ->
            let t = type_at sym in
            let jn, st = fresh st n in
            (out @ [ (jt ctx t, jn) ], bind_value cscope n { value = atom jn; kind = BLocal; btype = t; jname_ = jn }, st))
          ([], scope, st) k.Classes.header
      in
      let super_line, st =
        match k.Classes.parent with
        | None -> ([], st)
        | Some _ ->
            let values, st = exprs ctx st cscope (arg_exprs k.Classes.parent_args) in
            let values = List.map2 (fun a v -> typed_value ctx (type_of ctx cscope a) v) (arg_exprs k.Classes.parent_args) values in
            ([ Printf.sprintf "            super(%s);" (String.concat ", " (List.map (fun v -> v.text) values)) ], st)
      in
      let own =
        List.map
          (fun n ->
            let jn = match SMap.find_opt n cscope.names with Some b -> b.jname_ | None -> n in
            Printf.sprintf "            this.%s = %s;" (fname n) jn)
          k.Classes.own_header
      in
      let body, st =
        List.fold_left
          (fun (out, st) (MemberField (_, n, _, v, _, _, fs)) ->
            match v with
            | None -> (out, st)
            | Some e ->
                let jv, st = expr ctx st cscope e in
                let jv = typed_value ctx (type_at fs) jv in
                (out @ [ Printf.sprintf "            this.%s = %s;" (fname n) jv.text ], st))
          ([], st) c.c_fields
      in
      ( [ Printf.sprintf "        %s(%s) {" cls (String.concat ", " (List.map (fun (t, n) -> "final " ^ t ^ " " ^ n) params)) ]
        @ super_line @ own @ body @ [ "        }" ],
        st )
  in
  let methods, st =
    List.fold_left
      (fun (out, st) (MethodDecl (mi, name, params, _, body, override, private_, ms)) ->
        let ps, r =
          match type_at ms with TFunction (_, ps, r, _, _, _, _) -> (ps, r) | _ -> (List.map (fun _ -> TUnknown (mi, 0)) params, TTuple (mi, [], 0))
        in
        let st = List.fold_left need_type st (r :: ps) in
        let jname = method_ident name in
        match body with
        | None ->
            let typed = List.map2 (fun (Param (_, n, _, _, _)) t -> jt ctx t ^ " " ^ java_ident n) params ps in
            let result = if is_unit r then "void" else jt ctx r in
            ( out @ [ Printf.sprintf "        %s%s %s(%s);" (if interface then "" else "public abstract ") result jname (String.concat ", " typed) ],
              st )
        | Some body ->
            let t = TFunction (mi, self_t :: ps, r, 0, 0, None, []) in
            let saved = st.current in
            let st = { st with current = (if is_unit r then "!" else "") ^ jname } in
            let m, st =
              method_of ctx st scope jname (Param (mi, "self", None, None, 0) :: params) body t false false
            in
            let st = { st with current = saved } in
            let self_type, self_name = List.hd m.m_params in
            (* An override of a method a generic class or interface
               declares takes and gives what that declaration does, which
               Java writes boxed (`Integer next()` for `A next()`). *)
            let generic_above =
              override
              && List.exists
                   (fun n -> n <> c.c_name && (match Classes.find table n with Some k -> k.Classes.params <> [] && Classes.own_method table n name <> None | None -> false))
                   (Classes.supers table c.c_name)
            in
            let box t = match t with "int" -> "Integer" | "double" -> "Double" | "boolean" -> "Boolean" | t -> t in
            let m =
              if generic_above then
                { m with m_result = (if m.m_result = "void" then "void" else box m.m_result); m_params = List.map (fun (t, n) -> (box t, n)) m.m_params }
              else m
            in
            let used = labels_used m.m_body in
            let own_tparams = List.filter (fun v -> not (List.mem v tparams)) m.m_tparams in
            let modifiers =
              (if override then "@Override " else "")
              ^ if interface then "default " else if private_ then "private " else "public "
            in
            ( out
              @ [
                  Printf.sprintf "        %s%s%s %s(%s) {" modifiers
                    (if own_tparams = [] then "" else "<" ^ String.concat ", " own_tparams ^ "> ")
                    m.m_result jname
                    (String.concat ", " (List.map (fun (t, n) -> "final " ^ t ^ " " ^ n) (List.tl m.m_params)));
                  Printf.sprintf "            final %s %s = this;" self_type self_name;
                ]
              @ List.map (pprint_stmt used 3) m.m_body
              @ [ "        }" ],
              st ))
      ([], st) c.c_methods
  in
  let data =
    if interface then []
    else
      [
        Printf.sprintf "        public String pykTag() { return %s; }" (quote c.c_name);
        Printf.sprintf "        public Object[] pykFields() { return new Object[] { %s }; }"
          (String.concat ", " (List.map (fun (h, _) -> "this." ^ fname h) k.Classes.header));
      ]
      @ (if Classes.own_method table c.c_name "show" <> None then
           [ Printf.sprintf "        public String pykShow() { return %s(); }" (method_ident "show") ]
         else [])
      @
      (* The places of the header's private fields, which printing writes
         `_`; a class below one that has some says it has none. *)
      let hidden k =
        List.filter_map
          (fun n -> List.find_index (fun (h, _) -> h = n) k.Classes.header)
          (Classes.private_header k)
      in
      let rec above_hides name =
        match Classes.find table name with
        | Some k -> hidden k <> [] || (match k.Classes.parent with Some p -> above_hides p | None -> false)
        | None -> false
      in
      match hidden k with
      | [] when (match k.Classes.parent with Some p -> above_hides p | None -> false) ->
          [ "        public int[] pykPrivate() { return null; }" ]
      | [] -> []
      | places ->
          [
            Printf.sprintf "        public int[] pykPrivate() { return new int[] { %s }; }"
              (String.concat ", " (List.map string_of_int places));
          ]
  in
  (* `copy` and `deepcopy` (PYKING.md, "Copying"): a constructor making
     an object from another of its class, field by field -- the parent's
     part by the parent's, so a private field is copied where it can be
     read -- deep-copying each field where it is given the table of
     copies, which it puts the new object in first. The class the object
     is answers for it, so a Shape copies as the Square it is. *)
  let copier =
    if interface || not ctx.context.copies then []
    else
      let primitive t = List.mem t [ "int"; "double"; "boolean" ] in
      [
        "        @SuppressWarnings(\"unchecked\")";
        Printf.sprintf "        protected %s(final %s%s other, final java.util.IdentityHashMap<Object, Object> memo) {" cls cls generic;
      ]
      @ (match k.Classes.parent with
        | Some _ -> [ "            super(other, memo);" ]
        | None -> [ "            if (memo != null) memo.put(other, this);" ])
      @ List.map
          (fun f ->
            let n = fname f.Classes.f_name in
            let t = jt ctx (type_at f.Classes.f_sym) in
            if primitive t then Printf.sprintf "            this.%s = other.%s;" n n
            else
              Printf.sprintf "            this.%s = memo == null ? other.%s : (%s) %s.deepcopyIn(other.%s, memo);" n n t runtime_class n)
          k.Classes.fields
      @ [ "        }" ]
      @
      if c.c_kind = ClassAbstract then []
      else
        [
          Printf.sprintf "        public Object pykCopy() { return new %s%s(this, null); }" cls generic;
          Printf.sprintf "        public Object pykDeepcopy(java.util.IdentityHashMap<Object, Object> memo) { return new %s%s(this, memo); }" cls
            generic;
        ]
  in
  (String.concat "\n" ([ head ] @ fields @ constructor @ copier @ methods @ data @ [ "    }" ]), st)

(** One module of a program as a jprogram. `context` says what is true of
    it only as part of a program. [stmt] -> typ IntMap.t -> Module.context
    -> string -> jprogram *)
let translate_program stmts tmap (context : Module.context) version =
  let context =
    {
      context with
      copies =
        context.copies
        || Walk.exists_stmts
             (function Walk.NExpr (ECall (_, EVar (_, ("copy" | "deepcopy"), _), [ _ ], _)) -> true | _ -> false)
             stmts;
    }
  in
  let classes, tmap = Classes.program stmts tmap context.sigmaps in
  let class_texts = ref [] in
  let own_class = default_class_name context.context_name in
  if own_class = runtime_class then
    unsupported no_info (Printf.sprintf "a module whose Java class would be %s, which the runtime is" runtime_class);
  let own_datatypes =
    List.filter_map
      (function
        | SDatatype (_, _, _, _, sym, public, _) -> (
            match IntMap.find_opt sym tmap with Some (TData (_, d, _)) -> Some (d, public) | _ -> None)
        | _ -> None)
      stmts
  in
  let datatypes =
    List.fold_left
      (fun map (_, sigmap) ->
        List.fold_left
          (fun map (_, t, _) ->
            match t with TData (_, (Datatype (c, _, _, _) as d), _) -> SMap.add c d map | _ -> map)
          map sigmap)
      SMap.empty context.sigmaps
  in
  let datatypes = List.fold_left (fun map ((Datatype (c, _, _, _) as d), _) -> SMap.add c d map) datatypes own_datatypes in
  let class_names =
    List.fold_left
      (fun set ((Datatype (_, _, ctors, _) as d), _) ->
        List.fold_left (fun set (c, _) -> StringSet.add (ctor_class own_class c) set) (StringSet.add (type_class own_class d) set) ctors)
      (StringSet.singleton own_class) own_datatypes
  in
  let class_names =
    List.fold_left (fun set (m, _) -> StringSet.add (module_class m) set) class_names context.sigmaps
  in
  let modules =
    List.filter_map (function SImport (_, m, alias, false, _, _) -> Some (alias, m) | _ -> None) stmts
  in
  let ctx =
    {
      tmap;
      shape = shape_of version;
      context;
      own_class;
      datatypes;
      modules;
      class_names = List.fold_left (fun set c -> StringSet.add (ctor_class own_class c) set) class_names (List.filter_map (function SClass (_, c, _) -> Some c.c_name | _ -> None) stmts);
      erase = false;
      addressed = addressed_vars stmts;
      classes;
    }
  in
  let top = { ctx with erase = true } in
  let st =
    {
      (* main's own parameter. *)
      taken = StringSet.singleton "args";
      counter = 0;
      lifted = [];
      captures = [];
      tuples = [];
      fns = [];
      polys = [];
      current = "";
      methods_taken = StringSet.empty;
    }
  in
  let scope = { names = SMap.empty; loops = []; in_switch = false; tvars = []; cells = StringSet.empty; block = stmts } in
  (* What the module's own declaration half provides. *)
  let own_external = module_class (context.context_name ^ "_external") in
  let scope =
    List.fold_left
      (fun scope (field, t) ->
        match t with
        | TFunction _ | TForall (_, _, TFunction _, _) ->
            let _, _, r = function_parts t in
            bind_value scope field
              {
                value = atom (own_external ^ "." ^ field);
                kind = BMethod { jname = own_external ^ "." ^ java_ident field; lifted = false; void = is_unit r; mtype = t; external_ = true };
                btype = t;
                jname_ = "";
              }
        | t -> bind_value scope field { value = atom (own_external ^ "." ^ java_ident field); kind = BStatic; btype = t; jname_ = "" })
      scope context.own_declared
  in
  (* What a `from` line brings in. *)
  let scope =
    List.fold_left
      (fun scope s ->
        match s with
        | SImport (_, module_, _, true, fields, _) ->
            let sigmap = Option.value (List.assoc_opt module_ context.sigmaps) ~default:[] in
            List.fold_left
              (fun scope (exported, local) ->
                let reached = Module.reached_module context.external_fields module_ exported in
                let cls = module_class reached in
                match List.find_map (fun (n, t, _) -> if n = exported then Some t else None) sigmap with
                | Some ((TFunction _ | TForall (_, _, TFunction _, _)) as t) ->
                    let _, _, r = function_parts t in
                    bind_value scope local
                      {
                        value = atom (cls ^ "." ^ java_ident exported);
                        kind =
                          BMethod
                            {
                              jname = cls ^ "." ^ java_ident exported;
                              lifted = false;
                              void = is_unit r;
                              mtype = t;
                              external_ = reached <> module_ || List.mem module_ context.externals;
                            };
                        btype = t;
                        jname_ = "";
                      }
                | Some (TData _) -> scope
                | Some t -> bind_value scope local { value = atom (cls ^ "." ^ java_ident exported); kind = BStatic; btype = t; jname_ = "" }
                | None -> scope)
              scope fields
        | _ -> scope)
      scope stmts
  in
  let public_names = List.map fst (Module.public_names stmts) in
  (* Every top-level def is a static method, bound before anything is
     translated. *)
  let scope, st =
    List.fold_left
      (fun (scope, st) s ->
        match s with
        | SFunctionDef (_, name, _, _, _, sym, _, _, _) ->
            let t = Option.value (IntMap.find_opt sym tmap) ~default:(TUnknown (no_info, 0)) in
            let _, _, r = function_parts t in
            let jname = java_ident name in
            ( bind_value scope name
                {
                  value = atom jname;
                  kind = BMethod { jname; lifted = false; void = is_unit r; mtype = t; external_ = false };
                  btype = t;
                  jname_ = jname;
                },
              { st with methods_taken = StringSet.add jname st.methods_taken } )
        | _ -> (scope, st))
      (scope, st) stmts
  in
  let main_cells = captured_vars stmts in
  let scope = { scope with cells = main_cells } in
  (* The top level: a def is a method, a binding a static field assigned
     where it is, and everything else the body of main or init. *)
  let methods, body, statics, _, st =
    List.fold_left
      (fun (methods, body, statics, scope, st) s ->
        match s with
        | SFunctionDef _ when unreferenced s stmts ->
            (* Nothing calls it, so nothing worked its types out, and
               nothing needs it. *)
            (methods, body, statics, scope, st)
        | SFunctionDef (_, name, params, fbody, _, sym, _, _, _) ->
            let t = Option.value (IntMap.find_opt sym tmap) ~default:(TUnknown (no_info, 0)) in
            let _, _, r = function_parts t in
            let saved_taken = st.taken in
            let st = { st with current = (if is_unit r then "!" else "") ^ java_ident name; taken = StringSet.union saved_taken (StringSet.of_list (List.map (fun (_, _, n) -> n) statics)) } in
            let m, st =
              method_of ctx st { scope with cells = StringSet.empty } (java_ident name) params fbody t
                (List.mem name public_names && not context.main)
                false
            in
            (methods @ [ m ], body, statics, scope, { st with current = ""; taken = saved_taken })
        | SImport _ | SFunctionSig _ | SDatatype _ -> (methods, body, statics, scope, st)
        | SClass (info, c, _) ->
            let saved_taken = st.taken in
            let text, st = render_class ctx { st with taken = StringSet.union saved_taken (StringSet.of_list (List.map (fun (_, _, n) -> n) statics)) } scope info c in
            class_texts := !class_texts @ [ (c.c_name, text) ];
            (methods, body, statics, scope, { st with taken = saved_taken })
        | SLet (_, target, e, _, _, public, _) ->
            let v, st = expr top st scope e in
            let t = type_of ctx scope e in
            let assigns, statics, scope, st = static_bindings ctx st scope statics target v t public in
            (methods, body @ assigns, statics, scope, st)
        | SVar (_, name, e, _, _) when StringSet.mem name ctx.addressed ->
            (* A static cell, which a pointer to it points into. *)
            let v, st = expr top st scope e in
            let t = type_of ctx scope e in
            let jname, st = fresh st name in
            let st = { st with taken = StringSet.add jname st.taken } in
            let cell_type = jt ctx ~boxed:true t in
            let created =
              if String.contains cell_type '<' then Printf.sprintf "%s.cell(%s)" runtime_class v.text
              else Printf.sprintf "new %s[] { %s }" cell_type v.text
            in
            ( methods,
              body @ [ JLine (Printf.sprintf "%s = %s;" jname created) ],
              statics @ [ (false, cell_type ^ "[]", jname) ],
              bind_value scope name { value = atom ~boxed:true (jname ^ "[0]"); kind = BCell; btype = t; jname_ = "" },
              st )
        | SVar (_, name, e, _, _) ->
            let v, st = expr top st scope e in
            let t = type_of ctx scope e in
            let jname, st = fresh st name in
            let st = { st with taken = StringSet.add jname st.taken } in
            ( methods,
              body @ [ JLine (Printf.sprintf "%s = %s;" jname v.text) ],
              statics @ [ (false, jt ctx t, jname) ],
              bind_value scope name { value = atom jname; kind = BStatic; btype = t; jname_ = "" },
              st )
        | SLetStmt (_, target, inner, _, _, public) -> (
            let t =
              match IntMap.find_opt (stmt_sym s) tmap with Some t -> t | None -> target_type ctx scope target
            in
            match inner with
            | SLoop _ ->
                let loop_stmts, value, lt, st = loop top st scope inner in
                let t = match t with TUnknown _ -> lt | t -> t in
                let assigns, statics, scope, st =
                  static_bindings ctx st scope statics target (Option.value value ~default:null_expr) t public
                in
                (methods, body @ loop_stmts @ assigns, statics, scope, st)
            | _ ->
                let held, st = temp st "v" in
                let inner_stmts, st = tail top st scope (Assign held) inner in
                let assigns, statics, scope, st = static_bindings ctx st scope statics target (atom held) t public in
                (methods, body @ [ JLine (Printf.sprintf "final %s %s;" (jt top t) held) ] @ inner_stmts @ assigns, statics, scope, st))
        | s ->
            let st = { st with taken = StringSet.union st.taken (StringSet.of_list (List.map (fun (_, _, n) -> n) statics)) } in
            let out, scope, st = stmt top st scope s in
            (methods, body @ out, statics, scope, st))
      ([], [], [], scope, st) stmts
  in
  (* sys reads the program's arguments and its class, which only main is
     given. *)
  let takes_args =
    context.main
    && (List.mem "sys" context.starts
       || List.exists (fun (m, _) -> m = "sys" || m = "sys_external") context.sigmaps)
  in
  {
    classes_ = (let order = Classes.ordered ctx.classes stmts in
                List.map snd (List.stable_sort (fun (a, _) (b, _) -> compare (rank order a) (rank order b)) !class_texts));
    class_name_ = own_class;
    program_name = context.context_name;
    main = context.main;
    starts = List.map default_class_name context.starts;
    statics;
    methods = methods @ st.lifted;
    main_body = reachable body;
    datatypes_ = List.map (fun (d, public) -> jdatatype ctx d public) own_datatypes;
    shape_ = ctx.shape;
    copies_ = context.copies;
    tuples_ = st.tuples;
    fns_ = st.fns;
    polys_ = st.polys;
    capture_table = st.captures;
    takes_args;
  }

(* --- the printer --- *)

(** What a lifted method captures: what its own body reads from around
    it, and what every method it reaches captures -- except one written
    inside it, whose captures are its own locals.
    [(string, capture)] -> string -> [(string, string)] *)
let closure table name =
  let rec go seen name =
    if List.mem name seen then []
    else
      match List.assoc_opt name table with
      | None -> []
      | Some c ->
          c.direct
          @ List.concat_map
              (fun r ->
                match List.assoc_opt r table with
                | Some rc when rc.inside = name -> []
                | _ -> go (name :: seen) r)
              c.reaches
  in
  List.sort_uniq (fun (a, _) (b, _) -> compare a b) (go [] name)

(** text with every capture marker replaced by the names it stands for.
    jprogram -> string -> string *)
let expand_captures program text =
  let b = Buffer.create (String.length text) in
  let n = String.length text in
  let rec go i =
    if i >= n then ()
    else if text.[i] = '\001' then (
      let j = String.index_from text (i + 1) '\001' in
      let marker = String.sub text (i + 1) (j - i - 1) in
      (match String.split_on_char ':' marker with
      | [ kind; name; more ] ->
          let names = closure program.capture_table name in
          let pieces =
            if kind = "A" then List.map fst names
            else List.map (fun (n, t) -> Printf.sprintf "final %s %s" t n) names
          in
          Buffer.add_string b (String.concat ", " pieces);
          if pieces <> [] && more = "1" then Buffer.add_string b ", "
      | _ -> ());
      go (j + 1))
    else (
      Buffer.add_char b text.[i];
      go (i + 1))
  in
  go 0;
  Buffer.contents b

(** A method as Java source. jmethod -> string *)
let pprint_method m =
  let used = labels_used m.m_body in
  let params = List.map (fun (t, n) -> Printf.sprintf "final %s %s" t n) m.m_params in
  let params =
    if m.m_captures then capture_params m.m_name (params <> []) ^ String.concat ", " params
    else String.concat ", " params
  in
  Printf.sprintf "    %s static %s%s %s(%s) {\n%s\n    }"
    (if m.m_public then "public" else "private")
    (if m.m_tparams = [] then "" else "<" ^ String.concat ", " m.m_tparams ^ "> ")
    m.m_result m.m_name params
    (String.concat "\n" (List.map (pprint_stmt used 2) m.m_body))

(** A java8 class's `equals` and `hashCode`, Pyking's `==` and a hash
    agreeing with it -- what a record's are on java17 and java21 -- so
    that a tuple or a datatype can be a MutMap's key. string -> [string] *)
let structural_methods pad =
  [
    pad ^ "@Override";
    pad ^ Printf.sprintf "public boolean equals(Object other) { return %s.equal(this, other); }" runtime_class;
    pad ^ "@Override";
    pad ^ Printf.sprintf "public int hashCode() { return %s.hash(this); }" runtime_class;
  ]

(** What `copy` and `deepcopy` (PYKING.md, "Copying") call on a value of
    a datatype, a mutable struct or a tuple, each field (n, its Java type)
    of the class `cls` at `params`: a mutable struct's `pykCopy` makes a new
    one holding the same fields, and its `pykDeepcopy` puts the new one in
    the table of copies before copying its fields, so a cycle through it
    ends; a value that never changes is copied field by field. A class
    with no fields keeps `Data`'s, which answer the value itself.
    string -> string -> (string * string) list -> bool -> [string] *)
let copy_methods cls params fields writable =
  let primitive t = List.mem t [ "int"; "double"; "boolean"; "long"; "char"; "float" ] in
  let deep (n, t) = if primitive t then n else Printf.sprintf "(%s) %s.deepcopyIn(%s, memo)" t runtime_class n in
  let names = String.concat ", " (List.map fst fields) in
  if fields = [] then []
  else if writable then
    [
      Printf.sprintf "        public Object pykCopy() { return new %s%s(%s); }" cls params names;
      "        @SuppressWarnings(\"unchecked\")";
      "        public Object pykDeepcopy(java.util.IdentityHashMap<Object, Object> memo) {";
      Printf.sprintf "            final %s%s copy = new %s%s(%s);" cls params cls params names;
      "            memo.put(this, copy);";
    ]
    @ List.filter_map (fun (n, t) -> if primitive t then None else Some (Printf.sprintf "            copy.%s = %s;" n (deep (n, t)))) fields
    @ [ "            return copy;"; "        }" ]
  else
    [
      "        @SuppressWarnings(\"unchecked\")";
      Printf.sprintf "        public Object pykDeepcopy(java.util.IdentityHashMap<Object, Object> memo) { return new %s%s(%s); }" cls params
        (String.concat ", " (List.map deep fields));
    ]

(** A datatype's classes, in the shape the version gives them.
    shape -> jdatatype -> string *)
let pprint_datatype shape d =
  let params = if d.d_params = [] then "" else "<" ^ String.concat ", " d.d_params ^ ">" in
  let visibility = if d.d_public then "public" else "private" in
  let factory cls fields =
    Printf.sprintf "    %s static %s%s%s %s(%s) {\n        return new %s%s(%s);\n    }" visibility
      (if d.d_params = [] then "" else params ^ " ")
      d.d_type params cls
      (String.concat ", " (List.map (fun (n, t) -> "final " ^ t ^ " " ^ n) fields))
      cls (if d.d_params = [] then "" else "<>")
      (String.concat ", " (List.map fst fields))
  in
  let data_methods name fields =
    [
      Printf.sprintf "        public String pykTag() { return %s; }" (quote name);
      Printf.sprintf "        public Object[] pykFields() { return new Object[] { %s }; }"
        (String.concat ", " (List.map fst fields));
    ]
  in
  match (shape, d.d_ctors) with
  | _, [ (cls, name, fields) ] when d.d_writable ->
      (* A mutable struct, on every version: a class whose objects are shared
         and whose fields are written in place, which a record's never
         are. Identity is the object's own, which is what `same` asks. *)
      let boxed t = match t with "int" -> "Integer" | "double" -> "Double" | "boolean" -> "Boolean" | t -> t in
      String.concat "\n"
        ([ Printf.sprintf "    %s static final class %s%s implements %s.Struct {" visibility cls params runtime_class ]
        @ List.map (fun (n, t) -> Printf.sprintf "        public %s %s;" t n) fields
        @ [ Printf.sprintf "        public %s(%s) {" cls (String.concat ", " (List.map (fun (n, t) -> t ^ " " ^ n) fields)) ]
        @ List.map (fun (n, _) -> Printf.sprintf "            this.%s = %s;" n n) fields
        @ [ "        }" ]
        @ data_methods name fields
        @ (if d.d_copies then copy_methods cls params fields true else [])
        (* Field i written, for a pointer to it. *)
        @ [ "        @SuppressWarnings(\"unchecked\")"; "        public void pykSet(int i, Object value) {"; "            switch (i) {" ]
        @ List.mapi (fun i (n, t) -> Printf.sprintf "                case %d: %s = (%s) value; break;" i n (boxed t)) fields
        @ [ "                default: throw new IllegalStateException();"; "            }"; "        }"; "    }" ])
  | Java8, [ (cls, name, fields) ] ->
      String.concat "\n"
        ([ Printf.sprintf "    %s static final class %s%s implements %s.Data {" visibility cls params runtime_class ]
        @ List.map (fun (n, t) -> Printf.sprintf "        public final %s %s;" t n) fields
        @ [ Printf.sprintf "        public %s(%s) {" cls (String.concat ", " (List.map (fun (n, t) -> t ^ " " ^ n) fields)) ]
        @ List.map (fun (n, _) -> Printf.sprintf "            this.%s = %s;" n n) fields
        @ [ "        }" ]
        @ List.map (fun (n, t) -> Printf.sprintf "        public %s %s() { return %s; }" t n n) d.d_shared
        @ data_methods name fields @ (if d.d_copies then copy_methods cls params fields false else []) @ structural_methods "        " @ [ "    }" ])
  | _, [ (cls, name, fields) ] ->
      String.concat "\n"
        ([
           Printf.sprintf "    %s record %s%s(%s) implements %s.Data {" visibility cls params
             (String.concat ", " (List.map (fun (n, t) -> t ^ " " ^ n) fields))
             runtime_class;
         ]
        @ data_methods name fields @ (if d.d_copies then copy_methods cls params fields false else []) @ [ "    }" ])
  | Java8, _ ->
      let base =
        Printf.sprintf "    %s static abstract class %s%s implements %s.Data {\n%s    }" visibility d.d_type params runtime_class
          (String.concat "" (List.map (fun (n, t) -> Printf.sprintf "        public abstract %s %s();\n" t n) d.d_shared))
      in
      let ctor (cls, name, fields) =
        String.concat "\n"
          ([ factory cls fields; ""; Printf.sprintf "    %s static final class %s%s extends %s%s {" visibility cls params d.d_type params ]
          @ List.map (fun (n, t) -> Printf.sprintf "        public final %s %s;" t n) fields
          @ [
              Printf.sprintf "        public %s(%s) {" cls (String.concat ", " (List.map (fun (n, t) -> t ^ " " ^ n) fields));
            ]
          @ List.map (fun (n, _) -> Printf.sprintf "            this.%s = %s;" n n) fields
          @ [ "        }" ]
          @ List.map (fun (n, t) -> Printf.sprintf "        public %s %s() { return %s; }" t n n) (List.filter (fun f -> List.mem f d.d_shared) fields)
          @ data_methods name fields @ (if d.d_copies then copy_methods cls params fields false else []) @ structural_methods "        " @ [ "    }" ])
      in
      String.concat "\n\n" (base :: List.map ctor d.d_ctors)
  | _, _ ->
      let base =
        Printf.sprintf "    %s sealed interface %s%s extends %s.Data permits %s {\n%s    }" visibility d.d_type params runtime_class
          (String.concat ", " (List.map (fun (c, _, _) -> c) d.d_ctors))
          (String.concat "" (List.map (fun (n, t) -> Printf.sprintf "        %s %s();\n" t n) d.d_shared))
      in
      let ctor (cls, name, fields) =
        String.concat "\n"
          ([
             factory cls fields;
             "";
             Printf.sprintf "    %s record %s%s(%s) implements %s%s {" visibility cls params
               (String.concat ", " (List.map (fun (n, t) -> t ^ " " ^ n) fields))
               d.d_type params;
           ]
          @ data_methods name fields @ (if d.d_copies then copy_methods cls params fields false else []) @ [ "    }" ])
      in
      String.concat "\n\n" (base :: List.map ctor d.d_ctors)

(** The whole compilation unit. jprogram -> string -> string -> string
    -> string *)
let pprint_java_program (program : jprogram) version class_name source =
  let release = release_of version in
  let header =
    [ Printf.sprintf "// Generated from %s by the Pyking compiler. Do not edit." source ]
    @
    if program.main then
      [
        Printf.sprintf "// Target: %s. Compile with:  javac --release %s %s.java %s" version release class_name runtime_file;
        Printf.sprintf "//         then run with:            java %s" class_name;
      ]
    else [ Printf.sprintf "// Target: %s. The module '%s' of the program; compile it with the others." version program.program_name ]
  in
  let datatypes = List.map (pprint_datatype program.shape_) program.datatypes_ @ program.classes_ in
  let statics =
    List.map
      (fun (public, t, n) -> Printf.sprintf "    %s static %s %s;" (if public then "public" else "private") t n)
      program.statics
  in
  let methods = List.map pprint_method program.methods in
  let used = labels_used program.main_body in
  let main =
    let header = if program.main then "public static void main(String[] args)" else "public static void init()" in
    String.concat "\n"
      ([ "    " ^ header ^ " {" ]
      @ (if program.takes_args then
           [
             "        System.getProperties().put(\"pyking.args\", args);";
             Printf.sprintf "        System.getProperties().put(\"pyking.main\", %s.class);" class_name;
           ]
         else [])
      @ List.map (fun n -> Printf.sprintf "        %s.init();" n) program.starts
      @ List.map (pprint_stmt used 2) program.main_body
      @ [ "    }" ])
  in
  let sections =
    List.filter (fun s -> s <> "")
      [
        String.concat "\n\n" datatypes;
        String.concat "\n" statics;
        String.concat "\n\n" methods;
        main;
      ]
  in
  let text =
    String.concat "\n" header ^ "\n\n"
    ^ Printf.sprintf "public final class %s {\n\n%s\n}\n" class_name (String.concat "\n\n" sections)
  in
  expand_captures program text

(* --- the runtime --- *)

(** PykRuntime.java for a program of these modules: the tuples, function
    interfaces and polymorphic interfaces they name, and the helpers every
    module may call. [jprogram] -> string -> string *)
let runtime_source programs version =
  let shape = shape_of version in
  let copies = List.exists (fun p -> p.copies_) programs in
  let tuples = List.sort_uniq compare (List.init 7 (fun i -> i + 2) @ List.concat_map (fun p -> p.tuples_) programs) in
  let fns = List.sort_uniq compare (List.init 6 (fun i -> i + 3) @ List.concat_map (fun p -> p.fns_) programs) in
  let polys =
    List.fold_left (fun out (n, d) -> if List.mem_assoc n out then out else out @ [ (n, d) ]) [] (List.concat_map (fun p -> p.polys_) programs)
  in
  let tuple n =
    let params = List.init n (fun i -> Printf.sprintf "A%d" i) in
    let items =
      Printf.sprintf "        public Object[] pykItems() { return new Object[] { %s }; }"
        (String.concat ", " (List.mapi (fun i _ -> Printf.sprintf "a%d" i) params))
    in
    (* A tuple deep-copied is a new one of its parts deep-copied. *)
    let deep =
      if not copies then []
      else
      [
        "        @SuppressWarnings(\"unchecked\")";
        Printf.sprintf "        public Object pykDeepcopy(java.util.IdentityHashMap<Object, Object> memo) { return new T%d<%s>(%s); }" n
          (String.concat ", " params)
          (String.concat ", " (List.mapi (fun i p -> Printf.sprintf "(%s) deepcopyIn(a%d, memo)" p i) params));
      ]
    in
    match shape with
    | Java8 ->
        String.concat "\n"
          ([ Printf.sprintf "    public static final class T%d<%s> implements Tuple {" n (String.concat ", " params) ]
          @ List.mapi (fun i p -> Printf.sprintf "        public final %s a%d;" p i) params
          @ [
              Printf.sprintf "        public T%d(%s) {" n (String.concat ", " (List.mapi (fun i p -> Printf.sprintf "%s a%d" p i) params));
            ]
          @ List.mapi (fun i _ -> Printf.sprintf "            this.a%d = a%d;" i i) params
          @ [ "        }"; items ] @ deep @ structural_methods "        " @ [ "    }" ])
    | _ ->
        Printf.sprintf "    public record T%d<%s>(%s) implements Tuple {\n%s\n%s\n    }" n (String.concat ", " params)
          (String.concat ", " (List.mapi (fun i p -> Printf.sprintf "%s a%d" p i) params))
          items (String.concat "\n" deep)
  in
  let fn n =
    let params = List.init n (fun i -> Printf.sprintf "A%d" i) in
    Printf.sprintf "    public interface Fn%d<%s, R> {\n        R apply(%s);\n    }" n (String.concat ", " params)
      (String.concat ", " (List.mapi (fun i p -> Printf.sprintf "%s a%d" p i) params))
  in
  String.concat "\n"
    ([
       "// The runtime every module of a Pyking program compiled to Java shares:";
       "// its tuples, its function interfaces and how a value is written.";
       "// Generated by the Pyking compiler. Do not edit.";
       "";
       Printf.sprintf "public final class %s {" runtime_class;
       "";
       "    // A value of a datatype, as print writes it.";
       "    public interface Data {";
       "        String pykTag();";
       "        Object[] pykFields();";
     ]
    @ (if copies then
         [
           "";
           "        // copy(v) and deepcopy(v) of a value of it: one that never changes";
           "        // is its own copy; a mutable struct, an object, or a value holding";
           "        // one, says otherwise (PYKING.md, \"Copying\").";
           "        default Object pykCopy() { return this; }";
           "";
           "        default Object pykDeepcopy(java.util.IdentityHashMap<Object, Object> memo) { return this; }";
         ]
       else [])
    @ [
       "    }";
       "";
       "    // An object of a class: printed as its `show` says, where it has one,";
       "    // and otherwise as a datatype's value with its header's fields.";
       "    public interface Obj extends Data {";
       "        default String pykShow() { return null; }";
       "";
       "        // The places of its header's private fields, printed `_`.";
       "        default int[] pykPrivate() { return null; }";
       "    }";
       "";
       "    // A mutable struct, whose field i a pointer reads and writes.";
       "    public interface Struct extends Data {";
       "        void pykSet(int i, Object value);";
       "    }";
       "";
       "    // A tuple, as print writes it.";
       "    public interface Tuple {";
       "        Object[] pykItems();";
     ]
    @ (if copies then [ ""; "        Object pykDeepcopy(java.util.IdentityHashMap<Object, Object> memo);" ] else [])
    @ [
       "    }";
     ]
    @ List.concat_map (fun n -> [ ""; tuple n ]) tuples
    @ List.concat_map (fun n -> [ ""; fn n ]) fns
    @ List.concat_map (fun (_, d) -> [ ""; d ]) polys
    (* Lists of a few hundred lines joined by @: js_of_ocaml writes a list
       literal as arrays nested as deep as it is long, and a browser
       worker loading share/pyking.js overflows its stack parsing one of
       600 (tests/test_notebook.py, the page in Chromium). *)
    @ [
        "";
        "    public static Void printLine(String line) {";
        "        System.out.println(line);";
        "        return null;";
        "    }";
        "";
        "    public static Void debugLine(String line) {";
        "        System.err.println(line);";
        "        return null;";
        "    }";
        "";
        "    public static Void printSame(String text) {";
        "        System.out.print(text);";
        "        return null;";
        "    }";
        "";
        "    public static Void errorSame(String text) {";
        "        System.err.print(text);";
        "        return null;";
        "    }";
      ]
    @ (if not copies then []
       else
      [
        "";
        "    // copy(v) (PYKING.md, \"Copying\"): a new outermost store holding what";
        "    // v's holds; a value that never changes is its own copy.";
        "    @SuppressWarnings(\"unchecked\")";
        "    public static <T> T copy(T v) {";
        "        Object c = v;";
        "        if (v instanceof PykArray) {";
        "            c = new PykArray<Object>(((PykArray<?>) v).items.clone());";
        "        } else if (v instanceof PykView) {";
        "            PykView<?> w = (PykView<?>) v;";
        "            c = new PykView<Object>(new PykArray<Object>(w.owner.items.clone()), w.offset, w.length);";
        "        } else if (v instanceof PykDynArray) {";
        "            c = new PykDynArray<Object>(new java.util.ArrayList<Object>(((PykDynArray<?>) v).items));";
        "        } else if (v instanceof PykMutMap && !(v instanceof PykMap)) {";
        "            PykMutMap<Object, Object> m = new PykMutMap<Object, Object>();";
        "            m.entries.putAll(((PykMutMap<?, ?>) v).entries);";
        "            c = m;";
        "        } else if (v instanceof Data) {";
        "            c = ((Data) v).pykCopy();";
        "        }";
        "        return (T) c;";
        "    }";
        "";
        "    // deepcopy(v): a value equal to v sharing nothing writable with it.";
        "    @SuppressWarnings(\"unchecked\")";
        "    public static <T> T deepcopy(T v) {";
        "        return (T) deepcopyIn(v, new java.util.IdentityHashMap<Object, Object>());";
        "    }";
        "";
        "    // Each store met is copied once, by identity, through `memo`, so what";
        "    // v shares and its cycles its copy shares too. Functions are shared;";
        "    // a pointer stops the copy, since the place it points at is not part";
        "    // of the value.";
        "    public static Object deepcopyIn(Object v, java.util.IdentityHashMap<Object, Object> memo) {";
        "        if (v == null || v instanceof Integer || v instanceof Double || v instanceof Boolean";
        "                || v instanceof String || v instanceof PykChar) return v;";
        "        Object known = memo.get(v);";
        "        if (known != null) return known;";
        "        if (v instanceof PykArray) {";
        "            Object[] items = ((PykArray<?>) v).items;";
        "            Object[] made = new Object[items.length];";
        "            PykArray<Object> c = new PykArray<Object>(made);";
        "            memo.put(v, c);";
        "            for (int i = 0; i < items.length; i++) made[i] = deepcopyIn(items[i], memo);";
        "            return c;";
        "        }";
        "        if (v instanceof PykView) {";
        "            PykView<?> w = (PykView<?>) v;";
        "            @SuppressWarnings(\"unchecked\")";
        "            PykView<Object> c = new PykView<Object>((PykArray<Object>) deepcopyIn(w.owner, memo), w.offset, w.length);";
        "            memo.put(v, c);";
        "            return c;";
        "        }";
        "        if (v instanceof PykDynArray) {";
        "            java.util.ArrayList<Object> made = new java.util.ArrayList<Object>();";
        "            PykDynArray<Object> c = new PykDynArray<Object>(made);";
        "            memo.put(v, c);";
        "            for (Object x : ((PykDynArray<?>) v).items) made.add(deepcopyIn(x, memo));";
        "            return c;";
        "        }";
        "        if (v instanceof PykMutMap) {";
        "            PykMutMap<Object, Object> c = v instanceof PykMap ? new PykMap<Object, Object>() : new PykMutMap<Object, Object>();";
        "            memo.put(v, c);";
        "            for (java.util.Map.Entry<Object, Object> e : ((PykMutMap<?, ?>) v).entries.entrySet())";
        "                c.entries.put(e.getKey(), deepcopyIn(e.getValue(), memo));";
        "            return c;";
        "        }";
        "        if (v instanceof PykPtr)";
        "            throw fail(\"deepcopy met a pointer, which cannot be deep-copied: the place it points at is not part of the value\");";
        "        if (v instanceof java.util.List) {";
        "            java.util.ArrayList<Object> out = new java.util.ArrayList<Object>();";
        "            for (Object x : (java.util.List<?>) v) out.add(deepcopyIn(x, memo));";
        "            return java.util.Collections.unmodifiableList(out);";
        "        }";
        "        if (v instanceof Tuple) return ((Tuple) v).pykDeepcopy(memo);";
        "        if (v instanceof Data) return ((Data) v).pykDeepcopy(memo);";
        "        return v;";
        "    }";
      ])
    @ [

        "";
        "    // A call to a method answering nothing, where a value is wanted.";
        "    public static Void unit(Runnable call) {";
        "        call.run();";
        "        return null;";
        "    }";
        "";
        "    public static void ignore(Object value) {";
        "    }";
        "";
        "    // A condition javac cannot read as a constant.";
        "    public static boolean truth(boolean value) {";
        "        return value;";
        "    }";
        "";
        "    // An int raised to an int at least 0, by repeated squaring.";
        "    public static int ipow(int base, int exponent) {";
        "        int result = 1;";
        "        while (exponent > 0) {";
        "            if (exponent % 2 == 1) result = result * base;";
        "            base = base * base;";
        "            exponent = exponent / 2;";
        "        }";
        "        return result;";
        "    }";
        "";
        "    public static <T> java.util.List<T> concat(java.util.List<T> a, java.util.List<T> b) {";
        "        java.util.ArrayList<T> out = new java.util.ArrayList<T>(a.size() + b.size());";
        "        out.addAll(a);";
        "        out.addAll(b);";
        "        return java.util.Collections.unmodifiableList(out);";
        "    }";
        "";
        "    public static <T> java.util.List<T> single(T value) {";
        "        return java.util.Collections.singletonList(value);";
        "    }";
        "";
        "    @SafeVarargs";
        "    public static <T> T[] cell(T... value) {";
        "        return value;";
        "    }";
        "";
        "    public static <A, R> R let(A value, java.util.function.Function<A, R> body) {";
        "        return body.apply(value);";
        "    }";
        "";
        "    public static <T> java.util.List<T> empty() {";
        "        return java.util.Collections.emptyList();";
        "    }";
        "";
        "    // A comprehension's `for`: over a list or an array.";
        "    public static <A, B> java.util.List<B> flatMap(Iterable<A> items, java.util.function.Function<A, java.util.List<B>> f) {";
        "        java.util.ArrayList<B> out = new java.util.ArrayList<B>();";
        "        for (A item : items) out.addAll(f.apply(item));";
        "        return java.util.Collections.unmodifiableList(out);";
        "    }";
        "";
        "    // A runtime error: what the program printed so far, then the";
        "    // message on stderr, and status 1. Answers an exception only so";
        "    // that a caller can `throw` it, which javac reads as the end.";
        "    public static RuntimeException fail(String message) {";
        "        System.out.flush();";
        "        System.err.println(\"error: \" + message);";
        "        System.err.flush();";
        "        System.exit(1);";
        "        return new IllegalStateException(message);";
        "    }";
        "";
        "    // \" element\" or \" elements\", after a count.";
        "    static String elements(int n) {";
        "        return n == 1 ? \" element\" : \" elements\";";
        "    }";
        "";
        "    // What an element is read from and written to by index: an array, a";
        "    // DynArray or a view. Every index is checked, a read's and a write's alike,";
        "    // against the length as it is then; walking one reads element i when";
        "    // turn i is reached, and goes on while i is below the length.";
        "    public static abstract class PykStore<T> implements Iterable<T> {";
        "        public abstract int size();";
        "";
        "        // Element i, unchecked, and element i written, unchecked.";
        "        abstract Object at(int i);";
        "";
        "        abstract void put(int i, Object value);";
        "";
        "        // \"an array\", \"a DynArray\" or \"a view\", for a message.";
        "        abstract String kind();";
        "";
        "        public void check(int i) {";
        "            if (i < 0 || i >= size())";
        "                throw fail(\"the index \" + i + \" is outside \" + kind() + \" of \" + size() + elements(size()));";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public T get(int i) {";
        "            check(i);";
        "            return (T) at(i);";
        "        }";
        "";
        "        public void set(int i, Object value) {";
        "            check(i);";
        "            put(i, value);";
        "        }";
        "";
        "        // Elements low up to high, copied, high the length where it is";
        "        // null; the bounds checked first.";
        "        Object[] copy(int low, Integer high) {";
        "            int n = size();";
        "            int h = high == null ? n : high;";
        "            if (low < 0 || low > h || h > n)";
        "                throw fail(\"the slice \" + low + \":\" + h + \" is outside \" + kind() + \" of \" + n + elements(n));";
        "            Object[] out = new Object[h - low];";
        "            for (int i = low; i < h; i++) out[i - low] = at(i);";
        "            return out;";
        "        }";
        "";
        "        // The elements as they are now, as a list.";
        "        @SuppressWarnings(\"unchecked\")";
        "        public java.util.List<T> toList() {";
        "            java.util.ArrayList<T> out = new java.util.ArrayList<T>(size());";
        "            for (int i = 0; i < size(); i++) out.add((T) at(i));";
        "            return java.util.Collections.unmodifiableList(out);";
        "        }";
        "";
        "        @Override";
        "        public java.util.Iterator<T> iterator() {";
        "            return new java.util.Iterator<T>() {";
        "                private int next = 0;";
        "";
        "                @Override";
        "                public boolean hasNext() {";
        "                    return next < size();";
        "                }";
        "";
        "                @Override";
        "                public T next() {";
        "                    return get(next++);";
        "                }";
        "            };";
        "        }";
        "    }";
        "";
        "    // An array: a fixed number of elements, written in place and shared";
        "    // by every name holding it.";
        "    public static final class PykArray<T> extends PykStore<T> {";
        "        final Object[] items;";
        "";
        "        PykArray(Object[] items) {";
        "            this.items = items;";
        "        }";
        "";
        "        public int size() {";
        "            return items.length;";
        "        }";
        "";
        "        Object at(int i) {";
        "            return items[i];";
        "        }";
        "";
        "        void put(int i, Object value) {";
        "            items[i] = value;";
        "        }";
        "";
        "        String kind() {";
        "            return \"an array\";";
        "        }";
        "";
        "        // a[low:high]: a new array.";
        "        public PykArray<T> slice(int low, Integer high) {";
        "            return new PykArray<T>(copy(low, high));";
        "        }";
        "";
        "        // &a[i]: element i, its index checked now.";
        "        public PykPtr<T> pointer(int i) {";
        "            check(i);";
        "            return new PykPtr<T>(this, i);";
        "        }";
        "";
        "        // view(a, i, j): elements i up to j, shared.";
        "        public PykView<T> view(int i, int j) {";
        "            if (i < 0 || i > j || j > items.length)";
        "                throw fail(\"the view \" + i + \":\" + j + \" is outside an array of \" + items.length + elements(items.length));";
        "            return new PykView<T>(this, i, j - i);";
        "        }";
        "    }";
        "";
        "    // A view (a Slice): a run of an array's elements, read and written";
        "    // where they are, in the array.";
        "    public static final class PykView<T> extends PykStore<T> {";
        "        final PykArray<T> owner;";
        "        final int offset;";
        "        final int length;";
        "";
        "        PykView(PykArray<T> owner, int offset, int length) {";
        "            this.owner = owner;";
        "            this.offset = offset;";
        "            this.length = length;";
        "        }";
        "";
        "        public int size() {";
        "            return length;";
        "        }";
        "";
        "        Object at(int i) {";
        "            return owner.items[offset + i];";
        "        }";
        "";
        "        void put(int i, Object value) {";
        "            owner.items[offset + i] = value;";
        "        }";
        "";
        "        String kind() {";
        "            return \"a view\";";
        "        }";
        "";
        "        // w[low:high]: a new array.";
        "        public PykArray<T> slice(int low, Integer high) {";
        "            return new PykArray<T>(copy(low, high));";
        "        }";
        "";
        "        // &w[i]: the array's element offset + i, the index checked now.";
        "        public PykPtr<T> pointer(int i) {";
        "            check(i);";
        "            return new PykPtr<T>(owner, offset + i);";
        "        }";
        "";
        "        // view(w, i, j): a view of the same array, the offsets added.";
        "        public PykView<T> view(int i, int j) {";
        "            if (i < 0 || i > j || j > length)";
        "                throw fail(\"the view \" + i + \":\" + j + \" is outside a view of \" + length + elements(length));";
        "            return new PykView<T>(owner, offset + i, j - i);";
        "        }";
        "    }";
      ]
    @ [
        "";
        "    // A DynArray: an array that grows and shrinks at run time, shared by every";
        "    // name holding it.";
        "    public static final class PykDynArray<T> extends PykStore<T> {";
        "        final java.util.ArrayList<Object> items;";
        "";
        "        PykDynArray(java.util.ArrayList<Object> items) {";
        "            this.items = items;";
        "        }";
        "";
        "        public int size() {";
        "            return items.size();";
        "        }";
        "";
        "        Object at(int i) {";
        "            return items.get(i);";
        "        }";
        "";
        "        void put(int i, Object value) {";
        "            items.set(i, value);";
        "        }";
        "";
        "        String kind() {";
        "            return \"a DynArray\";";
        "        }";
        "";
        "        public Void push(Object value) {";
        "            items.add(value);";
        "            return null;";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public T pop() {";
        "            if (items.isEmpty()) throw fail(\"pop from an empty DynArray\");";
        "            return (T) items.remove(items.size() - 1);";
        "        }";
        "";
        "        public Void insert(int i, Object value) {";
        "            if (i < 0 || i > items.size())";
        "                throw fail(\"insert's index \" + i + \" is outside 0 to \" + items.size() + \", the DynArray's length\");";
        "            items.add(i, value);";
        "            return null;";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public T remove(int i) {";
        "            check(i);";
        "            return (T) items.remove(i);";
        "        }";
        "";
        "        public Void clear() {";
        "            items.clear();";
        "            return null;";
        "        }";
        "";
        "        // v[low:high]: a new DynArray.";
        "        public PykDynArray<T> slice(int low, Integer high) {";
        "            return new PykDynArray<T>(new java.util.ArrayList<Object>(java.util.Arrays.asList(copy(low, high))));";
        "        }";
        "    }";
        "";
        "    // A pointer: a place -- slot 0 of a `var`'s cell, an element of an";
        "    // array, a field of a mutable struct -- read and written where it is. Two";
        "    // are equal when they name one place: the same store, the same slot.";
        "    public static final class PykPtr<T> {";
        "        final Object store;";
        "        final int slot;";
        "";
        "        PykPtr(Object store, int slot) {";
        "            this.store = store;";
        "            this.slot = slot;";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public T get() {";
        "            if (store instanceof PykArray) return (T) ((PykArray<?>) store).items[slot];";
        "            if (store instanceof Struct) return (T) ((Struct) store).pykFields()[slot];";
        "            return (T) ((Object[]) store)[slot];";
        "        }";
        "";
        "        public Void set(Object value) {";
        "            if (store instanceof PykArray) ((PykArray<?>) store).items[slot] = value;";
        "            else if (store instanceof Struct) ((Struct) store).pykSet(slot, value);";
        "            else ((Object[]) store)[slot] = value;";
        "            return null;";
        "        }";
        "";
        "        @Override";
        "        public boolean equals(Object other) {";
        "            return other instanceof PykPtr && ((PykPtr<?>) other).store == store && ((PykPtr<?>) other).slot == slot;";
        "        }";
        "";
        "        @Override";
        "        public int hashCode() {";
        "            return 31 * System.identityHashCode(store) + slot;";
        "        }";
        "    }";
        "";
        "    // &x: the cell of a `var` a pointer is taken to.";
        "    public static <T> PykPtr<T> pointer(T[] cell, int slot) {";
        "        return new PykPtr<T>(cell, slot);";
        "    }";
        "";
        "    // &s.f: field `slot` of a mutable struct.";
        "    public static <T> PykPtr<T> pointer(Struct struct, int slot) {";
        "        return new PykPtr<T>(struct, slot);";
        "    }";
        "    // dynarray(): no elements.";
        "    public static <T> PykDynArray<T> dynarrayEmpty() {";
        "        return new PykDynArray<T>(new java.util.ArrayList<Object>());";
        "    }";
        "";
        "    // dynarray(xs): the list's elements.";
        "    public static <T> PykDynArray<T> dynarrayOfList(java.util.List<T> list) {";
        "        return new PykDynArray<T>(new java.util.ArrayList<Object>(list));";
        "    }";
        "";
        "    // copy_into(dst, src): src's elements over dst's first ones, right";
        "    // where the two are runs of one array that overlap (arraycopy is a";
        "    // memmove).";
        "    public static Void copyInto(PykStore<?> dst, PykStore<?> src) {";
        "        int n = src.size();";
        "        int m = dst.size();";
        "        if (n > m) throw fail(\"copy_into copies \" + n + elements(n) + \" into \" + m);";
        "        System.arraycopy(storage(src), start(src), storage(dst), start(dst), n);";
        "        return null;";
        "    }";
        "";
        "    private static Object[] storage(PykStore<?> run) {";
        "        return run instanceof PykView ? ((PykView<?>) run).owner.items : ((PykArray<?>) run).items;";
        "    }";
        "";
        "    private static int start(PykStore<?> run) {";
        "        return run instanceof PykView ? ((PykView<?>) run).offset : 0;";
        "    }";
        "";
        "    // xs[low:high]: a new list, the bounds checked.";
        "    public static <T> java.util.List<T> slice(java.util.List<T> list, int low, Integer high) {";
        "        int n = list.size();";
        "        int h = high == null ? n : high;";
        "        if (low < 0 || low > h || h > n)";
        "            throw fail(\"the slice \" + low + \":\" + h + \" is outside a list of \" + n + elements(n));";
        "        return java.util.Collections.unmodifiableList(new java.util.ArrayList<T>(list.subList(low, h)));";
        "    }";
        "";
        "    // s[low:high]: by code point, the bounds checked.";
        "    public static String slice(String s, int low, Integer high) {";
        "        int n = s.codePointCount(0, s.length());";
        "        int h = high == null ? n : high;";
        "        if (low < 0 || low > h || h > n)";
        "            throw fail(\"the slice \" + low + \":\" + h + \" is outside a String of \" + n + elements(n));";
        "        return s.substring(s.offsetByCodePoints(0, low), s.offsetByCodePoints(0, h));";
        "    }";
        "";
        "    // A MutMap: its entries in the order their keys were first put, keys";
        "    // compared and hashed by their own equals and hashCode, which are";
        "    // Pyking's `==` for every type a key can have. Shared by every name";
        "    // holding it. `version` counts the keys put and taken, which a walk";
        "    // over the keys watches.";
        "    public static class PykMutMap<K, V> implements Iterable<K> {";
        "        final java.util.LinkedHashMap<Object, Object> entries = new java.util.LinkedHashMap<Object, Object>();";
        "        private int version = 0;";
        "";
        "        public int size() {";
        "            return entries.size();";
        "        }";
        "";
        "        // What a message calls it.";
        "        String word() {";
        "            return \"MutMap\";";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public V get(Object key) {";
        "            if (!entries.containsKey(key)) throw fail(\"the \" + word() + \" has no key \" + show(key));";
        "            return (V) entries.get(key);";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public V get(Object key, V otherwise) {";
        "            return entries.containsKey(key) ? (V) entries.get(key) : otherwise;";
        "        }";
        "";
        "        public boolean has(Object key) {";
        "            return entries.containsKey(key);";
        "        }";
        "";
        "        // A new key at the end; a key already there keeps its place.";
        "        public Void put(Object key, Object value) {";
        "            if (!entries.containsKey(key)) version++;";
        "            entries.put(key, value);";
        "            return null;";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public V remove(Object key) {";
        "            if (!entries.containsKey(key)) throw fail(\"the MutMap has no key \" + show(key) + \" to remove\");";
        "            version++;";
        "            return (V) entries.remove(key);";
        "        }";
        "";
        "        public Void discard(Object key) {";
        "            if (entries.containsKey(key)) {";
        "                version++;";
        "                entries.remove(key);";
        "            }";
        "            return null;";
        "        }";
        "";
        "        public Void clear() {";
        "            entries.clear();";
        "            version++;";
        "            return null;";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public java.util.List<K> keys() {";
        "            return java.util.Collections.unmodifiableList(new java.util.ArrayList<K>((java.util.Set<K>) (Object) entries.keySet()));";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public java.util.List<V> values() {";
        "            return java.util.Collections.unmodifiableList(new java.util.ArrayList<V>((java.util.Collection<V>) (Object) entries.values()));";
        "        }";
        "";
        "        @SuppressWarnings(\"unchecked\")";
        "        public java.util.List<T2<K, V>> items() {";
        "            java.util.ArrayList<T2<K, V>> out = new java.util.ArrayList<T2<K, V>>(entries.size());";
        "            for (java.util.Map.Entry<Object, Object> e : entries.entrySet()) out.add(new T2<K, V>((K) e.getKey(), (V) e.getValue()));";
        "            return java.util.Collections.unmodifiableList(out);";
        "        }";
        "";
        "        // The keys in order. A key put or taken while it walks stops the";
        "        // program at the next step, the last one too; a value replaced";
        "        // does not.";
        "        @Override";
        "        public java.util.Iterator<K> iterator() {";
        "            final java.util.Iterator<Object> keys = entries.keySet().iterator();";
        "            final int seen = version;";
        "            return new java.util.Iterator<K>() {";
        "                @Override";
        "                public boolean hasNext() {";
        "                    if (version != seen) throw fail(\"the MutMap changed while a for loop was reading it\");";
        "                    return keys.hasNext();";
        "                }";
        "";
        "                @Override";
        "                @SuppressWarnings(\"unchecked\")";
        "                public K next() {";
        "                    return (K) keys.next();";
        "                }";
        "            };";
        "        }";
        "    }";
      ]
    @ [
        "";
        "    // A Map: a MutMap nothing writes once it is made, `==` to another";
        "    // with the same keys, each with an equal value, in whatever order.";
        "    public static final class PykMap<K, V> extends PykMutMap<K, V> {";
        "        @Override";
        "        String word() {";
        "            return \"Map\";";
        "        }";
        "    }";
        "";
        "    // map(): no entries.";
        "    public static <K, V> PykMap<K, V> mapEmpty() {";
        "        return new PykMap<K, V>();";
        "    }";
        "";
        "    // map(pairs): as mutmap(pairs).";
        "    public static <K, V> PykMap<K, V> mapOfList(java.util.List<T2<K, V>> pairs) {";
        "        PykMap<K, V> out = new PykMap<K, V>();";
        "        for (T2<K, V> pair : pairs) {";
        "            Object[] kv = pair.pykItems();";
        "            out.put(kv[0], kv[1]);";
        "        }";
        "        return out;";
        "    }";
        "";
        "    // panic(message): a runtime error, answering whatever type is wanted.";
        "    public static <T> T panic(String message) {";
        "        throw fail(message);";
        "    }";
        "";
        "    // mutmap(): no entries.";
        "    public static <K, V> PykMutMap<K, V> mutmapEmpty() {";
        "        return new PykMutMap<K, V>();";
        "    }";
        "";
        "    // mutmap(pairs): a key given twice keeps its first place and its last";
        "    // value.";
        "    public static <K, V> PykMutMap<K, V> mutmapOfList(java.util.List<T2<K, V>> pairs) {";
        "        PykMutMap<K, V> out = new PykMutMap<K, V>();";
        "        for (T2<K, V> pair : pairs) {";
        "            Object[] kv = pair.pykItems();";
        "            out.put(kv[0], kv[1]);";
        "        }";
        "        return out;";
        "    }";
        "";
        "    // Pyking's `==` on two values of one type: lists and tuples part by";
        "    // part, datatypes by constructor and then field by field, Maps by";
        "    // their entries in whatever order, a Float by IEEE's == (nan is not";
        "    // itself; -0.0 is 0.0), anything else by its own equals.";
        "    public static boolean equal(Object a, Object b) {";
        "        if (a == null || b == null) return a == b;";
        "        if (a instanceof Double && b instanceof Double) return ((Double) a).doubleValue() == ((Double) b).doubleValue();";
        "        if (a instanceof java.util.List && b instanceof java.util.List) {";
        "            java.util.List<?> x = (java.util.List<?>) a;";
        "            java.util.List<?> y = (java.util.List<?>) b;";
        "            if (x.size() != y.size()) return false;";
        "            java.util.Iterator<?> i = x.iterator();";
        "            java.util.Iterator<?> j = y.iterator();";
        "            while (i.hasNext()) if (!equal(i.next(), j.next())) return false;";
        "            return true;";
        "        }";
        "        if (a instanceof PykMap && b instanceof PykMap) {";
        "            java.util.LinkedHashMap<Object, Object> x = ((PykMap<?, ?>) a).entries;";
        "            java.util.LinkedHashMap<Object, Object> y = ((PykMap<?, ?>) b).entries;";
        "            if (x.size() != y.size()) return false;";
        "            for (java.util.Map.Entry<Object, Object> e : x.entrySet())";
        "                if (!y.containsKey(e.getKey()) || !equal(e.getValue(), y.get(e.getKey()))) return false;";
        "            return true;";
        "        }";
        "        if (a instanceof Tuple && b instanceof Tuple) return equalAll(((Tuple) a).pykItems(), ((Tuple) b).pykItems());";
        "        if (a instanceof Data && b instanceof Data)";
        "            return ((Data) a).pykTag().equals(((Data) b).pykTag()) && equalAll(((Data) a).pykFields(), ((Data) b).pykFields());";
        "        return a.equals(b);";
        "    }";
        "";
        "    private static boolean equalAll(Object[] a, Object[] b) {";
        "        if (a.length != b.length) return false;";
        "        for (int i = 0; i < a.length; i++) if (!equal(a[i], b[i])) return false;";
        "        return true;";
        "    }";
        "";
        "    // A hash agreeing with equal: what a java8 tuple's or datatype's";
        "    // hashCode is, so that one can be a MutMap's key.";
        "    public static int hash(Object value) {";
        "        if (value == null) return 0;";
        "        if (value instanceof java.util.List) {";
        "            int h = 1;";
        "            for (Object item : (java.util.List<?>) value) h = 31 * h + hash(item);";
        "            return h;";
        "        }";
        "        if (value instanceof Tuple) return hashAll(1, ((Tuple) value).pykItems());";
        "        if (value instanceof Data) return hashAll(((Data) value).pykTag().hashCode(), ((Data) value).pykFields());";
        "        return value.hashCode();";
        "    }";
        "";
        "    private static int hashAll(int h, Object[] parts) {";
        "        for (Object part : parts) h = 31 * h + hash(part);";
        "        return h;";
        "    }";
        "";
        "    // Room for an array of n elements, n checked first.";
        "    private static Object[] slots(int n) {";
        "        if (n < 0) throw fail(\"an array's size is never negative, and this one is \" + n);";
        "        try {";
        "            return new Object[n];";
        "        } catch (OutOfMemoryError tooBig) {";
        "            throw fail(\"an array of \" + n + \" elements is more than this machine can hold\");";
        "        }";
        "    }";
        "";
        "    // array(xs): the list's elements.";
        "    public static <T> PykArray<T> arrayOfList(java.util.List<T> list) {";
        "        Object[] items = slots(list.size());";
        "        int i = 0;";
        "        for (T item : list) items[i++] = item;";
        "        return new PykArray<T>(items);";
        "    }";
        "";
        "    // array(n, v): n elements, every one the value v.";
        "    public static <T> PykArray<T> arrayFill(int n, T value) {";
        "        Object[] items = slots(n);";
        "        java.util.Arrays.fill(items, value);";
        "        return new PykArray<T>(items);";
        "    }";
        "";
        "    // array(n, f): element i is f(i), made in index order.";
        "    public static <T> PykArray<T> arrayInit(int n, java.util.function.Function<Integer, T> f) {";
        "        Object[] items = slots(n);";
        "        for (int i = 0; i < n; i++) items[i] = f.apply(i);";
        "        return new PykArray<T>(items);";
        "    }";
        "";
        "    // array(n, seed, f): each element and the next state from f of the";
        "    // state before; the last state is dropped.";
        "    public static <T, S> PykArray<T> arrayUnfold(int n, S seed, java.util.function.Function<S, T2<T, S>> f) {";
        "        Object[] items = slots(n);";
        "        S state = seed;";
        "        for (int i = 0; i < n; i++) {";
        "            T2<T, S> step = f.apply(state);";
        (match shape with Java8 -> "            items[i] = step.a0;" | _ -> "            items[i] = step.a0();");
        (match shape with Java8 -> "            state = step.a1;" | _ -> "            state = step.a1();");
        "        }";
        "        return new PykArray<T>(items);";
        "    }";
        "";
        "    public static java.util.List<Integer> range(int stop) {";
        "        return range(0, stop, 1);";
        "    }";
        "";
        "    public static java.util.List<Integer> range(int start, int stop) {";
        "        return range(start, stop, 1);";
        "    }";
        "";
        "    public static java.util.List<Integer> range(int start, int stop, int step) {";
        "        if (step == 0) throw new IllegalArgumentException(\"'range' step must not be zero\");";
        "        java.util.ArrayList<Integer> out = new java.util.ArrayList<Integer>();";
        "        for (int n = start; step > 0 ? n < stop : n > stop; n += step) out.add(n);";
        "        return java.util.Collections.unmodifiableList(out);";
        "    }";
        "";
        "    // A Char: one Unicode code point. A class of its own, so that print";
        "    // tells it from an Integer and a String.";
        "    public static final class PykChar implements Comparable<PykChar> {";
        "        public final int code;";
        "";
        "        public PykChar(int code) {";
        "            this.code = code;";
        "        }";
        "";
        "        @Override";
        "        public boolean equals(Object other) {";
        "            return other instanceof PykChar && ((PykChar) other).code == code;";
        "        }";
        "";
        "        @Override";
        "        public int hashCode() {";
        "            return code;";
        "        }";
        "";
        "        @Override";
        "        public int compareTo(PykChar other) {";
        "            return Integer.compare(code, other.code);";
        "        }";
        "";
        "        @Override";
        "        public String toString() {";
        "            return new String(Character.toChars(code));";
        "        }";
        "    }";
        "";
        "    public static PykChar chr(int code) {";
        "        return new PykChar(code);";
        "    }";
        "";
        "    // The Char of a code point, or '\\0' where n is none.";
        "    public static PykChar charOfInt(int n) {";
        "        return new PykChar(n >= 0 && n <= 0x10FFFF && !(n >= 0xD800 && n <= 0xDFFF) ? n : 0);";
        "    }";
        "";
        "    // A String's first Char, or '\\0' for \"\".";
        "    public static PykChar charOfString(String s) {";
        "        return new PykChar(s.isEmpty() ? 0 : s.codePointAt(0));";
        "    }";
        "";
        "    // s[i]: the i-th code point, counting from 0.";
        "    public static PykChar charAt(String s, int i) {";
        "        if (i < 0 || i >= s.codePointCount(0, s.length()))";
        "            throw new IndexOutOfBoundsException(\"String index \" + i + \" out of range\");";
        "        return new PykChar(s.codePointAt(s.offsetByCodePoints(0, i)));";
        "    }";
        "";
        "    // A String's Chars, in order: what `for c in s` walks.";
        "    public static java.util.List<PykChar> chars(String s) {";
        "        java.util.ArrayList<PykChar> out = new java.util.ArrayList<PykChar>();";
        "        for (int k = 0; k < s.length(); k = s.offsetByCodePoints(k, 1)) out.add(new PykChar(s.codePointAt(k)));";
        "        return java.util.Collections.unmodifiableList(out);";
        "    }";
        "";
        "    // A String's length in code points, as Pyking counts it.";
        "    public static int len(String s) {";
        "        return s.codePointCount(0, s.length());";
        "    }";
        "";
        "    // What print writes for a value: a String or a Char bare, everything";
        "    // else as it is written inside another value.";
        "    public static String str(Object value) {";
        "        if (value instanceof String) return (String) value;";
        "        if (value instanceof PykChar) return value.toString();";
        "        return show(value);";
        "    }";
        "";
        "    // print's line of several values: each written only once all of";
        "    // them are worked out, which Java does before it calls this.";
        "    public static String line(Object... values) {";
        "        StringBuilder out = new StringBuilder();";
        "        for (int i = 0; i < values.length; i++) {";
        "            if (i > 0) out.append(' ');";
        "            out.append(str(values[i]));";
        "        }";
        "        return out.toString();";
        "    }";
        "";
        "    public static String show(Object value) {";
        "        StringBuilder out = new StringBuilder();";
        "        write(out, value, java.util.Collections.newSetFromMap(new java.util.IdentityHashMap<Object, Boolean>()));";
        "        return out.toString();";
        "    }";
        "";
        "    // path: the stores, MutMaps and datatype values writing is inside";
        "    // of. One met again inside itself -- a cycle, which only a store, a";
        "    // MutMap or a mutable struct can make -- is written `...`; one that is";
        "    // only shared is written in full wherever it is.";
        "    private static void write(StringBuilder out, Object value, java.util.Set<Object> path) {";
        "        if (value == null) {";
        "            out.append(\"()\");";
        "        } else if (value instanceof String) {";
        "            out.append(quote((String) value));";
        "        } else if (value instanceof PykChar) {";
        "            out.append(quoteChar((PykChar) value));";
        "        } else if (value instanceof Double) {";
        "            out.append(floatStr((Double) value));";
        "        } else if (value instanceof java.util.List) {";
        "            out.append('[');";
        "            boolean first = true;";
        "            for (Object item : (java.util.List<?>) value) {";
        "                if (!first) out.append(\", \");";
        "                first = false;";
        "                write(out, item, path);";
        "            }";
        "            out.append(']');";
        "        } else if (value instanceof PykStore) {";
        "            // A view is on the path as the array it is of.";
        "            PykStore<?> store = (PykStore<?>) value;";
        "            Object self = store instanceof PykView ? ((PykView<?>) store).owner : store;";
        "            if (!path.add(self)) {";
        "                out.append(\"...\");";
        "                return;";
        "            }";
        "            out.append(store instanceof PykDynArray ? \"dynarray([\" : store instanceof PykView ? \"view([\" : \"array([\");";
        "            for (int i = 0; i < store.size(); i++) {";
        "                if (i > 0) out.append(\", \");";
        "                write(out, store.at(i), path);";
        "            }";
        "            out.append(\"])\");";
        "            path.remove(self);";
        "        } else if (value instanceof PykPtr) {";
        "            // What it points at now, never an address; on the path as the";
        "            // store it points into.";
        "            Object store = ((PykPtr<?>) value).store;";
        "            if (!path.add(store)) {";
        "                out.append(\"...\");";
        "                return;";
        "            }";
        "            out.append(\"Ptr(\");";
        "            write(out, ((PykPtr<?>) value).get(), path);";
        "            out.append(')');";
        "            path.remove(store);";
        "        } else if (value instanceof PykMutMap) {";
        "            if (!path.add(value)) {";
        "                out.append(\"...\");";
        "                return;";
        "            }";
        "            out.append(value instanceof PykMap ? \"map([\" : \"mutmap([\");";
        "            boolean first = true;";
        "            for (java.util.Map.Entry<Object, Object> entry : ((PykMutMap<?, ?>) value).entries.entrySet()) {";
        "                if (!first) out.append(\", \");";
        "                first = false;";
        "                out.append('(');";
        "                write(out, entry.getKey(), path);";
        "                out.append(\", \");";
        "                write(out, entry.getValue(), path);";
        "                out.append(')');";
        "            }";
        "            out.append(\"])\");";
        "            path.remove(value);";
        "        } else if (value instanceof Obj && ((Obj) value).pykShow() != null) {";
        "            out.append(((Obj) value).pykShow());";
        "        } else if (value instanceof Data) {";
        "            Data data = (Data) value;";
        "            Object[] fields = data.pykFields();";
        "            if (fields.length == 0) {";
        "                out.append(data.pykTag());";
        "                return;";
        "            }";
        "            if (!path.add(value)) {";
        "                out.append(\"...\");";
        "                return;";
        "            }";
        "            out.append(data.pykTag()).append('(');";
        "            int[] hidden = value instanceof Obj ? ((Obj) value).pykPrivate() : null;";
        "            for (int i = 0; i < fields.length; i++) {";
        "                if (i > 0) out.append(\", \");";
        "                if (hidden != null && java.util.Arrays.binarySearch(hidden, i) >= 0) out.append('_');";
        "                else write(out, fields[i], path);";
        "            }";
        "            out.append(')');";
        "            path.remove(value);";
        "        } else if (value instanceof Tuple) {";
        "            Object[] parts = ((Tuple) value).pykItems();";
        "            out.append('(');";
        "            for (int i = 0; i < parts.length; i++) {";
        "                if (i > 0) out.append(\", \");";
        "                write(out, parts[i], path);";
        "            }";
        "            out.append(parts.length == 1 ? \",)\" : \")\");";
        "        } else {";
        "            out.append(String.valueOf(value));";
        "        }";
        "    }";
      ]
    @ [
        "";
        "    // A String inside another value: in double quotes, escaped.";
        "    private static String quote(String text) {";
        "        StringBuilder out = new StringBuilder(\"\\\"\");";
        "        for (int i = 0; i < text.length(); i++) {";
        "            char c = text.charAt(i);";
        "            switch (c) {";
        "                case '\\\\': out.append(\"\\\\\\\\\"); break;";
        "                case '\"': out.append(\"\\\\\\\"\"); break;";
        "                case '\\n': out.append(\"\\\\n\"); break;";
        "                case '\\t': out.append(\"\\\\t\"); break;";
        "                case '\\r': out.append(\"\\\\r\"); break;";
        "                case '\\0': out.append(\"\\\\0\"); break;";
        "                default: out.append(c);";
        "            }";
        "        }";
        "        return out.append('\"').toString();";
        "    }";
        "";
        "    // A Char inside another value: in single quotes, escaped.";
        "    private static String quoteChar(PykChar c) {";
        "        switch (c.code) {";
        "            case '\\'': return \"'\\\\''\";";
        "            case '\\\\': return \"'\\\\\\\\'\";";
        "            case '\\n': return \"'\\\\n'\";";
        "            case '\\t': return \"'\\\\t'\";";
        "            case '\\r': return \"'\\\\r'\";";
        "            case 0: return \"'\\\\0'\";";
        "            default: return \"'\" + c + \"'\";";
        "        }";
        "    }";
        "";
        "    // A Float written the way Pyking writes one. Locale.ROOT, since a";
        "    // comma is the decimal separator in some locales.";
        "    public static String floatStr(double x) {";
        "        if (Double.isNaN(x)) return \"nan\";";
        "        if (x == Double.POSITIVE_INFINITY) return \"inf\";";
        "        if (x == Double.NEGATIVE_INFINITY) return \"-inf\";";
        "        String sign = (x < 0.0 || (x == 0.0 && 1.0 / x < 0.0)) ? \"-\" : \"\";";
        "        double a = java.lang.Math.abs(x);";
        "        if (a == 0.0) return sign + \"0.0\";";
        "        String s = \"\";";
        "        for (int p = 0; p <= 16; p++) {";
        "            s = String.format(java.util.Locale.ROOT, \"%.\" + p + \"e\", a);";
        "            if (Double.parseDouble(s) == a) break;";
        "        }";
        "        int at = s.indexOf('e');";
        "        String digits = s.substring(0, at).replace(\".\", \"\");";
        "        int decpt = Integer.parseInt(s.substring(at + 1)) + 1;";
        "        int n = digits.length();";
        "        while (n > 1 && digits.charAt(n - 1) == '0') n--;";
        "        digits = digits.substring(0, n);";
        "        if (decpt <= -4 || decpt > 16) {";
        "            String mantissa = n == 1 ? digits : digits.charAt(0) + \".\" + digits.substring(1);";
        "            return sign + mantissa + \"e\" + (decpt - 1);";
        "        }";
        "        StringBuilder out = new StringBuilder(sign);";
        "        if (decpt <= 0) {";
        "            out.append(\"0.\");";
        "            for (int i = 0; i < -decpt; i++) out.append('0');";
        "            return out.append(digits).toString();";
        "        }";
        "        if (decpt >= n) {";
        "            out.append(digits);";
        "            for (int i = 0; i < decpt - n; i++) out.append('0');";
        "            return out.append(\".0\").toString();";
        "        }";
        "        return out.append(digits, 0, decpt).append('.').append(digits.substring(decpt)).toString();";
        "    }";
        "";
        "    // The conversions Java's own would get wrong (builtin.ml, \"what a";
        "    // conversion reads\").";
        "    public static int intOfString(String s) {";
        "        if (!s.matches(\"[+-]?[0-9]+\")) return 0;";
        "        try {";
        "            long n = Long.parseLong(s.startsWith(\"+\") ? s.substring(1) : s);";
        "            return n >= -2147483648L && n <= 2147483647L ? (int) n : 0;";
        "        } catch (NumberFormatException tooLong) {";
        "            return 0;";
        "        }";
        "    }";
        "";
        "    public static int truncate(double x) {";
        "        if (Double.isNaN(x) || x <= -2147483649.0 || x >= 2147483648.0) return 0;";
        "        return (int) x;";
        "    }";
        "";
        "    public static double floatOfString(String s) {";
        "        if (s.equals(\"inf\") || s.equals(\"+inf\")) return Double.POSITIVE_INFINITY;";
        "        if (s.equals(\"-inf\")) return Double.NEGATIVE_INFINITY;";
        "        if (!s.matches(\"[+-]?[0-9]+(\\\\.[0-9]+)?([eE][+-]?[0-9]+)?\")) return Double.NaN;";
        "        return Double.parseDouble(s);";
        "    }";
        "}";
        "";
      ])
