(** `?` and `??` removed, after the type checker and before elaborate.ml
    reads the program: each becomes a value-form `match` the statement
    holding it is preceded by, and the place it stood is the name that
    `match` binds. What comes out is ordinary Pyking, so no backend and
    not the interpreter knows either operator exists (PYKING.md, "The
    `?` and `??` operators").

      t = e?           __try__7 = match e:
                           case Ok(__try__8): __try__8
                           case Error(__try__9): return Error(__try__9)
                       t = __try__7

    `??` is the same `match` with the default as its other arm, so the
    default is worked out only where there is no value. The checker does
    not run again: each node built here is given its type from what it
    already worked out -- the operand's type in `tmap`, and the
    function's result type, which it records under the `?` as
    `Tried` (typesystem.ml).

    Evaluation order is kept. A `match` is a statement, so the parts of
    an expression worked out before a `?` are bound to names first,
    `f(a(), g()?)` becoming `a()` bound, then the `match`, then the call;
    and a `?` that might not run -- a branch of an `if ... then ...
    else`, the right of a Bool `and` or `or`, the default of a `??` --
    stays inside a value-form `if` or `match` of its own, which runs it
    only where the original would have. parser.ml refuses `?` and `??`
    where no statement can stand before them (a lambda, a
    comprehension, a `while` condition, a `case` guard, a default).

    Data structures:
      work -- the symbols handed out and the types recorded for them.

    Functions:
      program qmap tmap stmts -- one module with `?` and `??` removed.
      generated_name name -- whether the pass made this name up. *)

open Lexer
open Syntax
open Typesystem

(* What every name this pass makes up is built around. *)
let marker = "__try__"

(** Whether this name is one the pass made up rather than one the
    program wrote. string -> bool *)
let generated_name name =
  let width = String.length marker in
  let rec at i =
    if i + width > String.length name then false
    else if String.sub name i width = marker then true
    else at (i + 1)
  in
  at 0

(** The symbols handed out, the types recorded for the nodes built, and
    what the checker resolved each `?` to. *)
type work = { next : int; tmap : typ IntMap.t; qmap : resolution IntMap.t }

(** A symbol of its own, with its type recorded. work -> typ -> (int, work) *)
let node work type_ =
  (work.next, { work with next = work.next + 1; tmap = IntMap.add work.next type_ work.tmap })

(** A made-up name, from a symbol nothing else has. work -> (string, work) *)
let fresh_name work = (marker ^ string_of_int work.next, { work with next = work.next + 1 })

(** The type the checker recorded for a node. work -> int -> info -> typ *)
let type_at work sym i =
  match IntMap.find_opt sym work.tmap with
  | Some t -> t
  | None ->
      invalid_arg
        (Printf.sprintf "%s:%d:%d: lower_try.ml found no type for a node" i.file i.row1 i.col1)

(** Whether an expression holds a `?` or a `??` anywhere in it. expr -> bool *)
let holds e =
  Walk.exists (function Walk.NExpr (ETry _ | ECoalesce _) -> true | _ -> false) (Walk.NExpr e)

(** What a `?` or a `??` takes apart: the constructor holding the value,
    the one standing for its absence, and whether that one holds an
    error. typ -> (string * string * typ option) *)
let shape type_ =
  match type_ with
  | TCon (_, _, [ _ ], _) -> ("Some", "None", None)
  | TCon (_, _, [ _; error ], _) -> ("Ok", "Error", Some error)
  | _ -> invalid_arg "lower_try.ml: '?' on neither an Option nor a Result"

(** A name, typed. info -> string -> typ -> work -> (expr, work) *)
let var i name type_ work =
  let s, work = node work type_ in
  (EVar (i, name, s), work)

(** An expression statement, typed as its expression. info -> expr -> work
    -> (stmt, work) *)
let expr_stmt i e work =
  let s, work = node work (type_at work (expr_sym e) i) in
  (SExprStmt (i, e, s), work)

(** `name = <value-form statement>`, the statement worth `type_`, and the
    name it binds as an expression. info -> stmt -> typ -> work ->
    (stmt, expr, work) *)
let bind_value i inner type_ work =
  let name, work = fresh_name work in
  let target_sym, work = node work type_ in
  let binding_sym, work = node work type_ in
  let read, work = var i name type_ work in
  (SLetStmt (i, TargetName (i, name, target_sym), inner, None, binding_sym, false), read, work)

(** `name = e`, and the name as an expression. info -> expr -> work ->
    (stmt, expr, work) *)
let bind_expr i e work =
  let type_ = type_at work (expr_sym e) i in
  let name, work = fresh_name work in
  let target_sym, work = node work type_ in
  let binding_sym, work = node work type_ in
  let read, work = var i name type_ work in
  (SLet (i, TargetName (i, name, target_sym), e, None, binding_sym, false, false), read, work)

(** A constructor pattern of one field binding a fresh name -- or
    matching it with `_`, where nothing reads it -- or of none.
    ?bind:bool -> info -> string -> typ -> typ option -> work -> (pattern,
    expr option, work) -- the pattern, and the name it binds read as an
    expression. *)
let constructor_pattern ?(bind = true) i name matched field work =
  let pattern_sym, work = node work matched in
  match field with
  | None -> (PConstructor (i, None, name, [], [], pattern_sym), None, work)
  | Some field_type when not bind ->
      let wildcard_sym, work = node work field_type in
      (PConstructor (i, None, name, [ PWildcard (i, wildcard_sym) ], [], pattern_sym), None, work)
  | Some field_type ->
      let bound, work = fresh_name work in
      let capture_sym, work = node work field_type in
      let read, work = var i bound field_type work in
      (PConstructor (i, None, name, [ PCapture (i, bound, capture_sym) ], [], pattern_sym), Some read, work)

(** A `match` of `subject` whose value arm is worth what it holds and
    whose other arm is `absent`, given the error where there is one and
    `keep_error` asks for it. ?keep_error:bool -> info -> expr -> typ ->
    (expr option -> work -> ([stmt], work)) -> work -> (stmt, work) *)
let taken_apart ?(keep_error = true) i subject value_type absent work =
  let subject_type = type_at work (expr_sym subject) i in
  let present, missing, error = shape subject_type in
  let value_pattern, value_read, work =
    constructor_pattern i present subject_type (Some value_type) work
  in
  let missing_pattern, error_read, work =
    constructor_pattern ~bind:keep_error i missing subject_type error work
  in
  let value_body, work = expr_stmt i (Option.get value_read) work in
  let missing_body, work = absent error_read work in
  let first_case, work = node work value_type in
  let second_case, work = node work value_type in
  let match_sym, work = node work value_type in
  ( SMatch
      ( i,
        subject,
        [
          MatchCase (i, value_pattern, None, [ value_body ], first_case);
          MatchCase (i, missing_pattern, None, missing_body, second_case);
        ],
        match_sym ),
    work )

(** The constant parts of an expression: what binding to a name first
    could not change. A name is one too -- the callee of a call most of
    all, which may be a builtin and no value at all. expr -> bool *)
let constant e =
  match e with
  | EInt _ | EFloat _ | EString _ | EChar _ | EBool _ | EVar _ | EQualified _ -> true
  | EConstruct (_, _, _, [], _) -> true
  (* A module's function, `text.upper`, or a method reached through a
     name: reading it changes nothing, and it stays the callee it was
     rather than becoming a function value. *)
  | EField (_, EVar _, _, _) -> true
  | _ -> false

(** One expression with its `?`s and `??`s removed: the statements to
    run before it, in order, and what stands in its place.
    work -> expr -> ([stmt], expr, work) *)
let rec lift work e =
  if not (holds e) then ([], e, work)
  else
    match e with
    | ETry (i, operand, s) ->
        let before, operand, work = lift work operand in
        let value_type = type_at work s i in
        let returned =
          match IntMap.find_opt s work.qmap with
          | Some (Tried t) -> t
          | _ -> invalid_arg "lower_try.ml: a '?' the checker did not resolve"
        in
        let give_back error_read work =
          let _, missing, _ = shape returned in
          let args = match error_read with Some read -> [ (None, read) ] | None -> [] in
          let made, work = node work returned in
          let returned_sym, work = node work returned in
          ([ SReturn (i, EConstruct (i, None, missing, args, made), returned_sym) ], work)
        in
        let taken, work = taken_apart i operand value_type give_back work in
        let binding, read, work = bind_value i taken value_type work in
        (before @ [ binding ], read, work)
    | ECoalesce (i, left, right, s) ->
        let before, left, work = lift work left in
        let value_type = type_at work s i in
        let otherwise _ work =
          let right_before, right, work = lift work right in
          let last, work = expr_stmt i right work in
          (right_before @ [ last ], work)
        in
        let taken, work = taken_apart ~keep_error:false i left value_type otherwise work in
        let binding, read, work = bind_value i taken value_type work in
        (before @ [ binding ], read, work)
    | EIf (i, condition, then_, else_, s) when holds then_ || holds else_ ->
        (* Only one branch runs, so each keeps its own statements. *)
        let before, condition, work = lift work condition in
        let branch e work =
          let inner, e, work = lift work e in
          let last, work = expr_stmt i e work in
          (inner @ [ last ], work)
        in
        let then_body, work = branch then_ work in
        let else_body, work = branch else_ work in
        let if_sym, work = node work (type_at work s i) in
        let binding, read, work =
          bind_value i (SIf (i, condition, then_body, Some else_body, if_sym)) (type_at work s i) work
        in
        (before @ [ binding ], read, work)
    | EBinary (i, ((BAnd _ | BOr _) as op), left, right, s)
      when holds right && (match type_at work s i with TBool _ -> true | _ -> false) ->
        (* A Bool `and` or `or` works its right out only where the left
           has not decided: so does the `if` that stands for it. *)
        let before, left, work = lift work left in
        let bool_type = type_at work s i in
        let right_body work =
          let inner, right, work = lift work right in
          let last, work = expr_stmt i right work in
          (inner @ [ last ], work)
        in
        let decided value work =
          let lit_sym, work = node work bool_type in
          let last, work = expr_stmt i (EBool (i, value, lit_sym)) work in
          ([ last ], work)
        in
        let then_body, else_body, work =
          match op with
          | BAnd _ ->
              let then_body, work = right_body work in
              let else_body, work = decided false work in
              (then_body, else_body, work)
          | _ ->
              let then_body, work = decided true work in
              let else_body, work = right_body work in
              (then_body, else_body, work)
        in
        let if_sym, work = node work bool_type in
        let binding, read, work =
          bind_value i (SIf (i, left, then_body, Some else_body, if_sym)) bool_type work
        in
        (before @ [ binding ], read, work)
    | ELet (i, target, _, value, body, s) when holds body ->
        (* The body sees the name and nothing after it does: the one arm
           of a `match` on the value is that scope. *)
        let before, value, work = lift work value in
        let rec pattern target =
          match target with
          | TargetName (ti, name, ts) -> PCapture (ti, name, ts)
          | TargetTuple (ti, parts, ts) -> PTuple (ti, List.map pattern parts, ts)
        in
        let inner, body, work = lift work body in
        let last, work = expr_stmt i body work in
        let type_ = type_at work s i in
        let case_sym, work = node work type_ in
        let match_sym, work = node work type_ in
        let binding, read, work =
          bind_value i
            (SMatch (i, value, [ MatchCase (i, pattern target, None, inner @ [ last ], case_sym) ], match_sym))
            type_ work
        in
        (before @ [ binding ], read, work)
    | _ -> (
        match parts e with
        | Some (children, rebuild) ->
            let before, children, work = in_order work children in
            (before, rebuild children, work)
        | None -> ([], e, work))

(** Expressions worked out left to right, each with its `?`s removed. An
    expression before one with statements of its own is bound to a name
    first, unless it is constant, so it is still worked out first.
    work -> [expr] -> ([stmt], [expr], work) *)
and in_order work es =
  let before, done_, work =
    List.fold_left
      (fun (before, done_, work) e ->
        let inner, e, work = lift work e in
        if inner = [] then (before, done_ @ [ e ], work)
        else
          let bound, done_, work =
            List.fold_left
              (fun (bound, done_, work) earlier ->
                if constant earlier then (bound, done_ @ [ earlier ], work)
                else
                  let binding, read, work = bind_expr (expr_info earlier) earlier work in
                  (bound @ [ binding ], done_ @ [ read ], work))
              ([], [], work) done_
          in
          (before @ bound @ inner, done_ @ [ e ], work))
      ([], [], work) es
  in
  (before, done_, work)

(** An expression's parts in the order they are worked out, and how to
    put it back together from them; None for one with none.
    expr -> ([expr] * ([expr] -> expr)) option *)
and parts e =
  let two make l r = Some ([ l; r ], function [ l; r ] -> make l r | _ -> e) in
  let one make x = Some ([ x ], function [ x ] -> make x | _ -> e) in
  let many make xs = Some (xs, make) in
  let with_labels args make =
    let labels = List.map fst args in
    Some (List.map snd args, fun xs -> make (List.combine labels xs))
  in
  match e with
  | EAdd (i, l, r, s) -> two (fun l r -> EAdd (i, l, r, s)) l r
  | ESub (i, l, r, s) -> two (fun l r -> ESub (i, l, r, s)) l r
  | EMul (i, l, r, s) -> two (fun l r -> EMul (i, l, r, s)) l r
  | EDiv (i, l, r, s) -> two (fun l r -> EDiv (i, l, r, s)) l r
  | EConcat (i, l, r, s) -> two (fun l r -> EConcat (i, l, r, s)) l r
  | ELessThan (i, l, r, s) -> two (fun l r -> ELessThan (i, l, r, s)) l r
  | ELessThanEq (i, l, r, s) -> two (fun l r -> ELessThanEq (i, l, r, s)) l r
  | EGreatThan (i, l, r, s) -> two (fun l r -> EGreatThan (i, l, r, s)) l r
  | EGreatThanEq (i, l, r, s) -> two (fun l r -> EGreatThanEq (i, l, r, s)) l r
  | EEq (i, l, r, s) -> two (fun l r -> EEq (i, l, r, s)) l r
  | EBinary (i, op, l, r, s) -> two (fun l r -> EBinary (i, op, l, r, s)) l r
  | EIndex (i, l, r, s) -> two (fun l r -> EIndex (i, l, r, s)) l r
  | ENeg (i, x, s) -> one (fun x -> ENeg (i, x, s)) x
  | EUnary (i, op, x, s) -> one (fun x -> EUnary (i, op, x, s)) x
  | EAddr (i, x, s) -> one (fun x -> EAddr (i, x, s)) x
  | EDeref (i, x, s) -> one (fun x -> EDeref (i, x, s)) x
  | EField (i, x, name, s) -> one (fun x -> EField (i, x, name, s)) x
  | ESlice (i, seq, low, high, s) ->
      let bounds = List.filter_map (fun b -> b) [ low; high ] in
      many
        (fun xs ->
          match xs with
          | seq :: rest ->
              let take b rest = match (b, rest) with Some _, x :: rest -> (Some x, rest) | _ -> (None, rest) in
              let low, rest = take low rest in
              let high, _ = take high rest in
              ESlice (i, seq, low, high, s)
          | [] -> e)
        (seq :: bounds)
  | ECall (i, func, args, s) ->
      let labels = List.map fst args in
      many
        (fun xs ->
          match xs with
          | func :: given -> ECall (i, func, List.combine labels given, s)
          | [] -> e)
        (func :: List.map snd args)
  | EList (i, xs, s) -> many (fun xs -> EList (i, xs, s)) xs
  | ETuple (i, xs, s) -> many (fun xs -> ETuple (i, xs, s)) xs
  | EConstruct (i, m, name, args, s) -> with_labels args (fun args -> EConstruct (i, m, name, args, s))
  | EMethod (i, obj, name, args, s) ->
      let labels = List.map fst args in
      many
        (fun xs ->
          match xs with
          | obj :: given -> EMethod (i, obj, name, List.combine labels given, s)
          | [] -> e)
        (obj :: List.map snd args)
  | ESuper (i, owner, name, args, s) -> with_labels args (fun args -> ESuper (i, owner, name, args, s))
  | EUpcast (i, x, t, s) -> one (fun x -> EUpcast (i, x, t, s)) x
  | ELet (i, target, annotation, value, body, s) ->
      (* The body holds no `?` (`lift` took that case), so only the value
         is worked out here, before the body. *)
      one (fun value -> ELet (i, target, annotation, value, body, s)) value
  | EIf (i, c, a, b, s) -> one (fun c -> EIf (i, c, a, b, s)) c
  | _ -> None

(** One statement with its `?`s and `??`s removed: the statements that
    stand in its place. work -> stmt -> ([stmt], work) *)
and statement work s =
  let simple make e =
    let before, e, work = lift work e in
    (before @ [ make e ], work)
  in
  match s with
  | SLet (i, target, e, annotation, sym, public, implicit) ->
      simple (fun e -> SLet (i, target, e, annotation, sym, public, implicit)) e
  | SVar (i, name, e, annotation, sym) -> simple (fun e -> SVar (i, name, e, annotation, sym)) e
  | SMutate (i, name, e, sym) -> simple (fun e -> SMutate (i, name, e, sym)) e
  | SReturn (i, e, sym) -> simple (fun e -> SReturn (i, e, sym)) e
  | SExprStmt (i, e, sym) -> simple (fun e -> SExprStmt (i, e, sym)) e
  | SBreak (i, Some e, sym) -> simple (fun e -> SBreak (i, Some e, sym)) e
  | SContinue (i, Some e, sym) -> simple (fun e -> SContinue (i, Some e, sym)) e
  | SSetIndex (i, owner, index, value, sym) ->
      let before, xs, work = in_order work [ owner; index; value ] in
      (match xs with
      | [ owner; index; value ] -> (before @ [ SSetIndex (i, owner, index, value, sym) ], work)
      | _ -> ([ s ], work))
  | SSetField (i, owner, field, value, sym) ->
      let before, xs, work = in_order work [ owner; value ] in
      (match xs with
      | [ owner; value ] -> (before @ [ SSetField (i, owner, field, value, sym) ], work)
      | _ -> ([ s ], work))
  | SSetDeref (i, pointer, value, sym) ->
      let before, xs, work = in_order work [ pointer; value ] in
      (match xs with
      | [ pointer; value ] -> (before @ [ SSetDeref (i, pointer, value, sym) ], work)
      | _ -> ([ s ], work))
  | SLetStmt (i, target, inner, annotation, sym, public) ->
      let before, inner, work = value_form work inner in
      (before @ [ SLetStmt (i, target, inner, annotation, sym, public) ], work)
  | SReturnStmt (i, inner, sym) ->
      let before, inner, work = value_form work inner in
      (before @ [ SReturnStmt (i, inner, sym) ], work)
  | SIf _ | SMatch _ | SLoop _ ->
      let before, s, work = value_form work s in
      (before @ [ s ], work)
  | SFunctionDef (i, name, params, body, result, sym, public, implicits, implicit)
    when not (IntMap.mem sym work.tmap) ->
      (* A `def` nothing calls and no annotation types is never worked
         out (PYKING.md, "Functions without annotations"), so nothing
         says what its `?`s take apart -- and nothing runs them either.
         Each stands in for a `panic` that can never be reached, which
         the backends that write such a `def` out need no types for. *)
      let unreachable e =
        match e with
        | ETry (ei, _, _) | ECoalesce (ei, _, _, _) ->
            ECall
              ( ei,
                EVar (ei, "panic", 0),
                [ (None, EString (ei, "'" ^ name ^ "' was never called, so this never runs", 0)) ],
                0 )
        | e -> e
      in
      ([ SFunctionDef (i, name, params, Walk.map_stmts unreachable body, result, sym, public, implicits, implicit) ], work)
  | SFunctionDef (i, name, params, body, result, sym, public, implicits, implicit) ->
      let body, work = block work body in
      ([ SFunctionDef (i, name, params, body, result, sym, public, implicits, implicit) ], work)
  | SClass (i, c, sym) ->
      let methods, work =
        List.fold_left
          (fun (done_, work) (MethodDecl (mi, name, params, result, body, a, b, ms)) ->
            match body with
            | None -> (done_ @ [ MethodDecl (mi, name, params, result, body, a, b, ms) ], work)
            | Some body ->
                let body, work = block work body in
                (done_ @ [ MethodDecl (mi, name, params, result, Some body, a, b, ms) ], work))
          ([], work) c.c_methods
      in
      ([ SClass (i, { c with c_methods = methods }, sym) ], work)
  | _ -> ([ s ], work)

(** An `if`, a `match` or a loop -- one standing alone or one whose value
    is taken: what is worked out before it (its condition, subject, or
    accumulator and sequence), and the statement with each of its
    blocks done. work -> stmt -> ([stmt], stmt, work) *)
and value_form work s =
  match s with
  | SIf (i, condition, then_body, else_body, sym) ->
      let before, condition, work = lift work condition in
      let then_body, work = block work then_body in
      let else_body, work =
        match else_body with
        | None -> (None, work)
        | Some body ->
            let body, work = block work body in
            (Some body, work)
      in
      (before, SIf (i, condition, then_body, else_body, sym), work)
  | SMatch (i, subject, cases, sym) ->
      let before, subject, work = lift work subject in
      let cases, work =
        List.fold_left
          (fun (done_, work) (MatchCase (ci, pattern, guard, body, cs)) ->
            let body, work = block work body in
            (done_ @ [ MatchCase (ci, pattern, guard, body, cs) ], work))
          ([], work) cases
      in
      (before, SMatch (i, subject, cases, sym), work)
  | SLoop (i, target, init, annotation, iterate, body, sym) ->
      (* The accumulator is worked out before a `for`'s sequence. *)
      let before, init, work =
        match init with
        | None -> ([], None, work)
        | Some init ->
            let before, init, work = lift work init in
            (before, Some init, work)
      in
      let sequence_before, iterate, work =
        match iterate with
        | Some (ForIn (fi, element, sequence, fs)) ->
            let inner, sequence, work = lift work sequence in
            (inner, Some (ForIn (fi, element, sequence, fs)), work)
        | other -> ([], other, work)
      in
      let body, work = block work body in
      (before @ sequence_before, SLoop (i, target, init, annotation, iterate, body, sym), work)
  | other -> ([], other, work)

(** A block with its `?`s and `??`s removed. work -> [stmt] -> ([stmt], work) *)
and block work stmts =
  List.fold_left
    (fun (done_, work) s ->
      let made, work = statement work s in
      (done_ @ made, work))
    ([], work) stmts

(* --- conversions given a default --- *)

(** Whether this is a call of a conversion builtin given a default --
    `int(x, d)`, `float(x, d)`, `bool(x, d)` or `char(x, d)` -- or of
    one answering an Option, `int_option(x)` and the rest: the builtin,
    whose name the checker records no type for, and not a definition of
    the same name, whose it does. work -> expr -> bool *)
let defaulted_conversion work e =
  let builtin fs = match IntMap.find_opt fs work.tmap with None | Some (TBuiltin _) -> true | Some _ -> false in
  match e with
  | ECall (_, EVar (_, ("int" | "float" | "bool" | "char"), fs), [ _; _ ], _) -> builtin fs
  | ECall (_, EVar (_, ("int_option" | "float_option" | "bool_option" | "char_option"), fs), [ _ ], _) -> builtin fs
  | _ -> false

(** The one-argument conversion, and what it is tested by, as an
    expression (PYKING.md, "Conversions"): where the conversion has no
    answer -- `int` of a String that is not a number, of a NaN, `char` of
    an Int that is no code point -- the default instead, which is worked
    out only then. Each test tells a real 0, NaN, false or '\0' from one
    that stands for no answer, from the argument itself. `int_option(x)`
    and the rest are the same tests, answering `Some(v)` and `None`.
    work -> expr -> (expr, work) *)
let conversion work e =
  let parts =
    match e with
    | ECall (i, EVar (fi, name, _), [ (_, value); (_, default) ], s) -> Some (i, fi, name, value, Some default, s)
    | ECall (i, EVar (fi, name, _), [ (_, value) ], s) ->
        Some (i, fi, String.sub name 0 (String.length name - String.length "_option"), value, None, s)
    | _ -> None
  in
  match parts with
  | Some (i, fi, name, value, given, s) ->
      (* What the call answers, and the conversion's own answer inside it:
         the same, or the Option holding it. *)
      let whole = type_at work s i in
      let answer = match (given, whole) with None, TCon (_, _, [ inner ], _) -> inner | _ -> whole in
      let from = type_at work (expr_sym value) i in
      let work = ref work in
      let typed t make = let sym, w = node !work t in work := w; make sym in
      let wrap v =
        match given with
        | Some _ -> v
        | None -> typed whole (fun sym -> EConstruct (i, None, "Some", [ (None, v) ], sym))
      in
      let default =
        match given with
        | Some default -> default
        | None -> typed whole (fun sym -> EConstruct (i, None, "None", [], sym))
      in
      let t_int = TInt (i, 0) and t_float = TFloat (i, 0) and t_string = TString (i, 0)
      and t_bool = TBool (i, 0) and t_char = TChar (i, 0) in
      let int_ n = typed t_int (fun sym -> EInt (i, n, sym)) in
      let float_ x = typed t_float (fun sym -> EFloat (i, x, sym)) in
      let string_ x = typed t_string (fun sym -> EString (i, x, sym)) in
      let bool_ b = typed t_bool (fun sym -> EBool (i, b, sym)) in
      let char_ c = typed t_char (fun sym -> EChar (i, c, sym)) in
      let call builtin arg result =
        let callee = typed (TBuiltin (fi, builtin, 0)) (fun sym -> EVar (fi, builtin, sym)) in
        typed result (fun sym -> ECall (i, callee, [ (None, arg) ], sym))
      in
      let eq l r = typed t_bool (fun sym -> EEq (i, l, r, sym)) in
      let neq l r = typed t_bool (fun sym -> EBinary (i, BNeq, l, r, sym)) in
      let both l r = typed t_bool (fun sym -> EBinary (i, BAnd Word, l, r, sym)) in
      let either l r = typed t_bool (fun sym -> EBinary (i, BOr Word, l, r, sym)) in
      let between l x r =
        both
          (typed t_bool (fun sym -> EGreatThan (i, x (), l, sym)))
          (typed t_bool (fun sym -> ELessThan (i, x (), r, sym)))
      in
      let if_ c a b = typed whole (fun sym -> EIf (i, c, a, b, sym)) in
      (* `let name = bound in body name`, the name read as often as body
         asks. *)
      let let_ bound body =
        let t = type_at !work (expr_sym bound) i in
        let name, w = fresh_name !work in
        work := w;
        let target = typed t (fun sym -> TargetName (i, name, sym)) in
        let read () = typed t (fun sym -> EVar (i, name, sym)) in
        let result = body read in
        typed (type_at !work (expr_sym result) i) (fun sym -> ELet (i, target, None, bound, result, sym))
      in
      let plain () = wrap (call name value answer) in
      let built =
        match (name, from) with
        | "int", TString _ ->
            (* 0 is an answer where the text is a zero: a sign, if any,
               and nothing but zeros, which is what `int` reads back as 1
               or -1 with a 1 written after it. *)
            let_ value (fun t ->
                let_ (call "int" (t ()) t_int) (fun v ->
                    let zero_text =
                      let_ (call "int" (typed t_string (fun sym -> EAdd (i, t (), string_ "1", sym))) t_int)
                        (fun u ->
                          both
                            (either (eq (u ()) (int_ 1)) (eq (u ()) (int_ (-1))))
                            (both (neq (t ()) (string_ ""))
                               (both (neq (t ()) (string_ "+")) (neq (t ()) (string_ "-")))))
                    in
                    if_ (either (neq (v ()) (int_ 0)) zero_text) (wrap (v ())) default))
        | "int", TFloat _ ->
            (* 0 is an answer for a Float strictly between -1 and 1; a NaN
               or an infinity is not, and neither is one past the range. *)
            let_ value (fun t ->
                let_ (call "int" (t ()) t_int) (fun v ->
                    if_
                      (either (neq (v ()) (int_ 0)) (between (float_ (-1.0)) t (float_ 1.0)))
                      (wrap (v ())) default))
        | "float", TString _ ->
            (* NaN is an answer only for the text "nan". *)
            let_ value (fun t ->
                let_ (call "float" (t ()) t_float) (fun v ->
                    if_ (either (eq (v ()) (v ())) (eq (t ()) (string_ "nan"))) (wrap (v ())) default))
        | "bool", TString _ ->
            let_ value (fun t ->
                if_ (eq (t ()) (string_ "true")) (wrap (bool_ true))
                  (if_ (eq (t ()) (string_ "false")) (wrap (bool_ false)) default))
        | "bool", TInt _ ->
            let_ value (fun t ->
                if_ (eq (t ()) (int_ 1)) (wrap (bool_ true)) (if_ (eq (t ()) (int_ 0)) (wrap (bool_ false)) default))
        | "bool", TFloat _ ->
            let_ value (fun t ->
                if_ (eq (t ()) (float_ 1.0)) (wrap (bool_ true))
                  (if_ (eq (t ()) (float_ 0.0)) (wrap (bool_ false)) default))
        | "char", TInt _ ->
            (* '\0' is an answer only for 0. *)
            let_ value (fun t ->
                let_ (call "char" (t ()) t_char) (fun c ->
                    if_ (either (neq (c ()) (char_ 0)) (eq (t ()) (int_ 0))) (wrap (c ())) default))
        | "char", TString _ ->
            let_ value (fun t -> if_ (eq (t ()) (string_ "")) default (wrap (call "char" (t ()) t_char)))
        | _ ->
            (* An Int, a Bool or a Char always converts, and a Float to a
               Float: the default is never needed. *)
            plain ()
      in
      (built, !work)
  | None -> (e, work)

(** Every conversion given a default in a module made its one-argument
    form and a test. work -> [stmt] -> ([stmt], work) *)
let conversions work stmts =
  let work = ref work in
  let rewrite e =
    if defaulted_conversion !work e then (
      let built, w = conversion !work e in
      work := w;
      built)
    else e
  in
  let stmts = Walk.map_stmts rewrite stmts in
  (stmts, !work)

(** One module with `?` and `??` removed, and the types of the nodes
    built added to tmap. Nothing is done to a module holding neither.
    ?start:int -> resolution IntMap.t -> typ IntMap.t -> [stmt] ->
    ([stmt], typ IntMap.t) *)
let program ?(start = 0) qmap tmap stmts =
  let work = { next = max (Analyses.highest_sym stmts) start + 1; tmap; qmap } in
  let tries = Walk.exists_stmts (function Walk.NExpr (ETry _ | ECoalesce _) -> true | _ -> false) stmts in
  let converts =
    Walk.exists_stmts (function Walk.NExpr e -> defaulted_conversion work e | _ -> false) stmts
  in
  if not (tries || converts) then (stmts, tmap)
  else
    (* Past `start` too: one numbering spans every module of a program. *)
    let stmts, work = if tries then block work stmts else (stmts, work) in
    let stmts, work = if converts then conversions work stmts else (stmts, work) in
    (stmts, work.tmap)
