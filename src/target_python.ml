(** The Python code-generation backend: Pyking AST (syntax.ml) to a
    Python-shaped AST (the `Py` nodes below) to Python source text.
    See docs/target_python.md for how each
    construct compiles and where the output is not optimal.

    Data structures:
      Unsupported -- a construct this backend does not translate.
      pyexpr / pypattern / pytarget / pycompclause / pystmt -- the
        Python-target AST; see the comment on each variant for its
        shape.
      pyprogram -- a translated program: the host boilerplate and the
        program itself.
      scope -- Pyking name -> Python name, threaded through translation.
      gen -- what the translation accumulates as it runs: the generated
        helpers and the counters that name them.

    Functions:
      translate_program stmts tmap -- translates a whole program.
      translate_expr e scope gen -- translates one expression.
      translate_stmt s scope gen -- translates one statement.
      translate_pattern p scope / translate_target t scope -- translate
        a match pattern / assignment target.
      pprint_py_program program -- pyprogram to Python source text.
      pprint_py_expr e / pprint_py_stmt s -- one node to source text. *)

open Lexer
open Syntax

(** A construct this backend does not translate, with the source
    position. *)
exception Unsupported of info * string

(* --- Python target AST ---

   Structurally the same shape as syntax.ml's expr/stmt, with one
   deliberate difference: Pyking's SLet/SVar/SMutate (immutable binding
   vs. mutable declaration vs. mutation) all collapse into a single
   PyAssign, since Python itself has no such distinction -- every one of
   them is just `target = expr`. Only SLet's target can destructure a
   tuple in Pyking; SVar/SMutate keep a plain name, wrapped in
   PyTargetName here so all three still produce the same
   uniformly-shaped PyAssign. *)

type pyexpr =
  | PyInt of info * int
  | PyFloat of info * float
  | PyString of info * string
  | PyBool of info * bool (* True / False *)
  | PyVar of info * string
  | PyAdd of info * pyexpr * pyexpr (* left + right *)
  | PySub of info * pyexpr * pyexpr (* left - right *)
  | PyMul of info * pyexpr * pyexpr (* left * right *)
  | PyFloorDiv of info * pyexpr * pyexpr
      (* left // right. Only the division helper builds one: Pyking's
         `/` truncates and Python's `//` floors, so the helper corrects
         the sign around this. *)
  | PyNeg of info * pyexpr (* -operand (unary minus) *)
  | PyLessThan of info * pyexpr * pyexpr
  | PyLessThanEq of info * pyexpr * pyexpr
  | PyGreatThan of info * pyexpr * pyexpr
  | PyGreatThanEq of info * pyexpr * pyexpr
  | PyEq of info * pyexpr * pyexpr
  | PyAttr of info * pyexpr * string (* target.name *)
  | PyAnd of info * pyexpr * pyexpr (* left and right *)
  | PyBinOp of info * string * int * int * int * pyexpr * pyexpr
      (* left op right: the spelling, then the precedence it prints at
         and the ones its left and right operands need *)
  | PyUnOp of info * string * int * int * pyexpr
      (* op operand: the spelling (with its space, for `not `), the
         precedence it prints at and the one its operand needs *)
  | PySlice of info * pyexpr * pyexpr option * pyexpr option
      (* target[start:stop]; either end may be absent *)
  | PyIndex of info * pyexpr * pyexpr (* target[index] *)
  | PyCall of info * pyexpr * pyexpr list (* func(args...) *)
  | PyList of info * pyexpr list (* [elements...] *)
  | PyTuple of info * pyexpr list (* (e1, e2, ...) / (e,) / () *)
  | PyIfExp of info * pyexpr * pyexpr * pyexpr
      (* then_expr if cond else else_expr *)
  | PyListComp of info * pyexpr * pycompclause list
      (* [expr for target in seq {for ... | if ...}] *)
  | PyLambda of info * (string * pyexpr option) list * pyexpr
      (* lambda a, b=e: body. A parameter with a default is one a
         lambda inside a loop pins to the turn it was built in. *)
  | PyKeyword of info * string * pyexpr
      (* name=value, a keyword argument; only ever a PyCall's argument *)
  | PyWalrus of info * string * pyexpr (* (name := value) *)

and pypattern =
  | PyPInt of info * int (* case 0: *)
  | PyPString of info * string (* case "foo": *)
  | PyPBool of info * bool (* case True: / case False: *)
  | PyPWildcard of info (* case _: *)
  | PyPCapture of info * string (* case name: *)
  | PyPTuple of info * pypattern list (* case (p1, p2, ...): *)
  | PyPGuarded of info * string * pyexpr option * pystmt list
      (* case str() as name: -- with a guard and the bindings it makes
         possible, put where they belong by `match_case` *)
  | PyPList of info * pypattern list * pylistrest option * pypattern list
      (* case [p1, ..., *rest_or_wildcard, ..., pk]: *)
  | PyPClass of info * string * pypattern list (* case Name(p1, ...): *)
  | PyPOr of info * pypattern list (* case p1 | p2: *)
  | PyPAs of info * pypattern * string (* case p as name: *)

and pylistrest = PyListRest of info * string option
(* the `*name` / `*_` star sub-pattern of a PyPList *)

and pymatchcase = PyMatchCase of info * pypattern * pystmt list * pyexpr option
(* case pattern [if guard]: body *)

and pytarget =
  | PyTargetName of info * string (* name *)
  | PyTargetTuple of info * pytarget list (* (t1, t2, ...) *)
  | PyTargetIndex of info * pyexpr * pyexpr (* a[i], an array's element *)
  | PyTargetAttr of info * pyexpr * string (* p.x, a mutable struct's field *)

and pycompclause =
  | PyCompFor of info * pytarget * pyexpr (* for target in sequence *)
  | PyCompIf of info * pyexpr (* if condition *)

and pystmt =
  | PyAssign of info * pytarget * pyexpr (* target = expr *)
  | PyReturn of info * pyexpr (* return expr *)
  | PyExprStmt of info * pyexpr (* expr used as a statement *)
  | PyImport of info * string * string option (* import module [as alias] *)
  | PyFromImport of info * string * (string * string) list
      (* from module import name [as alias], ... *)
  | PyGlobal of info * string list (* global a, b *)
  | PyNonlocal of info * string list (* nonlocal a, b *)
  | PyFor of info * string * pyexpr * pystmt list * pystmt list option
      (* for name in iterable: body [else: orelse] *)
  | PyWhile of info * pyexpr * pystmt list * pystmt list option
      (* while cond: body [else: orelse] *)
  | PyBreak of info
  | PyContinue of info
  | PyIf of info * pyexpr * pystmt list * pystmt list option
      (* if cond: then_body [else: else_body] *)
  | PyFunctionDef of info * string * string list * pystmt list
      (* def name(params...): body *)
  | PyMatch of info * pyexpr * pymatchcase list
      (* match subject: case pattern: body ... *)
  | PyDataclass of info * string * string list * (string * string) list * string option * bool
      (* @dataclass(frozen=True, slots=True) class Name[params]: field:
         annotation ... -- and `_pyk_tag = 'Tag'` where the constructor's
         Pyking name is not the class's. The bool is a `mutable struct`'s:
         @dataclass(slots=True, eq=False) instead, its fields written in
         place and two values equal only when they are one object *)
  | PyTypeAlias of info * string * string list * string
      (* type Name[params] = annotation *)
  | PyClassDef of info * string * string list * string list * pystmt list
      (* class Name[params](bases...): body -- a Pyking class or
         interface (docs/target_python.md, "Classes") *)

(** A translated program: the host boilerplate (e.g. the Bool-printing
    helper; usually empty) and the translated program itself. *)
type pyprogram = {
  imports : pystmt list;  (* what declaring a datatype needs, first *)
  prelude : pystmt list;
  formats : bool;  (* whether the prelude holds the Bool walker *)
  floats : bool;  (* whether the prelude holds the Float formatter *)
  float_helper : string;  (* what that formatter is called *)
  format_helper : string;  (* what the Bool walker is called, where there is one *)
  conversions : string list;  (* the conversion helpers the prelude holds *)
  stmts : pystmt list;
}

(* --- pretty printer: Python target AST -> Python source text ---

   Two levels beside the arithmetic ones the printers below use (1 for a
   comparison, up to 5 for an atom): `and` is looser than all of them,
   and a call, an attribute or a slice binds tighter, so their target is
   asked for an atom. *)

let and_prec = 0
let call_prec = 5

(** s, parenthesized if prec is below min_prec.
    int -> int -> string -> string *)
let parens prec min_prec s = if prec < min_prec then "(" ^ s ^ ")" else s

let print_escape c =
  match c with
  | '\\' -> "\\\\"
  | '\'' -> "\\'"
  | '\n' -> "\\n"
  | '\t' -> "\\t"
  | '\r' -> "\\r"
  (* Python source may not hold a raw NUL, which a String or a Char
     literal (`'\0'`) can. *)
  | '\000' -> "\\x00"
  | c -> String.make 1 c

(** s as a single-quoted Python string literal, escapes applied.
    string -> string *)
let quote_string s =
  let buffer = Buffer.create (String.length s + 2) in
  Buffer.add_char buffer '\'';
  String.iter (fun c -> Buffer.add_string buffer (print_escape c)) s;
  Buffer.add_char buffer '\'';
  Buffer.contents buffer

(** e as Python source text, parenthesized if its precedence is below
    min_prec. pyexpr -> int -> string *)
let rec pprint_py_expr ?(min_prec = 0) e =
  let at prec e = pprint_py_expr ~min_prec:prec e in
  let binary prec operand_prec right_prec left spelling right =
    parens prec min_prec
      (Printf.sprintf "%s %s %s" (at operand_prec left) spelling
         (at right_prec right))
  in
  match e with
  | PyInt (_, v) -> string_of_int v
  (* Python reads back every text Builtin.float_text writes but three:
     it spells the two infinities and a NaN as calls. *)
  | PyFloat (_, v) ->
      if v <> v then "float('nan')"
      else if v = infinity then "float('inf')"
      else if v = neg_infinity then "float('-inf')"
      else Builtin.float_text v
  | PyString (_, s) -> quote_string s
  | PyBool (_, v) -> if v then "True" else "False"
  | PyVar (_, name) -> name
  | PyAttr (_, target, name) ->
      Printf.sprintf "%s.%s" (at call_prec target) name
  | PySlice (_, target, start, stop) ->
      Printf.sprintf "%s[%s:%s]" (at call_prec target)
        (match start with None -> "" | Some e -> pprint_py_expr e)
        (match stop with None -> "" | Some e -> pprint_py_expr e)
  | PyIndex (_, target, index) ->
      Printf.sprintf "%s[%s]" (at call_prec target) (pprint_py_expr index)
  (* `and` binds looser than everything built here, so it takes the
     lowest level and its operands are parenthesized where they need to
     be by the rule above. *)
  | PyAnd (_, l, r) -> binary and_prec and_prec (and_prec + 1) l "and" r
  | PyBinOp (_, spelling, prec, left_prec, right_prec, l, r) ->
      binary prec left_prec right_prec l spelling r
  | PyUnOp (_, spelling, prec, operand_prec, operand) ->
      parens prec min_prec (spelling ^ at operand_prec operand)
  | PyAdd (_, l, r) -> binary 2 2 3 l "+" r
  | PySub (_, l, r) -> binary 2 2 3 l "-" r
  | PyMul (_, l, r) -> binary 3 3 4 l "*" r
  | PyFloorDiv (_, l, r) -> binary 3 3 4 l "//" r
  | PyNeg (_, operand) ->
      (* Python's unary minus binds tighter than `*`/`/` too, so the
         same precedences as Pyking's ENeg apply: 4 for itself, 5 for
         its operand. *)
      parens 4 min_prec (Printf.sprintf "-%s" (at 5 operand))
  | PyLessThan (_, l, r) -> binary 1 2 2 l "<" r
  | PyLessThanEq (_, l, r) -> binary 1 2 2 l "<=" r
  | PyGreatThan (_, l, r) -> binary 1 2 2 l ">" r
  | PyGreatThanEq (_, l, r) -> binary 1 2 2 l ">=" r
  | PyEq (_, l, r) -> binary 1 2 2 l "==" r
  | PyCall (_, f, args) ->
      (* The callee prints at 5 so a negated one keeps its parens:
         `(-f)(x)` calls the negation, `-f(x)` negates the result. *)
      Printf.sprintf "%s(%s)" (at 5 f)
        (String.concat ", " (List.map (fun a -> pprint_py_expr a) args))
  | PyList (_, elements) ->
      Printf.sprintf "[%s]"
        (String.concat ", " (List.map (fun e -> pprint_py_expr e) elements))
  | PyTuple (_, elements) -> (
      match elements with
      | [ single ] -> Printf.sprintf "(%s,)" (pprint_py_expr single)
      | elements ->
          Printf.sprintf "(%s)"
            (String.concat ", " (List.map (fun e -> pprint_py_expr e) elements)))
  | PyListComp (_, e, clauses) ->
      Printf.sprintf "[%s %s]" (pprint_py_expr e)
        (String.concat " " (List.map pprint_py_comp_clause clauses))
  | PyKeyword (_, name, value) ->
      Printf.sprintf "%s=%s" name (pprint_py_expr value)
  | PyWalrus (_, name, value) ->
      Printf.sprintf "(%s := %s)" name (pprint_py_expr value)
  | PyLambda (_, params, body) ->
      (* Python's `lambda` binds as loosely as its conditional
         expression, so the same precedence 0: as an operand of
         anything it is parenthesized, and its body takes everything to
         its right. *)
      let parameters =
        String.concat ", "
          (List.map
             (fun (name, default) ->
               match default with
               | None -> name
               | Some e -> Printf.sprintf "%s=%s" name (pprint_py_expr e))
             params)
      in
      parens 0 min_prec
        (Printf.sprintf "lambda%s: %s"
           (if params = [] then "" else " " ^ parameters)
           (pprint_py_expr body))
  | PyIfExp (_, cond, then_expr, else_expr) ->
      (* Python's conditional expression binds looser than every
         operator here, so precedence 0 -- as an operand of anything it
         gets parenthesized. `then_expr`/`cond` print at 1 so a nested
         conditional there is parenthesized; the else branch prints at
         0, keeping a right-associative `else ... if ... else` chain
         flat, exactly as Python itself associates it. *)
      parens 0 min_prec
        (Printf.sprintf "%s if %s else %s" (at 1 then_expr) (at 1 cond)
           (pprint_py_expr else_expr))

(** c as Python source text. pycompclause -> string *)
and pprint_py_comp_clause c =
  (* min_prec 1 forces parens around a PyIfExp: Python's comprehension
     grammar excludes a bare conditional expression after `in`/`if`. *)
  match c with
  | PyCompFor (_, target, sequence) ->
      Printf.sprintf "for %s in %s" (pprint_py_target target)
        (pprint_py_expr ~min_prec:1 sequence)
  | PyCompIf (_, condition) ->
      Printf.sprintf "if %s" (pprint_py_expr ~min_prec:1 condition)

(** t as Python source text. pytarget -> string *)
and pprint_py_target t =
  match t with
  | PyTargetName (_, name) -> name
  | PyTargetTuple (_, elements) -> (
      match elements with
      | [ single ] -> Printf.sprintf "(%s,)" (pprint_py_target single)
      | elements ->
          Printf.sprintf "(%s)"
            (String.concat ", " (List.map pprint_py_target elements)))
  | PyTargetIndex (info, owner, index) -> pprint_py_expr (PyIndex (info, owner, index))
  | PyTargetAttr (info, owner, field) -> pprint_py_expr (PyAttr (info, owner, field))

(** p as Python source text. pypattern -> string *)
let rec pprint_py_pattern p =
  match p with
  | PyPInt (_, v) -> string_of_int v
  | PyPString (_, s) -> quote_string s
  (* True/False are value patterns to Python's match (PEP 634). *)
  | PyPBool (_, v) -> if v then "True" else "False"
  | PyPWildcard _ -> "_"
  | PyPCapture (_, name) -> name
  (* `str() as name`: the class test is what makes the guard below it
     safe to run on any subject. *)
  | PyPGuarded (_, name, _, _) -> Printf.sprintf "str() as %s" name
  | PyPClass (_, name, fields) ->
      Printf.sprintf "%s(%s)" name
        (String.concat ", " (List.map pprint_py_pattern fields))
  | PyPOr (_, alternatives) ->
      String.concat " | " (List.map pprint_py_alternative alternatives)
  | PyPAs (_, inner, name) -> pprint_py_alternative inner ^ " as " ^ name
  | PyPTuple (_, elements) -> (
      match elements with
      | [ single ] -> Printf.sprintf "(%s,)" (pprint_py_pattern single)
      | elements ->
          Printf.sprintf "(%s)"
            (String.concat ", " (List.map pprint_py_pattern elements)))
  | PyPList (_, prefix, rest, suffix) ->
      let parts = List.map pprint_py_pattern prefix in
      let parts =
        parts
        @ (match rest with
          | None -> []
          | Some (PyListRest (_, Some name)) -> [ "*" ^ name ]
          | Some (PyListRest (_, None)) -> [ "*_" ])
        @ List.map pprint_py_pattern suffix
      in
      Printf.sprintf "[%s]" (String.concat ", " parts)

(** A pattern where `|` or `as` surrounds it, parenthesized where it is
    itself one. pypattern -> string *)
and pprint_py_alternative p =
  match p with
  | PyPOr _ | PyPAs _ -> "(" ^ pprint_py_pattern p ^ ")"
  | _ -> pprint_py_pattern p

(** A class's or an alias's type parameters as PEP 695 writes them,
    nothing where it has none. [string] -> string *)
let type_params params =
  if params = [] then "" else "[" ^ String.concat ", " params ^ "]"

(** Renders a statement list as source lines, with a blank line around
    each nested def (never at the block's own start or end).
    [pystmt] -> int -> [string] *)
let rec render_block stmts level =
  let is_def s =
    match s with PyFunctionDef _ | PyDataclass _ -> true | _ -> false
  in
  let lines, _, _ =
    List.fold_left
      (fun (lines, index, prev_was_def) s ->
        let lines =
          if index > 0 && (is_def s || prev_was_def) then lines @ [ "" ] else lines
        in
        (lines @ [ pprint_py_stmt ~level s ], index + 1, is_def s))
      ([], 0, false) stmts
  in
  lines

(** s as Python source text, indented to level. pystmt -> int -> string *)
and pprint_py_stmt ?(level = 0) s =
  let pad = String.concat "" (List.init level (fun _ -> "    ")) in
  match s with
  | PyAssign (_, target, e) ->
      Printf.sprintf "%s%s = %s" pad (pprint_py_target target) (pprint_py_expr e)
  | PyReturn (_, e) -> Printf.sprintf "%sreturn %s" pad (pprint_py_expr e)
  | PyExprStmt (_, e) -> Printf.sprintf "%s%s" pad (pprint_py_expr e)
  | PyImport (_, module_, alias) -> (
      match alias with
      | None -> Printf.sprintf "%simport %s" pad module_
      | Some alias -> Printf.sprintf "%simport %s as %s" pad module_ alias)
  | PyFromImport (_, module_, fields) ->
      Printf.sprintf "%sfrom %s import %s" pad module_
        (String.concat ", "
           (List.map
              (fun (name, local) ->
                if name = local then name
                else Printf.sprintf "%s as %s" name local)
              fields))
  | PyGlobal (_, names) ->
      Printf.sprintf "%sglobal %s" pad (String.concat ", " names)
  | PyNonlocal (_, names) ->
      Printf.sprintf "%snonlocal %s" pad (String.concat ", " names)
  | PyFor (_, name, iterable, body, orelse) ->
      let lines =
        [ Printf.sprintf "%sfor %s in %s:" pad name (pprint_py_expr iterable) ]
        @ render_block body (level + 1)
      in
      let lines =
        match orelse with
        | Some (_ :: _ as orelse) ->
            lines @ [ pad ^ "else:" ] @ render_block orelse (level + 1)
        | _ -> lines
      in
      String.concat "\n" lines
  | PyWhile (_, cond, body, orelse) ->
      let lines =
        [ Printf.sprintf "%swhile %s:" pad (pprint_py_expr cond) ]
        @ render_block body (level + 1)
      in
      let lines =
        match orelse with
        | Some (_ :: _ as orelse) ->
            lines @ [ pad ^ "else:" ] @ render_block orelse (level + 1)
        | _ -> lines
      in
      String.concat "\n" lines
  | PyBreak _ -> pad ^ "break"
  | PyContinue _ -> pad ^ "continue"
  | PyIf (_, cond, then_body, else_body) ->
      let lines =
        [ Printf.sprintf "%sif %s:" pad (pprint_py_expr cond) ]
        @ render_block then_body (level + 1)
      in
      (* An else body of exactly one if prints as elif, flattening an
         else-if ladder instead of nesting one indent per branch. *)
      let rec ladder lines else_body =
        match else_body with
        | Some [ PyIf (_, elif_cond, elif_body, else_body2) ] ->
            ladder
              (lines
              @ [ Printf.sprintf "%selif %s:" pad (pprint_py_expr elif_cond) ]
              @ render_block elif_body (level + 1))
              else_body2
        | None -> lines
        | Some else_body ->
            lines @ [ pad ^ "else:" ] @ render_block else_body (level + 1)
      in
      String.concat "\n" (ladder lines else_body)
  | PyFunctionDef (_, name, params, body) ->
      String.concat "\n"
        ([ Printf.sprintf "%sdef %s(%s):" pad name (String.concat ", " params) ]
        @ render_block body (level + 1))
  | PyDataclass (info, name, params, fields, tag, writable) ->
      let body =
        List.map (fun (field, annotation) -> Printf.sprintf "%s    %s: %s" pad field annotation) fields
        @ (match tag with
          | Some tag -> [ Printf.sprintf "%s    _pyk_tag = %s" pad (pprint_py_expr (PyString (info, tag))) ]
          | None -> [])
      in
      String.concat "\n"
        ([
           (if writable then Printf.sprintf "%s@dataclass(slots=True, eq=False)" pad
            else Printf.sprintf "%s@dataclass(frozen=True, slots=True)" pad);
           Printf.sprintf "%sclass %s%s:" pad name (type_params params);
         ]
        @ if body = [] then [ pad ^ "    pass" ] else body)
  | PyTypeAlias (_, name, params, annotation) ->
      Printf.sprintf "%stype %s%s = %s" pad name (type_params params) annotation
  | PyClassDef (_, name, params, bases, body) ->
      String.concat "\n"
        ([
           Printf.sprintf "%sclass %s%s%s:" pad name (type_params params)
             (if bases = [] then "" else "(" ^ String.concat ", " bases ^ ")");
         ]
        @ if body = [] then [ pad ^ "    pass" ] else render_block body (level + 1))
  | PyMatch (_, subject, cases) ->
      String.concat "\n"
        ([ Printf.sprintf "%smatch %s:" pad (pprint_py_expr subject) ]
        @ List.concat_map
            (fun (PyMatchCase (_, pattern, body, guard)) ->
              (Printf.sprintf "%s    case %s%s:" pad (pprint_py_pattern pattern)
                 (match guard with
                 | None -> ""
                 | Some guard -> " if " ^ pprint_py_expr guard)
              :: render_block body (level + 2)))
            cases)

(* Markers around the prelude, separating host boilerplate from the
   translated source (docs/target_python.md, "Booleans"). *)
let prelude_begin = "# --- prelude begins ---"

(* The note belongs to the Bool walker rather than to the prelude, which
   may also hold the division helper or the by-path module loader. It is
   printed only where that walker is. *)
let prelude_format_note =
  String.concat "\n"
    [
      "# Pyking prints a Bool as `true`/`false`, not Python's own capitalised";
      "# `True`/`False`, wherever it sits -- on its own, or inside a list or";
      "# a tuple. This helper exists because at least one value printed below";
      "# isn't provably free of Bools from its Pyking source form alone (a";
      "# variable, a call, or a container), so it is walked at runtime.";
    ]

let prelude_end = "# --- prelude ends; the compiled program follows ---"

(** The name of the Float division helper that goes with a Float
    formatter called `name`. string -> string *)
let float_divide_helper name =
  "__pyk_fdiv" ^ String.sub name (String.length "__pyk_float")
                   (String.length name - String.length "__pyk_float")

(** The Float remainder and power helpers that go with it, named the
    same way. string -> string *)
let float_mod_helper name = "__pyk_fmod" ^ String.sub (float_divide_helper name) 10
    (String.length (float_divide_helper name) - 10)

let float_pow_helper name = "__pyk_fpow" ^ String.sub (float_divide_helper name) 10
    (String.length (float_divide_helper name) - 10)

(** builtin.ml's rule, in Python, and the division that goes with it.
    Python's own `repr` follows the same thresholds but writes the
    exponent with a sign and a leading zero, so the digits are found
    here rather than read off it; and Python raises where IEEE answers,
    so dividing by zero is spelled out. string -> string *)
let float_helper_def name =
  String.concat "\n"
    [
      Printf.sprintf "def %s(a, b):" (float_divide_helper name);
      "    if b == 0.0:";
      "        # Python raises where IEEE answers. Pyking follows IEEE.";
      "        if a != a or a == 0.0:";
      "            return float('nan')";
      "        below = (a < 0.0) != (repr(b)[0] == '-')";
      "        return float('-inf') if below else float('inf')";
      "    return a / b";
      "";
      "";
      Printf.sprintf "def %s(a, b):" (float_mod_helper name);
      "    # Python's fmod raises on a zero divisor or an infinite";
      "    # dividend, where IEEE answers NaN.";
      "    if b == 0.0 or a != a or b != b or a in (float('inf'), float('-inf')):";
      "        return float('nan')";
      "    return __import__('math').fmod(a, b)";
      "";
      "";
      Printf.sprintf "def %s(a, b):" (float_pow_helper name);
      "    # Python's pow raises on an overflow, a zero to a negative";
      "    # power and a negative number to a fraction, where IEEE";
      "    # answers an infinity or a NaN.";
      "    odd = b == b and abs(b) != float('inf') and b == int(b) and int(b) % 2 == 1";
      "    try:";
      "        return __import__('math').pow(a, b)";
      "    except OverflowError:";
      "        return float('-inf') if a < 0.0 and odd else float('inf')";
      "    except ValueError:";
      "        if a == 0.0:";
      "            return float('-inf') if repr(a)[0] == '-' and odd else float('inf')";
      "        return float('nan')";
      "";
      "";
      Printf.sprintf "def %s(x):" name;
      "    if x != x:";
      "        return 'nan'";
      "    if x == float('inf'):";
      "        return 'inf'";
      "    if x == float('-inf'):";
      "        return '-inf'";
      "    if x == 0.0:";
      "        # The two zeros compare equal; repr tells them apart.";
      "        return '-0.0' if repr(x)[0] == '-' else '0.0'";
      "    sign = '-' if x < 0.0 else ''";
      "    a = abs(x)";
      "    p = 0";
      "    while p < 16:";
      "        s = '%.*e' % (p, a)";
      "        if float(s) == a:";
      "            break";
      "        p = p + 1";
      "    else:";
      "        s = '%.*e' % (16, a)";
      "    at = s.index('e')";
      "    digits = s[:at].replace('.', '')";
      "    decpt = int(s[at + 1:]) + 1";
      "    digits = digits.rstrip('0') or '0'";
      "    n = len(digits)";
      "    if decpt <= -4 or decpt > 16:";
      "        mantissa = digits if n == 1 else digits[0] + '.' + digits[1:]";
      "        return sign + mantissa + 'e' + str(decpt - 1)";
      "    if decpt <= 0:";
      "        return sign + '0.' + '0' * (-decpt) + digits";
      "    if decpt >= n:";
      "        return sign + digits + '0' * (decpt - n) + '.0'";
      "    return sign + digits[:decpt] + '.' + digits[decpt:]";
    ]

(* The conversions a Python builtin would get wrong, each a fixed block
   of host text in the prelude, emitted only where the program uses it:
   Python's own `int` and `float` read strings Pyking does not (" 3",
   "1_000", "0x1F" through `int(s, 0)`) and raise where Pyking answers a
   default (builtin.ml, "what a conversion reads"). *)

let int_helper = "__pyk_int"
let mod_helper = "__pyk_mod"
let truncate_helper = "__pyk_trunc"
let float_parse_helper = "__pyk_float_of"

(* A Char is a one-character Python str of its own class, so that the
   print formatter, which walks a value at run time, can tell it from a
   String and quote it as a Char (docs/target_python.md, "Characters").
   Every module that has a Char in it defines the class; the formatter
   asks only whether a str is a subclass, so a Char built in one module
   prints right in another. *)
let char_class = "__PykChar"
let char_code_helper = "__pyk_code"
let chars_helper = "__pyk_chars"
let char_of_int_helper = "__pyk_char_of_int"
let char_of_string_helper = "__pyk_char_of_str"

(* An array is a Python list of a class of its own that is never grown,
   so that the print formatter can tell it from a list, and every index
   into one is checked by a helper here (docs/target_python.md,
   "Arrays"). Like the Char class, every module that makes an array
   defines the class, and the formatter asks only whether a list is a
   subclass. *)
let array_class = "__PykArray"
let fail_helper = "__pyk_fail"
let array_size_helper = "__pyk_array_size"
let array_index_helper = "__pyk_array_index"
let array_get_helper = "__pyk_array_get"

(** The prelude helper each of the builtin array makers compiles to, by
    the plain name elaborate.ml gives the member. [(string, string)] *)
let array_makers =
  [
    ("list__array", "__pyk_array_list");
    ("fill__array", "__pyk_array_fill");
    ("init__array_init", "__pyk_array_init");
    ("unfold__array_init", "__pyk_array_unfold");
  ]

(* A DynArray is a Python list of a class of its own too, grown and shrunk
   by the list's own methods; its index checks and the DynArray builtins that
   can fail are helpers here (docs/target_python.md, "DynArrays"). The class
   is called directly to make one: `__PykDynArray()` and `__PykDynArray(xs)`. *)
let dynarray_class = "__PykDynArray"
let dynarray_index_helper = "__pyk_dynarray_index"
let dynarray_get_helper = "__pyk_dynarray_get"
let dynarray_pop_helper = "__pyk_dynarray_pop"
let dynarray_insert_helper = "__pyk_dynarray_insert"
let dynarray_remove_helper = "__pyk_dynarray_remove"

(** The two makers of `dynarray`, by the plain name elaborate.ml gives them. *)
let dynarray_makers = [ "empty__dynarray"; "list__dynarray" ]

(* A MutMap is a Python dict of a class of its own, which keeps its keys in
   the order they were put in as Pyking's does, and counts the keys put
   in and taken out for a `for` over it to check (docs/target_python.md,
   "MutMaps"). A key holding a list, which Python cannot hash, is held in a
   `__PykKey` that hashes a form of it made of tuples; every helper that
   takes a key goes through `__pyk_key`, and every one that gives keys
   back through `__pyk_unkey`. *)
let mutmap_class = "__PykMutMap"
let key_class = "__PykKey"
let frozen_helper = "__pyk_frozen"
let key_helper = "__pyk_key"
let unkey_helper = "__pyk_unkey"
let mutmap_list_helper = "__pyk_mutmap_list"
let mutmap_get_helper = "__pyk_mutmap_get"
let mutmap_set_helper = "__pyk_mutmap_set"
let mutmap_has_helper = "__pyk_mutmap_has"
let mutmap_remove_helper = "__pyk_mutmap_remove"
let mutmap_discard_helper = "__pyk_mutmap_discard"
let mutmap_clear_helper = "__pyk_mutmap_clear"
let mutmap_keys_helper = "__pyk_mutmap_keys"
let mutmap_items_helper = "__pyk_mutmap_items"
let mutmap_walk_helper = "__pyk_mutmap_walk"

(* A Map is a dict of a class of its own too, made once and never
   written, so every MutMap helper that only reads serves it; only what
   makes one, and a missing key's message, are its own
   (docs/target_python.md, "Maps"). *)
let map_class = "__PykMap"
let map_list_helper = "__pyk_map_list"
let map_get_helper = "__pyk_map_get"

(* A view is an object of a class of its own holding the array, the
   offset of its first element and its length; it answers `len` and a
   `for` itself, and its index reads and writes go through helpers
   (docs/target_python.md, "Slices and views"). A slice of anything is
   one helper, which checks the bounds and copies. *)
let view_class = "__PykView"
let view_helper = "__pyk_view"
let view_index_helper = "__pyk_view_index"
let view_get_helper = "__pyk_view_get"
let copy_into_helper = "__pyk_copy_into"
let slice_helper = "__pyk_slice"

(* A pointer is an object of a class of its own naming a place: a slot
   of a store -- an array's element by index, or a field by name of a
   mutable struct or of a `var`'s box (docs/target_python.md, "Pointers").
   `*p` is `p.get()` and `*p := v` is `p.set(v)`. A `var` whose address
   the module takes anywhere lives in a box, made afresh where it is
   declared, so each turn of a loop has its own and the box outlives the
   function it was made in for as long as a pointer holds it. *)
let ptr_class = "__PykPtr"
let box_class = "__PykBox"
let array_addr_helper = "__pyk_array_addr"
let view_addr_helper = "__pyk_view_addr"

(* Structural `==` where Python's own would differ: Python takes an
   object to equal itself before comparing, so a NaN inside a list or a
   datatype equals itself there (docs/target_python.md, "Equality"). *)
let equal_helper = "__pyk_eq"

(* `copy(x)` and `deepcopy(x)` (PYKING.md, "Copying"): one helper each,
   walking the value at run time, by its Python class. *)
let copy_helper = "__pyk_copy"
let deepcopy_helper = "__pyk_deepcopy"

(** The helpers a helper calls, which the prelude has to hold beside it.
    string -> [string] *)
let conversion_needs name =
  let keyed = [ key_helper; key_class; frozen_helper ] in
  if name = view_class || name = ptr_class || name = box_class then []
  else if name = array_addr_helper then [ ptr_class; array_index_helper; fail_helper ]
  else if name = view_addr_helper then [ ptr_class; view_index_helper; fail_helper ]
  else if name = view_helper then [ view_class; fail_helper ]
  else if name = view_index_helper then [ fail_helper ]
  else if name = view_get_helper then [ view_index_helper; fail_helper ]
  else if name = copy_into_helper then [ fail_helper ]
  else if name = copy_helper then []
  else if name = deepcopy_helper then [ fail_helper ]
  else if name = slice_helper then [ array_class; fail_helper ]
  else if name = key_helper then [ key_class; frozen_helper ]
  else if name = mutmap_list_helper then mutmap_class :: keyed
  else if name = map_list_helper then map_class :: keyed
  else if name = mutmap_get_helper || name = map_get_helper || name = mutmap_remove_helper then
    keyed @ [ fail_helper ]
  else if name = mutmap_set_helper || name = mutmap_has_helper || name = mutmap_discard_helper then keyed
  else if name = mutmap_keys_helper || name = mutmap_items_helper then [ unkey_helper ]
  else if name = mutmap_walk_helper then [ unkey_helper; fail_helper ]
  else if name = fail_helper || name = array_class || name = dynarray_class then []
  else if name = dynarray_index_helper || name = dynarray_pop_helper || name = dynarray_insert_helper then
    [ fail_helper ]
  else if name = dynarray_get_helper || name = dynarray_remove_helper then [ dynarray_index_helper; fail_helper ]
  else if name = array_size_helper || name = array_index_helper then [ fail_helper ]
  else if name = array_get_helper then [ array_index_helper; fail_helper ]
  else if name = List.assoc "list__array" array_makers then [ array_class ]
  else if List.exists (fun (_, helper) -> helper = name) array_makers then
    [ array_class; array_size_helper; fail_helper ]
  else []

(** The text of one conversion helper; `formatter` is what the print
    walker is called, which a MutMap's missing-key error shows the key
    with. ?formatter:string -> string -> string *)
let conversion_def ?(formatter = "__pyk_str") name =
  String.concat "\n"
    (if name = ptr_class then
       [
         Printf.sprintf "class %s:" name;
         "    # A pointer: the place `slot` of `store` -- an array's element by";
         "    # index, or a field by name of a mutable struct or of a var's box.";
         "    __slots__ = ('store', 'slot')";
         "";
         "    def __init__(self, store, slot):";
         "        self.store = store";
         "        self.slot = slot";
         "";
         "    def get(self):";
         "        if isinstance(self.store, list):";
         "            return self.store[self.slot]";
         "        return getattr(self.store, self.slot)";
         "";
         "    def set(self, value):";
         "        if isinstance(self.store, list):";
         "            self.store[self.slot] = value";
         "        else:";
         "            setattr(self.store, self.slot, value)";
         "";
         "    def __eq__(self, other):";
         "        # Equal when the two name one place.";
         Printf.sprintf "        return (type(other).__name__ == '%s' and self.store is other.store" name;
         "                and self.slot == other.slot)";
       ]
     else if name = box_class then
       [
         Printf.sprintf "class %s:" name;
         "    # A var whose address is taken: its value, in a place of its own.";
         "    __slots__ = ('value',)";
         "";
         "    def __init__(self, value):";
         "        self.value = value";
       ]
     else if name = array_addr_helper then
       [
         Printf.sprintf "def %s(a, i):" name;
         Printf.sprintf "    return %s(a, %s(a, i))" ptr_class array_index_helper;
       ]
     else if name = view_addr_helper then
       [
         Printf.sprintf "def %s(w, k):" name;
         "    # A view's element is its array's.";
         Printf.sprintf "    return %s(w.owner, %s(w, k))" ptr_class view_index_helper;
       ]
     else if name = view_class then
       [
         Printf.sprintf "class %s:" name;
         "    # A view: elements offset up to offset + length of an array, shared.";
         "    __slots__ = ('owner', 'offset', 'length')";
         "";
         "    def __len__(self):";
         "        return self.length";
         "";
         "    def __iter__(self):";
         "        # Each element read as its turn comes.";
         "        for i in range(self.offset, self.offset + self.length):";
         "            yield self.owner[i]";
       ]
     else if name = view_helper then
       [
         Printf.sprintf "def %s(a, i, j):" name;
         "    # A view of a view is one of the same array, the offsets added.";
         Printf.sprintf "    if type(a).__name__ == '%s':" view_class;
         "        owner, offset, n, what = a.owner, a.offset, a.length, 'a view'";
         "    else:";
         "        owner, offset, n, what = a, 0, len(a), 'an array'";
         "    if not 0 <= i <= j <= n:";
         Printf.sprintf
           "        %s('the view ' + str(i) + ':' + str(j) + ' is outside ' + what + ' of ' + str(n)"
           fail_helper;
         "            + (' element' if n == 1 else ' elements'))";
         Printf.sprintf "    w = %s()" view_class;
         "    w.owner, w.offset, w.length = owner, offset + i, j - i";
         "    return w";
       ]
     else if name = view_index_helper then
       [
         Printf.sprintf "def %s(w, k):" name;
         "    # Where the view's element k is in its array, k checked against";
         "    # the view's length.";
         "    if 0 <= k < w.length:";
         "        return w.offset + k";
         Printf.sprintf
           "    %s('the index ' + str(k) + ' is outside a view of ' + str(w.length)" fail_helper;
         "        + (' element' if w.length == 1 else ' elements'))";
       ]
     else if name = view_get_helper then
       [
         Printf.sprintf "def %s(w, k):" name;
         Printf.sprintf "    return w.owner[%s(w, k)]" view_index_helper;
       ]
     else if name = copy_helper then
       [
         Printf.sprintf "def %s(v):" name;
         "    # A shallow copy: a new outermost store holding what v's holds.";
         "    # A value that never changes is its own copy.";
         "    t = type(v)";
         "    kind = t.__name__";
         Printf.sprintf "    if kind in ('%s', '%s'):" array_class dynarray_class;
         "        return t(v)";
         Printf.sprintf "    if kind == '%s':" mutmap_class;
         "        c = t()";
         "        c.update(v)";
         "        return c";
         Printf.sprintf "    if kind == '%s':" view_class;
         "        c = t()";
         "        c.owner, c.offset, c.length = type(v.owner)(v.owner), v.offset, v.length";
         "        return c";
         "    if isinstance(v, (int, float, str, list, tuple, dict)) or v is None or callable(v):";
         "        return v";
         "    params = getattr(t, '__dataclass_params__', None)";
         "    if params is not None and params.frozen:";
         "        return v";
         "    # A mutable struct or an object: its fields, as they are, every";
         "    # class's slots from its own up.";
         "    c = object.__new__(t)";
         "    for k in t.__mro__:";
         "        for f in k.__dict__.get('__slots__', ()):";
         "            object.__setattr__(c, f, getattr(v, f))";
         "    return c";
       ]
     else if name = deepcopy_helper then
       [
         Printf.sprintf "def %s(v, memo=None):" name;
         "    # A deep copy: every store in v copied once, by identity, so what";
         "    # v shares and its cycles its copy shares too. Functions are shared;";
         "    # a pointer stops the copy, since the place it points at is not part";
         "    # of the value.";
         "    if isinstance(v, (int, float, str)) or v is None:";
         "        return v";
         "    if memo is None:";
         "        memo = {}";
         "    key = id(v)";
         "    if key in memo:";
         "        return memo[key]";
         "    t = type(v)";
         "    kind = t.__name__";
         "    if t is list:";
         Printf.sprintf "        return [%s(x, memo) for x in v]" name;
         "    if t is tuple:";
         Printf.sprintf "        return tuple(%s(x, memo) for x in v)" name;
         Printf.sprintf "    if kind in ('%s', '%s'):" array_class dynarray_class;
         "        c = memo[key] = t()";
         Printf.sprintf "        c.extend(%s(x, memo) for x in v)" name;
         "        return c";
         Printf.sprintf "    if kind in ('%s', '%s'):" mutmap_class map_class;
         "        c = memo[key] = t()";
         "        for k, x in v.items():";
         Printf.sprintf "            c[k] = %s(x, memo)" name;
         "        return c";
         Printf.sprintf "    if kind == '%s':" view_class;
         "        c = memo[key] = t()";
         Printf.sprintf "        c.owner, c.offset, c.length = %s(v.owner, memo), v.offset, v.length" name;
         "        return c";
         Printf.sprintf "    if kind == '%s':" ptr_class;
         Printf.sprintf
           "        %s('deepcopy met a pointer, which cannot be deep-copied: the place it points at is not part of the value')"
           fail_helper;
         "    if callable(v) or not hasattr(t, '__slots__'):";
         "        return v";
         "    # A datatype's value, a mutable struct or an object: each field,";
         "    # every class's slots from its own up.";
         "    c = memo[key] = object.__new__(t)";
         "    for k in t.__mro__:";
         "        for f in k.__dict__.get('__slots__', ()):";
         Printf.sprintf "            object.__setattr__(c, f, %s(getattr(v, f), memo))" name;
         "    return c";
       ]
     else if name = copy_into_helper then
       [
         Printf.sprintf "def %s(dst, src):" name;
         "    # As memmove: src is read whole before anything is written, so";
         "    # it is right where the two overlap.";
         "    elements = list(src)";
         "    if len(elements) > len(dst):";
         Printf.sprintf "        %s('copy_into copies ' + str(len(elements))" fail_helper;
         "            + (' element' if len(elements) == 1 else ' elements') + ' into ' + str(len(dst)))";
         Printf.sprintf "    if type(dst).__name__ == '%s':" view_class;
         "        dst.owner[dst.offset:dst.offset + len(elements)] = elements";
         "    else:";
         "        dst[:len(elements)] = elements";
       ]
     else if name = slice_helper then
       [
         Printf.sprintf "def %s(s, low, high):" name;
         "    # A copy of elements low up to high (the end where it is None), of";
         "    # s's own kind -- a view's is an array -- the bounds checked first.";
         "    n = len(s)";
         "    if high is None:";
         "        high = n";
         "    if not 0 <= low <= high <= n:";
         "        kind = type(s).__name__";
         Printf.sprintf
           "        what = {'str': 'a String', 'list': 'a list', '%s': 'an array', '%s': 'a DynArray'}.get(kind, 'a view')"
           array_class dynarray_class;
         Printf.sprintf
           "        %s('the slice ' + str(low) + ':' + str(high) + ' is outside ' + what + ' of ' + str(n)"
           fail_helper;
         "            + (' element' if n == 1 else ' elements'))";
         Printf.sprintf "    if type(s).__name__ == '%s':" view_class;
         Printf.sprintf "        return %s(s.owner[s.offset + low:s.offset + high])" array_class;
         "    if type(s) is list or isinstance(s, str):";
         "        return s[low:high]";
         "    return type(s)(s[low:high])";
       ]
     else if name = mutmap_class then
       [
         Printf.sprintf "class %s(dict):" name;
         "    # A MutMap: a dict, in the order its keys were put in, and a count";
         "    # of the keys put in and taken out, which a for loop over it checks.";
         "    __slots__ = ('changes',)";
         "";
         "    def __init__(self):";
         "        self.changes = 0";
       ]
     else if name = map_class then
       [
         Printf.sprintf "class %s(dict):" name;
         "    # A Map: a dict, in the order its keys were put in, never written";
         "    # once made; `changes` stays 0 for the MutMap helpers that read it.";
         "    __slots__ = ('changes',)";
         "";
         "    def __init__(self):";
         "        self.changes = 0";
       ]
     else if name = key_class then
       [
         Printf.sprintf "class %s:" name;
         "    # A key holding a list, which Python cannot hash: hashed and";
         "    # compared by a form of it made of tuples, and given back as it was.";
         "    __slots__ = ('key', 'frozen')";
         "";
         "    def __eq__(self, other):";
         Printf.sprintf "        return type(other).__name__ == '%s' and self.frozen == other.frozen" name;
         "";
         "    def __hash__(self):";
         "        return hash(self.frozen)";
       ]
     else if name = frozen_helper then
       [
         Printf.sprintf "def %s(v):" name;
         "    if isinstance(v, (list, tuple)):";
         Printf.sprintf "        return tuple(%s(e) for e in v)" name;
         "    if hasattr(v, '__dataclass_fields__'):";
         Printf.sprintf "        return (type(v),) + tuple(%s(getattr(v, f)) for f in v.__match_args__)" name;
         "    return v";
       ]
     else if name = key_helper then
       [
         Printf.sprintf "def %s(k):" name;
         "    try:";
         "        hash(k)";
         "        return k";
         "    except TypeError:";
         Printf.sprintf "        key = %s()" key_class;
         "        key.key = k";
         Printf.sprintf "        key.frozen = %s(k)" frozen_helper;
         "        return key";
       ]
     else if name = unkey_helper then
       [
         Printf.sprintf "def %s(k):" name;
         Printf.sprintf "    return k.key if type(k).__name__ == '%s' else k" key_class;
       ]
     else if name = mutmap_list_helper then
       [
         Printf.sprintf "def %s(pairs):" name;
         "    # A key written twice keeps its first place and its last value.";
         Printf.sprintf "    d = %s()" mutmap_class;
         "    for k, v in pairs:";
         Printf.sprintf "        d[%s(k)] = v" key_helper;
         "    return d";
       ]
     else if name = map_list_helper then
       [
         Printf.sprintf "def %s(pairs):" name;
         "    # A key written twice keeps its first place and its last value.";
         Printf.sprintf "    d = %s()" map_class;
         "    for k, v in pairs:";
         Printf.sprintf "        d[%s(k)] = v" key_helper;
         "    return d";
       ]
     else if name = map_get_helper then
       [
         Printf.sprintf "def %s(d, k):" name;
         Printf.sprintf "    key = %s(k)" key_helper;
         "    if key in d:";
         "        return d[key]";
         Printf.sprintf "    %s('the Map has no key ' + %s(k, False))" fail_helper formatter;
       ]
     else if name = mutmap_get_helper then
       [
         Printf.sprintf "def %s(d, k):" name;
         Printf.sprintf "    key = %s(k)" key_helper;
         "    if key in d:";
         "        return d[key]";
         Printf.sprintf "    %s('the MutMap has no key ' + %s(k, False))" fail_helper formatter;
       ]
     else if name = mutmap_set_helper then
       [
         Printf.sprintf "def %s(d, k, v):" name;
         "    # A new key goes at the end; an existing one keeps its place.";
         Printf.sprintf "    key = %s(k)" key_helper;
         "    if key not in d:";
         "        d.changes += 1";
         "    d[key] = v";
       ]
     else if name = mutmap_has_helper then
       [ Printf.sprintf "def %s(d, k):" name; Printf.sprintf "    return %s(k) in d" key_helper ]
     else if name = mutmap_remove_helper then
       [
         Printf.sprintf "def %s(d, k):" name;
         Printf.sprintf "    key = %s(k)" key_helper;
         "    if key in d:";
         "        d.changes += 1";
         "        return d.pop(key)";
         Printf.sprintf "    %s('the MutMap has no key ' + %s(k, False) + ' to remove')" fail_helper formatter;
       ]
     else if name = mutmap_discard_helper then
       [
         Printf.sprintf "def %s(d, k):" name;
         Printf.sprintf "    key = %s(k)" key_helper;
         "    if key in d:";
         "        d.changes += 1";
         "        del d[key]";
       ]
     else if name = mutmap_clear_helper then
       [ Printf.sprintf "def %s(d):" name; "    d.changes += 1"; "    d.clear()" ]
     else if name = mutmap_keys_helper then
       [ Printf.sprintf "def %s(d):" name; Printf.sprintf "    return [%s(k) for k in d]" unkey_helper ]
     else if name = mutmap_items_helper then
       [
         Printf.sprintf "def %s(d):" name;
         Printf.sprintf "    return [(%s(k), v) for k, v in d.items()]" unkey_helper;
       ]
     else if name = mutmap_walk_helper then
       [
         Printf.sprintf "def %s(d):" name;
         "    # Each key in order. A key put in or taken out while the loop";
         "    # runs is an error at its next step, the last one included.";
         "    changes = d.changes";
         "    for k in list(d):";
         Printf.sprintf "        yield %s(k)" unkey_helper;
         "        if d.changes != changes:";
         Printf.sprintf "            %s('the MutMap changed while a for loop was reading it')" fail_helper;
       ]
     else if name = equal_helper then
       [
         Printf.sprintf "def %s(a, b):" name;
         "    # Part by part: Python's own == takes an object to equal itself,";
         "    # which a NaN does not.";
         "    if isinstance(a, (list, tuple)):";
         Printf.sprintf "        return len(a) == len(b) and all(%s(x, y) for x, y in zip(a, b))" name;
         "    if hasattr(a, '__dataclass_fields__'):";
         "        return type(a) is type(b) and all(";
         Printf.sprintf "            %s(getattr(a, f), getattr(b, f)) for f in a.__match_args__)" name;
         "    if isinstance(a, dict):";
         "        # A Map: the same keys, each with an equal value, in any order.";
         Printf.sprintf "        return len(a) == len(b) and all(k in b and %s(a[k], b[k]) for k in a)" name;
         "    return a == b";
       ]
     else if name = array_class then
       [
         Printf.sprintf "class %s(list):" name;
         "    # An array: a list never grown, told from a list when printed.";
         "    __slots__ = ()";
       ]
     else if name = dynarray_class then
       [
         Printf.sprintf "class %s(list):" name;
         "    # A DynArray: an array that grows, told from a list when printed.";
         "    __slots__ = ()";
       ]
     else if name = dynarray_index_helper then
       [
         Printf.sprintf "def %s(v, i):" name;
         "    # Checked against the length the DynArray has now.";
         "    n = len(v)";
         "    if 0 <= i < n:";
         "        return i";
         Printf.sprintf
           "    %s('the index ' + str(i) + ' is outside a DynArray of ' + str(n)" fail_helper;
         "        + (' element' if n == 1 else ' elements'))";
       ]
     else if name = dynarray_get_helper then
       [
         Printf.sprintf "def %s(v, i):" name;
         "    if 0 <= i < len(v):";
         "        return v[i]";
         Printf.sprintf "    %s(v, i)" dynarray_index_helper;
       ]
     else if name = dynarray_pop_helper then
       [
         Printf.sprintf "def %s(v):" name;
         "    if not v:";
         Printf.sprintf "        %s('pop from an empty DynArray')" fail_helper;
         "    return v.pop()";
       ]
     else if name = dynarray_insert_helper then
       [
         Printf.sprintf "def %s(v, i, x):" name;
         "    if not 0 <= i <= len(v):";
         Printf.sprintf
           "        %s(\"insert's index \" + str(i) + ' is outside 0 to ' + str(len(v))" fail_helper;
         "            + \", the DynArray's length\")";
         "    v.insert(i, x)";
       ]
     else if name = dynarray_remove_helper then
       [
         Printf.sprintf "def %s(v, i):" name;
         Printf.sprintf "    return v.pop(%s(v, i))" dynarray_index_helper;
       ]
     else if name = fail_helper then
       [
         Printf.sprintf "def %s(message):" name;
         "    # A runtime error: what was printed is written out, the message";
         "    # goes to standard error, and the program stops with status 1.";
         "    sys = __import__('sys')";
         "    sys.stdout.flush()";
         "    sys.stderr.write('error: ' + message + '\\n')";
         "    raise SystemExit(1)";
       ]
     else if name = array_size_helper then
       [
         Printf.sprintf "def %s(n):" name;
         "    if n < 0:";
         Printf.sprintf
           "        %s(\"an array's size is never negative, and this one is \" + str(n))"
           fail_helper;
       ]
     else if name = array_index_helper then
       [
         Printf.sprintf "def %s(a, i):" name;
         "    # No index counts from the end: a negative one is outside.";
         "    n = len(a)";
         "    if 0 <= i < n:";
         "        return i";
         Printf.sprintf
           "    %s('the index ' + str(i) + ' is outside an array of ' + str(n)" fail_helper;
         "        + (' element' if n == 1 else ' elements'))";
       ]
     else if name = array_get_helper then
       [
         Printf.sprintf "def %s(a, i):" name;
         "    if 0 <= i < len(a):";
         "        return a[i]";
         Printf.sprintf "    %s(a, i)" array_index_helper;
       ]
     else if name = List.assoc "list__array" array_makers then
       [ Printf.sprintf "def %s(xs):" name; Printf.sprintf "    return %s(xs)" array_class ]
     else if name = List.assoc "fill__array" array_makers then
       [
         Printf.sprintf "def %s(n, v):" name;
         Printf.sprintf "    %s(n)" array_size_helper;
         "    try:";
         Printf.sprintf "        return %s([v] * n)" array_class;
         "    except (MemoryError, OverflowError):";
         Printf.sprintf
           "        %s('an array of ' + str(n) + ' elements is more than this machine can hold')"
           fail_helper;
       ]
     else if name = List.assoc "init__array_init" array_makers then
       [
         Printf.sprintf "def %s(n, f):" name;
         Printf.sprintf "    %s(n)" array_size_helper;
         Printf.sprintf "    return %s([f(i) for i in range(n)])" array_class;
       ]
     else if name = List.assoc "unfold__array_init" array_makers then
       [
         Printf.sprintf "def %s(n, s, f):" name;
         Printf.sprintf "    %s(n)" array_size_helper;
         "    out = []";
         "    for _ in range(n):";
         "        e, s = f(s)";
         "        out.append(e)";
         Printf.sprintf "    return %s(out)" array_class;
       ]
     else if name = char_class then
       [
         Printf.sprintf "class %s(str):" name;
         "    # A Char: one code point, told from a String when printed.";
         "    __slots__ = ()";
       ]
     else if name = char_code_helper then
       (* Bound before any of the program runs, so a Pyking `ord` of
          the program's own cannot stand in for Python's. *)
       [ Printf.sprintf "%s = ord" name ]
     else if name = chars_helper then
       [
         Printf.sprintf "def %s(s):" name;
         Printf.sprintf "    return (%s(c) for c in s)" char_class;
       ]
     else if name = char_of_int_helper then
       [
         Printf.sprintf "def %s(n, chr=chr):" name;
         "    if 0 <= n <= 0x10FFFF and not 0xD800 <= n <= 0xDFFF:";
         Printf.sprintf "        return %s(chr(n))" char_class;
         Printf.sprintf "    return %s('\\0')" char_class;
       ]
     else if name = char_of_string_helper then
       [
         Printf.sprintf "def %s(s):" name;
         Printf.sprintf "    return %s(s[0] if s else '\\0')" char_class;
       ]
     else if name = mod_helper then
       [
         Printf.sprintf "def %s(a, b):" name;
         "    # Pyking's remainder takes the dividend's sign, as its `/`";
         "    # truncates toward zero; Python's `%` takes the divisor's.";
         "    r = abs(a) % abs(b)";
         "    return -r if a < 0 else r";
       ]
     else if name = int_helper then
       [
         Printf.sprintf "def %s(s):" name;
         "    digits = s[1:] if s[:1] in ('-', '+') else s";
         "    if not (digits.isascii() and digits.isdigit()):";
         "        return 0";
         "    n = int(s)";
         "    return n if -2147483648 <= n <= 2147483647 else 0";
       ]
     else if name = truncate_helper then
       [
         Printf.sprintf "def %s(x):" name;
         "    if x != x or x in (float('inf'), float('-inf')):";
         "        return 0";
         "    n = int(x)";
         "    return n if -2147483648 <= n <= 2147483647 else 0";
       ]
     else
       [
         Printf.sprintf "def %s(s):" name;
         "    if s in ('inf', '+inf', '-inf', 'nan'):";
         "        return float(s)";
         "    if __import__('re').fullmatch(r'[+-]?[0-9]+(\\.[0-9]+)?([eE][+-]?[0-9]+)?', s):";
         "        return float(s)";
         "    return float('nan')";
       ])

(** program as Python source text. pyprogram -> string *)
let rec pprint_py_program program =
  let imports =
    if program.imports = [] then ""
    else String.concat "\n" (render_block program.imports 0) ^ "\n\n"
  in
  imports ^ pprint_py_body program

(** program without its imports, as Python source text.
    pyprogram -> string *)
and pprint_py_body program =
  let body = String.concat "\n" (render_block program.stmts 0) in
  if program.prelude = [] && not program.floats && program.conversions = [] then body
  else
    let rendered = render_block program.prelude 0 in
    (* The Float formatter is a fixed block of host text, like every
       other backend's, rather than a tree built out of Py* nodes. *)
    let rendered =
      if program.floats then
        rendered @ (if rendered = [] then [] else [ "" ])
        @ [ float_helper_def program.float_helper ]
      else rendered
    in
    let rendered =
      List.fold_left
        (fun rendered name ->
          rendered @ (if rendered = [] then [] else [ "" ])
          @ [ conversion_def ~formatter:program.format_helper name ])
        rendered program.conversions
    in
    let prelude_body = String.concat "\n" rendered in
    let opening =
      if program.formats then [ prelude_begin; prelude_format_note ]
      else [ prelude_begin ]
    in
    String.concat "\n"
      (opening @ [ ""; prelude_body; ""; prelude_end; ""; body ])

(* --- translation: Pyking AST (syntax.ml) -> Python target AST ---

   Refutable comprehension patterns compile to a generated `__pm*`
   helper; see docs/target_python.md, "List comprehensions with
   refutable patterns". *)

module SMap = Map.Make (String)

(** What the translation accumulates as it runs, threaded through it as
    a value: the identifiers the source already uses (so a generated
    name can avoid all of them), the checker's symbol -> type table
    (which is what decides how a print argument is formatted), the
    counters that name the generated helpers, and the helpers
    themselves. It is threaded through the translation rather than
    held anywhere, so nothing has to be reset between programs. *)
type gen = {
  used : StringSet.t;
  types : typ IntMap.t;
  comp_counter : int;
  turn_counter : int;
  write_counter : int;  (* names the temporaries of an element write *)
  pending : pystmt list;
  format_helper : string option;
  format_def : pystmt option;
  floats : bool;  (* whether any type in this module holds a Float *)
  float_name : string;  (* what the Float formatter is called *)
  divide_def : pystmt option;
  import_def : pystmt option;
  conversions : string list;  (* the conversion helpers used so far *)
  (* Which of each module's names the target's own source provides, and
     which modules have no Pyking half at all. A qualified name reaches
     the implementation where the field is one of the first. *)
  external_fields : (string * string list) list;
  externals : string list;
  (* This module's own name, and the names it declared rather than
     defined -- the host's half of it. *)
  own_module : string;
  own_external : string list;
  (* What each name a module was imported under actually names, so that
     a qualified name can be asked which half provides it. *)
  module_aliases : (string * string) list;
  (* Whether the host evaluates annotations lazily (3.14), so a field may
     name a datatype declared after it without quotes; whether a
     dataclass and a Callable annotation were emitted, which is what
     their imports follow; and the datatypes of this module already
     declared, which an annotation names unquoted. *)
  deferred : bool;
  dataclasses : bool;
  callables : bool;
  declared : StringSet.t;
  (* The `var`s whose address the module takes somewhere, by name: each
     lives in a box (docs/target_python.md, "Pointers"). *)
  boxed : StringSet.t;
  (* The program's classes, the one whose members are being written, and
     whether an abstract base or `override` was written, which is what
     their imports follow. *)
  classes : Classes.table;
  class_ctx : string option;
  abstracts : bool;
  overrides : bool;
}

(** Every identifier used anywhere in a program: what a generated name
    has to avoid. [stmt] -> StringSet.t *)
let collect_identifiers stmts =
  Walk.fold_stmts
    (fun found node ->
      match Walk.name_field node with
      | Some name -> StringSet.add name found
      | None -> found)
    StringSet.empty stmts

(** Every identifier an import puts in play that the walk above does not
    see: a module's own name, which is not held in a field named `name`,
    and the local names of a `from` line, which are the second half of a
    pair. [stmt] -> StringSet.t *)
let import_identifiers stmts =
  Walk.fold_stmts
    (fun found node ->
      match node with
      | Walk.NStmt (SImport (_, module_name, _, _, fields, _)) ->
          List.fold_left
            (fun found (_, local) -> StringSet.add local found)
            (StringSet.add module_name found)
            fields
      | Walk.NExpr (EQualified (_, module_name, _, _)) ->
          StringSet.add module_name found
      | _ -> found)
    StringSet.empty stmts

(** A fresh (item_var, helper_name) pair for one refutable comprehension
    clause, e.g. ("item1", "__pm1"), guaranteed not to collide with any
    source identifier. gen -> (string, string, gen) *)
let fresh_comp_names gen =
  let rec go counter =
    let item = Printf.sprintf "item%d" counter in
    let helper = Printf.sprintf "__pm%d" counter in
    if StringSet.mem item gen.used || StringSet.mem helper gen.used then
      go (counter + 1)
    else (item, helper, { gen with comp_counter = counter })
  in
  go (gen.comp_counter + 1)

(** A fresh name for a per-iteration factory (`__pyk_turn1`), guaranteed
    not to collide with any source identifier. gen -> (string, gen) *)
let fresh_turn_name gen =
  let rec go counter =
    let name = Printf.sprintf "__pyk_turn%d" counter in
    if StringSet.mem name gen.used then go (counter + 1)
    else (name, { gen with turn_counter = counter })
  in
  go (gen.turn_counter + 1)

(** A fresh pair of names for the array and the index of one element
    write (`__pyk_owner1`, `__pyk_at1`), guaranteed not to collide with
    any source identifier. gen -> (string, string, gen) *)
let fresh_write_names gen =
  let rec go counter =
    let owner = Printf.sprintf "__pyk_owner%d" counter in
    let at = Printf.sprintf "__pyk_at%d" counter in
    if StringSet.mem owner gen.used || StringSet.mem at gen.used then go (counter + 1)
    else (owner, at, { gen with write_counter = counter })
  in
  go (gen.write_counter + 1)

(** The names pattern would bind, in order. pattern -> [string] *)
let rec pattern_captured_names pattern =
  match pattern with
  | PCapture (_, name, _) -> [ name ]
  | PTuple (_, elements, _) -> List.concat_map pattern_captured_names elements
  | PText (_, _, name, _, _) -> (
      match name with None -> [] | Some name -> [ name ])
  | PList (_, prefix, rest, suffix, _) ->
      List.concat_map pattern_captured_names prefix
      @ (match rest with
        (* `.._` names nothing: it is the anonymous rest. *)
        | Some (ListRest (_, Some name, _)) when name <> "_" -> [ name ]
        | _ -> [])
      @ List.concat_map pattern_captured_names suffix
  | PConstructor (_, _, _, fields, _, _) -> List.concat_map pattern_captured_names fields
  | POr (_, first :: _, _) -> pattern_captured_names first
  | PAs (_, inner, name, _) -> pattern_captured_names inner @ [ name ]
  | _ -> []

(** Whether pattern matches every value it could be given -- names, `_`,
    and tuples built from those -- so it needs no match helper in a
    comprehension. pattern -> bool *)
let rec is_irrefutable pattern =
  match pattern with
  | PCapture _ | PWildcard _ -> true
  | PTuple (_, elements, _) -> List.for_all is_irrefutable elements
  | _ -> false

(* --- scopes and renaming ---

   Pyking blocks are scopes; Python's are not. A binding is renamed only
   when it would otherwise be confused with a live one in the same
   Python function scope. See docs/target_python.md, "Blocks are scopes;
   Python's are not". *)

(** The names in scope during translation.
    outer -- Pyking name -> Python name, from enclosing Python function
      scopes.
    local -- the same, for the current Python function scope.
    block -- names bound by the innermost Pyking block.
    shadowed -- outer names this Python scope reads (see `free_names`).
    captured -- names functions defined in this scope read from around
      them (see `captured_names`).
    loop_names -- names the nearest enclosing loop rebinds each turn, or
      None outside a loop.
    accumulator -- the Python variable the nearest enclosing loop keeps
      its accumulator in, which a `break x`/`continue x` assigns; None
      outside a loop or in one carrying nothing.
    depth -- how many Python function scopes deep this is; 0 is the
      module.
    mutables -- each `var` in scope, and the depth its declaration sits
      at, which is what decides `global` from `nonlocal`.
    used -- every Python name handed out by an enclosing block of this
      Python function scope; `local` keeps only the newest name per
      Pyking name, so this is what remembers the ones a shadow
      replaced. *)
type scope = {
  outer : string SMap.t;
  local : string SMap.t;
  block : StringSet.t;
  shadowed : StringSet.t;
  captured : StringSet.t;
  loop_names : StringSet.t option;
  accumulator : pytarget option;
  depth : int;
  mutables : int SMap.t;
  used : StringSet.t;
}

let empty_scope =
  {
    outer = SMap.empty;
    local = SMap.empty;
    block = StringSet.empty;
    shadowed = StringSet.empty;
    captured = StringSet.empty;
    loop_names = None;
    accumulator = None;
    depth = 0;
    mutables = SMap.empty;
    used = StringSet.empty;
  }

(** The scope for a `def` body or a comprehension: Python opens a fresh
    scope there, so everything visible so far becomes closure state and
    nothing inside it can collide with anything outside.

    `shadowed` is what the body reads from *outside* itself (see
    `free_names`), and so what it may not quietly rebind -- see `bind`.
    `captured` is what the functions *inside* it read from around them.
    scope -> StringSet.t -> StringSet.t -> scope *)
let function_scope scope shadowed captured =
  (* `loop_names` is deliberately dropped: a body's own bindings are per
     *call*, and what it captures from a loop around it was settled
     where the `def` was written. *)
  {
    outer = SMap.union (fun _ _ inner -> Some inner) scope.outer scope.local;
    local = SMap.empty;
    block = StringSet.empty;
    shadowed;
    captured;
    loop_names = None;
    accumulator = None;
    depth = scope.depth + 1;
    mutables = scope.mutables;
    used = StringSet.empty;
  }

(** The scope for a nested Pyking block: the same Python function scope
    -- which is exactly why bindings inside it may need renaming -- but
    its own set of block-local names, and its bindings are dropped when
    the caller keeps using its own scope. scope -> scope *)
let block_scope scope =
  {
    scope with
    block = StringSet.empty;
    (* `used` is inherited rather than reset: a name this block hands
       out must miss every one an enclosing block is still using. It
       deliberately does not travel back out, so two *sibling* blocks
       may reuse a name -- nothing reads the first one once it ends. *)
  }

(** The scope for a loop body: a block scope that also tracks names
    bound afresh each turn (docs/target_python.md, "A def inside a
    loop"). scope -> scope *)
let loop_scope scope =
  let block = block_scope scope in
  {
    block with
    loop_names = Some (Option.value scope.loop_names ~default:StringSet.empty);
  }

(** Whether the program itself binds name, rather than it being a
    builtin passed through untouched. string -> scope -> bool *)
let is_bound name scope =
  SMap.mem name scope.local || SMap.mem name scope.outer

(** The Python name a Pyking name reads as; a name bound nowhere is a
    builtin and passes through unchanged. string -> scope -> string *)
let lookup name scope =
  match SMap.find_opt name scope.local with
  | Some found -> found
  | None -> ( match SMap.find_opt name scope.outer with Some found -> found | None -> name)

(* How this module's code reaches each class another module exports
   (`Classes.reached`), set as a module's translation starts. *)
let foreign_classes : (string * (string option * string)) list ref = ref []

(** A class as this module's Python names it: its own by its binding,
    another module's through the import that brings it, as `alias.Name`
    or by the name a `from` line gave it. string -> scope -> string *)
let class_text name scope =
  match List.assoc_opt name !foreign_classes with
  | Some (Some alias, n) -> lookup alias scope ^ "." ^ n
  | Some (None, local) -> lookup local scope
  | None -> lookup name scope


(* Legal Pyking identifiers that are reserved words in Python (see
   docs/target_python.md, "Names that are keywords in Python"):
   `keyword.kwlist` and `keyword.softkwlist`, written out since nothing
   here can ask Python. *)
let reserved =
  List.fold_left
    (fun set name -> StringSet.add name set)
    StringSet.empty
    [
      "False"; "None"; "True"; "and"; "as"; "assert"; "async"; "await";
      "break"; "class"; "continue"; "def"; "del"; "elif"; "else"; "except";
      "finally"; "for"; "from"; "global"; "if"; "import"; "in"; "is";
      "lambda"; "nonlocal"; "not"; "or"; "pass"; "raise"; "return"; "try";
      "while"; "with"; "yield"; "_"; "case"; "match"; "type";
      (* What the output imports to declare a datatype or a class. *)
      "dataclass"; "Callable"; "ABC"; "abstractmethod"; "override";
      (* Python's builtins that the output and its helpers call by name:
         a Pyking binding -- a `def`, a module (`import list`), a
         constructor -- may not take one over, or a helper reading
         `list` or `len` would find it instead. *)
      "abs"; "all"; "any"; "bool"; "chr"; "dict"; "float"; "getattr";
      "hasattr"; "hash"; "id"; "int"; "isinstance"; "len"; "list"; "map";
      "next"; "object"; "ord"; "pow"; "print"; "range"; "repr"; "set";
      "setattr"; "slice"; "str"; "tuple"; "type"; "zip";
      "KeyError"; "MemoryError"; "OverflowError"; "SystemExit"; "TypeError";
      "ValueError";
    ]

(** name2, or name3, ... -- the first not already used, as a Python name
    or a Pyking one, anywhere in scope. string -> scope -> string *)
let fresh_py_name name scope =
  let add_keys map set = SMap.fold (fun key _ set -> StringSet.add key set) map set in
  let add_values map set =
    SMap.fold (fun _ value set -> StringSet.add value set) map set
  in
  let taken =
    add_values scope.outer
      (add_keys scope.outer
         (add_values scope.local (add_keys scope.local scope.used)))
  in
  let rec go n =
    let candidate = Printf.sprintf "%s%d" name n in
    if StringSet.mem candidate taken || StringSet.mem candidate reserved then
      go (n + 1)
    else candidate
  in
  go 2

(** Whether a Python name is already spoken for in this function scope.
    string -> scope -> bool *)
let is_taken py_name scope =
  SMap.mem py_name scope.local
  || SMap.exists (fun _ value -> value = py_name) scope.local
  || StringSet.mem py_name scope.used

(** The name another module's public `name` is bound under in its own
    file: a reserved word is `word_` there (see `bind`).
    string -> string *)
let public_py_name name = if StringSet.mem name reserved then name ^ "_" else name

(** Binds a Pyking name, renaming only where it would otherwise land on
    a Python name still live in this function scope
    (docs/target_python.md, "Blocks are scopes; Python's are not").
    `rebinding` marks a value binding (`=` or `var`) that may reuse this
    block's own prior binding of name, unless a function already
    captured it; `mutable_` marks a `var`, whose declaring depth is what
    later decides `global` from `nonlocal`.
    string -> scope -> bool -> bool -> bool -> (string, scope) *)
let bind ?(rebinding = false) ?(loop_carried = true) ?(mutable_ = false) name
    scope =
  if StringSet.mem name scope.block && not (rebinding && StringSet.mem name scope.captured)
  then (SMap.find name scope.local, scope)
  else
    let py_name =
      (* A reserved word becomes `word_`, the same in every module, so
         that a public one -- a constructor called `None` -- is imported
         by the name it was exported under. *)
      if StringSet.mem name reserved && not (is_taken (name ^ "_") scope) then
        name ^ "_"
      else if
        StringSet.mem name reserved
        || SMap.mem name scope.local
        || SMap.exists (fun _ value -> value = name) scope.local
        || StringSet.mem name scope.used
        || StringSet.mem name scope.shadowed
      then fresh_py_name name scope
      else name
    in
    ( py_name,
      {
        scope with
        local = SMap.add name py_name scope.local;
        block = StringSet.add name scope.block;
        (* Inside a loop, this name is bound afresh on every turn --
           unless it is a `var`, which is one location whatever the loop
           does with it. *)
        loop_names =
          (match scope.loop_names with
          | None -> None
          | Some names ->
              Some
                (if loop_carried then StringSet.add name names
                 else StringSet.remove name names));
        (* A `var` records where it was declared; anything else of that
           name is no longer a cell, so it drops out. *)
        mutables =
          (if mutable_ then SMap.add name scope.depth scope.mutables
           else SMap.remove name scope.mutables);
        used = StringSet.add py_name scope.used;
      } )

(** An irrefutable pattern compiled directly to a Python
    assignment/for target. pattern -> scope -> (pytarget, scope) *)
let rec pattern_to_target pattern scope =
  match pattern with
  | PCapture (info, name, _) ->
      let py_name, scope = bind name scope in
      (PyTargetName (info, py_name), scope)
  | PWildcard (info, _) -> (PyTargetName (info, "_"), scope)
  | PTuple (info, elements, _) ->
      let py_elements, scope =
        List.fold_left
          (fun (out, scope) element ->
            let py_element, scope = pattern_to_target element scope in
            (out @ [ py_element ], scope))
          ([], scope) elements
      in
      (PyTargetTuple (info, py_elements), scope)
  | _ -> (PyTargetName (pattern_info pattern, "_"), scope)

(** The names an assignment target binds. assign_target -> [string] *)
let rec target_names target =
  match target with
  | TargetName (_, name, _) -> [ name ]
  | TargetTuple (_, elements, _) -> List.concat_map target_names elements

(* --- what a body reads from outside itself ---

   Any binding inside a Python function makes that name local to the
   whole function, so a block that shadows a name the rest of the
   function still reads cannot keep the plain name either. See
   docs/target_python.md, "Blocks are scopes; Python's are not". *)

let set_of names =
  List.fold_left (fun set name -> StringSet.add name set) StringSet.empty names

(** Adds e's free names to free. expr -> StringSet.t -> StringSet.t
    -> StringSet.t *)
let rec free_in_expr e bound free =
  match e with
  | EVar (_, name, _) -> if StringSet.mem name bound then free else StringSet.add name free
  | EQualified (_, module_name, _, _) ->
      (* What the name reaches is another module's; what is free here is
         the module itself, which the top level bound. *)
      if StringSet.mem module_name bound then free
      else StringSet.add module_name free
  | EInt _ | EString _ | EBool _ -> free
  | ENeg (_, operand, _) -> free_in_expr operand bound free
  | ECall (_, func, args, _) ->
      List.fold_left
        (fun free arg -> free_in_expr arg bound free)
        (free_in_expr func bound free) (arg_exprs args)
  | EList (_, elements, _) | ETuple (_, elements, _) ->
      List.fold_left (fun free e -> free_in_expr e bound free) free elements
  | EIf (_, cond, then_expr, else_expr, _) ->
      List.fold_left
        (fun free e -> free_in_expr e bound free)
        free [ cond; then_expr; else_expr ]
  | EListComp (_, e, clauses, _) ->
      (* A comprehension is its own scope: each `for` binds for the
         clauses after it and for the element expression. *)
      let comp_bound, free =
        List.fold_left
          (fun (comp_bound, free) clause ->
            match clause with
            | CompFor (_, pattern, sequence, _) ->
                ( StringSet.union comp_bound
                    (set_of (pattern_captured_names pattern)),
                  free_in_expr sequence comp_bound free )
            | CompIf (_, condition, _) ->
                (comp_bound, free_in_expr condition comp_bound free))
          (bound, free) clauses
      in
      free_in_expr e comp_bound free
  | ELet (_, target, _, value, body, _) ->
      free_in_expr body
        (StringSet.union bound (set_of (List.map fst (Analyses.target_names target))))
        (free_in_expr value bound free)
  | ELambda (_, params, body, _) ->
      (* A lambda is a scope: its parameters bind for its body, and what
         the body reads from outside is free here. *)
      free_in_expr body
        (StringSet.union bound
           (set_of (List.map (fun (Param (_, n, _, _, _)) -> n) params)))
        free
  | EConstruct (_, _, _, args, _) ->
      List.fold_left (fun free arg -> free_in_expr arg bound free) free (arg_exprs args)
  | EField (_, record, _, _) -> free_in_expr record bound free
  | EMethod (_, obj, _, args, _) ->
      List.fold_left (fun free arg -> free_in_expr arg bound free) (free_in_expr obj bound free) (arg_exprs args)
  | ESuper (_, _, _, args, _) -> List.fold_left (fun free arg -> free_in_expr arg bound free) free (arg_exprs args)
  | EUpcast (_, inner, _, _) -> free_in_expr inner bound free
  | ESlice (_, seq, low, high, _) ->
      List.fold_left
        (fun free e -> free_in_expr e bound free)
        free
        (seq :: List.filter_map (fun b -> b) [ low; high ])
  | EAddr (_, place, _) -> free_in_expr place bound free
  | EDeref (_, pointer, _) -> free_in_expr pointer bound free
  | e -> (
      match Interpreter.binary_operands e with
      | Some (left, right) -> free_in_expr right bound (free_in_expr left bound free)
      | None -> free)

(** Walks one block, adding to free and extending bound as the block's
    own bindings appear. [stmt] -> StringSet.t -> StringSet.t
    -> StringSet.t *)
and free_in_block stmts bound free =
  (* Every `def` in the block is in scope throughout it (see
     `declare_functions`), so they are bound before anything is
     walked. *)
  let bound =
    List.fold_left
      (fun bound s ->
        match s with
        | SFunctionDef (_, name, _, _, _, _, _, _, _) -> StringSet.add name bound
        | _ -> bound)
      bound stmts
  in
  snd
    (List.fold_left
       (fun (bound, free) s -> free_in_stmt s bound free)
       (bound, free) stmts)

(** A nested block: sees bound; what it binds does not escape.
    [stmt] -> StringSet.t -> StringSet.t -> StringSet.t *)
and free_in_nested stmts bound free = free_in_block stmts bound free

(** Adds s's free names to free, and answers the bound set it leaves.
    stmt -> StringSet.t -> StringSet.t -> (StringSet.t, StringSet.t) *)
and free_in_stmt s bound free =
  match s with
  | SLet (_, target, e, _, _, _, _) ->
      let free = free_in_expr e bound free in
      (StringSet.union bound (set_of (target_names target)), free)
  | SLetStmt (_, target, inner, _, _, _) ->
      let _, free = free_in_stmt inner bound free in
      (StringSet.union bound (set_of (target_names target)), free)
  | SVar (_, name, e, _, _) ->
      let free = free_in_expr e bound free in
      (StringSet.add name bound, free)
  | SMutateTuple _ -> after_desugar "target_python"
  | SMutate (_, name, e, _) ->
      (* `:=` writes a `var` that is already in scope; it binds nothing,
         so an enclosing one stays what the name means. *)
      let free =
        if StringSet.mem name bound then free else StringSet.add name free
      in
      (bound, free_in_expr e bound free)
  | SReturn (_, e, _) | SExprStmt (_, e, _) -> (bound, free_in_expr e bound free)
  | SSetDeref (_, owner, value, _) -> (bound, free_in_expr value bound (free_in_expr owner bound free))
  | SSetField (_, owner, _, value, _) -> (bound, free_in_expr value bound (free_in_expr owner bound free))
  | SSetIndex (_, owner, index, value, _) ->
      (* An element write binds nothing: the array is written, not the
         name it was reached through. *)
      ( bound,
        List.fold_left
          (fun free e -> free_in_expr e bound free)
          free [ owner; index; value ] )
  | SReturnStmt (_, inner, _) ->
      let _, free = free_in_stmt inner bound free in
      (bound, free)
  | SLoop (_, target, init, _, iterate, body, _) ->
      (* The initializer is read outside the loop; the accumulator is
         bound in the body and nowhere else. *)
      let inner, free =
        match target with
        | None -> (bound, free)
        | Some target ->
            let free =
              match init with
              | Some init -> free_in_expr init bound free
              | None -> free
            in
            (StringSet.union bound (set_of (target_names target)), free)
      in
      let free =
        match iterate with
        | Some (ForIn (_, name_target, sequence, _)) ->
            let name = loop_name name_target in
            let free = free_in_expr sequence bound free in
            free_in_nested body (StringSet.add name inner) free
        | Some (WhileTest (_, condition, _)) ->
            let free = free_in_expr condition inner free in
            free_in_nested body inner free
        | None -> free_in_nested body inner free
      in
      (bound, free)
  | SBreak (_, Some e, _) | SContinue (_, Some e, _) ->
      (bound, free_in_expr e bound free)
  | SBreak _ | SContinue _ -> (bound, free)
  | SIf (_, cond, then_body, else_body, _) ->
      let free = free_in_expr cond bound free in
      let free = free_in_nested then_body bound free in
      let free =
        match else_body with
        | None -> free
        | Some else_body -> free_in_nested else_body bound free
      in
      (bound, free)
  | SFunctionDef (_, name, params, body, _, _, _, _, _) ->
      let bound = StringSet.add name bound in
      let free =
        free_in_nested body
          (StringSet.union bound (set_of (List.map (fun (Param (_, n, _, _, _)) -> n) params)))
          free
      in
      (bound, free)
  | SMatch (_, subject, cases, _) ->
      let free = free_in_expr subject bound free in
      let free =
        List.fold_left
          (fun free (MatchCase (_, pattern, guard, body, _)) ->
            let inner = StringSet.union bound (set_of (pattern_captured_names pattern)) in
            let free =
              match guard with Some g -> free_in_expr g inner free | None -> free
            in
            free_in_nested body inner free)
          free cases
      in
      (bound, free)
  | SImport _ | SFunctionSig _ | SDatatype _ -> (bound, free)
  | SClass (_, c, _) ->
      (* Each method is a def, with `self` and its parameters bound. *)
      let free =
        List.fold_left
          (fun free (MethodDecl (_, _, params, _, body, _, _, _)) ->
            match body with
            | None -> free
            | Some body ->
                free_in_nested body
                  (StringSet.union bound (set_of ("self" :: List.map (fun (Param (_, n, _, _, _)) -> n) params)))
                  free)
          free c.c_methods
      in
      let with_header = StringSet.union bound (set_of (List.map (fun (MemberField (_, n, _, _, _, _, _)) -> n) c.c_header)) in
      let free =
        List.fold_left
          (fun free (MemberField (_, _, _, v, _, _, _)) -> match v with Some e -> free_in_expr e with_header free | None -> free)
          free c.c_fields
      in
      (bound, free)

(** The names stmts read from outside themselves: every name used before
    stmts (or bound) has bound it. [stmt] -> StringSet.t -> StringSet.t *)
let free_names stmts bound = free_in_block stmts bound StringSet.empty

(** Adds to captured every name a lambda inside this node reads from
    around it. A nested block is not followed: it is asked the same
    question in its own scope. Walk.node -> StringSet.t -> StringSet.t
    -> StringSet.t *)
let rec lambda_captures node bound captured =
  match node with
  | Walk.NStmt _ -> captured
  | Walk.NExpr (ELambda (_, params, body, _)) ->
      let inner =
        StringSet.union bound
          (set_of (List.map (fun (Param (_, n, _, _, _)) -> n) params))
      in
      lambda_captures (Walk.NExpr body) inner
        (free_in_expr body inner captured)
  | node ->
      List.fold_left
        (fun captured child -> lambda_captures child bound captured)
        captured (Walk.children node)

(** The same, for one statement's own expressions.
    stmt -> StringSet.t -> StringSet.t -> StringSet.t *)
let statement_lambda_captures s bound captured =
  List.fold_left
    (fun captured child -> lambda_captures child bound captured)
    captured
    (Walk.children (Walk.NStmt s))

(** Adds to captured every name a function defined in stmts (or a nested
    block) reads from around it.
    [stmt] -> StringSet.t -> StringSet.t -> StringSet.t *)
let rec captured_in_block stmts bound captured =
  let bound =
    List.fold_left
      (fun bound s ->
        match s with
        | SFunctionDef (_, name, _, _, _, _, _, _, _) -> StringSet.add name bound
        | _ -> bound)
      bound stmts
  in
  List.fold_left
    (fun captured s ->
      let captured = statement_lambda_captures s bound captured in
      match s with
      | SFunctionDef (_, name, params, body, _, _, _, _, _) ->
          let inner =
            StringSet.add name
              (set_of (List.map (fun (Param (_, n, _, _, _)) -> n) params))
          in
          (* A function nested inside this one is part of the same
             question one level down, and is reached when that body is
             translated. *)
          StringSet.union captured (free_names body inner)
      | SLoop (_, target, _, _, iterate, body, _) ->
          let inner =
            match target with
            | None -> bound
            | Some target ->
                StringSet.union bound (set_of (target_names target))
          in
          let inner =
            match iterate with
            | Some (ForIn (_, name_target, _, _)) -> let name = loop_name name_target in StringSet.add name inner
            | _ -> inner
          in
          captured_in_block body inner captured
      | SIf (_, _, then_body, else_body, _) ->
          let captured = captured_in_block then_body bound captured in
          (match else_body with
          | None -> captured
          | Some else_body -> captured_in_block else_body bound captured)
      | SLetStmt (_, _, inner, _, _, _) | SReturnStmt (_, inner, _) ->
          captured_in_block [ inner ] bound captured
      | SMatch (_, _, cases, _) ->
          List.fold_left
            (fun captured (MatchCase (_, pattern, _, body, _)) ->
              captured_in_block body
                (StringSet.union bound (set_of (pattern_captured_names pattern)))
                captured)
            captured cases
      | _ -> captured)
    captured stmts

(** The names the functions defined anywhere in this Python function
    scope read from around them -- a rebinding of one of those names
    needs its own Python variable (docs/target_python.md, "A rebinding
    some function captured"). [stmt] -> StringSet.t -> StringSet.t *)
let captured_names stmts bound =
  captured_in_block stmts bound StringSet.empty

(* --- what a body writes to from outside itself ---

   Python makes any assigned name local to the whole function, so a
   `def` that writes a `var` bound outside it has to say so: `global`
   for one declared at the module level, `nonlocal` for one in an
   enclosing function. Every other backend needs nothing here --
   JavaScript closes over the binding, OCaml over the `ref` -- and C and
   Java refuse such a function outright, having no closures at all. See
   docs/target_python.md, "A `var` written from inside a function". *)

(** Adds to written and declared over one statement list.
    [stmt] -> (StringSet.t, StringSet.t) -> (StringSet.t, StringSet.t) *)
let rec mutated_in_block stmts state =
  List.fold_left
    (fun (written, declared) s ->
      match s with
      | SVar (_, name, _, _, _) -> (written, StringSet.add name declared)
      | SMutate (_, name, _, _) -> (StringSet.add name written, declared)
      | SIf (_, _, then_body, else_body, _) ->
          let state = mutated_in_block then_body (written, declared) in
          (match else_body with
          | None -> state
          | Some else_body -> mutated_in_block else_body state)
      | SLoop (_, _, _, _, _, body, _) ->
          mutated_in_block body (written, declared)
      | SMatch (_, _, cases, _) ->
          List.fold_left
            (fun state (MatchCase (_, _, _, body, _)) -> mutated_in_block body state)
            (written, declared) cases
      | SLetStmt (_, _, inner, _, _, _) | SReturnStmt (_, inner, _) ->
          mutated_in_block [ inner ] (written, declared)
      | _ -> (written, declared))
    state stmts

(** The names a body writes with `:=` and does not itself declare with
    `var`. The walk stops at a nested `def`: that body declares its own.
    [stmt] -> StringSet.t *)
let mutated_names stmts =
  let written, declared =
    mutated_in_block stmts (StringSet.empty, StringSet.empty)
  in
  StringSet.diff written declared

(** The `global`/`nonlocal` lines a function body needs for the names it
    writes: `global` for a `var` declared at the module level,
    `nonlocal` for one in an enclosing function. A name no `var` in
    scope owns gets neither -- analyses.ml has already refused a `:=`
    that names anything else.
    StringSet.t -> scope -> info -> [pystmt] *)
let scope_declarations names scope info =
  let outer, enclosing =
    List.fold_left
      (fun (outer, enclosing) name ->
        match SMap.find_opt name scope.mutables with
        | None -> (outer, enclosing)
        | Some 0 -> (outer @ [ lookup name scope ], enclosing)
        | Some _ -> (outer, enclosing @ [ lookup name scope ]))
      ([], []) (StringSet.elements names)
  in
  (if outer = [] then [] else [ PyGlobal (info, outer) ])
  @ if enclosing = [] then [] else [ PyNonlocal (info, enclosing) ]

(* --- the generated helpers --- *)

(** One character of a quoted string, escaped as Pyking escapes it: a
    chain of conditionals rather than a table, since the helper is built
    as Python's own AST. quote is the quote mark around it, which is
    escaped too: a double one for a String inside a value, a single one
    for a Char (builtin.ml, quote_string and quote_char).
    info -> string -> pyexpr -> pyexpr *)
let escaped info quote char =
  let escapes =
    [
      ("\\", "\\\\"); (quote, "\\" ^ quote); ("\n", "\\n"); ("\t", "\\t");
      ("\r", "\\r"); ("\000", "\\0");
    ]
  in
  List.fold_left
    (fun result (literal, escape) ->
      PyIfExp
        (info, PyEq (info, char, PyString (info, literal)), PyString (info, escape), result))
    char (List.rev escapes)

(* Module names CPython has built into the interpreter. `import time`
   finds the frozen `time` before any sibling `time.py`, and no
   `sys.path` order changes it: the builtin importer sits ahead of the
   path finder in `sys.meta_path`. A Pyking module with one of these
   names is loaded by path instead (`build_import_helper`).

   The list is a superset on purpose. Some of these are builtin only on
   some platforms, and loading a Pyking module by path is right whether
   or not the name would have collided -- so a name here that is not
   builtin costs a helper and nothing else. See
   docs/target_python.md, "Module names Python has already taken". *)
let shadowed_modules =
  [
    "array"; "atexit"; "binascii"; "builtins"; "cmath"; "errno";
    "faulthandler"; "fcntl"; "gc"; "grp"; "io"; "itertools"; "marshal"; "math";
    "msvcrt";
    "nt"; "posix"; "pwd"; "pyexpat"; "select"; "sys"; "syslog"; "time";
    "unicodedata"; "winreg"; "zlib";
  ]

(** Whether Python has this module name already, so that an ordinary
    `import` of it could never reach the file beside the program.
    string -> bool *)
let shadowed name = List.mem name shadowed_modules

let import_helper = "__pyk_import"

(** What a shadowed module is bound to before its fields are taken off
    it: a `from` line needs the module itself somewhere, and loading it
    once per field would run its top level once per field.
    string -> string *)
let shadowed_binding module_ = Printf.sprintf "__pyk_mod_%s" module_

(** Synthesizes the loader a module whose name Python has built in
     needs. Emitted only where a program imports such a name, the way
    every other helper here is. info -> pystmt *)
let build_import_helper info =
  let var n = PyVar (info, n) in
  let call f args = PyCall (info, f, args) in
  let attr e n = PyAttr (info, e, n) in
  let path =
    call (var "join")
      [
        call (var "dirname") [ call (var "abspath") [ var "__file__" ] ];
        PyAdd (info, var "name", PyString (info, ".py"));
      ]
  in
  PyFunctionDef
    ( info,
      import_helper,
      [ "name" ],
      [
        PyFromImport
          ( info,
            "importlib.util",
            [
              ("module_from_spec", "module_from_spec");
              ("spec_from_file_location", "spec_from_file_location");
            ] );
        PyFromImport
          ( info,
            "os.path",
            [ ("abspath", "abspath"); ("dirname", "dirname"); ("join", "join") ]
          );
        PyAssign
          ( info,
            PyTargetName (info, "spec"),
            call (var "spec_from_file_location") [ var "name"; path ] );
        PyAssign
          ( info,
            PyTargetName (info, "module"),
            call (var "module_from_spec") [ var "spec" ] );
        PyExprStmt
          ( info,
            call (attr (attr (var "spec") "loader") "exec_module") [ var "module" ]
          );
        PyReturn (info, var "module");
      ] )

let divide_helper = "__pyk_div"

(** Synthesizes Pyking's `/`: integer division truncating toward zero.
    Python's `//` rounds down instead, so the two differ whenever
    exactly one operand is negative -- `-7 // 2` is -4 where every
    Pyking backend gives -3. Division by zero is left to Python, as it
    is left to each host (docs/targets.md). info -> pystmt *)
let build_divide_helper info =
  let var n = PyVar (info, n) in
  let size =
    PyFloorDiv
      ( info,
        PyCall (info, var "abs", [ var "a" ]),
        PyCall (info, var "abs", [ var "b" ]) )
  in
  let same_sign =
    PyEq
      ( info,
        PyLessThan (info, var "a", PyInt (info, 0)),
        PyLessThan (info, var "b", PyInt (info, 0)) )
  in
  PyFunctionDef
    ( info,
      divide_helper,
      [ "a"; "b" ],
      [
        PyAssign (info, PyTargetName (info, "q"), size);
        PyReturn (info, PyIfExp (info, same_sign, var "q", PyNeg (info, var "q")));
      ] )

(** Synthesizes the closure-free formatter Pyking's print needs: a Bool
    spelled `true`/`false` wherever it sits, including inside a list or
    a tuple, which is why this walks a value instead of merely testing
    it. Everything else is left to Python's own spelling, which already
    agrees (builtin.ml's rules). info -> string -> string? -> pystmt *)
let build_format_helper info name floats =
  let var n = PyVar (info, n) in
  let text s = PyString (info, s) in
  let call fn args = PyCall (info, var fn, args) in
  let isa value type_name = call "isinstance" [ value; var type_name ] in
  let joined parts =
    match parts with
    | [] -> text ""
    | first :: rest ->
        List.fold_left (fun result part -> PyAdd (info, result, part)) first rest
  in
  let v, top, out, element = (var "v", var "top", var "out", var "e") in
  let inner = PyCall (info, var name, [ element; PyBool (info, false); var "path" ]) in
  (* The recursion-path guard: `path` holds the id of every array and
     datatype value the walk is inside of. One met again on that path is
     a cycle, which only a mutable struct or an array can make, and prints
     as `...`; one that is merely shared prints in full wherever it is.
     An id is a safe key here, since everything on the path is alive. *)
  let enter =
    [
      PyIf
        ( info,
          PyBinOp (info, "in", 1, 2, 2, call "id" [ v ], var "path"),
          [ PyReturn (info, text "...") ],
          None );
      PyAssign
        ( info,
          PyTargetName (info, "path"),
          PyAdd (info, var "path", PyTuple (info, [ call "id" [ v ] ])) );
    ]
  in
  (* out = out + (', ' if out != '' else '') + <the element> *)
  let step =
    PyAssign
      ( info,
        PyTargetName (info, "out"),
        joined
          [
            out;
            PyIfExp (info, PyEq (info, out, text ""), text "", text ", ");
            inner;
          ] )
  in
  let body =
    [
      (* A Bool is the whole point of the helper. *)
      PyIf
        ( info,
          isa v "bool",
          [ PyReturn (info, PyIfExp (info, v, text "true", text "false")) ],
          None );
    ]
    (* A Float, where a module has one at all: Python's own spelling of
       a double is not Pyking's. The arm is left out otherwise, so a
       program with no Float carries no Float formatter. *)
    @ (match floats with
      | None -> []
      | Some float_name ->
          [
            PyIf
              ( info,
                isa v "float",
                [ PyReturn (info, call float_name [ v ]) ],
                None );
          ])
    @ [
      (* A string prints bare on its own and quoted inside something --
         quoted the way Pyking quotes, which is not always the way
         Python's own repr does. A Char is a str of a class of its own
         (`char_class`), single-quoted where a String is double-quoted. *)
      PyIf
        ( info,
          isa v "str",
          (let quoted quote =
             [
               PyAssign (info, PyTargetName (info, "out"), text quote);
               PyFor
                 ( info,
                   "c",
                   v,
                   [
                     PyAssign
                       ( info,
                         PyTargetName (info, "out"),
                         PyAdd (info, out, escaped info quote (PyVar (info, "c"))) );
                   ],
                   None );
               PyReturn (info, PyAdd (info, out, text quote));
             ]
           in
           [
             PyIf (info, top, [ PyReturn (info, v) ], None);
             PyIf
               ( info,
                 PyBinOp (info, "is not", 1, 2, 2, call "type" [ v ], var "str"),
                 quoted "'",
                 None );
           ]
           @ quoted "\""),
          None );
      PyIf
        ( info,
          isa v "list",
          [
            (* An array or a DynArray is a list of a class of its own
               (`array_class`, `dynarray_class`), which may hold itself; a
               list never does. *)
            PyIf
              ( info,
                PyBinOp (info, "is not", 1, 2, 2, call "type" [ v ], var "list"),
                enter,
                None );
            PyAssign (info, PyTargetName (info, "out"), text "");
            PyFor (info, "e", v, [ step ], None);
            (* An array or a DynArray is written as what makes one. A DynArray's
               class is asked for by name, so one made in any module
               prints right. *)
            PyIf
              ( info,
                PyBinOp (info, "is not", 1, 2, 2, call "type" [ v ], var "list"),
                [
                  PyReturn
                    ( info,
                      joined
                        [
                          PyIfExp
                            ( info,
                              PyEq (info, PyAttr (info, call "type" [ v ], "__name__"), text dynarray_class),
                              text "dynarray([",
                              text "array([" );
                          out;
                          text "])";
                        ] );
                ],
                None );
            PyReturn (info, joined [ text "["; out; text "]" ]);
          ],
          None );
      PyIf
        ( info,
          isa v "tuple",
          [
            PyAssign (info, PyTargetName (info, "out"), text "");
            PyFor (info, "e", v, [ step ], None);
            (* The singleton keeps the comma that tells it from a
               parenthesized value, exactly as Pyking writes it. *)
            PyIf
              ( info,
                PyEq (info, call "len" [ v ], PyInt (info, 1)),
                [ PyReturn (info, joined [ text "("; out; text ",)" ]) ],
                None );
            PyReturn (info, joined [ text "("; out; text ")" ]);
          ],
          None );
      (* An object prints what its `show` says, or else its class's name
         and its header's fields, as a struct prints. *)
      PyIf
        ( info,
          call "hasattr" [ v; text "_pyk_header" ],
          [ PyIf (info, call "getattr" [ v; text "_pyk_show"; PyBool (info, false) ], [ PyReturn (info, PyCall (info, PyAttr (info, v, "show"), [])) ], None) ]
          @ enter
          @ [
            PyAssign (info, PyTargetName (info, "out"), text "");
            PyFor
              ( info,
                "f",
                PyAttr (info, v, "_pyk_header"),
                [
                  (* a private field is written `_` *)
                  PyIf
                    ( info,
                      PyBinOp (info, "in", 1, 2, 2, var "f", call "getattr" [ v; text "_pyk_private"; PyTuple (info, []) ]),
                      [
                        PyAssign
                          ( info,
                            PyTargetName (info, "out"),
                            joined [ out; PyIfExp (info, PyEq (info, out, text ""), text "", text ", "); text "_" ] );
                      ],
                      Some [ PyAssign (info, PyTargetName (info, "e"), call "getattr" [ v; var "f" ]); step ] );
                ],
                None );
            PyReturn
              ( info,
                PyAdd
                  ( info,
                    PyAttr (info, call "type" [ v ], "__name__"),
                    PyIfExp (info, PyAttr (info, v, "_pyk_header"), joined [ text "("; out; text ")" ], text "") ) );
          ],
          None );
      (* A datatype's value prints as its constructor applied to its
         fields, every field by position. *)
      PyIf
        ( info,
          call "hasattr" [ v; text "__dataclass_fields__" ],
          enter
          @ [
            PyAssign (info, PyTargetName (info, "out"), text "");
            PyFor
              ( info,
                "f",
                PyAttr (info, v, "__match_args__"),
                [
                  PyAssign (info, PyTargetName (info, "e"), call "getattr" [ v; var "f" ]);
                  step;
                ],
                None );
            PyReturn
              ( info,
                PyAdd
                  ( info,
                    call "getattr" [ v; text "_pyk_tag"; PyAttr (info, call "type" [ v ], "__name__") ],
                    PyIfExp
                      ( info,
                        PyAttr (info, v, "__match_args__"),
                        joined [ text "("; out; text ")" ],
                        text "" ) ) );
          ],
          None );
      (* A pointer is written as what it points at now; on the path it
         is the store it points into. *)
      PyIf
        ( info,
          PyEq (info, PyAttr (info, call "type" [ v ], "__name__"), text ptr_class),
          [
            PyIf
              ( info,
                PyBinOp (info, "in", 1, 2, 2, call "id" [ PyAttr (info, v, "store") ], var "path"),
                [ PyReturn (info, text "...") ],
                None );
            PyAssign
              ( info,
                PyTargetName (info, "path"),
                PyAdd (info, var "path", PyTuple (info, [ call "id" [ PyAttr (info, v, "store") ] ])) );
            PyReturn
              ( info,
                joined
                  [
                    text "Ptr(";
                    PyCall (info, var name, [ PyCall (info, PyAttr (info, v, "get"), []); PyBool (info, false); var "path" ]);
                    text ")";
                  ] );
          ],
          None );
      (* A view is written as its elements are now, marked as a view; on
         the path it is the array it shares. *)
      PyIf
        ( info,
          PyEq (info, PyAttr (info, call "type" [ v ], "__name__"), text view_class),
          [
            PyIf
              ( info,
                PyBinOp (info, "in", 1, 2, 2, call "id" [ PyAttr (info, v, "owner") ], var "path"),
                [ PyReturn (info, text "...") ],
                None );
            PyAssign
              ( info,
                PyTargetName (info, "path"),
                PyAdd (info, var "path", PyTuple (info, [ call "id" [ PyAttr (info, v, "owner") ] ])) );
            PyAssign (info, PyTargetName (info, "out"), text "");
            PyFor (info, "e", v, [ step ], None);
            PyReturn (info, joined [ text "view(["; out; text "])" ]);
          ],
          None );
      (* A MutMap or a Map is written as what makes one: its entries, in
         order, as (key, value) tuples. A key held as a `key_class` is shown as it
         was. *)
      PyIf
        ( info,
          isa v "dict",
          enter
          @ [
              PyAssign (info, PyTargetName (info, "out"), text "");
              PyFor
                ( info,
                  "k",
                  v,
                  [
                    PyAssign
                      ( info,
                        PyTargetName (info, "e"),
                        PyTuple
                          ( info,
                            [
                              PyIfExp
                                ( info,
                                  PyEq
                                    ( info,
                                      PyAttr (info, call "type" [ var "k" ], "__name__"),
                                      text key_class ),
                                  PyAttr (info, var "k", "key"),
                                  var "k" );
                              PyIndex (info, v, var "k");
                            ] ) );
                    step;
                  ],
                  None );
              PyReturn
                ( info,
                  joined
                    [
                      PyIfExp
                        ( info,
                          PyEq (info, PyAttr (info, call "type" [ v ], "__name__"), text map_class),
                          text "map([",
                          text "mutmap([" );
                      out;
                      text "])";
                    ] );
            ],
          None );
      PyReturn (info, call "str" [ v ]);
    ]
  in
  PyFunctionDef (info, name, [ "v"; "top"; "path=()" ], body)

(** The name of the print-formatting helper for a value that might hold
    a Bool at runtime and cannot be proven either way from its Pyking
    source form (docs/target_python.md, "Booleans"), building and
    recording it the first time this is called.
    info -> gen -> (string, gen) *)
let format_helper_name info gen =
  match gen.format_helper with
  | Some name -> (name, gen)
  | None ->
      let rec go n =
        let candidate =
          if n = 0 then "__pyk_str" else Printf.sprintf "__pyk_str%d" n
        in
        if StringSet.mem candidate gen.used then go (n + 1) else candidate
      in
      let name = go 0 in
      ( name,
        {
          gen with
          format_helper = Some name;
          format_def =
            Some
              (build_format_helper info name
                 (if gen.floats then Some gen.float_name else None));
        } )

(* Pyking's checker gives every expression a type, so whether a given
   expression holds a Bool is read straight off it -- `types`, keyed by
   symbol, which `translate_program` is handed. A `Bool` is spelled
   inline, anything with no `Bool` anywhere inside it is printed as
   Python already prints it, and only a value that really can hold one
   (a `[Bool]`, a `(Int, Bool)`, a type nothing has pinned down) needs
   the runtime walk. That is what keeps an ordinary program's output
   free of a prelude it has no use for. *)

(** Whether the checker settled this expression's type as Float, which
    is what picks Python's `/` over the truncating helper.
    expr -> gen -> bool *)
let is_float_expr e gen =
  match IntMap.find_opt (expr_sym e) gen.types with
  | Some (TFloat _) -> true
  | _ -> false

(** Whether the checker gave this expression an array type -- what
    makes `e[i]` a checked read. expr -> gen -> bool *)
let is_array_expr e gen =
  match IntMap.find_opt (expr_sym e) gen.types with
  | Some t -> Typesystem.array_element t <> None
  | None -> false

(** Whether the checker gave this expression a DynArray type. expr -> gen -> bool *)
let is_dynarray_expr e gen =
  match IntMap.find_opt (expr_sym e) gen.types with
  | Some (TCon (_, "DynArray", [ _ ], _)) -> true
  | _ -> false

(** Whether a type is exactly Float, which is the one case a bare
    Python `str` gets wrong. typ option -> bool *)
let is_float_type type_ =
  match type_ with Some (TFloat _) -> true | _ -> false

(** Whether a Float sits anywhere inside a type -- what decides whether
    the runtime walker needs its Float arm at all. typ -> bool *)
let rec holds_float type_ =
  match type_ with
  | TFloat _ -> true
  | TList (_, element, _) -> holds_float element
  | TTuple (_, elements, _) -> List.exists holds_float elements
  | TFunction (_, params, result, _, _, _, _) ->
      List.exists holds_float params || holds_float result
  | TForall (_, _, body, _) -> holds_float body
  | TCon (_, ("Array" | "DynArray" | "MutMap" | "Map" | "Slice" | "Ptr"), args, _) -> List.exists holds_float args
  | _ -> false

(** Whether a value of this type can be changed after it is made --
    an array, a mutable struct, or something holding one -- so that when it
    is formatted can be seen. A datatype of this module is looked up in
    `types` by name; one from elsewhere, or a type nothing decided, is
    taken to be changeable. typ -> typ IntMap.t -> bool *)
let changeable type_ types =
  let local =
    IntMap.fold
      (fun _ t found ->
        match t with
        | TData (_, (Datatype (name, _, _, _) as d), _) -> (name, d) :: found
        | _ -> found)
      types []
  in
  let rec go seen type_ =
    match type_ with
    | TInt _ | TFloat _ | TString _ | TChar _ | TBool _ | TFunction _ | TBuiltin _ -> false
    | TList (_, element, _) -> go seen element
    | TTuple (_, elements, _) -> List.exists (go seen) elements
    | TCon (_, name, args, _) when name <> "Array" && List.mem name seen ->
        List.exists (go seen) args
    | TCon (_, name, args, _) -> (
        match List.assoc_opt name local with
        | Some (Datatype (_, _, constructors, false)) ->
            List.exists (go (name :: seen)) args
            || List.exists
                 (fun (_, fields) -> List.exists (fun (_, t) -> go (name :: seen) t) fields)
                 constructors
        | _ -> true)
    | _ -> true
  in
  go [] type_

(** Whether `==` on values of this type needs `equal_helper`: a Float
    sits somewhere inside it -- not the type itself, which Python's `==`
    already compares by IEEE. A datatype of this module is looked up in
    `types`; one from elsewhere, or a type nothing decided, is taken to
    hold one. typ -> typ IntMap.t -> bool *)
let float_inside type_ types =
  let local =
    IntMap.fold
      (fun _ t found ->
        match t with
        | TData (_, (Datatype (name, _, _, _) as d), _) -> (name, d) :: found
        | _ -> found)
      types []
  in
  let rec go seen type_ =
    match type_ with
    | TFloat _ -> true
    | TInt _ | TString _ | TChar _ | TBool _ | TFunction _ | TBuiltin _ -> false
    | TList (_, element, _) -> go seen element
    | TTuple (_, elements, _) -> List.exists (go seen) elements
    | TCon (_, "Ptr", _, _) -> false (* compared by the place it names *)
    | TCon (_, name, args, _) when List.mem name seen -> List.exists (go seen) args
    | TCon (_, name, args, _) -> (
        match List.assoc_opt name local with
        | Some (Datatype (_, _, constructors, _)) ->
            List.exists (go (name :: seen)) args
            || List.exists
                 (fun (_, fields) -> List.exists (fun (_, t) -> go (name :: seen) t) fields)
                 constructors
        | None -> true)
    | _ -> true
  in
  match type_ with TFloat _ -> false | _ -> go [] type_

(** "bool" for a Bool, "not-bool" for a type with no Bool anywhere
    inside it, "unknown" otherwise. typ option -> string *)
let rec bool_kind type_ =
  match type_ with
  | Some (TBool _) -> "bool"
  (* A variable nothing constrained is the element type of a list with
     no elements, so no Bool is ever formatted through it. A *rigid* one
     is a type the caller chose and could be anything, which falls
     through to "unknown". *)
  | Some (TInt _) | Some (TString _) | Some (TChar _) | Some (TVar (_, _, _, false)) ->
      "not-bool"
  | Some (TList (_, element, _)) ->
      if bool_kind (Some element) = "not-bool" then "not-bool" else "unknown"
  | Some (TTuple (_, elements, _)) ->
      (* `()` is the zero-element tuple, and holds nothing at all. *)
      if List.for_all (fun e -> bool_kind (Some e) = "not-bool") elements then
        "not-bool"
      else "unknown"
  | _ -> "unknown"

(** Whether a String or a Char sits anywhere *inside* a list or tuple
    of this type. Such a string is quoted when it is printed, and
    Python's own `repr` picks its quotes for itself, and a Char's repr
    is a String's, so the helper has to spell it instead. A String or a Char on its own is not one of these: it
    prints bare, which Python already agrees with.
    typ option -> bool -> bool *)
let rec nests_a_string type_ inside =
  match type_ with
  | Some (TString _) | Some (TChar _) -> inside
  | Some (TList (_, element, _)) -> nests_a_string (Some element) true
  | Some (TTuple (_, elements, _)) ->
      List.exists (fun e -> nests_a_string (Some e) true) elements
  | _ -> false

(** `held[len(prefix):len(held) - len(suffix)]`, with either end left
    off where it is empty.
    info -> string -> string -> string -> pyexpr *)
let slice_middle info held prefix suffix =
  let start =
    if prefix = "" then None else Some (PyInt (info, Builtin.utf8_length prefix))
  in
  let stop =
    if suffix = "" then None
    else
      Some
        (PySub
           ( info,
             PyCall (info, PyVar (info, "len"), [ PyVar (info, held) ]),
             PyInt (info, Builtin.utf8_length suffix) ))
  in
  PySlice (info, PyVar (info, held), start, stop)

(** The PyPGuarded nodes inside a pattern, outermost first.
    pypattern -> [pypattern] *)
let rec guarded_in py_pattern =
  match py_pattern with
  | PyPGuarded _ -> [ py_pattern ]
  | PyPTuple (_, elements) -> List.concat_map guarded_in elements
  | PyPList (_, prefix, _, suffix) ->
      List.concat_map guarded_in (prefix @ suffix)
  | PyPClass (_, _, fields) -> List.concat_map guarded_in fields
  | PyPOr (_, alternatives) -> List.concat_map guarded_in alternatives
  | PyPAs (_, inner, _) -> guarded_in inner
  | _ -> []

(** Every guard and binding a pattern carries, in source order: the
    guards joined with `and`, the bindings concatenated.
    pypattern -> (pyexpr option, [pystmt]) *)
let guarded_parts py_pattern =
  List.fold_left
    (fun (guard, bindings) found ->
      match found with
      | PyPGuarded (info, _, found_guard, found_bindings) ->
          let guard =
            match (guard, found_guard) with
            | _, None -> guard
            | None, Some found_guard -> Some found_guard
            | Some guard, Some found_guard -> Some (PyAnd (info, guard, found_guard))
          in
          (guard, bindings @ found_bindings)
      | _ -> (guard, bindings))
    (None, []) (guarded_in py_pattern)

(** One arm, with every guarded pattern's parts put where they belong:
    the tests joined onto the `case`, and the bindings they need at the
    top of the body. A guarded pattern may sit anywhere inside the arm's
    pattern -- `case ("a" ++ x, [n] ++ _)` has one nested in a tuple --
    and Python's guard covers the whole arm, which is what "every part
    matched" means. info -> pypattern -> [pystmt] -> pymatchcase *)
let match_case ?guard info py_pattern body =
  let found, bindings = guarded_parts py_pattern in
  match guard with
  | None -> PyMatchCase (info, py_pattern, bindings @ body, found)
  | Some written ->
      (* The case's own guard is asked last, and may name what a split
         string bound -- so those bindings are made in the guard itself,
         each a `[name := value]`, which is never empty and so never
         false. *)
      let walruses =
        List.filter_map
          (function
            | PyAssign (i, PyTargetName (_, n), e) -> Some (PyList (i, [ PyWalrus (i, n, e) ]))
            | _ -> None)
          bindings
      in
      let parts = Option.to_list found @ walruses @ [ written ] in
      let joined =
        List.fold_left
          (fun joined part -> PyAnd (info, joined, part))
          (List.hd parts) (List.tl parts)
      in
      PyMatchCase (info, py_pattern, body, Some joined)

(** Translates a pattern, answering it with the scope its captures
    extend. pattern -> scope -> (pypattern, scope) *)
let rec translate_pattern p scope =
  match p with
  | PInt (info, v, _) -> (PyPInt (info, v), scope)
  | PString (info, s, _) -> (PyPString (info, s), scope)
  (* A Char is a one-character str, which a literal pattern compares
     equal to. *)
  | PChar (info, code_point, _) -> (PyPString (info, Builtin.utf8 code_point), scope)
  | PBool (info, v, _) -> (PyPBool (info, v), scope)
  | PWildcard (info, _) -> (PyPWildcard info, scope)
  | PCapture (info, name, _) ->
      let py_name, scope = bind name scope in
      (PyPCapture (info, py_name), scope)
  | PTuple (info, elements, _) ->
      let py_elements, scope = translate_patterns elements scope in
      (PyPTuple (info, py_elements), scope)
  | PList (info, prefix, rest, suffix, _) ->
      let py_prefix, scope = translate_patterns prefix scope in
      let py_rest, scope =
        match rest with
        | None -> (None, scope)
        | Some (ListRest (rest_info, None, _)) ->
            (Some (PyListRest (rest_info, None)), scope)
        | Some (ListRest (rest_info, Some name, _)) ->
            let py_name, scope = bind name scope in
            (Some (PyListRest (rest_info, Some py_name)), scope)
      in
      let py_suffix, scope = translate_patterns suffix scope in
      (PyPList (info, py_prefix, py_rest, py_suffix), scope)
  | PText (info, prefix, name, suffix, _) ->
      (* Python's `match` cannot split a string, so the arm captures the
         whole and tests it: `case str() as t if t.startswith(...)`,
         with the middle sliced out at the top of the body. *)
      let held, scope = bind "__text" scope in
      let tests =
        (if prefix = "" then []
         else
           [
             PyCall
               ( info,
                 PyAttr (info, PyVar (info, held), "startswith"),
                 [ PyString (info, prefix) ] );
           ])
        @ (if suffix = "" then []
           else
             [
               PyCall
                 ( info,
                   PyAttr (info, PyVar (info, held), "endswith"),
                   [ PyString (info, suffix) ] );
             ])
        @
        if prefix <> "" && suffix <> "" then
          (* A prefix and a suffix that overlap would each match on their
             own; the length is what keeps them apart. *)
          [
            PyGreatThanEq
              ( info,
                PyCall (info, PyVar (info, "len"), [ PyVar (info, held) ]),
                PyInt (info, Builtin.utf8_length prefix + Builtin.utf8_length suffix) );
          ]
        else []
      in
      let guard =
        List.fold_left
          (fun guard test ->
            match guard with
            | None -> Some test
            | Some guard -> Some (PyAnd (info, guard, test)))
          None tests
      in
      let bindings, scope =
        match name with
        | None -> ([], scope)
        | Some name ->
            let py_name, scope = bind name scope in
            ( [
                PyAssign
                  ( info,
                    PyTargetName (info, py_name),
                    slice_middle info held prefix suffix );
              ],
              scope )
      in
      (PyPGuarded (info, held, guard, bindings), scope)
  | PConstructor (info, module_, name, fields, _, _) ->
      let fields, scope = translate_patterns fields scope in
      let reached =
        match module_ with
        | Some alias -> lookup alias scope ^ "." ^ public_py_name name
        | None -> class_text name scope
      in
      (PyPClass (info, reached, fields), scope)
  | POr (info, alternatives, _) ->
      (* Python's own `|`, whose alternatives bind the same names: each
         one binds them anew, under the Python names the first gave
         them. *)
      let first, rest =
        match alternatives with x :: xs -> (x, xs) | [] -> (p, [])
      in
      let py_first, after = translate_pattern first scope in
      let names = pattern_captured_names first in
      let renamed =
        List.map (fun n -> (n, lookup n after)) names
      in
      let py_rest =
        List.map
          (fun one ->
            let py_one, inner = translate_pattern one scope in
            let mapping = List.map (fun n -> (lookup n inner, List.assoc n renamed)) names in
            rename_pattern mapping py_one)
          rest
      in
      if List.exists (fun q -> guarded_in q <> []) (py_first :: py_rest) then
        raise
          (Unsupported
             ( info,
               "a `++` string pattern inside '|' is not supported by the \
                Python backend: the string is split in the arm's guard, and \
                Python's `|` has none per alternative" ));
      (PyPOr (info, py_first :: py_rest), after)
  | PAs (info, inner, name, _) ->
      let py_inner, scope = translate_pattern inner scope in
      let py_name, scope = bind name scope in
      (PyPAs (info, py_inner, py_name), scope)
  | PTyped (info, name, t, _) ->
      (* `case c: Circle` is Python's `case Circle() as c`. *)
      let cls = match t with TCon (_, n, _, _) -> class_text n scope | _ -> "object" in
      let py_name, scope = bind name scope in
      (PyPAs (info, PyPClass (info, cls, []), py_name), scope)

(** A pattern with the capture names `mapping` gives renamed.
    [(string, string)] -> pypattern -> pypattern *)
and rename_pattern mapping p =
  let go = rename_pattern mapping in
  let renamed n = Option.value (List.assoc_opt n mapping) ~default:n in
  match p with
  | PyPCapture (i, n) -> PyPCapture (i, renamed n)
  | PyPTuple (i, ps) -> PyPTuple (i, List.map go ps)
  | PyPList (i, pre, rest, suf) ->
      PyPList
        ( i,
          List.map go pre,
          (match rest with
          | Some (PyListRest (ri, Some n)) -> Some (PyListRest (ri, Some (renamed n)))
          | other -> other),
          List.map go suf )
  | PyPClass (i, n, ps) -> PyPClass (i, n, List.map go ps)
  | PyPOr (i, ps) -> PyPOr (i, List.map go ps)
  | PyPAs (i, q, n) -> PyPAs (i, go q, renamed n)
  | other -> other

and translate_patterns patterns scope =
  List.fold_left
    (fun (out, scope) p ->
      let py_p, scope = translate_pattern p scope in
      (out @ [ py_p ], scope))
    ([], scope) patterns

(** Translates an assignment target, answering it with the scope its
    names extend. assign_target -> scope -> bool -> (pytarget, scope) *)
let rec translate_target ?(rebinding = false) t scope =
  match t with
  | TargetName (info, name, _) ->
      let py_name, scope = bind ~rebinding name scope in
      (PyTargetName (info, py_name), scope)
  | TargetTuple (info, elements, _) ->
      let py_elements, scope =
        List.fold_left
          (fun (out, scope) element ->
            let py_element, scope = translate_target ~rebinding element scope in
            (out @ [ py_element ], scope))
          ([], scope) elements
      in
      (PyTargetTuple (info, py_elements), scope)

(** Synthesizes a closure-free PyFunctionDef named helper_name that
    tests one value against pattern -- `[(bound names...)]` on a match,
    `[]` otherwise -- records it among the pending helpers, and answers
    the captured names. pattern -> string -> gen -> ([string], gen) *)
let build_match_helper pattern helper_name gen =
  let info = pattern_info pattern in
  let v = PyVar (info, "v") in
  let names = pattern_captured_names pattern in
  let success =
    PyReturn
      ( info,
        PyList
          (info, [ PyTuple (info, List.map (fun n -> PyVar (info, n)) names) ])
      )
  in
  let py_pattern, _ = translate_pattern pattern empty_scope in
  let match_stmt = PyMatch (info, v, [ match_case info py_pattern [ success ] ]) in
  let failure = PyReturn (info, PyList (info, [])) in
  let helper =
    PyFunctionDef (info, helper_name, [ "v" ], [ match_stmt; failure ])
  in
  (names, { gen with pending = gen.pending @ [ helper ] })

(** Whether e is a call to the builtin range (not a shadowed name).
    expr -> scope -> bool *)
let is_builtin_range e scope =
  match e with
  | ECall (_, EVar (_, "range", _), _, _) -> not (is_bound "range" scope)
  | _ -> false

(* The DynArray builtins worth unit, which are a list method's call (or a
   helper's) answering None: like print, written bare as a statement and
   followed by the unit they are worth in value position. *)
let dynarray_unit_builtins = [ "push"; "insert"; "clear"; "discard"; "copy_into" ]

(* Every builtin that changes a DynArray or a MutMap. *)
let dynarray_changers = dynarray_unit_builtins @ [ "pop"; "remove" ]

(* The builtins over DynArrays and MutMaps that answer a value. *)
let store_value_builtins = [ "pop"; "remove"; "get"; "has"; "keys"; "values"; "items"; "view" ]

(** Whether expr is a call that crosses the host boundary (print or
    debug), or a DynArray builtin worth unit -- and not a definition of the
    program's own by that name -- which needs no return emitted in tail
    position.
    expr -> scope -> bool *)
let yields_unit e scope =
  match e with
  | ECall (_, EVar (_, name, _), _, _) ->
      (Builtin.crosses_host name || List.mem name dynarray_unit_builtins) && not (is_bound name scope)
  | _ -> false

(** A target read back as an expression: what a loop's accumulator holds
    once the loop has stopped. pytarget -> pyexpr *)
let rec target_as_expr target =
  match target with
  | PyTargetName (info, name) -> PyVar (info, name)
  | PyTargetTuple (info, elements) ->
      PyTuple (info, List.map target_as_expr elements)
  | PyTargetIndex (info, owner, index) -> PyIndex (info, owner, index)
  | PyTargetAttr (info, owner, field) -> PyAttr (info, owner, field)

(** Whether control can reach the end of py_body without returning -- if
    so, an explicit `return ()` is needed, since unit is the empty tuple
    and Python's implicit None is not it. [pystmt] -> bool *)
let rec falls_through py_body =
  match List.rev py_body with
  | [] -> true
  | last :: _ -> (
      match last with
      | PyReturn _ -> false
      | PyIf (_, _, then_body, Some else_body) ->
          falls_through then_body || falls_through else_body
      | PyMatch (_, _, cases) ->
          (* Every `match` runs one of its arms (exhaustive.ml), so it
             falls through where one of them does. *)
          List.exists
            (fun (PyMatchCase (_, _, body, _)) -> falls_through body)
            cases
      | _ -> true)

(** The names a statement binds in the block it is written in.
    stmt -> [string] *)
let stmt_bound_names s =
  match s with
  | SLet (_, target, _, _, _, _, _) | SLetStmt (_, target, _, _, _, _) ->
      target_names target
  | SVar (_, name, _, _, _) -> [ name ]
  | SFunctionDef (_, name, _, _, _, _, _, _, _) -> [ name ]
  | _ -> []

(** The names a def's body reads freely (own name and parameters
    excluded). stmt -> StringSet.t *)
let def_body_names s =
  match s with
  | SFunctionDef (_, name, params, body, _, _, _, _, _) ->
      free_names body
        (StringSet.add name
           (set_of (List.map (fun (Param (_, n, _, _, _)) -> n) params)))
  | _ -> StringSet.empty

(** The loop-carried names a def reads, or an empty set for anything
    else or outside a loop. stmt -> StringSet.t option -> StringSet.t *)
let loop_captures s loop_names =
  match (loop_names, s) with
  | Some loop_names, SFunctionDef _ ->
      StringSet.inter (def_body_names s) loop_names
  | _ -> StringSet.empty

(** Everything a turn of the loop rebinds, as seen positionally from
    index in this block: what the loop already carries, plus what the
    block binds above that point (`var` excluded, but for one in a box,
    which each turn makes afresh: `boxed`).
    [stmt] -> int -> scope -> StringSet.t -> StringSet.t option *)
let loop_names_before stmts index scope boxed =
  match scope.loop_names with
  | None -> None
  | Some names ->
      Some
        (List.fold_left
           (fun names (position, statement) ->
             if position >= index then names
             else
               match statement with
               | SVar (_, name, _, _, _) when not (StringSet.mem name boxed) -> names
               | statement ->
                   StringSet.union names (set_of (stmt_bound_names statement)))
           names
           (List.mapi (fun position statement -> (position, statement)) stmts))

(** Whether a statement may be lifted into a factory: no return (would
    leave the factory, not the enclosing function), no `:=` (would write
    the factory's own local), and no break/continue for a loop the
    factory is not inside -- `in_loop` says a loop moving with it is. A
    nested def's own returns don't count against it.
    stmt -> bool -> bool *)
let rec movable s in_loop =
  match s with
  | SReturn _ | SReturnStmt _ | SMutate _ -> false
  | SBreak _ | SContinue _ -> in_loop
  | SLetStmt (_, _, inner, _, _, _) -> movable inner in_loop
  | SIf (_, _, then_body, else_body, _) ->
      List.for_all (fun st -> movable st in_loop) then_body
      && (match else_body with
         | None -> true
         | Some else_body -> List.for_all (fun st -> movable st in_loop) else_body)
  (* A loop takes its own break/continue with it, wherever it is moved
     to. *)
  | SLoop (_, _, _, _, _, body, _) -> List.for_all (fun st -> movable st true) body
  | SMatch (_, _, cases, _) ->
      List.for_all
        (fun (MatchCase (_, _, _, body, _)) ->
          List.for_all (fun st -> movable st in_loop) body)
        cases
  | _ -> true

(** The statement indices between a group's defs that have to travel
    with them into the factory (docs/gap.md).
    [stmt] -> [int] -> [int] -> StringSet.t -> [int] *)
let absorbed stmts defs members captures =
  let first = List.hd members in
  let last = List.nth members (List.length members - 1) in
  let between low high =
    List.filter (fun j -> j >= low && j < high) (List.init (List.length stmts) (fun i -> i))
  in
  let needed =
    List.filter
      (fun j ->
        (not (List.mem j defs))
        && (match List.nth stmts j with
           | SLet _ | SLetStmt _ -> true
           | _ -> false)
        && not
             (StringSet.is_empty
                (StringSet.inter captures
                   (set_of (stmt_bound_names (List.nth stmts j))))))
      (between first last)
  in
  if needed = [] then []
  else
    let window =
      List.filter
        (fun j -> not (List.mem j defs))
        (between (first + 1) (List.nth needed (List.length needed - 1) + 1))
    in
    if List.for_all (fun j -> movable (List.nth stmts j) false) window then window
    else needed

(** Which defs of this loop body have to be built together, one turn at
    a time, keyed by the index each group starts at: the connected
    components of "names another def of this block" that capture
    something the loop rebinds (docs/gap.md).
    [stmt] -> scope -> StringSet.t -> [(int, ([int], [int], StringSet.t))] *)
let turn_groups stmts scope boxed =
  match scope.loop_names with
  | None -> []
  | Some _ ->
      let defs =
        List.filter_map
          (fun (index, s) ->
            match s with SFunctionDef _ -> Some (index, s) | _ -> None)
          (List.mapi (fun index s -> (index, s)) stmts)
      in
      if defs = [] then []
      else
        let name_of s =
          match s with SFunctionDef (_, name, _, _, _, _, _, _, _) -> name | _ -> ""
        in
        let index_of = List.map (fun (index, s) -> (name_of s, index)) defs in
        (* Union-find over "def i names def j", in either direction. *)
        let parent =
          List.fold_left
            (fun parent (index, _) -> IntMap.add index index parent)
            IntMap.empty defs
        in
        let rec root parent i =
          let p = IntMap.find i parent in
          if p = i then i else root parent p
        in
        let parent =
          List.fold_left
            (fun parent (index, s) ->
              StringSet.fold
                (fun name parent ->
                  match List.assoc_opt name index_of with
                  | None -> parent
                  | Some other ->
                      let a = root parent index and b = root parent other in
                      if a <> b then IntMap.add a b parent else parent)
                (def_body_names s) parent)
            parent defs
        in
        let components =
          List.fold_left
            (fun components (index, _) ->
              let r = root parent index in
              match List.assoc_opt r components with
              | Some _ ->
                  List.map
                    (fun (key, ms) ->
                      if key = r then (key, ms @ [ index ]) else (key, ms))
                    components
              | None -> components @ [ (r, [ index ]) ])
            [] defs
        in
        (* Each `def` is asked what *it* can see, at its own place in the
           block -- see `loop_names_before`. *)
        let captured_by =
          List.map
            (fun (index, s) ->
              (index, loop_captures s (loop_names_before stmts index scope boxed)))
            defs
        in
        List.filter_map
          (fun (_, members) ->
            let members = List.sort compare members in
            let captures =
              List.fold_left
                (fun captures index ->
                  StringSet.union captures (List.assoc index captured_by))
                StringSet.empty members
            in
            let captures =
              StringSet.diff captures
                (set_of
                   (List.map
                      (fun index -> name_of (List.nth stmts index))
                      members))
            in
            if StringSet.is_empty captures then
              (* Nothing the loop rebinds reaches these, so Python's own
                 scoping is already right and they translate as they
                 are. *)
              None
            else
              let def_indices = List.map fst defs in
              let taken = absorbed stmts def_indices members captures in
              Some
                ( List.hd members,
                  ( members,
                    taken,
                    StringSet.diff captures
                      (set_of
                         (List.concat_map
                            (fun index -> stmt_bound_names (List.nth stmts index))
                            taken)) ) ))
          components

(* --- the translation proper --- *)

(** gen with the named prelude helper recorded, and the Char class
    ahead of it where the helper builds a Char. string -> gen -> gen *)
let add_conversion name gen =
  let add name gen =
    if List.mem name gen.conversions then gen
    else { gen with conversions = gen.conversions @ [ name ] }
  in
  let gen =
    if List.mem name [ chars_helper; char_of_int_helper; char_of_string_helper ]
    then add char_class gen
    else gen
  in
  let gen = List.fold_left (fun gen need -> add need gen) gen (conversion_needs name) in
  (* A missing key is shown as the print walker shows it. *)
  let gen =
    if name = mutmap_get_helper || name = map_get_helper || name = mutmap_remove_helper then
      snd (format_helper_name Lexer.{ file = ""; row1 = 1; col1 = 0; row2 = 1; col2 = 0 } gen)
    else gen
  in
  add name gen

(** The `var`s declared inside a loop's body that a function or a lambda
    written in that body names -- by name, over-approximated. Each turn
    declares one afresh, and a function made in a turn has to keep that
    turn's, which in Python takes a box handed to the turn's factory
    (docs/target_python.md, "A def inside a loop"). [stmt] -> StringSet.t *)
let loop_vars_captured stmts =
  let names_in node =
    Walk.fold
      (fun found n ->
        match n with
        | Walk.NExpr (EVar (_, name, _)) | Walk.NStmt (SMutate (_, name, _, _)) -> StringSet.add name found
        | _ -> found)
      StringSet.empty node
  in
  Walk.fold_stmts
    (fun found node ->
      match node with
      | Walk.NStmt (SLoop (_, _, _, _, _, body, _)) ->
          let declared =
            Walk.fold_stmts
              (fun declared n ->
                match n with Walk.NStmt (SVar (_, name, _, _, _)) -> StringSet.add name declared | _ -> declared)
              StringSet.empty body
          in
          let in_functions =
            Walk.fold_stmts
              (fun names n ->
                match n with
                | Walk.NStmt (SFunctionDef _) | Walk.NExpr (ELambda _) -> StringSet.union names (names_in n)
                | _ -> names)
              StringSet.empty body
          in
          StringSet.union found (StringSet.inter declared in_functions)
      | _ -> found)
    StringSet.empty stmts

(** Whether name is, here, a `var` that lives in a box: one this module
    takes the address of somewhere (`gen.boxed`, by name), and the
    binding in scope is a `var`. string -> scope -> gen -> bool *)
let is_boxed name scope gen = StringSet.mem name gen.boxed && SMap.mem name scope.mutables

(** Whether the checker gave this expression a view's type, `Slice(T)`.
    expr -> gen -> bool *)
let is_view_expr e gen =
  match IntMap.find_opt (expr_sym e) gen.types with
  | Some (TCon (_, "Slice", [ _ ], _)) -> true
  | _ -> false

(** Whether the checker gave this expression a MutMap type, or a Map
    one: a Map is read by the MutMap helpers (see `map_class`).
    expr -> gen -> bool *)
let is_mutmap_expr e gen =
  match IntMap.find_opt (expr_sym e) gen.types with
  | Some (TCon (_, ("MutMap" | "Map"), [ _; _ ], _)) -> true
  | _ -> false

(** Whether the checker gave this expression a Map type. expr -> gen -> bool *)
let is_map_expr e gen =
  match IntMap.find_opt (expr_sym e) gen.types with
  | Some (TCon (_, "Map", [ _; _ ], _)) -> true
  | _ -> false

(** Whether the checker gave this expression the type String -- what
    makes a `for` walk its Chars. expr -> gen -> bool *)
let is_string_expr e gen =
  match IntMap.find_opt (expr_sym e) gen.types with
  | Some (TString _) -> true
  | _ -> false

(** A sequence a `for` walks, as Python iterates it: a String's
    characters are made Chars on the way. expr -> pyexpr -> gen ->
    (pyexpr, gen) *)
let walked sequence py_sequence gen =
  if is_mutmap_expr sequence gen then
    (* A MutMap's keys, in order, checked for a change at every step. *)
    ( PyCall (expr_info sequence, PyVar (expr_info sequence, mutmap_walk_helper), [ py_sequence ]),
      add_conversion mutmap_walk_helper gen )
  else if is_string_expr sequence gen then
    ( PyCall (expr_info sequence, PyVar (expr_info sequence, chars_helper), [ py_sequence ]),
      add_conversion chars_helper gen )
  else (py_sequence, gen)

(** Translates one expression. expr -> scope -> gen -> (pyexpr, gen) *)
let rec translate_expr e scope gen =
  let binary build info l r =
    let py_l, gen = translate_expr l scope gen in
    let py_r, gen = translate_expr r scope gen in
    (build info py_l py_r, gen)
  in
  match e with
  | EInt (info, v, _) -> (PyInt (info, v), gen)
  | EFloat (info, v, _) -> (PyFloat (info, v), gen)
  | EString (info, s, _) -> (PyString (info, s), gen)
  | EBool (info, v, _) -> (PyBool (info, v), gen)
  | EChar (info, code_point, _) ->
      ( PyCall (info, PyVar (info, char_class), [ PyString (info, Builtin.utf8 code_point) ]),
        add_conversion char_class gen )
  | EVar (info, name, _)
    when List.mem_assoc name array_makers && not (is_bound name scope) ->
      (* `array(...)` in its four forms, each a prelude helper. *)
      let helper = List.assoc name array_makers in
      (PyVar (info, helper), add_conversion helper gen)
  | EVar (info, "empty__mutmap", _) when not (is_bound "empty__mutmap" scope) ->
      (PyVar (info, mutmap_class), add_conversion mutmap_class gen)
  | EVar (info, "list__mutmap", _) when not (is_bound "list__mutmap" scope) ->
      (PyVar (info, mutmap_list_helper), add_conversion mutmap_list_helper gen)
  | EVar (info, "empty__map", _) when not (is_bound "empty__map" scope) ->
      (PyVar (info, map_class), add_conversion map_class gen)
  | EVar (info, "list__map", _) when not (is_bound "list__map" scope) ->
      (PyVar (info, map_list_helper), add_conversion map_list_helper gen)
  | EVar (info, name, _) when List.mem name dynarray_makers && not (is_bound name scope) ->
      (* `dynarray()` and `dynarray(xs)` are the class itself, called. *)
      (PyVar (info, dynarray_class), add_conversion dynarray_class gen)
  | EVar (info, name, _) ->
      (* A name this module *declared* rather than defined is the host's,
         and lives in the implementation beside this file -- the two
         halves are one module, so it is written unqualified here and
         reached through `<module>_external` in the output. *)
      if List.mem name gen.own_external then
        (PyAttr (info, PyVar (info, gen.own_module ^ "_external"), name), gen)
      else if is_boxed name scope gen then
        (PyAttr (info, PyVar (info, lookup name scope), "value"), gen)
      else (PyVar (info, lookup name scope), gen)
  | EQualified (info, module_name, name, _) ->
      (* `m.f` is Python's own attribute access on the imported module,
         which is what an `import m` above binds -- and a module is up to
         two modules here, since a name the target's own source provides
         lives in the implementation. *)
      let alias = lookup module_name scope in
      let real =
        Option.value
          (List.assoc_opt module_name gen.module_aliases)
          ~default:module_name
      in
      let reached =
        if Module.reached_module gen.external_fields real name <> real then
          alias ^ "_external"
        else alias
      in
      (PyAttr (info, PyVar (info, reached), public_py_name name), gen)
  | EConstruct (info, module_, name, args, _) ->
      (* A constructor is a class (see `datatype_class`), so building a
         value is calling it. *)
      let callee =
        match module_ with
        | None -> PyVar (info, class_text name scope)
        | Some alias -> fst (translate_expr (EQualified (info, alias, name, 0)) scope gen)
      in
      let py_args, gen = translate_each (arg_exprs args) scope gen in
      (PyCall (info, callee, py_args), gen)
  | EField (info, record, name, _) ->
      let py_record, gen = translate_expr record scope gen in
      (PyAttr (info, py_record, member_name gen (owner_class gen record) name), gen)
  | EMethod (info, obj, name, args, _) ->
      let py_obj, gen = translate_expr obj scope gen in
      let py_args, gen = translate_each (arg_exprs args) scope gen in
      (PyCall (info, PyAttr (info, py_obj, member_name gen (owner_class gen obj) name), py_args), gen)
  | ESuper (info, owner, name, args, _) ->
      (* The implementation the checker chose, called on self by its
         class: Python's own MRO plays no part. *)
      let py_args, gen = translate_each (arg_exprs args) scope gen in
      if Classes.is_foreign owner && not (List.mem_assoc owner !foreign_classes) then
        (* A class of a module this one does not import: Python's own
           `super` finds the same body, its order being Pyking's. *)
        let current = match gen.class_ctx with Some c -> class_text c scope | None -> "object" in
        ( PyCall
            ( info,
              PyAttr (info, PyCall (info, PyVar (info, "super"), [ PyVar (info, current); PyVar (info, lookup "self" scope) ]), member_name gen (Some owner) name),
              py_args ),
          gen )
      else
      ( PyCall (info, PyAttr (info, PyVar (info, class_text owner scope), member_name gen (Some owner) name), PyVar (info, lookup "self" scope) :: py_args),
        gen )
  | EUpcast (_, inner, _, _) -> translate_expr inner scope gen
  | EAdd (info, l, r, _) -> binary (fun i a b -> PyAdd (i, a, b)) info l r
  (* Python's `+` concatenates strings and lists as well as adding, so
     both Pyking operators land on the same node. *)
  | EConcat (info, l, r, _) -> binary (fun i a b -> PyAdd (i, a, b)) info l r
  | ESub (info, l, r, _) -> binary (fun i a b -> PySub (i, a, b)) info l r
  | EMul (info, l, r, _) -> binary (fun i a b -> PyMul (i, a, b)) info l r
  | EDiv (info, l, r, _) when is_float_expr l gen ->
      (* Python is the one host that raises on a zero divisor rather
         than answering with an infinity or a NaN, so a Float division
         goes through a helper as an Int one does. *)
      let py_l, gen = translate_expr l scope gen in
      let py_r, gen = translate_expr r scope gen in
      ( PyCall
          ( info,
            PyVar (info, float_divide_helper gen.float_name),
            [ py_l; py_r ] ),
        gen )
  | EDiv (info, l, r, _) ->
      (* Pyking's `/` truncates toward zero; Python's `//` rounds down,
         so they part company on a negative operand. A helper in the
         prelude does it, rather than the same conditional inlined at
         every division. *)
      let gen =
        match gen.divide_def with
        | Some _ -> gen
        | None -> { gen with divide_def = Some (build_divide_helper info) }
      in
      let py_l, gen = translate_expr l scope gen in
      let py_r, gen = translate_expr r scope gen in
      (PyCall (info, PyVar (info, divide_helper), [ py_l; py_r ]), gen)
  | ENeg (info, operand, _) ->
      let py_operand, gen = translate_expr operand scope gen in
      (PyNeg (info, py_operand), gen)
  | ELessThan (info, l, r, _) ->
      binary (fun i a b -> PyLessThan (i, a, b)) info l r
  | ELessThanEq (info, l, r, _) ->
      binary (fun i a b -> PyLessThanEq (i, a, b)) info l r
  | EGreatThan (info, l, r, _) ->
      binary (fun i a b -> PyGreatThan (i, a, b)) info l r
  | EGreatThanEq (info, l, r, _) ->
      binary (fun i a b -> PyGreatThanEq (i, a, b)) info l r
  | (EEq (info, l, r, _) | EBinary (info, BNeq, l, r, _))
    when float_inside
           (Option.value (IntMap.find_opt (expr_sym l) gen.types) ~default:(TUnknown (info, 0)))
           gen.types ->
      (* A Float inside: compared part by part, so a NaN there equals
         nothing, itself included. *)
      let py_l, gen = translate_expr l scope gen in
      let py_r, gen = translate_expr r scope gen in
      let equal = PyCall (info, PyVar (info, equal_helper), [ py_l; py_r ]) in
      ( (match e with EEq _ -> equal | _ -> PyUnOp (info, "not ", 0, 1, equal)),
        add_conversion equal_helper gen )
  | EEq (info, l, r, _) -> binary (fun i a b -> PyEq (i, a, b)) info l r
  | EBinary (info, op, l, r, _) -> (
      (* Python's levels, at this printer's scale: `and`/`or` 0, a
         comparison 1, `+` 2, `*` 3, unary 4, an atom 5. Python's own
         bitwise operators sit between a comparison and `+`, which the
         scale has no room for, so they print at a comparison's level
         with their operands one up: a nested one is parenthesized, which
         reads the same. *)
      let node spelling prec left_prec right_prec =
        binary
          (fun i a b -> PyBinOp (i, spelling, prec, left_prec, right_prec, a, b))
          info l r
      in
      let helper name gen =
        let py_l, gen = translate_expr l scope gen in
        let py_r, gen = translate_expr r scope gen in
        (PyCall (info, PyVar (info, name), [ py_l; py_r ]), gen)
      in
      match op with
      | BAnd _ -> node "and" 0 1 1
      | BOr _ -> node "or" 0 1 1
      | BNeq | BBoolXor -> node "!=" 1 2 2
      | BBitAnd _ -> node "&" 1 2 2
      | BBitOr _ -> node "|" 1 2 2
      | BXor -> node "^" 1 2 2
      | BShiftLeft -> node "<<" 1 2 2
      | BShiftRight -> node ">>" 1 2 2
      | BPow when is_float_expr l gen -> helper (float_pow_helper gen.float_name) gen
      (* `**` binds tighter than a unary minus on its left and takes one
         on its right, as Pyking's `^` does. *)
      | BPow -> node "**" 4 5 4
      | BMod when is_float_expr l gen -> helper (float_mod_helper gen.float_name) gen
      | BMod ->
          let gen =
            if List.mem mod_helper gen.conversions then gen
            else { gen with conversions = gen.conversions @ [ mod_helper ] }
          in
          helper mod_helper gen)
  | EUnary (info, op, operand, _) ->
      let py_operand, gen = translate_expr operand scope gen in
      ( (match op with
        | UNot _ -> PyUnOp (info, "not ", 0, 1, py_operand)
        | UBitNot _ -> PyUnOp (info, "~", 4, 5, py_operand)),
        gen )
  | EAddr (_, EDeref (_, pointer, _), _) -> translate_expr pointer scope gen
  | EAddr (info, EVar (_, name, _), _) ->
      (* The `var`'s box, whose `value` is the place. *)
      ( PyCall
          ( info,
            PyVar (info, ptr_class),
            [ PyVar (info, lookup name scope); PyString (info, "value") ] ),
        add_conversion ptr_class gen )
  | EAddr (info, EIndex (_, owner, index, _), _) ->
      (* An element's place: the owner, then the index, then the check. *)
      let helper = if is_view_expr owner gen then view_addr_helper else array_addr_helper in
      let py_args, gen = translate_each [ owner; index ] scope gen in
      (PyCall (info, PyVar (info, helper), py_args), add_conversion helper gen)
  | EAddr (info, EField (_, owner, field, _), _) ->
      let py_owner, gen = translate_expr owner scope gen in
      ( PyCall (info, PyVar (info, ptr_class), [ py_owner; PyString (info, public_py_name field) ]),
        add_conversion ptr_class gen )
  | EAddr (info, _, _) -> raise (Unsupported (info, "an address of something that is not a place"))
  | EDeref (info, pointer, _) ->
      let py_pointer, gen = translate_expr pointer scope gen in
      (PyCall (info, PyAttr (info, py_pointer, "get"), []), gen)
  | ESlice (info, seq, low, high, _) ->
      (* One helper for every kind: Python's own slice clamps where
         Pyking checks, and an array's or a DynArray's would be a plain list.
         The sequence, then the bounds, then the check. *)
      let py_seq, gen = translate_expr seq scope gen in
      let bound b default gen =
        match b with Some e -> translate_expr e scope gen | None -> (default, gen)
      in
      let py_low, gen = bound low (PyInt (info, 0)) gen in
      let py_high, gen = bound high (PyVar (info, "None")) gen in
      ( PyCall (info, PyVar (info, slice_helper), [ py_seq; py_low; py_high ]),
        add_conversion slice_helper gen )
  | EIndex (info, l, index, _) when is_array_expr l gen ->
      (* Every read of an array is checked: a Python list would count a
         negative index from the end, and raise its own error past it. *)
      let py_l, gen = translate_expr l scope gen in
      let py_index, gen = translate_expr index scope gen in
      ( PyCall (info, PyVar (info, array_get_helper), [ py_l; py_index ]),
        add_conversion array_get_helper gen )
  | EIndex (info, l, index, _) when is_view_expr l gen ->
      (* A view's index is checked against the view's length. *)
      let py_l, gen = translate_expr l scope gen in
      let py_index, gen = translate_expr index scope gen in
      ( PyCall (info, PyVar (info, view_get_helper), [ py_l; py_index ]),
        add_conversion view_get_helper gen )
  | EIndex (info, l, index, _) when is_mutmap_expr l gen ->
      (* A missing key is an error, not Python's KeyError. *)
      let get = if is_map_expr l gen then map_get_helper else mutmap_get_helper in
      let py_l, gen = translate_expr l scope gen in
      let py_index, gen = translate_expr index scope gen in
      (PyCall (info, PyVar (info, get), [ py_l; py_index ]), add_conversion get gen)
  | EIndex (info, l, index, _) when is_dynarray_expr l gen ->
      (* A DynArray's index is checked against its length as it is now. *)
      let py_l, gen = translate_expr l scope gen in
      let py_index, gen = translate_expr index scope gen in
      ( PyCall (info, PyVar (info, dynarray_get_helper), [ py_l; py_index ]),
        add_conversion dynarray_get_helper gen )
  | EIndex (info, l, index, sym) -> (
      (* A String's s[i] is its i-th code point, which a Python str
         indexes too; it is made a Char. *)
      let indexed, gen = binary (fun i a b -> PyIndex (i, a, b)) info l index in
      match IntMap.find_opt sym gen.types with
      | Some (TChar _) ->
          (PyCall (info, PyVar (info, char_class), [ indexed ]), add_conversion char_class gen)
      | _ -> (indexed, gen))
  | ECall (info, EVar (_, "char", _), [ (_, argument) ], _)
    when not (is_bound "char" scope) -> (
      let translated, gen = translate_expr argument scope gen in
      let helper name =
        (PyCall (info, PyVar (info, name), [ translated ]), add_conversion name gen)
      in
      match IntMap.find_opt (expr_sym argument) gen.types with
      | Some (TChar _) -> (translated, gen)
      | Some (TString _) -> helper char_of_string_helper
      | _ -> helper char_of_int_helper)
  | ECall (info, EVar (_, name, _), args, _)
    when List.mem name dynarray_unit_builtins && not (is_bound name scope) ->
      (* push, insert and clear answer None, so in value position the
         call is followed by the unit it is worth, as print's is. *)
      let call, gen = dynarray_call info name (arg_exprs args) scope gen in
      ( PyIndex
          (info, PyTuple (info, [ call; PyTuple (info, []) ]), PyInt (info, 1)),
        gen )
  | ECall (info, EVar (_, name, _), args, _)
    when List.mem name store_value_builtins && not (is_bound name scope) ->
      dynarray_call info name (arg_exprs args) scope gen
  | ECall (info, EVar (_, name, _), args, _)
    when Builtin.crosses_host name && not (is_bound name scope) ->
      (* Python's own `print` answers None, and Pyking's answers unit --
         which this backend spells `()`, as the `return ()` on a
         unit-returning `def` does. In *value* position the two have to
         be made to agree, so the call is followed by the unit it is
         worth; a print written as a statement keeps the bare call (see
         `runtime_call_stmt`). *)
      let call, gen = runtime_call info name (arg_exprs args) scope gen in
      ( PyIndex
          (info, PyTuple (info, [ call; PyTuple (info, []) ]), PyInt (info, 1)),
        gen )
  | ECall (info, EVar (_, (("int" | "float" | "bool") as name), _), [ (_, argument) ], _)
    when not (is_bound name scope) ->
      conversion info name argument scope gen
  | ECall (info, EVar (_, "panic", _), [ (_, message) ], _) when not (is_bound "panic" scope) ->
      (* `panic(message)` is a runtime error like any other here: the
         helper raises, so the call answers whatever type is wanted. *)
      let py_message, gen = translate_expr message scope gen in
      (PyCall (info, PyVar (info, fail_helper), [ py_message ]), add_conversion fail_helper gen)
  | ECall (info, EVar (_, (("copy" | "deepcopy") as name), _), [ (_, argument) ], _) when not (is_bound name scope) ->
      (* A copy, made by a helper walking the value (PYKING.md, "Copying"). *)
      let helper = if name = "copy" then copy_helper else deepcopy_helper in
      let py_argument, gen = translate_expr argument scope gen in
      (PyCall (info, PyVar (info, helper), [ py_argument ]), add_conversion helper gen)
  | ECall (info, EVar (_, "same", _), [ (_, l); (_, r) ], _) when not (is_bound "same" scope) ->
      (* Two arrays, or two mutable structs, are the same when they are one
         Python object. *)
      binary (fun i a b -> PyBinOp (i, "is", 1, 2, 2, a, b)) info l r
  | ECall (info, EVar (_, "string", _), [ (_, argument) ], _)
    when not (is_bound "string" scope) ->
      (* string follows print's own Bool formatting rule. *)
      let translated, gen = translate_expr argument scope gen in
      let wrapped, gen = wrap_print_argument argument translated info gen in
      (PyCall (info, PyVar (info, "str"), [ wrapped ]), gen)
  | ECall (info, EVar (_, "range", _), args, _) when not (is_bound "range" scope)
    ->
      (* A range used as a value is materialised
         (docs/target_python.md, "range"); the for header keeps Python's
         lazy form. *)
      let py_args, gen = translate_each (arg_exprs args) scope gen in
      ( PyCall
          ( info,
            PyVar (info, "list"),
            [ PyCall (info, PyVar (info, "range"), py_args) ] ),
        gen )
  | ECall (info, f, args, _) ->
      let py_f, gen = translate_expr f scope gen in
      let py_args, gen = translate_each (arg_exprs args) scope gen in
      (PyCall (info, py_f, py_args), gen)
  | EList (info, elements, _) ->
      let py_elements, gen = translate_each elements scope gen in
      (PyList (info, py_elements), gen)
  | ETuple (info, elements, _) ->
      let py_elements, gen = translate_each elements scope gen in
      (PyTuple (info, py_elements), gen)
  | EIf (info, cond, then_expr, else_expr, _) ->
      (* Pyking's `if c then a else b` is exactly Python's conditional
         expression `a if c else b` -- same semantics (both branches
         lazy, `else` mandatory), only the operand order differs. *)
      let py_cond, gen = translate_expr cond scope gen in
      let py_then, gen = translate_expr then_expr scope gen in
      let py_else, gen = translate_expr else_expr scope gen in
      (PyIfExp (info, py_cond, py_then, py_else), gen)
  | EListComp (info, element, clauses, _) ->
      (* A Python comprehension has its own scope, exactly like a Pyking
         one, so its variables never need renaming -- but they must not
         leak into the enclosing scope either, hence the
         `function_scope`. *)
      let comp_scope =
        function_scope scope StringSet.empty StringSet.empty
      in
      (* A Python comprehension has one variable for all its turns, where
         Pyking binds it afresh each turn, so a lambda in it reading one
         would see the last turn's value: what a `for` clause binds is
         treated as a loop's names are, and a lambda reading it pins it
         (see ELambda). So is what a loop around the comprehension
         rebinds each turn. A `let` taken apart by a one-element
         comprehension has one turn, and needs none of this. *)
      let one_turn =
        match clauses with
        | [ CompFor (_, _, EList (_, [ _ ], _), _) ] -> true
        | _ -> false
      in
      let comp_scope =
        if one_turn then comp_scope else { comp_scope with loop_names = scope.loop_names }
      in
      let py_clauses, comp_scope, gen =
        List.fold_left
          (fun (out, comp_scope, gen) clause ->
            match clause with
            | CompFor (_, pattern, _, _) ->
                let clause_py, comp_scope, gen =
                  translate_comp_for clause comp_scope gen
                in
                let comp_scope =
                  if one_turn then comp_scope
                  else
                    {
                      comp_scope with
                      loop_names =
                        Some
                          (StringSet.union
                             (Option.value comp_scope.loop_names ~default:StringSet.empty)
                             (set_of (pattern_captured_names pattern)));
                    }
                in
                (out @ clause_py, comp_scope, gen)
            | CompIf (clause_info, condition, _) ->
                let py_condition, gen = translate_expr condition comp_scope gen in
                (out @ [ PyCompIf (clause_info, py_condition) ], comp_scope, gen))
          ([], comp_scope, gen) clauses
      in
      let py_element, gen = translate_expr element comp_scope gen in
      (PyListComp (info, py_element, py_clauses), gen)
  | ELet (info, TargetName (name_info, name, _), _, value, body, s) ->
      (* A lambda taking the name, called on the value. *)
      translate_expr
        (ECall (info, ELambda (info, [ Param (name_info, name, None, None, 0) ], body, 0), [ (None, value) ], s))
        scope gen
  | ELet (info, (TargetTuple _ as target), _, value, body, _) ->
      (* A comprehension over the one value, whose `for` takes it apart,
         and its only element. *)
      let rec pattern target =
        match target with
        | TargetName (i, name, s) -> PCapture (i, name, s)
        | TargetTuple (i, elements, s) -> PTuple (i, List.map pattern elements, s)
      in
      let comprehension =
        EListComp (info, body, [ CompFor (info, pattern target, EList (info, [ value ], 0), 0) ], 0)
      in
      let py_comprehension, gen = translate_expr comprehension scope gen in
      (PyIndex (info, py_comprehension, PyInt (info, 0)), gen)
  | ELambda (info, params, body, _) ->
      (* A Python lambda is a function scope, exactly like a `def` body,
         so its parameters never need renaming and nothing inside it
         leaks out.

         What it does need is the turn it was built in: inside a loop,
         Pyking binds the accumulator and the loop variable afresh every
         turn, where Python has one variable for all of them. Each
         loop-carried name the body reads therefore becomes a trailing
         parameter with that name as its default, which Python evaluates
         where the lambda is written. A lambda outside a loop gets none
         of this and reads exactly as it was written. See
         docs/target_python.md, "A def inside a loop". *)
      let names = List.map (fun (Param (_, n, _, _, _)) -> n) params in
      let bound = set_of names in
      let read = free_in_expr body bound StringSet.empty in
      let body_scope =
        function_scope scope read
          (lambda_captures (Walk.NExpr body) bound StringSet.empty)
      in
      let py_params, body_scope =
        List.fold_left
          (fun (out, body_scope) name ->
            let py_param, body_scope = bind name body_scope in
            (out @ [ (py_param, None) ], body_scope))
          ([], body_scope) names
      in
      let pinned =
        match scope.loop_names with
        | None -> []
        | Some loop_names ->
            List.map
              (fun name ->
                let py_name = lookup name scope in
                (py_name, Some (PyVar (info, py_name))))
              (StringSet.elements (StringSet.inter read loop_names))
      in
      let py_body, gen = translate_expr body body_scope gen in
      (PyLambda (info, py_params @ pinned, py_body), gen)
  | ETry (i, _, _) | ECoalesce (i, _, _, _) ->
      (* lower_try.ml makes both a `match` before elaborate.ml, so no
         backend is ever given one. *)
      raise (Invalid_argument (Printf.sprintf "%s:%d:%d: '?' or '??' reached %s" i.file i.row1 i.col1 "the Python backend"))

(** The class an expression's object is, where it is one: its type's,
    or the class whose members are being written. expr -> gen -> string? *)
and owner_class gen e =
  match IntMap.find_opt (expr_sym e) gen.types with
  | Some (TCon (_, name, _, _)) when Classes.find gen.classes name <> None -> Some name
  | _ -> ( match e with EVar (_, "self", _) -> gen.class_ctx | _ -> None)

(** What Python calls a member reached on an object of class `cls`: its
    own name, or for a private one the name Python's own mangling gives
    it inside its class, written out (`_Account__balance`), so it reads
    the same from anywhere. gen -> string? -> string -> string *)
and member_name gen cls name =
  match cls with
  | None -> public_py_name name
  | Some c -> (
      let private_owner =
        match Classes.field_of gen.classes c name with
        | Some f when f.Classes.f_private -> Some f.Classes.f_owner
        | Some _ -> None
        | None ->
            List.find_map
              (fun n ->
                match Classes.own_method gen.classes n name with
                | Some m when m.Classes.m_private -> Some n
                | _ -> None)
              (Classes.supers gen.classes c)
      in
      match private_owner with
      | Some owner ->
          (* Python mangles a private name by its class's own name, which
             is the part after the module for another module's class. *)
          let owner = match String.rindex_opt owner '.' with Some k -> String.sub owner (k + 1) (String.length owner - k - 1) | None -> owner in
          "_" ^ owner ^ "__" ^ name
      | None -> public_py_name name)

(** Every expression of a list, left to right.
    [expr] -> scope -> gen -> ([pyexpr], gen) *)
and translate_each exprs scope gen =
  List.fold_left
    (fun (out, gen) e ->
      let py_e, gen = translate_expr e scope gen in
      (out @ [ py_e ], gen))
    ([], gen) exprs

(** One print argument, formatted for Pyking's true/false spelling and
    its own string quoting: inline where the checker's type settles it,
    a call through the generated helper otherwise
    (docs/target_python.md, "Booleans").
    expr -> pyexpr -> info -> gen -> (pyexpr, gen) *)
and wrap_print_argument pyking_expr translated info gen =
  let type_ = IntMap.find_opt (expr_sym pyking_expr) gen.types in
  let kind = bool_kind type_ in
  if kind = "bool" then
    (PyIfExp (info, translated, PyString (info, "true"), PyString (info, "false")), gen)
  else if is_float_type type_ then
    (* Python spells a float its own way -- `1e+300` where Pyking writes
       `1e300` -- so even a bare one goes through the formatter. *)
    (PyCall (info, PyVar (info, gen.float_name), [ translated ]), gen)
  else if kind = "not-bool" && not (nests_a_string type_ false) then
    (translated, gen)
  else
    let name, gen = format_helper_name info gen in
    (PyCall (info, PyVar (info, name), [ translated; PyBool (info, true) ]), gen)

(** `int`, `float` or `bool` of one argument, by the argument's type:
    Python's own builtin where it agrees with Pyking, a comparison for
    `bool`, and a prelude helper where Python would read a String
    differently or raise on a Float with no Int to truncate to.
    info -> string -> expr -> scope -> gen -> (pyexpr, gen) *)
and conversion info name argument scope gen =
  let translated, gen = translate_expr argument scope gen in
  let helper helper_name gen =
    ( PyCall (info, PyVar (info, helper_name), [ translated ]),
      if List.mem helper_name gen.conversions then gen
      else { gen with conversions = gen.conversions @ [ helper_name ] } )
  in
  match (name, IntMap.find_opt (expr_sym argument) gen.types) with
  | "int", Some (TChar _) ->
      (PyCall (info, PyVar (info, char_code_helper), [ translated ]),
       add_conversion char_code_helper gen)
  | "float", Some (TChar _) ->
      ( PyCall
          ( info,
            PyVar (info, "float"),
            [ PyCall (info, PyVar (info, char_code_helper), [ translated ]) ] ),
        add_conversion char_code_helper gen )
  | _, Some (TChar _) ->
      (PyBinOp (info, "!=", 1, 2, 2, translated, PyString (info, "\000")), gen)
  | "int", Some (TString _) -> helper int_helper gen
  | "int", Some (TFloat _) -> helper truncate_helper gen
  | "int", Some (TInt _) | "float", Some (TFloat _) | "bool", Some (TBool _) ->
      (translated, gen)
  | "float", Some (TString _) -> helper float_parse_helper gen
  | ("int" | "float"), _ -> (PyCall (info, PyVar (info, name), [ translated ]), gen)
  | _, Some (TString _) -> (PyEq (info, translated, PyString (info, "true")), gen)
  | _, Some (TFloat _) -> (PyEq (info, translated, PyFloat (info, 1.0)), gen)
  | _, _ -> (PyEq (info, translated, PyInt (info, 1)), gen)

(** One host-crossing call (print or debug), as the bare Python call. A call's
    arguments are formatted, not merely translated -- see
    `wrap_print_argument`.
    info -> string -> [expr] -> scope -> gen -> (pyexpr, gen) *)
and runtime_call info name args scope gen =
  let formatted, gen =
    List.fold_left
      (fun (out, gen) a ->
        let translated, gen = translate_expr a scope gen in
        let wrapped, gen = wrap_print_argument a translated info gen in
        (out @ [ (a, translated, wrapped) ], gen))
      ([], gen) args
  in
  (* Every argument is worked out before any is formatted
     (docs/target_python.md, "Mutable structs"). Python formats each as
     it reaches it, so where an argument the walker formats can still be
     changed -- it holds an array or a mutable struct -- and a later one makes
     a call that could change it, the arguments are handed to a lambda
     first and formatted inside it. *)
  let rec late = function
    | [] -> false
    | (a, _, wrapped) :: rest ->
        ((match wrapped with
         | PyCall (_, PyVar (_, helper), _) -> Some helper = gen.format_helper
         | _ -> false)
        && changeable
             (Option.value (IntMap.find_opt (expr_sym a) gen.types) ~default:(TUnknown (info, 0)))
             gen.types
        && List.exists
             (fun (later, _, _) ->
               Walk.exists
                 (function
                   | Walk.NExpr (ECall (_, EVar (_, name, _), _, _))
                     when List.mem name Builtin.names
                          && (not (List.mem name dynarray_changers))
                          && not (is_bound name scope) ->
                       (* len, string and the like change nothing. *)
                       false
                   | Walk.NExpr (ECall _) -> true
                   | _ -> false)
                 (Walk.NExpr later))
             rest)
        || late rest
  in
  let py_args, bind_first =
    if late formatted then
      let named =
        List.mapi
          (fun i (a, translated, _) ->
            let param = Printf.sprintf "__pyk_arg%d" (i + 1) in
            let wrapped, _ = wrap_print_argument a (PyVar (info, param)) info gen in
            (param, translated, wrapped))
          formatted
      in
      ( List.map (fun (_, _, wrapped) -> wrapped) named,
        Some (List.map (fun (param, translated, _) -> (param, translated)) named) )
    else (List.map (fun (_, _, wrapped) -> wrapped) formatted, None)
  in
  let first_bound call =
    match bind_first with
    | None -> call
    | Some named ->
        PyCall
          ( info,
            PyLambda (info, List.map (fun (param, _) -> (param, None)) named, call),
            List.map snd named )
  in
  (* Every output builtin is Python's own `print`: `eprint`, `eprintsl`
     and `debug` sent to standard error, and `printsl` and `eprintsl`
     ending no line. The host's `sys` is reached through `__import__`,
     since a Pyking module may be called `sys` too. *)
  let stream =
    if Builtin.writes_error name then
      [
        PyKeyword
          ( info,
            "file",
            PyAttr
              ( info,
                PyCall (info, PyVar (info, "__import__"), [ PyString (info, "sys") ]),
                "stderr" ) );
      ]
    else []
  in
  let ending = if Builtin.ends_line name then [] else [ PyKeyword (info, "end", PyString (info, "")) ] in
  (first_bound (PyCall (info, PyVar (info, "print"), py_args @ ending @ stream)), gen)

(** Expands one Pyking CompFor into one or two Python comprehension
    clauses -- one for an irrefutable pattern, two (raw items, then a
    match helper) for a refutable one -- with the scope its pattern
    extends. comp_clause -> scope -> gen -> ([pycompclause], scope, gen) *)
and translate_comp_for clause scope gen =
  match clause with
  | CompFor (info, pattern, sequence, _) ->
      let py_sequence, gen = translate_expr sequence scope gen in
      (* A comprehension walks the DynArray's elements, or the MutMap's keys, as
         they are when it starts, which a call in it cannot change. *)
      let py_sequence, gen =
        if is_mutmap_expr sequence gen then
          ( PyCall (info, PyVar (info, mutmap_keys_helper), [ py_sequence ]),
            add_conversion mutmap_keys_helper gen )
        else if is_dynarray_expr sequence gen || is_view_expr sequence gen then
          (PyCall (info, PyVar (info, "list"), [ py_sequence ]), gen)
        else walked sequence py_sequence gen
      in
      if is_irrefutable pattern then
        let target, scope = pattern_to_target pattern scope in
        ([ PyCompFor (info, target, py_sequence) ], scope, gen)
      else
        let item_var, helper_name, gen = fresh_comp_names gen in
        let names, gen = build_match_helper pattern helper_name gen in
        (* The unpacking target is always a tuple target, e.g. `()` if
           the pattern captures nothing, `(n,)` for one name --
           PyTargetTuple already prints the right shape (including the
           singleton comma) in every case. *)
        let elements, scope =
          List.fold_left
            (fun (out, scope) name ->
              let py_name, scope = bind name scope in
              (out @ [ PyTargetName (info, py_name) ], scope))
            ([], scope) names
        in
        ( [
            PyCompFor (info, PyTargetName (info, item_var), py_sequence);
            PyCompFor
              ( info,
                PyTargetTuple (info, elements),
                PyCall
                  ( info,
                    PyVar (info, helper_name),
                    [ PyVar (info, item_var) ] ) );
          ],
          scope,
          gen )
  | CompIf _ -> ([], scope, gen)

(** range(n) as Python's own lazy range, for a for header.
    expr -> scope -> gen -> (pyexpr, gen) *)
and lazy_range call scope gen =
  match call with
  | ECall (info, _, args, _) ->
      let py_args, gen = translate_each (arg_exprs args) scope gen in
      (PyCall (info, PyVar (info, "range"), py_args), gen)
  | e -> translate_expr e scope gen

(** One of the builtins over DynArrays and MutMaps, as the bare Python call: a
    list or dict method where Python's agrees, a helper where an index, a
    length or a key has to be checked first or a MutMap counts the change.
    `remove` and `clear` are a DynArray's or a MutMap's by their first
    argument's type. Every argument is worked out first, left to right,
    as for any call.
    info -> string -> [expr] -> scope -> gen -> (pyexpr, gen) *)
and dynarray_call info name args scope gen =
  let on_mutmap = match args with first :: _ -> is_mutmap_expr first gen | [] -> false in
  let py_args, gen = translate_each args scope gen in
  let method_ m = function
    | owner :: rest -> PyCall (info, PyAttr (info, owner, m), rest)
    | [] -> PyCall (info, PyVar (info, m), [])
  in
  let helper h = (PyCall (info, PyVar (info, h), py_args), add_conversion h gen) in
  match name with
  | "get" -> (
      match py_args with
      | [ d; k; default ] ->
          ( PyCall
              ( info,
                PyAttr (info, d, "get"),
                [ PyCall (info, PyVar (info, key_helper), [ k ]); default ] ),
            add_conversion key_helper gen )
      | _ -> (PyCall (info, PyVar (info, "get"), py_args), gen))
  | "has" -> helper mutmap_has_helper
  | "view" -> helper view_helper
  | "copy_into" -> helper copy_into_helper
  | "keys" -> helper mutmap_keys_helper
  | "values" -> (PyCall (info, PyVar (info, "list"), [ method_ "values" py_args ]), gen)
  | "items" -> helper mutmap_items_helper
  | "discard" -> helper mutmap_discard_helper
  | "clear" when on_mutmap -> helper mutmap_clear_helper
  | "remove" when on_mutmap -> helper mutmap_remove_helper
  | "push" -> (method_ "append" py_args, gen)
  | "clear" -> (method_ "clear" py_args, gen)
  | "insert" -> helper dynarray_insert_helper
  | "pop" -> helper dynarray_pop_helper
  | _ -> helper dynarray_remove_helper

(** A host-crossing call written as a statement: the bare call, with
    none of the unit `translate_expr` adds for value position.
    expr -> scope -> gen -> (pystmt, gen) *)
and runtime_call_stmt e scope gen =
  match e with
  | ECall (info, EVar (_, name, _), args, _) when List.mem name dynarray_unit_builtins ->
      let call, gen = dynarray_call info name (arg_exprs args) scope gen in
      (PyExprStmt (info, call), gen)
  | ECall (info, EVar (_, name, _), args, _) ->
      let call, gen = runtime_call info name (arg_exprs args) scope gen in
      (PyExprStmt (info, call), gen)
  | e -> (PyExprStmt (expr_info e, PyTuple (expr_info e, [])), gen)

(** Binds every def in this block, and everything an import brings into
    it, before any of it is translated (docs/target_python.md,
    "Functions used before they are written"). Both are visible
    throughout the block they are written in, so both are bound ahead of
    it. [stmt] -> scope -> scope *)
and declare_functions stmts scope =
  List.fold_left
    (fun scope s ->
      match s with
      | SFunctionDef (_, name, _, _, _, _, _, _, _) -> snd (bind name scope)
      | SDatatype _ ->
          List.fold_left (fun scope name -> snd (bind name scope)) scope
            (Module.datatype_names s)
      | SClass (_, c, _) -> snd (bind c.c_name scope)
      | SImport (_, _, local, selected, fields, _) ->
          let names =
            if selected then List.map (fun (_, local) -> local) fields
            else [ local ]
          in
          List.fold_left (fun scope name -> snd (bind name scope)) scope names
      | _ -> scope)
    scope stmts

(** Translates a statement sequence, threading the scope through it. A
    caller entering a block passes a `block_scope` and discards the
    answered scope. [stmt] -> scope -> gen -> ([pystmt], scope, gen) *)
and translate_stmts stmts scope gen =
  let scope = declare_functions stmts scope in
  let groups = turn_groups stmts scope gen.boxed in
  (* Everything a group takes with it is emitted where the group starts,
     so those statements are passed over when the walk reaches them. *)
  let covered =
    List.concat_map
      (fun (start, (members, taken, _)) ->
        List.filter (fun i -> i <> start) (members @ taken))
      groups
  in
  let translated, scope, gen, _ =
    List.fold_left
      (fun (translated, scope, gen, index) statement ->
        if List.mem index covered then (translated, scope, gen, index + 1)
        else
          match List.assoc_opt index groups with
          | Some (members, taken, captures) ->
              let py_stmts, scope, gen =
                translate_turn_group members taken captures stmts scope gen
              in
              (translated @ py_stmts, scope, gen, index + 1)
          | None ->
              let py_stmts, scope, gen = translate_stmt statement scope gen in
              (translated @ py_stmts, scope, gen, index + 1))
      ([], scope, gen, 0) stmts
  in
  (translated, scope, gen)

(** One group of defs inside a loop, built by a factory taking the
    captured names as parameters (docs/target_python.md, "A def inside a
    loop"; docs/gap.md).
    [int] -> [int] -> StringSet.t -> [stmt] -> scope -> gen
    -> ([pystmt], scope, gen) *)
and translate_turn_group members taken captures stmts scope gen =
  let order = List.sort compare (members @ taken) in
  let py_captures =
    List.map (fun name -> lookup name scope) (StringSet.elements captures)
  in
  let inner, bound, inner_scope, gen =
    List.fold_left
      (fun (inner, bound, inner_scope, gen) i ->
        let py_stmts, inner_scope, gen =
          translate_stmt (List.nth stmts i) inner_scope gen
        in
        let bound =
          bound
          @ List.map
              (fun name -> lookup name inner_scope)
              (stmt_bound_names (List.nth stmts i))
        in
        (inner @ py_stmts, bound, inner_scope, gen))
      ([], [], scope, gen) order
  in
  let info = stmt_info (List.nth stmts (List.hd order)) in
  let factory, gen = fresh_turn_name gen in
  let returned =
    match bound with
    | [ single ] -> PyVar (info, single)
    | bound -> PyTuple (info, List.map (fun n -> PyVar (info, n)) bound)
  in
  let target =
    match bound with
    | [ single ] -> PyTargetName (info, single)
    | bound ->
        PyTargetTuple (info, List.map (fun n -> PyTargetName (info, n)) bound)
  in
  ( [
      PyFunctionDef
        (info, factory, py_captures, inner @ [ PyReturn (info, returned) ]);
      PyAssign
        ( info,
          target,
          PyCall
            ( info,
              PyVar (info, factory),
              List.map (fun p -> PyVar (info, p)) py_captures ) );
    ],
    inner_scope,
    gen )

(** Translates one statement, answering it with the scope it leaves
    behind. A loop answers with several statements.
    stmt -> scope -> gen -> ([pystmt], scope, gen) *)
and translate_stmt s scope gen =
  match s with
  | SLet (info, target, e, _, _, _, _) ->
      (* The right-hand side is translated *before* the target binds, so
         `x = x + 1` reads the outer `x` -- if that binding is a
         shadowing one, the read still resolves to the old name. *)
      let py_expr, gen = translate_expr e scope gen in
      let py_target, scope = translate_target ~rebinding:true target scope in
      ([ PyAssign (info, py_target, py_expr) ], scope, gen)
  | SLetStmt (info, target, (SLoop _ as loop), _, _, _) ->
      (* `x = loop ...` -- the loop's value is the accumulator it
         stopped with, so the binding is one assignment after it. *)
      let py_target, scope = translate_target ~rebinding:true target scope in
      let py_stmts, value, scope, gen = translate_loop loop scope gen in
      (py_stmts @ [ PyAssign (info, py_target, value) ], scope, gen)
  | SLetStmt (_, target, inner, _, _, _) ->
      (* The target binds in *this* scope (the branches are blocks of
         their own) and is bound first, so a branch that shadows a name
         cannot be handed the Python name the target is using. *)
      let py_target, scope = translate_target ~rebinding:true target scope in
      let py_stmt, gen = translate_value_stmt inner py_target scope gen in
      ([ py_stmt ], scope, gen)
  | SImport (info, module_name, local, selected, fields, _) ->
      (* Python's own import is Pyking's, name for name: a module is a
         file, and a public name is a name the module binds. There is no
         privacy to express -- Python has none -- so the `public` marks
         leave no trace in the output. The names were bound by
         `declare_functions`; where one had to be renamed, Python's own
         `as` says so. *)
      (* A module whose name Python has built into the interpreter cannot
         be reached by an ordinary `import`: the frozen one wins, however
         `sys.path` is ordered. Such a module is loaded by path instead,
         through a helper this puts in the prelude -- only here, so an
         ordinary program's output stays an ordinary program's. *)
      let gen =
        if shadowed module_name && not (List.mem module_name gen.externals) then
          match gen.import_def with
          | Some _ -> gen
          | None -> { gen with import_def = Some (build_import_helper info) }
        else gen
      in
      let loaded from_module target =
        PyAssign
          ( info,
            PyTargetName (info, target),
            PyCall
              ( info,
                PyVar (info, import_helper),
                [ PyString (info, from_module) ] ) )
      in
      (* One `import` per half of the module the name reaches: the file
         generated for it, the implementation the target's own source
         provides, or both. *)
      let external_here =
        Option.value
          (List.assoc_opt module_name gen.external_fields)
          ~default:[]
      in
      let half wanted =
        List.filter (fun (exported, _) -> List.mem exported external_here = wanted)
          fields
      in
      let one from_module alias_name chosen =
        if selected then
          let taken held =
            List.map
              (fun (exported, local_name) ->
                PyAssign
                  ( info,
                    PyTargetName (info, lookup local_name scope),
                    PyAttr (info, PyVar (info, held), public_py_name exported) ))
              chosen
          in
          if shadowed from_module then
            (* The module is bound once and its fields taken off it: one
               load per `from` line, since loading per field would run
               the module's top level once per field. *)
            let held = shadowed_binding from_module in
            loaded from_module held :: taken held
          else
            [
              PyFromImport
                ( info,
                  from_module,
                  List.map
                    (fun (exported, local_name) ->
                      (public_py_name exported, lookup local_name scope))
                    chosen );
            ]
        else if shadowed from_module then [ loaded from_module alias_name ]
        else
          let alias =
            if alias_name = from_module then None else Some alias_name
          in
          [ PyImport (info, from_module, alias) ]
      in
      let py_name = lookup local scope in
      let own =
        if List.mem module_name gen.externals then []
        else if selected && half false = [] && fields <> [] then []
        else one module_name py_name (half false)
      in
      let implementation =
        if external_here = [] then []
        else if selected && half true = [] then []
        else
          one (module_name ^ "_external") (py_name ^ "_external") (half true)
      in
      (own @ implementation, scope, gen)
  | SVar (info, name, e, _, _) ->
      let py_expr, gen = translate_expr e scope gen in
      (* A `var` is a mutable location: `:=` updates the one binding,
         and a function reading it is meant to see that (PYKING.md,
         "Names and scoping"). So it is *not* carried per turn of a loop
         -- a copy handed to a factory would freeze at the value it had
         when the turn's functions were built, which is the opposite of
         what `var` means. *)
      (* A boxed `var` declared in a loop is carried per turn after all:
         the box is this turn's, and a function made in the turn is handed
         it, so it keeps writing this turn's variable. *)
      let boxed_here = StringSet.mem name gen.boxed in
      let py_name, scope =
        bind ~rebinding:true ~loop_carried:boxed_here ~mutable_:true name scope
      in
      (* A `var` whose address is taken lives in a box, made afresh here. *)
      let py_expr, gen =
        if is_boxed name scope gen then
          (PyCall (info, PyVar (info, box_class), [ py_expr ]), add_conversion box_class gen)
        else (py_expr, gen)
      in
      ([ PyAssign (info, PyTargetName (info, py_name), py_expr) ], scope, gen)
  | SMutateTuple _ -> after_desugar "target_python"
  | SMutate (info, name, e, _) ->
      (* An update, not a binding: it reuses the variable's name,
         whatever renaming that variable got when it was declared. *)
      let py_expr, gen = translate_expr e scope gen in
      let py_name = lookup name scope in
      if is_boxed name scope gen then
        ([ PyAssign (info, PyTargetAttr (info, PyVar (info, py_name), "value"), py_expr) ], scope, gen)
      else ([ PyAssign (info, PyTargetName (info, py_name), py_expr) ], scope, gen)
  | SReturn (info, e, _) ->
      let py_expr, gen = translate_expr e scope gen in
      ([ PyReturn (info, py_expr) ], scope, gen)
  | SSetDeref (info, pointer, value, _) ->
      (* `*p := v`: the pointer, then the value, then the write. *)
      let py_pointer, gen = translate_expr pointer scope gen in
      let py_value, gen = translate_expr value scope gen in
      ([ PyExprStmt (info, PyCall (info, PyAttr (info, py_pointer, "set"), [ py_value ])) ], scope, gen)
  | SSetField (info, owner, field, value, _) ->
      (* `owner.field := value`: the owner first, then the value, then
         the write -- into the struct the owner was when it was worked
         out (docs/target_python.md, "Mutable structs"). Python's own
         `o.f = v` works the value out first, so where the order could
         be seen -- the owner is not a name no `:=` writes, and the value
         is not a literal or such a name -- the owner is held in a
         temporary ahead of the write. *)
      let stable e =
        match e with
        | EVar (_, name, _) -> not (SMap.mem name scope.mutables)
        | EInt _ | EFloat _ | EString _ | EChar _ | EBool _ -> true
        | _ -> false
      in
      let field = member_name gen (owner_class gen owner) field in
      let py_owner, gen = translate_expr owner scope gen in
      let setup, py_owner, gen =
        if stable owner || stable value then ([], py_owner, gen)
        else
          let held, _, gen = fresh_write_names gen in
          ([ PyAssign (info, PyTargetName (info, held), py_owner) ], PyVar (info, held), gen)
      in
      let py_value, gen = translate_expr value scope gen in
      ( setup @ [ PyAssign (info, PyTargetAttr (info, py_owner, public_py_name field), py_value) ],
        scope,
        gen )
  | SSetIndex (info, owner, index, value, _) when is_view_expr owner gen ->
      (* `w[k] := x` writes the array's element: the view and the index,
         then the index checked against the view's length, then the
         value, then the write -- as an array's, the check a statement
         ahead of a value that could be seen to come first
         (docs/target_python.md, "Slices and views"). *)
      let stable e =
        match e with
        | EVar (_, name, _) -> not (SMap.mem name scope.mutables)
        | EInt _ | EFloat _ | EString _ | EChar _ | EBool _ -> true
        | _ -> false
      in
      let py_owner, gen = translate_expr owner scope gen in
      let py_index, gen = translate_expr index scope gen in
      let gen = add_conversion view_index_helper gen in
      let place owner_ index_ = PyCall (info, PyVar (info, view_index_helper), [ owner_; index_ ]) in
      let setup, target, gen =
        if stable owner && stable index then
          if stable value then
            ([], PyTargetIndex (info, PyAttr (info, py_owner, "owner"), place py_owner py_index), gen)
          else
            ( [ PyExprStmt (info, place py_owner py_index) ],
              PyTargetIndex
                (info, PyAttr (info, py_owner, "owner"), PyAdd (info, PyAttr (info, py_owner, "offset"), py_index)),
              gen )
        else
          let held, at, gen = fresh_write_names gen in
          ( [
              PyAssign (info, PyTargetName (info, held), py_owner);
              PyAssign (info, PyTargetName (info, at), place (PyVar (info, held)) py_index);
            ],
            PyTargetIndex (info, PyAttr (info, PyVar (info, held), "owner"), PyVar (info, at)),
            gen )
      in
      let py_value, gen = translate_expr value scope gen in
      (setup @ [ PyAssign (info, target, py_value) ], scope, gen)
  | SSetIndex (info, owner, index, value, _) when is_mutmap_expr owner gen ->
      (* `d[k] := v`: the MutMap, the key, the value, then the write -- a
         call's own order, with nothing to check ahead of the value. *)
      let py_args, gen = translate_each [ owner; index; value ] scope gen in
      ( [ PyExprStmt (info, PyCall (info, PyVar (info, mutmap_set_helper), py_args)) ],
        scope,
        add_conversion mutmap_set_helper gen )
  | SSetIndex (info, owner, index, value, _) ->
      (* `owner[index] := value`: the array and the index first, then the
         index checked, then the value, then the write -- into the array
         the owner was when it was worked out (docs/target_python.md,
         "Arrays"). Python's own `a[i] = v` works the value out first, so
         the check is a statement of its own ahead of it. Where the
         value cannot change what the owner and the index are -- each a
         name no `:=` writes, or a literal -- they are written as
         themselves; otherwise each is held in a temporary first. *)
      let stable e =
        match e with
        | EVar (_, name, _) -> not (SMap.mem name scope.mutables)
        | EInt _ | EFloat _ | EString _ | EChar _ | EBool _ -> true
        | _ -> false
      in
      let py_owner, gen = translate_expr owner scope gen in
      let py_index, gen = translate_expr index scope gen in
      (* A DynArray's index is checked against its length as it is now, and
         checked again at the write where the value's own work could
         have shrunk it (docs/target_python.md, "DynArrays"). *)
      let dynarray = is_dynarray_expr owner gen in
      let index_helper = if dynarray then dynarray_index_helper else array_index_helper in
      let gen = add_conversion index_helper gen in
      let check owner_ index_ =
        PyCall (info, PyVar (info, index_helper), [ owner_; index_ ])
      in
      let setup, py_owner, py_index, gen =
        if stable owner && stable index then
          ([ PyExprStmt (info, check py_owner py_index) ], py_owner, py_index, gen)
        else
          let held, at, gen = fresh_write_names gen in
          ( [
              PyAssign (info, PyTargetName (info, held), py_owner);
              PyAssign (info, PyTargetName (info, at), check (PyVar (info, held)) py_index);
            ],
            PyVar (info, held),
            PyVar (info, at),
            gen )
      in
      let py_value, gen = translate_expr value scope gen in
      let setup, py_index =
        match setup with
        | _ when (not dynarray) || not (stable value) -> (setup, if dynarray then check py_owner py_index else py_index)
        | [ PyExprStmt _ ] ->
            (* Nothing can happen between the check and the write: the
               one check goes in the write itself. *)
            ([], check py_owner py_index)
        | _ -> (setup, py_index)
      in
      ( setup @ [ PyAssign (info, PyTargetIndex (info, py_owner, py_index), py_value) ],
        scope,
        gen )
  | SExprStmt (_, e, _) when yields_unit e scope ->
      (* Nothing reads what a statement is worth, so `print(x)` is
         written as itself rather than as the value form. *)
      let py_stmt, gen = runtime_call_stmt e scope gen in
      ([ py_stmt ], scope, gen)
  | SExprStmt (info, e, _) ->
      let py_expr, gen = translate_expr e scope gen in
      ([ PyExprStmt (info, py_expr) ], scope, gen)
  | SLoop _ ->
      let py_stmts, _, scope, gen = translate_loop s scope gen in
      (py_stmts, scope, gen)
  | SBreak (info, value, _) ->
      (* Python's own: the accumulator variable is left holding what this
         turn started with, which is what the loop is worth -- or is
         given the value written first. *)
      let assign, gen = jump_value value scope gen in
      (assign @ [ PyBreak info ], scope, gen)
  | SContinue (info, value, _) ->
      (* The next turn starts from the accumulator variable, so a value
         written is put there first. *)
      let assign, gen = jump_value value scope gen in
      (assign @ [ PyContinue info ], scope, gen)
  | SIf (info, cond, then_body, else_body, _) ->
      let py_cond, gen = translate_expr cond scope gen in
      let py_then, _, gen = translate_stmts then_body (block_scope scope) gen in
      let py_else, gen =
        match else_body with
        | None -> (None, gen)
        | Some else_body ->
            let py_else, _, gen =
              translate_stmts else_body (block_scope scope) gen
            in
            (Some py_else, gen)
      in
      ([ PyIf (info, py_cond, py_then, py_else) ], scope, gen)
  | SFunctionDef (info, name, params, body, _, _, _, _, _) ->
      let py_name, scope = bind name scope in
      let body_bound =
        StringSet.add name
          (set_of (List.map (fun (Param (_, n, _, _, _)) -> n) params))
      in
      let body_scope =
        function_scope scope (free_names body body_bound)
          (captured_names body body_bound)
      in
      let param_names, body_scope =
        List.fold_left
          (fun (out, body_scope) (Param (_, param_name, _, _, _)) ->
            let py_param, body_scope = bind param_name body_scope in
            (out @ [ py_param ], body_scope))
          ([], body_scope) params
      in
      (* Before anything in the body is translated, since the
         declarations name the variables as they are known *outside* it
         -- which is what `body_scope` still holds here. *)
      let declarations =
        (* A boxed `var` is written through its box, never rebound. *)
        scope_declarations
          (StringSet.filter (fun name -> not (is_boxed name body_scope gen)) (mutated_names body))
          body_scope info
      in
      let py_body, gen = translate_tail_block body body_scope gen in
      let py_body =
        if falls_through py_body then
          py_body @ [ PyReturn (info, PyTuple (info, [])) ]
        else py_body
      in
      ( [ PyFunctionDef (info, py_name, param_names, declarations @ py_body) ],
        scope,
        gen )
  | SReturnStmt (_, inner, _) ->
      (* `return if c: ...` -- the same push-down as a tail-position
         if/match, written explicitly. A loop answers with several
         statements (the accumulator, the loop, the return). *)
      let py_stmts, gen = translate_tail_stmt inner scope gen in
      (py_stmts, scope, gen)
  | SMatch (info, subject, cases, _) ->
      let py_subject, gen = translate_expr subject scope gen in
      let py_cases, gen =
        List.fold_left
          (fun (out, gen) c ->
            let py_case, gen = translate_case c scope gen in
            (out @ [ py_case ], gen))
          ([], gen) cases
      in
      ([ PyMatch (info, py_subject, py_cases) ], scope, gen)
  | SFunctionSig _ -> ([], scope, gen)
  | SClass (info, c, _) ->
      let tops, py_class, gen = translate_class info c scope gen in
      ([], scope, { gen with pending = gen.pending @ tops @ [ py_class ] })
  | SDatatype (info, name, params, constructors, sym, _, writable) ->
      (* A frozen dataclass per constructor, and the datatype's own name
         a type alias for their union -- what an import of it imports.
         Written at the top of the program, since a datatype is in scope
         throughout its module. A `mutable struct`'s one class is not
         frozen, and compares by identity (docs/target_python.md,
         "Mutable structs"). *)
      let fields_of cname =
        match IntMap.find_opt sym gen.types with
        | Some (TData (_, Datatype (_, _, typed, _), _)) ->
            Option.value (List.assoc_opt cname typed) ~default:[]
        | _ -> []
      in
      let tparams = List.map public_py_name params in
      let applied py_name =
        if tparams = [] then py_name else py_name ^ "[" ^ String.concat ", " tparams ^ "]"
      in
      let classes, gen =
        List.fold_left
          (fun (out, gen) (Constructor (ci, cname, fields, _)) ->
            let typed = fields_of cname in
            let annotated, gen =
              List.fold_left
                (fun (annotated, gen) (i, Field (_, label, _, _, _)) ->
                  let field =
                    match label with
                    | Some l -> public_py_name l
                    | None -> "_" ^ string_of_int i
                  in
                  let type_ =
                    match List.nth_opt typed i with Some (_, t) -> Some t | None -> None
                  in
                  let text, gen =
                    match type_ with
                    | Some t -> annotation t scope gen
                    | None -> ("object", gen)
                  in
                  (annotated @ [ (field, text) ], gen))
                ([], gen)
                (List.mapi (fun i f -> (i, f)) fields)
            in
            let py_name = lookup cname scope in
            let tag = if py_name = cname then None else Some cname in
            (out @ [ PyDataclass (ci, py_name, tparams, annotated, tag, writable) ], gen))
          ([], gen) constructors
      in
      let own =
        if List.exists (fun (Constructor (_, n, _, _)) -> n = name) constructors
        then []
        else
          [
            PyTypeAlias
              ( info,
                lookup name scope,
                tparams,
                String.concat " | "
                  (List.map
                     (fun (Constructor (_, cname, _, _)) -> applied (lookup cname scope))
                     constructors) );
          ]
      in
      ( [],
        scope,
        {
          gen with
          pending = gen.pending @ classes @ own;
          dataclasses = true;
          declared = StringSet.add name gen.declared;
        } )

(** A class or interface as a Python class: its fields in `__slots__`,
    its header's in `_pyk_header` (what printing shows) and
    `__match_args__` (what a pattern matches), a constructor setting up
    the parent's part first, and each method a def taking `self` --
    `@override` on an override, `@abstractmethod` where there is no body
    (docs/target_python.md, "Classes").
    info -> class_decl -> scope -> gen -> ([pystmt], pystmt, gen) *)
and translate_class info c scope gen =
  let table = gen.classes in
  let k = Option.get (Classes.find table c.c_name) in
  let outer_ctx = gen.class_ctx in
  let gen = { gen with class_ctx = Some c.c_name } in
  let attr name = member_name gen (Some c.c_name) name in
  let interface = c.c_kind = ClassInterface in
  let abstract_ = c.c_kind = ClassAbstract || interface in
  let bases =
    Option.to_list (Option.map (fun p -> class_text p scope) k.Classes.parent)
    @ List.map (fun (n, _) -> class_text n scope) k.Classes.interfaces
  in
  let bases = if abstract_ && bases = [] then [ "ABC" ] else bases in
  let quoted names = PyTuple (info, List.map (fun n -> PyString (info, n)) names) in
  let header_attrs = List.map (fun (n, _) -> member_name gen (Some c.c_name) n) k.Classes.header in
  let private_attrs = List.map (fun n -> member_name gen (Some c.c_name) n) (Classes.private_header k) in
  let shows = Classes.resolve table c.c_name "show" <> None && Classes.own_method table c.c_name "show" <> None in
  let class_attrs =
    [ PyAssign (info, PyTargetName (info, "__slots__"), quoted (List.map (fun f -> attr f.Classes.f_name) k.Classes.fields)) ]
    @ (if interface then []
       else
         [
           PyAssign (info, PyTargetName (info, "_pyk_header"), quoted header_attrs);
           PyAssign (info, PyTargetName (info, "__match_args__"), quoted header_attrs);
         ]
         @
         (* what printing writes `_`; a subclass's header never names a
            private field of its parent's, so inheriting it is harmless *)
         if private_attrs = [] then []
         else [ PyAssign (info, PyTargetName (info, "_pyk_private"), quoted private_attrs) ])
    @ if shows then [ PyAssign (info, PyTargetName (info, "_pyk_show"), PyBool (info, true)) ] else []
  in
  (* A def of Pyking's own, translated as any def is and then named as
     the member: its name must not meet a name of the program. *)
  let as_def mi name params body gen =
    let def_ = SFunctionDef (mi, "__pyk_member__", params, body, None, 0, false, [], false) in
    match translate_stmt def_ scope gen with
    | [ PyFunctionDef (di, _, ps, b) ], _, gen -> (PyFunctionDef (di, name, ps, b), gen)
    | _, _, gen -> (PyFunctionDef (mi, name, [ "self" ], [ PyExprStmt (mi, PyVar (mi, "...")) ]), gen)
  in
  (* Each member is a def at the module's top level, named for its class
     (no def of a program starts with an uppercase letter), and the class
     body names it: inside a class body Python would mangle the helpers'
     `__pyk_` names. *)
  let module_name member = lookup c.c_name scope ^ "__" ^ String.map (fun ch -> if ch = '_' then '_' else ch) member in
  let attached member def_ wrap =
    match def_ with
    | PyFunctionDef (di, _, ps, b) ->
        let top = module_name member in
        ( PyFunctionDef (di, top, ps, b),
          PyAssign (di, PyTargetName (di, member), match wrap with None -> PyVar (di, top) | Some w -> PyCall (di, PyVar (di, w), [ PyVar (di, top) ])) )
    | other -> (other, PyExprStmt (info, PyVar (info, "...")))
  in
  let self_param i = Param (i, "self", None, None, 0) in
  let init, gen =
    if interface then (None, gen)
    else
      let var i n = EVar (i, n, 0) in
      let parent =
        match k.Classes.parent with
        | Some p -> [ SExprStmt (info, ESuper (info, p, "__init__", k.Classes.parent_args, 0), 0) ]
        | None -> []
      in
      let sets =
        List.map (fun n -> SSetField (info, var info "self", n, var info n, 0)) k.Classes.own_header
        @ List.filter_map
            (fun (MemberField (fi, n, _, v, _, _, _)) -> Option.map (fun v -> SSetField (fi, var fi "self", n, v, 0)) v)
            c.c_fields
      in
      let params = self_param info :: List.map (fun (n, s) -> Param (info, n, None, None, s)) k.Classes.header in
      let def_, gen = as_def info "__init__" params (parent @ sets @ [ SExprStmt (info, ETuple (info, [], 0), 0) ]) gen in
      (* Python's constructor answers nothing: the unit a Pyking body
         ends in is left out. *)
      let def_ =
        match def_ with
        | PyFunctionDef (di, n, ps, b) ->
            let b =
              List.filter_map
                (function
                  | PyReturn (_, PyTuple (_, [])) -> None
                  | PyReturn (ri, e) -> Some (PyExprStmt (ri, e))
                  | other -> Some other)
                b
            in
            PyFunctionDef (di, n, ps, if b = [] then [ PyExprStmt (di, PyVar (di, "None")) ] else b)
        | other -> other
      in
      (Some def_, gen)
  in
  let tops, init =
    match init with
    | Some d ->
        let top, inside = attached "__init__" d None in
        ([ top ], [ inside ])
    | None -> ([], [])
  in
  let tops, methods, gen =
    List.fold_left
      (fun (tops, out, gen) (MethodDecl (mi, name, params, _, body, override, _, _)) ->
        let name_py = attr name in
        let params = self_param mi :: List.map (fun (Param (pi, pn, pt, _, ps)) -> Param (pi, pn, pt, None, ps)) params in
        match body with
        | None ->
            let names = List.map (fun (Param (_, n, _, _, _)) -> public_py_name n) params in
            let top, inside =
              attached name_py (PyFunctionDef (mi, name_py, names, [ PyExprStmt (mi, PyVar (mi, "...")) ])) (Some "abstractmethod")
            in
            (tops @ [ top ], out @ [ inside ], { gen with abstracts = true })
        | Some body ->
            let def_, gen = as_def mi name_py params body gen in
            let top, inside = attached name_py def_ (if override then Some "override" else None) in
            (tops @ [ top ], out @ [ inside ], if override then { gen with overrides = true } else gen))
      (tops, [], gen) c.c_methods
  in
  let gen = if abstract_ then { gen with abstracts = true } else gen in
  ( tops,
    PyClassDef (info, lookup c.c_name scope, List.map public_py_name c.c_params, bases, class_attrs @ init @ methods),
    { gen with class_ctx = outer_ctx } )

(** A Pyking type as a Python annotation: quoted where it names a
    datatype of this module not declared yet and the host does not
    defer annotations. typ -> scope -> gen -> (string, gen) *)
and annotation t scope gen =
  let rec text t gen =
    match t with
    | TInt _ -> ("int", gen, false)
    | TFloat _ -> ("float", gen, false)
    | TString _ -> ("str", gen, false)
    | TBool _ -> ("bool", gen, false)
    | TList (_, e, _) ->
        let e, gen, f = text e gen in
        ("list[" ^ e ^ "]", gen, f)
    | TTuple (_, [], _) -> ("tuple[()]", gen, false)
    | TTuple (_, es, _) ->
        let parts, gen, f = many es gen in
        ("tuple[" ^ String.concat ", " parts ^ "]", gen, f)
    | TFunction (_, ps, r, _, _, _, _) ->
        let parts, gen, f1 = many ps gen in
        let r, gen, f2 = text r gen in
        ( "Callable[[" ^ String.concat ", " parts ^ "], " ^ r ^ "]",
          { gen with callables = true },
          f1 || f2 )
    | TVar (_, v, _, _) -> (public_py_name v, gen, false)
    | TForall (_, _, body, _) -> text body gen
    | TCon (_, _, [ element ], _) when Typesystem.array_element t <> None
                                        || (match t with TCon (_, "DynArray", _, _) -> true | _ -> false) ->
        (* An array, or a DynArray, is a list of a class of its own. *)
        let e, gen, f = text element gen in
        ("list[" ^ e ^ "]", gen, f)
    | TCon (_, ("Slice" | "Ptr"), _, _) ->
        (* A view is an object of the prelude's class, which a module
           handed one need not have. *)
        ("object", gen, false)
    | TCon (_, ("MutMap" | "Map"), [ k; v ], _) ->
        (* A MutMap or a Map is a dict of a class of its own. *)
        let k, gen, f1 = text k gen in
        let v, gen, f2 = text v gen in
        ("dict[" ^ k ^ ", " ^ v ^ "]", gen, f1 || f2)
    | TCon (_, canonical, args, _) ->
        let head, forward =
          match String.rindex_opt canonical '.' with
          | None -> (lookup canonical scope, not (StringSet.mem canonical gen.declared))
          | Some at -> (
              let module_ = String.sub canonical 0 at in
              let local = String.sub canonical (at + 1) (String.length canonical - at - 1) in
              match List.find_opt (fun (_, m) -> m = module_) gen.module_aliases with
              | Some (alias, _) -> (lookup alias scope ^ "." ^ public_py_name local, false)
              | None -> ("object", false))
        in
        if head = "object" || args = [] then (head, gen, forward)
        else
          let parts, gen, f = many args gen in
          (head ^ "[" ^ String.concat ", " parts ^ "]", gen, forward || f)
    | _ -> ("object", gen, false)
  and many ts gen =
    List.fold_left
      (fun (out, gen, f) t ->
        let x, gen, g = text t gen in
        (out @ [ x ], gen, f || g))
      ([], gen, false) ts
  in
  let written, gen, forward = text t gen in
  if forward && not gen.deferred then
    (pprint_py_expr (PyString (Lexer.{ file = ""; row1 = 1; col1 = 0; row2 = 1; col2 = 0 }, written)), gen)
  else (written, gen)

(** One case arm outside a binding.
    match_case -> scope -> gen -> (pymatchcase, gen) *)
and translate_case (MatchCase (info, pattern, guard, body, _)) scope gen =
  let py_pattern, arm_scope = translate_pattern pattern (block_scope scope) in
  let guard, gen = translate_guard guard arm_scope gen in
  let py_body, _, gen = translate_stmts body arm_scope gen in
  (match_case ?guard info py_pattern py_body, gen)

(** A case's guard, where it has one, in the scope its pattern bound.
    expr? -> scope -> gen -> (pyexpr?, gen) *)
and translate_guard guard scope gen =
  match guard with
  | None -> (None, gen)
  | Some g ->
      let py_g, gen = translate_expr g scope gen in
      (Some py_g, gen)

(** Translates a statement list whose last statement is in tail position
    (PYKING.md, "Tail position"; docs/target_python.md, "Tail
    position"). [stmt] -> scope -> gen -> ([pystmt], gen) *)
and translate_tail_block stmts scope gen =
  match stmts with
  | [] -> ([], gen)
  | stmts ->
      (* Over the whole block, including the last statement: a `def` in
         tail position is still visible to everything above it. *)
      let scope = declare_functions stmts scope in
      let count = List.length stmts in
      let front = List.filteri (fun i _ -> i < count - 1) stmts in
      let last = List.nth stmts (count - 1) in
      let body, tail_scope, gen = translate_stmts front scope gen in
      let tail, gen = translate_tail_stmt last tail_scope gen in
      (body @ tail, gen)

(** The last statement of a body in tail position, as a list of Python
    statements. stmt -> scope -> gen -> ([pystmt], gen) *)
and translate_tail_stmt s scope gen =
  match s with
  | SExprStmt (_, e, _) when yields_unit e scope ->
      let py_stmts, _, gen = translate_stmt s scope gen in
      (py_stmts, gen)
  | SExprStmt (info, e, _) ->
      let py_expr, gen = translate_expr e scope gen in
      ([ PyReturn (info, py_expr) ], gen)
  | SIf (_, _, _, None, _) ->
      (* An `if` with no `else` supplies unit whatever its one branch
         ends in (PYKING.md, "Type checking"): a path runs no branch at
         all, so there is no value the statement can be counted on for.
         Translated as an ordinary statement, so the function falls out
         of its end -- Python's own implicit None, i.e. unit. *)
      let py_stmts, _, gen = translate_stmt s scope gen in
      (py_stmts, gen)
  | SIf (info, cond, then_body, Some else_body, _) ->
      let py_cond, gen = translate_expr cond scope gen in
      let py_then, gen = translate_tail_block then_body (block_scope scope) gen in
      let py_else, gen = translate_tail_block else_body (block_scope scope) gen in
      ([ PyIf (info, py_cond, py_then, Some py_else) ], gen)
  | SMatch (info, subject, cases, _) ->
      let py_subject, gen = translate_expr subject scope gen in
      let py_cases, gen =
        List.fold_left
          (fun (out, gen) c ->
            let py_case, gen = translate_tail_case c scope gen in
            (out @ [ py_case ], gen))
          ([], gen) cases
      in
      ([ PyMatch (info, py_subject, py_cases) ], gen)
  | SLoop (info, _, _, _, _, _, _) ->
      (* A function ending in a loop returns what the loop produced: the
         accumulator it stopped with. *)
      let py_stmts, value, _, gen = translate_loop s scope gen in
      (py_stmts @ [ PyReturn (info, value) ], gen)
  | s ->
      let py_stmts, _, gen = translate_stmt s scope gen in
      (py_stmts, gen)

(** One case arm of a match in tail position.
    match_case -> scope -> gen -> (pymatchcase, gen) *)
and translate_tail_case (MatchCase (info, pattern, guard, body, _)) scope gen =
  let py_pattern, arm_scope = translate_pattern pattern (block_scope scope) in
  let guard, gen = translate_guard guard arm_scope gen in
  let py_body, gen = translate_tail_block body arm_scope gen in
  (match_case ?guard info py_pattern py_body, gen)

(** Translates a value-form if/match (docs/target_python.md,
    "Value-form if/match"): the same PyIf/PyMatch the statement form
    produces, with each branch's tail assigned to py_target.
    stmt -> pytarget -> scope -> gen -> (pystmt, gen) *)
and translate_value_stmt s py_target scope gen =
  match s with
  | SIf (info, cond, then_body, else_body, _) ->
      (* The parser guarantees `else_body` is not None here. *)
      let py_cond, gen = translate_expr cond scope gen in
      let py_then, gen = translate_value_block then_body py_target scope gen in
      let py_else, gen =
        translate_value_block
          (Option.value else_body ~default:[])
          py_target scope gen
      in
      (PyIf (info, py_cond, py_then, Some py_else), gen)
  | SMatch (info, subject, cases, _) ->
      let py_subject, gen = translate_expr subject scope gen in
      let py_cases, gen =
        List.fold_left
          (fun (out, gen) c ->
            let py_case, gen = translate_value_case c py_target scope gen in
            (out @ [ py_case ], gen))
          ([], gen) cases
      in
      (PyMatch (info, py_subject, py_cases), gen)
  | s -> (PyExprStmt (stmt_info s, PyTuple (stmt_info s, [])), gen)

(** Translates one branch of a value-form if/match.
    [stmt] -> pytarget -> scope -> gen -> ([pystmt], gen) *)
and translate_value_block stmts py_target scope gen =
  let branch_scope = declare_functions stmts (block_scope scope) in
  let count = List.length stmts in
  let front = List.filteri (fun i _ -> i < count - 1) stmts in
  let body, branch_scope, gen = translate_stmts front branch_scope gen in
  match List.nth stmts (count - 1) with
  | SExprStmt (info, e, _) ->
      let py_expr, gen = translate_expr e branch_scope gen in
      (body @ [ PyAssign (info, py_target, py_expr) ], gen)
  | (SIf _ | SMatch _) as nested ->
      let py_stmt, gen = translate_value_stmt nested py_target branch_scope gen in
      (body @ [ py_stmt ], gen)
  | last ->
      let py_stmts, _, gen = translate_stmt last branch_scope gen in
      (body @ py_stmts, gen)

(** One case arm of a value-form match.
    match_case -> pytarget -> scope -> gen -> (pymatchcase, gen) *)
and translate_value_case (MatchCase (info, pattern, guard, body, _)) py_target scope gen
    =
  let py_pattern, arm_scope = translate_pattern pattern (block_scope scope) in
  let guard, gen = translate_guard guard arm_scope gen in
  let py_body, gen = translate_value_block body py_target arm_scope gen in
  (match_case ?guard info py_pattern py_body, gen)

(** The assignment a `break x`/`continue x` makes before it jumps: x
    into the variable holding the loop's accumulator. Nothing for a bare
    one. expr option -> scope -> gen -> ([pystmt], gen) *)
and jump_value value scope gen =
  match (value, scope.accumulator) with
  | Some e, Some target ->
      let py_expr, gen = translate_expr e scope gen in
      ([ PyAssign (expr_info e, target, py_expr) ], gen)
  | _ -> ([], gen)

(** Translates a loop into Python's own `while True`/`for` over a
    mutable accumulator variable (docs/target_python.md, "loop"): the
    initializer becomes the variable's first value and every tail of the
    body assigns the next one, so the variable holds what the loop is
    worth however it stops -- a `break` is Python's own, and leaves this
    turn's value where it is. Answers the statements, the expression
    holding the loop's value afterwards, and the scope -- which is the
    caller's, since the accumulator belongs to the body.
    stmt -> scope -> gen -> ([pystmt], pyexpr, scope, gen) *)
and translate_loop s scope gen =
  match s with
  | SLoop (info, target, init, _, iterate, body, _) ->
      let body_scope = loop_scope scope in
      let setup, py_target, value, body_scope, gen =
        match (target, init) with
        | Some target, Some init ->
            (* The initializer is translated before the accumulator
               binds, so `loop x = x + 1:` reads the enclosing `x`,
               exactly as an `=` binding does. *)
            let py_init, gen = translate_expr init scope gen in
            let py_target, body_scope =
              translate_target ~rebinding:true target body_scope
            in
            ( [ PyAssign (info, py_target, py_init) ],
              Some py_target,
              target_as_expr py_target,
              { body_scope with accumulator = Some py_target },
              gen )
        | _ ->
            ( [],
              None,
              PyTuple (info, []),
              { body_scope with accumulator = None },
              gen )
      in
      (* The iteration clause decides which Python loop this is. A `for`
         binds its element in the body's scope, where Python's own `for`
         target lives too, so it renames like anything else when it
         shadows. *)
      let py_name, py_sequence, body_scope, gen =
        match iterate with
        | Some (ForIn (_, name_target, sequence, _)) ->
            let name = loop_name name_target in
            (* `for i in range(n)` iterates lazily, as Python's own
               does: only a range used as a *value* is materialised into
               the list its type says it is. *)
            let py_sequence, gen =
              if is_builtin_range sequence scope then lazy_range sequence scope gen
              else translate_expr sequence scope gen
            in
            let py_sequence, gen = walked sequence py_sequence gen in
            let py_name, body_scope = bind name body_scope in
            (Some py_name, Some py_sequence, body_scope, gen)
        | _ -> (None, None, body_scope, gen)
      in
      let py_body, gen = translate_loop_block body py_target body_scope gen in
      let loop, gen =
        match iterate with
        | Some (ForIn _) ->
            ( PyFor
                (info, Option.get py_name, Option.get py_sequence, py_body, None),
              gen )
        | Some (WhileTest (_, condition, _)) ->
            let py_condition, gen = translate_expr condition body_scope gen in
            (PyWhile (info, py_condition, py_body, None), gen)
        | None -> (PyWhile (info, PyBool (info, true), py_body, None), gen)
      in
      (setup @ [ loop ], value, scope, gen)
  | s -> ([], PyTuple (stmt_info s, []), scope, gen)

(** Translates a loop body: whatever a path ends in is the next turn's
    accumulator, so every tail becomes an assignment to py_target --
    except a `break`/`continue`, which has already said what happens
    next. py_target is None for a loop carrying nothing, where the
    body's value is simply discarded.
    [stmt] -> pytarget option -> scope -> gen -> ([pystmt], gen) *)
and translate_loop_block stmts py_target scope gen =
  let scope = declare_functions stmts scope in
  match stmts with
  | [] -> ([], gen)
  | stmts ->
      let count = List.length stmts in
      let front = List.filteri (fun i _ -> i < count - 1) stmts in
      let body, scope, gen = translate_stmts front scope gen in
      let tail, gen =
        translate_loop_tail (List.nth stmts (count - 1)) py_target scope gen
      in
      (body @ tail, gen)

(** The last statement of a loop body, or of one branch of one.
    stmt -> pytarget option -> scope -> gen -> ([pystmt], gen) *)
and translate_loop_tail s py_target scope gen =
  match py_target with
  | None ->
      let py_stmts, _, gen = translate_stmt s scope gen in
      (py_stmts, gen)
  | Some target -> (
      match s with
      | SExprStmt (info, e, _) ->
          let py_expr, gen = translate_expr e scope gen in
          ([ PyAssign (info, target, py_expr) ], gen)
      | SIf (info, cond, then_body, else_body, _) ->
          let py_cond, gen = translate_expr cond scope gen in
          let py_then, gen =
            translate_loop_block then_body py_target (block_scope scope) gen
          in
          let py_else, gen =
            match else_body with
            | None ->
                (* A path that runs no branch produces nothing, and
                   nothing is unit -- what PYKING.md's tail-position
                   table says of every statement that yields no value,
                   and what interpreter.ml does with one. *)
                ([ PyAssign (info, target, PyTuple (info, [])) ], gen)
            | Some else_body ->
                translate_loop_block else_body py_target (block_scope scope) gen
          in
          ([ PyIf (info, py_cond, py_then, Some py_else) ], gen)
      | SMatch (info, subject, cases, _) ->
          let py_subject, gen = translate_expr subject scope gen in
          let py_cases, gen =
            List.fold_left
              (fun (out, gen) c ->
                let py_case, gen = translate_loop_case c py_target scope gen in
                (out @ [ py_case ], gen))
              ([], gen) cases
          in
          ([ PyMatch (info, py_subject, py_cases) ], gen)
      (* Each of these says by itself what happens next: two leave the
         loop, one leaves the whole function. *)
      | SBreak _ | SContinue _ | SReturn _ | SReturnStmt _ ->
          let py_stmts, _, gen = translate_stmt s scope gen in
          (py_stmts, gen)
      | s ->
          (* Anything else supplies unit, so that is the accumulator the
             next turn gets. *)
          let py_stmts, _, gen = translate_stmt s scope gen in
          ( py_stmts
            @ [ PyAssign (stmt_info s, target, PyTuple (stmt_info s, [])) ],
            gen ))

(** One case arm of a match at the tail of a loop body.
    match_case -> pytarget option -> scope -> gen -> (pymatchcase, gen) *)
and translate_loop_case (MatchCase (info, pattern, guard, body, _)) py_target scope gen
    =
  let py_pattern, arm_scope = translate_pattern pattern (block_scope scope) in
  let guard, gen = translate_guard guard arm_scope gen in
  let py_body, gen = translate_loop_block body py_target arm_scope gen in
  (match_case ?guard info py_pattern py_body, gen)

(** Translates a full program: every helper synthesized along the way is
    prepended. `tmap` is the checker's symbol -> type table, which is
    what decides how a print argument is formatted.
    [stmt] -> typ IntMap.t -> pyprogram *)
let translate_program ?(external_fields = []) ?(externals = []) ?(own = "")
    ?(target = Targets.default) ?(sigmaps = []) stmts tmap =
  let classes, tmap = Classes.program stmts tmap sigmaps in
  foreign_classes :=
    Classes.SMap.fold
      (fun name _ out -> if Classes.is_foreign name then match Classes.reached stmts name with Some r -> (name, r) :: out | None -> out else out)
      classes [];
  let used =
    StringSet.union (collect_identifiers stmts) (import_identifiers stmts)
  in
  (* Whether this module has a Float at all decides whether any of the
     Float formatting is emitted, so a program without one is compiled
     to exactly what it was compiled to before. *)
  let module_floats =
    IntMap.exists (fun _ type_ -> holds_float type_) tmap
  in
  (* Both halves are found together, so the two names always agree about
     which suffix they took. *)
  let float_name =
    let rec go n =
      let suffix = if n = 0 then "" else string_of_int n in
      if
        StringSet.mem ("__pyk_float" ^ suffix) used
        || StringSet.mem ("__pyk_fdiv" ^ suffix) used
      then go (n + 1)
      else "__pyk_float" ^ suffix
    in
    go 0
  in
  let gen =
    {
      used;
      types = tmap;
      comp_counter = 0;
      turn_counter = 0;
      write_counter = 0;
      pending = [];
      format_helper = None;
      format_def = None;
      floats = module_floats;
      float_name = float_name;
      divide_def = None;
      import_def = None;
      conversions = [];
      external_fields;
      externals;
      deferred = Targets.version target <> "12";
      dataclasses = false;
      callables = false;
      declared = StringSet.empty;
      boxed =
        StringSet.union
          (Walk.fold_stmts
             (fun found node ->
               match node with
               | Walk.NExpr (EAddr (_, EVar (_, name, _), _)) -> StringSet.add name found
               | _ -> found)
             StringSet.empty stmts)
          (loop_vars_captured stmts);
      own_module = own;
      own_external =
        Option.value (List.assoc_opt own external_fields) ~default:[];
      module_aliases =
        List.filter_map
          (function
            | SImport (_, module_, local, false, _, _) -> Some (local, module_)
            | _ -> None)
          stmts;
      classes;
      class_ctx = None;
      abstracts = false;
      overrides = false;
    }
  in
  let translated, _, gen =
    translate_stmts stmts
      {
        empty_scope with
        captured = captured_names stmts StringSet.empty;
      }
      gen
  in
  let prelude =
    List.filter_map (fun d -> d)
      [ gen.import_def; gen.divide_def; gen.format_def ]
  in
  (* The implementation of this module's own declaration half, imported
     so that a name declared here can be called here. *)
  let own_import =
    if gen.own_external = [] then []
    else [ PyImport (Lexer.{ file = ""; row1 = 1; col1 = 0; row2 = 1; col2 = 0 },
                     gen.own_module ^ "_external", None) ]
  in
  let at = Lexer.{ file = ""; row1 = 1; col1 = 0; row2 = 1; col2 = 0 } in
  let datatype_imports =
    (if gen.dataclasses then [ PyFromImport (at, "dataclasses", [ ("dataclass", "dataclass") ]) ]
     else [])
    @ (if gen.callables then [ PyFromImport (at, "collections.abc", [ ("Callable", "Callable") ]) ]
       else [])
    @ (if gen.abstracts then [ PyFromImport (at, "abc", [ ("ABC", "ABC"); ("abstractmethod", "abstractmethod") ]) ]
       else [])
    @ if gen.overrides then [ PyFromImport (at, "typing", [ ("override", "override") ]) ] else []
  in
  (* A class is written after the classes it names, which Python needs
     to exist when its own statement runs. *)
  let pending =
    let order = Classes.ordered gen.classes stmts in
    let classes, rest = List.partition (function PyClassDef _ -> true | _ -> false) gen.pending in
    let rank = function
      | PyClassDef (_, n, _, _, _) ->
          let rec find k = function [] -> k | x :: more -> if x = n then k else find (k + 1) more in
          find 0 order
      | _ -> 0
    in
    rest @ List.stable_sort (fun a b -> compare (rank a) (rank b)) classes
  in
  {
    imports = datatype_imports;
    prelude;
    formats = gen.format_def <> None;
    floats = gen.floats;
    float_helper = gen.float_name;
    format_helper = Option.value gen.format_helper ~default:"__pyk_str";
    conversions = gen.conversions;
    stmts =
      (* A class names another module's class it extends when its own
         statement runs, so the imports go before the classes. *)
      (let imports, rest =
         if List.exists (function PyClassDef _ -> true | _ -> false) pending then
           List.partition (function PyImport _ | PyFromImport _ -> true | _ -> false) translated
         else ([], translated)
       in
       own_import @ imports @ pending @ rest);
  }
