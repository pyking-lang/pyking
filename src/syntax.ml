(** The Pyking AST: one constructor per node kind, plus a pretty printer
    that prints it back out as Pyking source. Every stage after parsing
    (analyses, type checker) consumes exactly this. See
    docs/architecture.md.

    Every node carries the source span it was parsed from and its symbol
    (0 until analyses.symbolize hands one out), in that order: the info
    first and the sym last.

    Data structures:
      expr, typ, pattern, comp_clause, assign_target, stmt -- the six
        alternatives-types of the AST.
      param, list_rest, loop_iter, match_case -- the nodes with one
        constructor each.
      config -- what the printers show: symbols, the checker's types.

    Functions:
      pprint_program stmts symbols tmap -- the whole program as source;
        the only entry point callers use.
      pprint_expr / pprint_stmt / pprint_type / pprint_pattern /
        pprint_param / pprint_target -- print one node of that kind.
      expr_info / stmt_info / ... -- the span a node carries.
      expr_sym / stmt_sym / ... -- the symbol a node carries.
      set_expr_info / set_type_info / set_pattern_info /
        set_target_info -- one node with its span replaced. *)

open Lexer

(* --- the AST --- *)

type expr =
  | EInt of info * int * int
  | EFloat of info * float * int
  | EString of info * string * int
  | EChar of info * int * int (* 'a': one code point *)
  | EBool of info * bool * int (* 'true' / 'false' *)
  | EVar of info * string * int
  | EAdd of info * expr * expr * int (* left + right *)
  | ESub of info * expr * expr * int (* left - right *)
  | EMul of info * expr * expr * int (* left * right *)
  | EDiv of info * expr * expr * int (* left / right *)
  | ENeg of info * expr * int (* -operand (unary minus) *)
  | EConcat of info * expr * expr * int
      (* left + right, where the two are strings or lists: the checker
         decides that, and elaborate.ml turns such an EAdd into this *)
  | ELessThan of info * expr * expr * int (* left < right *)
  | ELessThanEq of info * expr * expr * int (* left <= right *)
  | EGreatThan of info * expr * expr * int (* left > right *)
  | EGreatThanEq of info * expr * expr * int (* left >= right *)
  | EEq of info * expr * expr * int (* left == right *)
  | EBinary of info * binop * expr * expr * int
      (* left op right, for every other binary operator *)
  | EUnary of info * unop * expr * int (* op operand: not, !, ~ *)
  | EIndex of info * expr * expr * int (* list[index] *)
  | EAddr of info * expr * int
      (* &place -- a pointer to a `var`, an array's or a view's element, a
         mutable struct's field, or what a pointer points at (PYKING.md,
         "Pointers") *)
  | EDeref of info * expr * int (* *p -- what a pointer points at, now *)
  | ESlice of info * expr * expr option * expr option * int
      (* seq[low:high] -- a copy of the elements from low up to high of a
         list, a String, an array, a DynArray or a view; an omitted bound is
         the start or the end (PYKING.md, "Slices") *)
  | ECall of info * expr * (string option * expr) list * int
      (* func(args...). Each argument carries the parameter name it was
         written with, where one was: `f(x, n = 1)`. Desugar_args
         removes every name, so nothing after it sees a Some. *)
  | EList of info * expr list * int (* [elements...] *)
  | ETuple of info * expr list * int (* (e1, e2, ...); () is Unit *)
  | EIf of info * expr * expr * expr * int (* if cond then a else b *)
  | EQualified of info * string * string * int
      (* module.name -- a public name of an imported module, reached
         through the name that module was imported under (its own, or an
         `as` alias). *)
  | EListComp of info * expr * comp_clause list * int
      (* [expr for pattern in seq {for ... | if ...}] *)
  | ELambda of info * param list * expr * int
      (* lam (x, y). expr -- one parameter with no type needs no
         parentheses. The body is one expression; nothing here holds
         statements. *)
  | ELet of info * assign_target * typ option * expr * expr * int
      (* let target[: type] = value in body. Desugar_args.ml also makes
         them, for a call whose named arguments are not in parameter
         order. *)
  | EConstruct of info * string option * string * (string option * expr) list
                  * int
      (* [module.]Name(args...) / [module.]Name -- a datatype's
         constructor applied to its fields, named where the source named
         them. The option is the module the constructor is reached
         through. Desugar_args puts every field in its position, named
         by the field's own name where it has one. *)
  | EField of info * expr * string * int (* expr.name -- a named field *)
  | EMethod of info * expr * string * (string option * expr) list * int
      (* obj.name(args) -- a method called on an object (PYKING.md,
         "Classes and interfaces"). The parser and the checker see an
         ECall of an EField; elaborate.ml makes this node once the
         checker has found the method, with every argument in its
         position. *)
  | ESuper of info * string * string * (string option * expr) list * int
      (* super.name(args) -- the implementation the class inherited,
         called on self. The first string is the class or interface
         whose body runs: "" as parsed, filled in by elaborate.ml. *)
  | EUpcast of info * expr * typ * int
      (* expr's object seen as one of its supertypes: a class its class
         extends or an interface it implements. Never written: made by
         elaborate.ml where the checker found one, and printed as expr
         alone. *)
  | ETry of info * expr * int
      (* expr? -- an Option's or a Result's value, or the enclosing
         function returns its `None` or its `Error` (PYKING.md, "The `?`
         and `??` operators"). The checker types it; lower_try.ml makes
         it a value-form `match` before elaborate.ml, so no backend sees
         one. *)
  | ECoalesce of info * expr * expr * int
      (* left ?? right -- an Option's or a Result's value, or `right`,
         worked out only where there is none. Removed by lower_try.ml as
         ETry is. *)

(* The binary operators beside the arithmetic and comparison ones above.
   `and`, `or` and `not` keep how they were written, so `-t pyking`
   prints a program back in its own spelling: the words, or `&&`, `||`
   and `!`. On two Ints the words are bitwise, and elaborate.ml turns
   such a BAnd into the BBitAnd it computes, spelled Word. `xor` on two
   Bools becomes the BBoolXor it computes, still printed `xor`. *)
and binop =
  | BMod (* % *)
  | BPow (* ^ *)
  | BNeq (* != *)
  | BAnd of spelling (* and / && on Bools: short-circuit *)
  | BOr of spelling (* or / || on Bools: short-circuit *)
  | BBitAnd of spelling (* & ; `and` on Ints where Word *)
  | BBitOr of spelling (* | ; `or` on Ints where Word *)
  | BXor (* xor on Ints *)
  | BBoolXor (* xor on Bools: true where exactly one is *)
  | BShiftLeft (* << *)
  | BShiftRight (* >> *)

and unop =
  | UNot of spelling (* not / ! on a Bool *)
  | UBitNot of spelling (* ~ ; `not` on an Int where Word *)

and spelling = Word | Symbol

and typ =
  | TInt of info * int (* Int *)
  | TFloat of info * int (* Float *)
  | TString of info * int (* String *)
  | TChar of info * int (* Char *)
  | TBool of info * int (* Bool *)
  | TList of info * typ * int (* [element] *)
  | TTuple of info * typ list * int (* (e1, e2, ...); zero elements is () *)
  | TUnknown of info * int
      (* ?  -- a type nothing has decided yet. Never written in source. *)
  | TBuiltin of info * string * int
      (* the type of a name denoting a host operation: print, range,
         string, len. Never written in source, never printed. *)
  | TFunction of info * typ list * typ * int * int * stmt option
                 * implicit_param list
      (* (T1, T2, ..., implicit n: T) -> T. The middle two fields are
         the type checker's alone: the symbol of the definition whose
         body is still to be checked, and that definition. Nothing in
         the source produces them and no printer shows them. The last is
         the implicit parameters, which are trailing and are part of the
         type by name as well as by type (PYKING.md, "Implicits"). *)
  | TVar of info * string * int * bool
      (* a lowercase name: a type the caller chooses. The flag is
         `rigid`: false for a variable the checker made rather than the
         source. A symbol of -1 marks an enclosing definition's
         variable in the type of a definition written inside it, which
         prints as `?`. *)
  | TForall of info * string list * typ * int (* all a b. body *)
  | TCon of info * string * typ list * int
      (* Name / Name(T1, ...) / module.Name(...) -- a datatype applied
         to its parameters. In a type the checker made, the name is the
         canonical one: bare for a datatype of the module being checked,
         `module.Name` for one declared in another module. *)
  | TData of info * datatype * int
      (* what a module's signature says about a datatype it exports.
         Never written in source, never printed. *)
  | TClass of info * class_info * int
      (* what a module's signature says about a class or an interface it
         exports, every type in it named as another module names it.
         Never written in source, never printed. *)

and datatype = Datatype of string * string list * (string * (string option * typ) list) list * bool
(* a datatype as another module sees it: its canonical name, its
   parameters, each constructor with its fields (the name, where the
   field has one, and the type), and whether it is a `mutable struct`, whose
   fields are written in place. *)

and implicit_param = IParam of string * typ

(* What the checker knows of one class or interface (PYKING.md, "Classes
   and interfaces"): every type in it written in terms of the class's own
   parameters, which are rigid. A module exports it whole, as a TClass,
   so another module may use, implement and extend the class. *)
and class_info = {
  cl_name : string;
  cl_kind : class_kind;
  cl_params : string list;
  cl_parent : (string * typ list) option; (* the parent class, at its arguments *)
  cl_interfaces : (string * typ list) list; (* the interfaces named in the header *)
  cl_header : (string * typ) list; (* what the constructor takes *)
  cl_fields : field_info list; (* the fields it declares itself *)
  cl_methods : method_info list; (* the methods it declares itself *)
  cl_info : info;
}

and field_info = { fd_name : string; fd_type : typ; fd_var : bool; fd_private : bool; fd_info : info }

and method_info = {
  md_name : string;
  md_params : (string * typ * expr option) list; (* each with its default, where it has one *)
  md_return : typ;
  md_abstract : bool; (* no body: an abstract method, or an interface's signature *)
  md_private : bool;
  md_override : bool;
  md_info : info;
}

(* A class, an abstract class or an interface (PYKING.md, "Classes and
   interfaces"). *)
and class_kind = ClassPlain | ClassAbstract | ClassInterface

(* `[public] [abstract] class Name(header) [extends P(args)] [implements
   I, J]:` and its members, or `[public] interface Name(params) [extends
   I, J]:`. An interface's `extends` is its `implements` here. *)
and class_decl = {
  c_name : string;
  c_kind : class_kind;
  c_params : string list; (* its type parameters *)
  c_header : member_field list; (* the constructor's parameters, each a field *)
  c_extends : class_ref option; (* the one parent class, with its constructor's arguments *)
  c_implements : class_ref list; (* the interfaces, with no arguments *)
  c_fields : member_field list; (* the fields declared in the body *)
  c_methods : method_decl list;
  c_public : bool;
}

(* [module.]Name(T1, ...)(args) -- a supertype named in a class header:
   its type arguments and, for the parent class, its constructor's
   arguments. Desugar_args puts each argument in its position. *)
and class_ref = ClassRef of info * string option * string * typ list * (string option * expr) list * int

(* [private] [var] name: Type [= default] -- a field. A header field's
   default is a constructor default, removed by desugar_args; a body
   field's is its initial value, which every body field has. *)
and member_field = MemberField of info * string * typ option * expr option * bool * bool * int
(* info, name, type, default or initial value, `var`, `private`, sym *)

(* [private] [override] [abstract] def name(self, params) [-> T]: body.
   The parameters leave out `self`. The body is None for an abstract
   method and an interface's signature. A parameter's default is kept
   (as the call to the def desugar_args made of it, or the literal):
   elaborate.ml fills it in where a call leaves it out. *)
and method_decl = MethodDecl of info * string * param list * typ option * stmt list option * bool * bool * int
(* info, name, params, return type, body, `override`, `private`, sym *)
(* `implicit name: type`, in a function type. It carries no info and no
   sym: it is part of a type, and a type is synthesized. *)

and pattern =
  | PInt of info * int * int (* case 0: *)
  | PString of info * string * int (* case "foo": *)
  | PChar of info * int * int (* case 'a': *)
  | PBool of info * bool * int (* case true: / case false: *)
  | PWildcard of info * int (* case _: *)
  | PCapture of info * string * int (* case name: *)
  | PTuple of info * pattern list * int (* case (p1, p2, ...): *)
  | PList of info * pattern list * list_rest option * pattern list * int
      (* case [p1, ..., pk]: at most one rest marker, prefix/suffix
         split around it. *)
  | PText of info * string * string option * string * int
      (* case "ab" ++ rest ++ "z": prefix, the name the middle binds to
         (None where it is discarded), suffix. *)
  | PConstructor of info * string option * string * pattern list
                    * (string * pattern) list * int
      (* case [module.]Name(p1, ..., field = p): positional patterns,
         then named ones. Desugar_args puts every field in its position,
         `_` where none was written, so nothing after it sees a named
         one. *)
  | POr of info * pattern list * int (* case p1 | p2 | ...: *)
  | PAs of info * pattern * string * int (* case p as name: *)
  | PTyped of info * string * typ * int
      (* case name: Class: -- an object of that class or interface (or
         of a class below it), bound to the name at that type *)

and list_rest = ListRest of info * string option * int
(* the `..` / `..name` rest marker inside a PList *)

and comp_clause =
  | CompFor of info * pattern * expr * int (* for pattern in sequence *)
  | CompIf of info * expr * int (* if condition *)

and assign_target =
  | TargetName of info * string * int (* name *)
  | TargetTuple of info * assign_target list * int (* (t1, t2, ...) *)

and param = Param of info * string * typ option * expr option * int
(* name[: type][= default]. Desugar_args removes every default, so
   nothing after it sees a Some. *)

and constructor = Constructor of info * string * field list * int
(* Name(field, ...) -- one alternative of a datatype *)

and field = Field of info * string option * typ option * expr option * int
(* Type / name: Type / name = default / name: Type = default -- a field
   of a constructor. A field written with a literal default and no type
   has the literal's type; one with any other default and no type has
   None, and the type checker takes its type from the default.
   Desugar_args removes every default. *)

and loop_iter =
  | ForIn of info * assign_target * expr * int
      (* for name in sequence, or for (a, b) in sequence *)
  | WhileTest of info * expr * int (* while condition *)

and match_case = MatchCase of info * pattern * expr option * stmt list * int
(* case pattern [if guard]: body *)

and stmt =
  | SLet of info * assign_target * expr * typ option * int * bool * bool
      (* [public] [implicit] target[: type] = expr. The type is the
         binding's as the *source* wrote it; the checker records what it
         inferred in its own table instead. The flags are `public` (the
         module exports this name) and `implicit` (an implicit argument
         may be resolved to it). *)
  | SLetStmt of info * assign_target * stmt * typ option * int * bool
      (* target = <if/match statement in value form> *)
  | SVar of info * string * expr * typ option * int (* var name[: type] = expr *)
  | SMutate of info * string * expr * int (* name := expr *)
  | SSetIndex of info * expr * expr * expr * int
      (* owner[index] := value -- an element of an array written. The
         owner and the index are worked out, the index checked, then the
         value, and the element of the owner first worked out is written
         (PYKING.md, "Arrays"). *)
  | SSetDeref of info * expr * expr * int
      (* *p := value -- what a pointer points at, written. The pointer is
         worked out, then the value, and the place the pointer was is
         written (PYKING.md, "Pointers"). *)
  | SSetField of info * expr * string * expr * int
      (* owner.field := value -- a field of a `mutable struct` written. The
         owner is worked out, then the value, and the field of the owner
         first worked out is written (PYKING.md, "Mutable structs"). *)
  | SMutateTuple of info * assign_target * expr * int
      (* a, (b, c) := expr -- several `var`s written at once. Desugar_args
         rewrites it into an `=` binding of the parts and one `:=` per
         name, so nothing after it sees one. *)
  | SReturn of info * expr * int (* return expr *)
  | SReturnStmt of info * stmt * int
      (* return <if/match statement in value form> *)
  | SExprStmt of info * expr * int (* expr used as a statement *)
  | SLoop of
      info
      * assign_target option
      * expr option
      * typ option
      * loop_iter option
      * stmt list
      * int
      (* [loop target[: type] = init] [for n in e | while c] : body.
         Every loop in the language is this one node with different
         halves written. *)
  | SBreak of info * expr option * int
      (* break [value]: the value is what the loop is worth *)
  | SContinue of info * expr option * int
      (* continue [value]: the value is the next turn's accumulator *)
  | SIf of info * expr * stmt list * stmt list option * int
      (* if cond: then_body [else: else_body] *)
  | SFunctionDef of
      info
      * string
      * param list
      * stmt list
      * typ option
      * int
      * bool
      * param list
      * bool
      (* [public] [implicit] def name(params... [, implicit n: T]...)
         [-> return_type]: body. The last two fields are the implicit
         parameters, which are trailing, and whether the definition is
         itself implicit. *)
  | SFunctionSig of info * string * typ * int * bool
      (* [public] def name : type -- a def's type on a line of its own *)
  | SMatch of info * expr * match_case list * int
      (* match subject: case pattern: body ... *)
  | SDatatype of info * string * string list * constructor list * int * bool * bool
      (* [public] datatype Name(a, b): one constructor per line. The
         flags are `public`, and whether it is a `mutable struct`. *)
  | SClass of info * class_decl * int
      (* a class, an abstract class or an interface *)
  | SImport of info * string * string * bool * (string * string) list * int
      (* import module [as name] / from module import field [as name].
         The fields are the module's own name for each thing taken and
         the name it is known by here; for the plain form the list is
         what a qualified name reaches, filled in by the module
         system. *)

(* --- the span and the symbol each node carries --- *)

(** The label an argument written `..e` carries in a constructor's
    argument list. Desugar_args removes every one. String *)
let spread_label = ".."

(** The source span of one expression. expr -> info *)
let expr_info e =
  match e with
  | EInt (i, _, _) -> i
  | EFloat (i, _, _) -> i
  | EString (i, _, _) -> i
  | EChar (i, _, _) -> i
  | EBool (i, _, _) -> i
  | EVar (i, _, _) -> i
  | EAdd (i, _, _, _) -> i
  | ESub (i, _, _, _) -> i
  | EMul (i, _, _, _) -> i
  | EDiv (i, _, _, _) -> i
  | ENeg (i, _, _) -> i
  | EConcat (i, _, _, _) -> i
  | ELessThan (i, _, _, _) -> i
  | ELessThanEq (i, _, _, _) -> i
  | EGreatThan (i, _, _, _) -> i
  | EGreatThanEq (i, _, _, _) -> i
  | EEq (i, _, _, _) -> i
  | EBinary (i, _, _, _, _) -> i
  | EUnary (i, _, _, _) -> i
  | EIndex (i, _, _, _) -> i
  | ESlice (i, _, _, _, _) -> i
  | EAddr (i, _, _) | EDeref (i, _, _) -> i
  | ECall (i, _, _, _) -> i
  | EList (i, _, _) -> i
  | ETuple (i, _, _) -> i
  | EIf (i, _, _, _, _) -> i
  | EListComp (i, _, _, _) -> i
  | ELambda (i, _, _, _) -> i
  | ELet (i, _, _, _, _, _) -> i
  | EQualified (i, _, _, _) -> i
  | EConstruct (i, _, _, _, _) -> i
  | EField (i, _, _, _) -> i
  | EMethod (i, _, _, _, _) -> i
  | ESuper (i, _, _, _, _) -> i
  | EUpcast (i, _, _, _) -> i
  | ETry (i, _, _) -> i
  | ECoalesce (i, _, _, _) -> i

(** The symbol of one expression. expr -> int *)
let expr_sym e =
  match e with
  | EInt (_, _, s) -> s
  | EFloat (_, _, s) -> s
  | EString (_, _, s) -> s
  | EChar (_, _, s) -> s
  | EBool (_, _, s) -> s
  | EVar (_, _, s) -> s
  | EAdd (_, _, _, s) -> s
  | ESub (_, _, _, s) -> s
  | EMul (_, _, _, s) -> s
  | EDiv (_, _, _, s) -> s
  | ENeg (_, _, s) -> s
  | EConcat (_, _, _, s) -> s
  | ELessThan (_, _, _, s) -> s
  | ELessThanEq (_, _, _, s) -> s
  | EGreatThan (_, _, _, s) -> s
  | EGreatThanEq (_, _, _, s) -> s
  | EEq (_, _, _, s) -> s
  | EBinary (_, _, _, _, s) -> s
  | EUnary (_, _, _, s) -> s
  | EIndex (_, _, _, s) -> s
  | ESlice (_, _, _, _, s) -> s
  | EAddr (_, _, s) | EDeref (_, _, s) -> s
  | ECall (_, _, _, s) -> s
  | EList (_, _, s) -> s
  | ETuple (_, _, s) -> s
  | EIf (_, _, _, _, s) -> s
  | EListComp (_, _, _, s) -> s
  | ELambda (_, _, _, s) -> s
  | ELet (_, _, _, _, _, s) -> s
  | EQualified (_, _, _, s) -> s
  | EConstruct (_, _, _, _, s) -> s
  | EField (_, _, _, s) -> s
  | EMethod (_, _, _, _, s) -> s
  | ESuper (_, _, _, _, s) -> s
  | EUpcast (_, _, _, s) -> s
  | ETry (_, _, s) -> s
  | ECoalesce (_, _, _, s) -> s

(** The source span of one type. typ -> info *)
let type_info t =
  match t with
  | TInt (i, _) -> i
  | TFloat (i, _) -> i
  | TString (i, _) -> i
  | TChar (i, _) -> i
  | TBool (i, _) -> i
  | TList (i, _, _) -> i
  | TTuple (i, _, _) -> i
  | TUnknown (i, _) -> i
  | TBuiltin (i, _, _) -> i
  | TFunction (i, _, _, _, _, _, _) -> i
  | TVar (i, _, _, _) -> i
  | TForall (i, _, _, _) -> i
  | TCon (i, _, _, _) -> i
  | TData (i, _, _) -> i
  | TClass (i, _, _) -> i

(** The symbol of one type. typ -> int *)
let type_sym t =
  match t with
  | TInt (_, s) -> s
  | TFloat (_, s) -> s
  | TString (_, s) -> s
  | TChar (_, s) -> s
  | TBool (_, s) -> s
  | TList (_, _, s) -> s
  | TTuple (_, _, s) -> s
  | TUnknown (_, s) -> s
  | TBuiltin (_, _, s) -> s
  | TFunction (_, _, _, s, _, _, _) -> s
  | TVar (_, _, s, _) -> s
  | TForall (_, _, _, s) -> s
  | TCon (_, _, _, s) -> s
  | TData (_, _, s) -> s
  | TClass (_, _, s) -> s

(** The source span of one pattern. pattern -> info *)
let pattern_info p =
  match p with
  | PInt (i, _, _) -> i
  | PString (i, _, _) -> i
  | PChar (i, _, _) -> i
  | PBool (i, _, _) -> i
  | PWildcard (i, _) -> i
  | PCapture (i, _, _) -> i
  | PTuple (i, _, _) -> i
  | PList (i, _, _, _, _) -> i
  | PText (i, _, _, _, _) -> i
  | PConstructor (i, _, _, _, _, _) -> i
  | POr (i, _, _) -> i
  | PAs (i, _, _, _) -> i
  | PTyped (i, _, _, _) -> i

(** The symbol of one pattern. pattern -> int *)
let pattern_sym p =
  match p with
  | PInt (_, _, s) -> s
  | PString (_, _, s) -> s
  | PChar (_, _, s) -> s
  | PBool (_, _, s) -> s
  | PWildcard (_, s) -> s
  | PCapture (_, _, s) -> s
  | PTuple (_, _, s) -> s
  | PList (_, _, _, _, s) -> s
  | PText (_, _, _, _, s) -> s
  | PConstructor (_, _, _, _, _, s) -> s
  | POr (_, _, s) -> s
  | PAs (_, _, _, s) -> s
  | PTyped (_, _, _, s) -> s

(** The source span of one list-pattern rest marker. list_rest -> info *)
let rest_info (ListRest (i, _, _)) = i

(** The name a list-pattern rest marker binds, if any.
    list_rest -> string option *)
let rest_name (ListRest (_, name, _)) = name

(** The symbol of one comprehension clause. comp_clause -> int *)
let comp_sym c =
  match c with CompFor (_, _, _, s) -> s | CompIf (_, _, s) -> s

(** The source span of one assignment target. assign_target -> info *)
let target_info t =
  match t with TargetName (i, _, _) -> i | TargetTuple (i, _, _) -> i

(** The symbol of one assignment target. assign_target -> int *)
let target_sym t =
  match t with TargetName (_, _, s) -> s | TargetTuple (_, _, s) -> s

(** The expressions of a call's arguments, dropping any parameter names
    the caller wrote. After Desugar_args there are none.
    [(String?, expr)] -> [expr] *)
let arg_exprs args = List.map snd args

(** A call's arguments with no parameter name written on any of them.
    [expr] -> [(String?, expr)] *)
let plain_args args = List.map (fun e -> (None, e)) args

(** The source span of one parameter. param -> info *)
let param_info (Param (i, _, _, _, _)) = i

(** The symbol of one parameter. param -> int *)
let param_sym (Param (_, _, _, _, s)) = s

(** The source span of one loop iteration clause. loop_iter -> info *)
let loop_iter_info it =
  match it with ForIn (i, _, _, _) -> i | WhileTest (i, _, _) -> i

(** The source span of one case clause. match_case -> info *)
let case_info (MatchCase (i, _, _, _, _)) = i

(** The pattern of one case clause. match_case -> pattern *)
let case_pattern (MatchCase (_, p, _, _, _)) = p

(** The guard of one case clause, where it has one.
    match_case -> expr option *)
let case_guard (MatchCase (_, _, g, _, _)) = g

(** The body of one case clause. match_case -> [stmt] *)
let case_body (MatchCase (_, _, _, b, _)) = b

(** The name Elaborate gives the element a `for (a, b) in xs` walks,
    which it then takes apart at the top of the body; `sym` is the
    target's symbol, which no other loop shares. int -> string *)
let for_element_name sym = Printf.sprintf "__for_element_%d__" sym

(** The one name a `for` binds once Elaborate has lowered a tuple
    target, which is all a backend or the interpreter is given.
    assign_target -> string *)
let loop_name target =
  match target with
  | TargetName (_, name, _) -> name
  | TargetTuple _ -> invalid_arg "loop_name: a tuple target Elaborate did not lower"

(** The name Elaborate gives part `j` of the tuple `a[k]` takes apart,
    `sym` being the index expression's symbol, which no other has.
    int -> int -> string *)
let tuple_part_name sym j = Printf.sprintf "__part_%d_%d__" sym j

(** Whether a name is one tuple_part_name made. string -> bool *)
let is_tuple_part_name name =
  let prefix = "__part_" in
  String.length name > String.length prefix
  && String.sub name 0 (String.length prefix) = prefix

(** Whether a name is one for_element_name made. string -> bool *)
let is_for_element_name name =
  let prefix = "__for_element_" in
  String.length name > String.length prefix
  && String.sub name 0 (String.length prefix) = prefix

(** The `()` a bare `return` gives, written where nothing was: an empty
    span just after the `return` token `info`, which is what tells it
    from a `()` written out (PYKING.md, "`return` statements").
    info -> expr *)
let bare_return_value info =
  ETuple ({ info with row1 = info.row2; col1 = info.col2 }, [], 0)

(** Whether `e`, returned by a `return` spanning `info`, is the `()` a
    bare `return` stands for rather than one written out.
    info -> expr -> bool *)
let is_bare_return info e =
  match e with
  | ETuple (u, [], _) ->
      u.row1 = u.row2 && u.col1 = u.col2 && u.row2 = info.row2 && u.col2 = info.col2
  | _ -> false

(** The source span of one statement. stmt -> info *)
let stmt_info s =
  match s with
  | SLet (i, _, _, _, _, _, _) -> i
  | SLetStmt (i, _, _, _, _, _) -> i
  | SVar (i, _, _, _, _) -> i
  | SMutate (i, _, _, _) -> i
  | SMutateTuple (i, _, _, _) -> i
  | SSetIndex (i, _, _, _, _) -> i
  | SSetField (i, _, _, _, _) -> i
  | SSetDeref (i, _, _, _) -> i
  | SReturn (i, _, _) -> i
  | SReturnStmt (i, _, _) -> i
  | SExprStmt (i, _, _) -> i
  | SLoop (i, _, _, _, _, _, _) -> i
  | SBreak (i, _, _) -> i
  | SContinue (i, _, _) -> i
  | SIf (i, _, _, _, _) -> i
  | SFunctionDef (i, _, _, _, _, _, _, _, _) -> i
  | SFunctionSig (i, _, _, _, _) -> i
  | SMatch (i, _, _, _) -> i
  | SImport (i, _, _, _, _, _) -> i
  | SDatatype (i, _, _, _, _, _, _) -> i
  | SClass (i, _, _) -> i

(** The symbol of one statement. stmt -> int *)
let stmt_sym s =
  match s with
  | SLet (_, _, _, _, s, _, _) -> s
  | SLetStmt (_, _, _, _, s, _) -> s
  | SVar (_, _, _, _, s) -> s
  | SMutate (_, _, _, s) -> s
  | SMutateTuple (_, _, _, s) -> s
  | SSetIndex (_, _, _, _, s) -> s
  | SSetField (_, _, _, _, s) -> s
  | SSetDeref (_, _, _, s) -> s
  | SReturn (_, _, s) -> s
  | SReturnStmt (_, _, s) -> s
  | SExprStmt (_, _, s) -> s
  | SLoop (_, _, _, _, _, _, s) -> s
  | SBreak (_, _, s) -> s
  | SContinue (_, _, s) -> s
  | SIf (_, _, _, _, s) -> s
  | SFunctionDef (_, _, _, _, _, s, _, _, _) -> s
  | SFunctionSig (_, _, _, s, _) -> s
  | SMatch (_, _, _, s) -> s
  | SImport (_, _, _, _, _, s) -> s
  | SDatatype (_, _, _, _, s, _, _) -> s
  | SClass (_, _, s) -> s

(** A class with every expression in it -- its fields' values, the
    parent's arguments, its methods' defaults -- rewritten by `expr`, and
    every method body by `body`. (expr -> expr) -> (stmt list -> stmt
    list) -> class_decl -> class_decl *)
let map_class expr body c =
  let field (MemberField (i, n, t, v, var, private_, s)) = MemberField (i, n, t, Option.map expr v, var, private_, s) in
  let ref_ (ClassRef (i, m, n, ts, args, s)) = ClassRef (i, m, n, ts, List.map (fun (l, a) -> (l, expr a)) args, s) in
  let method_ (MethodDecl (i, n, params, ret, b, override, private_, s)) =
    let params = List.map (fun (Param (pi, pn, pt, d, ps)) -> Param (pi, pn, pt, Option.map expr d, ps)) params in
    MethodDecl (i, n, params, ret, Option.map body b, override, private_, s)
  in
  {
    c with
    c_header = List.map field c.c_header;
    c_extends = Option.map ref_ c.c_extends;
    c_fields = List.map field c.c_fields;
    c_methods = List.map method_ c.c_methods;
  }

(** Every method body of a class. class_decl -> stmt list list *)
let method_bodies c =
  List.filter_map (fun (MethodDecl (_, _, _, _, b, _, _, _)) -> b) c.c_methods

(* --- compound assignment ---
   `x += e` is parsed as the `x := x + e` it means, so nothing after the
   parser has a node of its own to handle. What still tells the two
   apart is where the `x` being read was written: a compound
   assignment's is the name the statement starts with, and in a `:=`
   written out it comes after the `:=`. *)

(** The binary expression `x op e` a compound assignment `x op= e` is
    written as, for the operator's text: `+`, `<<`, `xor`, ...
    string -> info -> expr -> expr *)
let rec compound_expr op i target right = compound_on op (EVar (i, target, 0)) right

(** `left op right`, for a compound assignment's operator text, spanning
    from `left` to `right`. string -> expr -> expr -> expr *)
and compound_on op left right =
  let i = expr_info left in
  let whole = { i with row2 = (expr_info right).row2; col2 = (expr_info right).col2 } in
  match op with
  | "+" -> EAdd (whole, left, right, 0)
  | "-" -> ESub (whole, left, right, 0)
  | "*" -> EMul (whole, left, right, 0)
  | "/" -> EDiv (whole, left, right, 0)
  | "%" -> EBinary (whole, BMod, left, right, 0)
  | "^" -> EBinary (whole, BPow, left, right, 0)
  | "&" -> EBinary (whole, BBitAnd Symbol, left, right, 0)
  | "|" -> EBinary (whole, BBitOr Symbol, left, right, 0)
  | "xor" -> EBinary (whole, BXor, left, right, 0)
  | "<<" -> EBinary (whole, BShiftLeft, left, right, 0)
  | ">>" -> EBinary (whole, BShiftRight, left, right, 0)
  | _ -> invalid_arg ("compound_expr: " ^ op)

(** The operator and the right-hand side of a `:=` that was written as a
    compound assignment, `x op= e`; None for one written out.
    stmt -> (string * expr) option *)
let compound_parts stmt =
  match stmt with
  | SMutate (i, name, e, _) -> (
      let starts (left : expr) =
        match left with
        | EVar (vi, n, _) -> n = name && vi.row1 = i.row1 && vi.col1 = i.col1
        | _ -> false
      in
      match e with
      | (EAdd (_, l, r, _) | EConcat (_, l, r, _)) when starts l -> Some ("+", r)
      | ESub (_, l, r, _) when starts l -> Some ("-", r)
      | EMul (_, l, r, _) when starts l -> Some ("*", r)
      | EDiv (_, l, r, _) when starts l -> Some ("/", r)
      | EBinary (_, op, l, r, _) when starts l -> (
          match op with
          | BMod -> Some ("%", r)
          | BPow -> Some ("^", r)
          | BBitAnd _ -> Some ("&", r)
          | BBitOr _ -> Some ("|", r)
          | BXor | BBoolXor -> Some ("xor", r)
          | BShiftLeft -> Some ("<<", r)
          | BShiftRight -> Some (">>", r)
          | _ -> None)
      | _ -> None)
  | _ -> None

(** Raises Invalid_argument, for a stage after desugar_args that met a
    node only the parser makes and desugar_args removes (a tuple `:=`).
    string -> 'a *)
let after_desugar stage =
  invalid_arg (stage ^ ": a tuple ':=' reached a stage after desugar_args")

(** The operator and right-hand side of an element or field write
    written as a compound assignment (`a[i] op= e`, `p.x op= e`), or None
    for one written out with `:=`: the element or field a compound
    assignment reads is written where the statement starts.
    stmt -> (string * expr) option *)
let index_compound_parts stmt =
  match stmt with
  | SSetIndex (i, _, _, e, _) | SSetField (i, _, _, e, _) | SSetDeref (i, _, e, _) -> (
      let starts (left : expr) =
        match (stmt, left) with
        | SSetIndex _, EIndex (vi, _, _, _) | SSetField _, EField (vi, _, _, _) | SSetDeref _, EDeref (vi, _, _) ->
            vi.row1 = i.row1 && vi.col1 = i.col1
        | _ -> false
      in
      match e with
      | (EAdd (_, l, r, _) | EConcat (_, l, r, _)) when starts l -> Some ("+", r)
      | ESub (_, l, r, _) when starts l -> Some ("-", r)
      | EMul (_, l, r, _) when starts l -> Some ("*", r)
      | EDiv (_, l, r, _) when starts l -> Some ("/", r)
      | EBinary (_, op, l, r, _) when starts l -> (
          match op with
          | BMod -> Some ("%", r)
          | BPow -> Some ("^", r)
          | BBitAnd _ -> Some ("&", r)
          | BBitOr _ -> Some ("|", r)
          | BXor | BBoolXor -> Some ("xor", r)
          | BShiftLeft -> Some ("<<", r)
          | BShiftRight -> Some (">>", r)
          | _ -> None)
      | _ -> None)
  | _ -> None

(** How a `:=` statement was written: `:=`, or the compound operator
    (`+=`, `xor=`, ...). stmt -> string *)
let assignment_word stmt =
  match (compound_parts stmt, index_compound_parts stmt) with
  | Some (op, _), _ | None, Some (op, _) -> op ^ "="
  | None, None -> ":="

(* --- one node with its span replaced ---
   What `dataclasses.replace(node, info=...)` does in src/: a
   parenthesized expression, type, pattern or target is the node inside
   with the parentheses' span. *)

(** One expression with its span replaced. info -> expr -> expr *)
let set_expr_info i e =
  match e with
  | EInt (_, v, s) -> EInt (i, v, s)
  | EFloat (_, v, s) -> EFloat (i, v, s)
  | EString (_, v, s) -> EString (i, v, s)
  | EChar (_, v, s) -> EChar (i, v, s)
  | EBool (_, v, s) -> EBool (i, v, s)
  | EVar (_, n, s) -> EVar (i, n, s)
  | EAdd (_, l, r, s) -> EAdd (i, l, r, s)
  | ESub (_, l, r, s) -> ESub (i, l, r, s)
  | EMul (_, l, r, s) -> EMul (i, l, r, s)
  | EDiv (_, l, r, s) -> EDiv (i, l, r, s)
  | ENeg (_, o, s) -> ENeg (i, o, s)
  | EConcat (_, l, r, s) -> EConcat (i, l, r, s)
  | ELessThan (_, l, r, s) -> ELessThan (i, l, r, s)
  | ELessThanEq (_, l, r, s) -> ELessThanEq (i, l, r, s)
  | EGreatThan (_, l, r, s) -> EGreatThan (i, l, r, s)
  | EGreatThanEq (_, l, r, s) -> EGreatThanEq (i, l, r, s)
  | EEq (_, l, r, s) -> EEq (i, l, r, s)
  | EBinary (_, op, l, r, s) -> EBinary (i, op, l, r, s)
  | EUnary (_, op, o, s) -> EUnary (i, op, o, s)
  | EIndex (_, l, x, s) -> EIndex (i, l, x, s)
  | ESlice (_, l, a, b, s) -> ESlice (i, l, a, b, s)
  | EAddr (_, e, s) -> EAddr (i, e, s)
  | EDeref (_, e, s) -> EDeref (i, e, s)
  | ECall (_, f, a, s) -> ECall (i, f, a, s)
  | EList (_, es, s) -> EList (i, es, s)
  | ETuple (_, es, s) -> ETuple (i, es, s)
  | EIf (_, c, t, e2, s) -> EIf (i, c, t, e2, s)
  | EListComp (_, e2, cs, s) -> EListComp (i, e2, cs, s)
  | ELambda (_, ps, b, s) -> ELambda (i, ps, b, s)
  | ELet (_, t, a, v, b, s) -> ELet (i, t, a, v, b, s)
  | EQualified (_, m, n, s) -> EQualified (i, m, n, s)
  | EConstruct (_, m, n, a, s) -> EConstruct (i, m, n, a, s)
  | EField (_, e2, n, s) -> EField (i, e2, n, s)
  | EMethod (_, o, n, a, s) -> EMethod (i, o, n, a, s)
  | ESuper (_, c, n, a, s) -> ESuper (i, c, n, a, s)
  | EUpcast (_, e2, t, s) -> EUpcast (i, e2, t, s)
  | ETry (_, e2, s) -> ETry (i, e2, s)
  | ECoalesce (_, l, r, s) -> ECoalesce (i, l, r, s)

(** One type with its span replaced. info -> typ -> typ *)
let set_type_info i t =
  match t with
  | TInt (_, s) -> TInt (i, s)
  | TFloat (_, s) -> TFloat (i, s)
  | TString (_, s) -> TString (i, s)
  | TChar (_, s) -> TChar (i, s)
  | TBool (_, s) -> TBool (i, s)
  | TList (_, e, s) -> TList (i, e, s)
  | TTuple (_, es, s) -> TTuple (i, es, s)
  | TUnknown (_, s) -> TUnknown (i, s)
  | TBuiltin (_, n, s) -> TBuiltin (i, n, s)
  | TFunction (_, ps, r, s, tm, d, ips) -> TFunction (i, ps, r, s, tm, d, ips)
  | TVar (_, n, s, rigid) -> TVar (i, n, s, rigid)
  | TForall (_, vs, b, s) -> TForall (i, vs, b, s)
  | TCon (_, n, args, s) -> TCon (i, n, args, s)
  | TData (_, d, s) -> TData (i, d, s)
  | TClass (_, c, s) -> TClass (i, c, s)

(** One pattern with its span replaced. info -> pattern -> pattern *)
let set_pattern_info i p =
  match p with
  | PInt (_, v, s) -> PInt (i, v, s)
  | PString (_, v, s) -> PString (i, v, s)
  | PChar (_, v, s) -> PChar (i, v, s)
  | PBool (_, v, s) -> PBool (i, v, s)
  | PWildcard (_, s) -> PWildcard (i, s)
  | PCapture (_, n, s) -> PCapture (i, n, s)
  | PTuple (_, ps, s) -> PTuple (i, ps, s)
  | PList (_, pre, r, suf, s) -> PList (i, pre, r, suf, s)
  | PText (_, pre, r, suf, s) -> PText (i, pre, r, suf, s)
  | PConstructor (_, m, n, ps, named, s) -> PConstructor (i, m, n, ps, named, s)
  | POr (_, ps, s) -> POr (i, ps, s)
  | PAs (_, p2, n, s) -> PAs (i, p2, n, s)
  | PTyped (_, n, t, s) -> PTyped (i, n, t, s)

(** One assignment target with its span replaced.
    info -> assign_target -> assign_target *)
let set_target_info i t =
  match t with
  | TargetName (_, n, s) -> TargetName (i, n, s)
  | TargetTuple (_, ts, s) -> TargetTuple (i, ts, s)

(* --- the printers --- *)

module IntMap = Map.Make (Int)
module IntSet = Set.Make (Int)
module StringSet = Set.Make (String)

(** What the printers show. `symbols` appends each node's symbol as @n
    (`--symbols`). `tmap` is the type checker's symbol -> type table
    when one was given, and every annotation then comes from it instead
    of from the source. `signed` holds the definitions whose type is
    written on a `def name : type` line of their own, which print no
    annotations of their own.

    The three travel as one value the printers pass along, rather than
    as flags something sets before the walk and clears after it. *)
type config = {
  symbols : bool;
  tmap : typ IntMap.t option;
  signed : IntSet.t;
  local_names : (string * string) list;
      (* a type a `from` line brought in, `module.Name`, and the name it
         has here *)
}

(** What every printer starts from: no symbols, no inferred types. *)
let default_config = { symbols = false; tmap = None; signed = IntSet.empty; local_names = [] }

(** Appends a node's symbol number to text if symbols were asked for.
    A node whose printed form is not already one token or already
    bracketed is parenthesized first: without that, `1 + 2` would print
    as `1@1 + 2@2@3`, where the last @3 looks like it belongs to the 2.
    config -> int -> bool -> string -> string *)
let with_sym cfg sym self_delimited text =
  if not cfg.symbols then text
  else
    let body = if self_delimited then text else "(" ^ text ^ ")" in
    Printf.sprintf "%s@%d" body sym

let expr_self_delimited e =
  match e with
  | EInt _ | EFloat _ | EString _ | EChar _ | EBool _ | EVar _ | EQualified _ | EList _
  | ETuple _ | EListComp _ | EConstruct _ | EField _ | EIndex _ | ESlice _ ->
      true
  | _ -> false

let type_self_delimited t =
  match t with
  | TInt _ | TFloat _ | TString _ | TChar _ | TBool _ | TList _ | TTuple _ | TCon _ ->
      true
  | _ -> false

let pattern_self_delimited p =
  match p with PText _ | POr _ | PAs _ -> false | _ -> true

(** The type to print for a node: from tmap if one was given, otherwise
    the node's own annotation.
    config -> int -> typ option -> typ option *)
let node_type cfg sym annotation =
  match cfg.tmap with
  | None -> annotation
  | Some m -> IntMap.find_opt sym m

let wrap_prec prec min_prec s = if prec < min_prec then "(" ^ s ^ ")" else s

(* The printer's precedence levels, loosest first (PYKING.md, the
   grammar). A level is a multiple of ten so that an operand one level up
   is `level + 1`. *)
let prec_low = 0 (* lam, if ... then ... else, let *)
let prec_or = 10
let prec_and = 20
let prec_not = 30
let prec_compare = 40
let prec_coalesce = 45 (* ??, right-associative *)
let prec_bit_or = 50
let prec_xor = 60
let prec_bit_and = 70
let prec_shift = 80
let prec_add = 90
let prec_mul = 100
let prec_unary = 110
let prec_power = 120
let prec_atom = 130

(** How a binary operator is written. binop -> string *)
let binop_text op =
  match op with
  | BMod -> "%"
  | BPow -> "^"
  | BNeq -> "!="
  | BAnd Word | BBitAnd Word -> "and"
  | BAnd Symbol -> "&&"
  | BOr Word | BBitOr Word -> "or"
  | BOr Symbol -> "||"
  | BBitAnd Symbol -> "&"
  | BBitOr Symbol -> "|"
  | BXor | BBoolXor -> "xor"
  | BShiftLeft -> "<<"
  | BShiftRight -> ">>"

(** How a unary operator is written. unop -> string *)
let unop_text op =
  match op with
  | UNot Word | UBitNot Word -> "not"
  | UNot Symbol -> "!"
  | UBitNot Symbol -> "~"

(** The level a binary operator binds at. The words `and` and `or` keep
    their own level on Ints as well, which is where the parser read them.
    binop -> int *)
let binop_prec op =
  match op with
  | BOr _ | BBitOr Word -> prec_or
  | BAnd _ | BBitAnd Word -> prec_and
  | BNeq -> prec_compare
  | BBitOr Symbol -> prec_bit_or
  | BXor | BBoolXor -> prec_xor
  | BBitAnd Symbol -> prec_bit_and
  | BShiftLeft | BShiftRight -> prec_shift
  | BMod -> prec_mul
  | BPow -> prec_power

(* Always delimit with double quotes, as a String is written, and
   escape whatever the lexer's scan_string can decode back, so the output
   round-trips. *)
(* A String as Pyking source: builtin.ml's escapes, and a `$` that the
   lexer would read as the start of an interpolation -- one before a
   `{`, a letter or `_` -- written `\$`, so the program printed reads
   back as the same String. *)
(* String interpolation is rewritten by the parser into `+` and calls
   of the builtin `string` (PYKING.md, "String interpolation"). Such a
   call's callee is given an empty span at its `$`, which no name a
   program writes has: that is how the checker tells it from a call the
   program wrote, and words its errors for the interpolation. *)
let interpolation_callee (i : info) =
  EVar ({ i with row2 = i.row1; col2 = i.col1 }, "string", 0)

let is_interpolation_callee e =
  match e with
  | EVar (i, "string", _) -> i.row1 = i.row2 && i.col1 = i.col2
  | _ -> false

let quote_string s =
  let quoted = Builtin.quote_string s in
  let n = String.length quoted in
  let b = Buffer.create (n + 2) in
  String.iteri
    (fun i ch ->
      match (ch, if i + 1 < n then quoted.[i + 1] else ' ') with
      | '$', ('{' | '_' | 'a' .. 'z' | 'A' .. 'Z') -> Buffer.add_string b "\\$"
      | ch, _ -> Buffer.add_char b ch)
    quoted;
  Buffer.contents b

(** A type's name as this module spells it: `option.Option` is `Option`
    where a `from option import Option` brought it in. config -> string
    -> string *)
let local_name cfg name =
  match List.assoc_opt name cfg.local_names with
  | Some local -> local
  (* Another module's class or datatype through a plain import, written
     with the import's alias: `shapes.Rect` as `sh.Rect`. *)
  | None when String.contains name '.' && List.mem_assoc (String.sub name 0 (String.rindex name '.') ^ ".") cfg.local_names ->
      let k = String.rindex name '.' in
      List.assoc (String.sub name 0 k ^ ".") cfg.local_names ^ String.sub name (k + 1) (String.length name - k - 1)
  (* The builtin option and result are every module's, so each is
     written as one. *)
  | None when name = "option.Option" -> "Option"
  | None when name = "result.Result" -> "Result"
  | None -> name

let rec pprint_type cfg t =
  (* The outermost `all` is not printed: every free variable of a
     written annotation is quantified there, so the quantifier carries
     no information the type does not already show. A nested one is
     printed. *)
  match t with
  | TForall (_, _, body, _) ->
      with_sym cfg (type_sym t) (type_self_delimited t)
        (pprint_type_body cfg body)
  | _ ->
      with_sym cfg (type_sym t) (type_self_delimited t)
        (pprint_type_body cfg t)

(** Formats one type with its outermost `all` shown -- what a type
    *inside* another is printed as. config -> typ -> string *)
and pprint_type_nested cfg t =
  with_sym cfg (type_sym t) (type_self_delimited t) (pprint_type_body cfg t)

(** A type as it must be written where something follows it: an `all`
    reaches to the end of the type, so one used as an element or a
    parameter is parenthesized. config -> typ -> string *)
and grouped cfg t =
  match t with
  | TForall _ -> "(" ^ pprint_type_nested cfg t ^ ")"
  | _ -> pprint_type cfg t

and pprint_type_body cfg t =
  match t with
  | TInt _ -> "Int"
  | TFloat _ -> "Float"
  | TString _ -> "String"
  | TChar _ -> "Char"
  | TBool _ -> "Bool"
  | TList (_, element, _) -> "[" ^ grouped cfg element ^ "]"
  | TTuple (_, elements, _) ->
      (* A singleton keeps the comma that tells it from a grouping,
         exactly as the singleton *value* `(e,)` does. *)
      let inside = String.concat ", " (List.map (grouped cfg) elements) in
      if List.length elements = 1 then "(" ^ inside ^ ",)" else "(" ^ inside ^ ")"
  | TUnknown _ ->
      (* Only ever printed for something the checker was asked about
         before anything had decided it. Deliberately not spellable. *)
      "?"
  | TBuiltin (_, name, _) -> "builtin " ^ name
  | TFunction (_, params, result, _, _, _, implicits) ->
      (* The parentheses are the parameter *list*'s, not a tuple's, so
         one parameter that happens to be a tuple keeps its own pair.
         An implicit parameter prints its name as well as its type: both
         are part of the type, since both are what resolves it. *)
      let written =
        List.map (grouped cfg) params
        @ List.map
            (fun (IParam (name, t)) ->
              Printf.sprintf "implicit %s: %s" name (grouped cfg t))
            implicits
      in
      Printf.sprintf "(%s) -> %s" (String.concat ", " written)
        (pprint_type cfg result)
  | TVar (_, _, -1, _) -> "?"
  | TVar (_, name, _, _) -> name
  | TForall (_, vars, body, _) ->
      Printf.sprintf "all %s. %s" (String.concat " " vars)
        (pprint_type cfg body)
  | TCon (_, name, [], _) -> local_name cfg name
  | TCon (_, name, args, _) ->
      local_name cfg name ^ "(" ^ String.concat ", " (List.map (grouped cfg) args) ^ ")"
  | TData (_, Datatype (name, _, _, _), _) -> "datatype " ^ name
  | TClass (_, c, _) -> "class " ^ c.cl_name

(** Formats a type in annotation position, without a symbol suffix when
    it came from tmap (a checker-built type has no symbol of its own).
    config -> typ -> string *)
let pprint_annotation_type cfg t =
  match cfg.tmap with
  | None -> pprint_type cfg t
  | Some _ -> pprint_type { cfg with symbols = false } t

(** Whether a type can be written in Pyking's own syntax. `TUnknown`
    prints as `?`, which the lexer does not accept, and `TBuiltin` names
    an operation rather than a value -- so a type holding one of them
    anywhere is printed as no annotation at all. typ -> bool *)
let rec spellable t =
  match t with
  | TUnknown _ | TBuiltin _ | TData _ | TVar (_, _, -1, _) -> false
  | TCon (_, _, args, _) -> List.for_all spellable args
  | TList (_, element, _) -> spellable element
  | TTuple (_, elements, _) -> List.for_all spellable elements
  | TFunction (_, params, result, _, _, _, implicits) ->
      List.for_all spellable params
      && List.for_all (fun (IParam (_, t)) -> spellable t) implicits
      && spellable result
  | TForall (_, _, body, _) -> spellable body
  | _ -> true

(** Formats `: Type` for a node whose type is known and writable, ""
    otherwise. config -> int -> typ option -> string *)
let annotation cfg sym type_ =
  match node_type cfg sym type_ with
  | None -> ""
  | Some t -> if spellable t then ": " ^ pprint_annotation_type cfg t else ""

(** Formats one assignment target. config -> assign_target -> string *)
let rec pprint_target cfg t =
  with_sym cfg (target_sym t) true (pprint_target_body cfg t)

and pprint_target_body cfg t =
  match t with
  | TargetName (_, name, _) -> name
  | TargetTuple (_, elements, _) -> (
      match elements with
      | [ single ] -> "(" ^ pprint_target cfg single ^ ",)"
      | _ ->
          "(" ^ String.concat ", " (List.map (pprint_target cfg) elements) ^ ")")

(** Formats one expression, parenthesized if needed for min_prec.
    config -> expr -> int -> string *)
let rec pprint_expr cfg e min_prec =
  with_sym cfg (expr_sym e) (expr_self_delimited e)
    (pprint_expr_body cfg e min_prec)

and pprint_expr_body cfg e min_prec =
  (* min_prec is the precedence required by the surrounding context; a
     sub-expression built from a lower-precedence operator is
     parenthesized so re-parsing reproduces the same AST. *)
  let infix prec l text r =
    (* Left-associative: the left operand may be at this level, the
       right one has to be above it. *)
    wrap_prec prec min_prec
      (pprint_expr cfg l prec ^ " " ^ text ^ " " ^ pprint_expr cfg r (prec + 1))
  in
  let comparison l text r =
    (* Comparisons do not chain, so neither operand may be one. *)
    wrap_prec prec_compare min_prec
      (pprint_expr cfg l (prec_compare + 1) ^ " " ^ text ^ " "
      ^ pprint_expr cfg r (prec_compare + 1))
  in
  match e with
  | EInt (_, v, _) -> string_of_int v
  (* The canonical text, so `-t pyking` output re-parses to the same
     double and an .ast.out stays stable (docs/builtin.md). *)
  | EFloat (_, v, _) -> Builtin.float_text v
  | EString (_, s, _) -> quote_string s
  | EChar (_, c, _) -> Builtin.quote_char c
  | EBool (_, v, _) -> if v then "true" else "false"
  | EVar (_, name, _) -> (
      (* A builtin set's member, renamed by elaborate.ml (`fill__array`),
         is printed by the name a program writes it with, so what is
         printed reads back as itself. *)
      match
        List.find_opt
          (fun member -> Names.renamed member = name)
          (List.concat_map snd Builtin.overload_sets)
      with
      | Some member -> member
      | None -> name)
  | EQualified (_, module_name, name, _) -> module_name ^ "." ^ name
  | EConstruct (_, module_, name, args, _) ->
      let reached =
        match module_ with Some m -> m ^ "." ^ name | None -> local_name cfg name
      in
      if args = [] then reached
      else Printf.sprintf "%s(%s)" reached (pprint_args cfg args)
  | EField (_, record, name, _) -> pprint_expr cfg record prec_atom ^ "." ^ name
  | EMethod (_, obj, name, args, _) ->
      Printf.sprintf "%s.%s(%s)" (pprint_expr cfg obj prec_atom) name (pprint_args cfg args)
  | ESuper (_, _, name, args, _) -> Printf.sprintf "super.%s(%s)" name (pprint_args cfg args)
  | EUpcast (_, e, _, _) -> pprint_expr_body cfg e min_prec
  | ETry (_, e, _) -> pprint_expr cfg e prec_atom ^ "?"
  | ECoalesce (_, l, r, _) ->
      (* Right-associative: `a ?? b ?? c` is `a ?? (b ?? c)`. *)
      wrap_prec prec_coalesce min_prec
        (pprint_expr cfg l (prec_coalesce + 1) ^ " ?? " ^ pprint_expr cfg r prec_coalesce)
  | EIndex (_, list, index, _) ->
      pprint_expr cfg list prec_atom ^ "[" ^ pprint_expr cfg index prec_low ^ "]"
  | EAddr (_, e, _) ->
      (* `&` and `*` take what follows them, an index or a field
         included: `&a[i]` is the element's, and a field through a
         pointer needs parentheses around the `*`. *)
      wrap_prec prec_unary min_prec ("&" ^ pprint_expr cfg e prec_unary)
  | EDeref (_, e, _) -> wrap_prec prec_unary min_prec ("*" ^ pprint_expr cfg e prec_unary)
  | ESlice (_, seq, low, high, _) ->
      let bound b = match b with Some e -> pprint_expr cfg e prec_low | None -> "" in
      pprint_expr cfg seq prec_atom ^ "[" ^ bound low ^ ":" ^ bound high ^ "]"
  | EAdd (_, l, r, _) | EConcat (_, l, r, _) ->
      (* Concatenation is written `+` as addition is: the checker tells
         the two apart, and elaborate.ml is what made an EConcat. *)
      infix prec_add l "+" r
  | ESub (_, l, r, _) -> infix prec_add l "-" r
  | EMul (_, l, r, _) -> infix prec_mul l "*" r
  | EDiv (_, l, r, _) -> infix prec_mul l "/" r
  | ENeg (_, operand, _) ->
      (* Unary minus binds tighter than `*`/`/`. Its operand prints one
         level above it, so a `^` stays bare (`-2 ^ 2` is `-(2 ^ 2)`)
         and any other operator underneath is parenthesized. *)
      wrap_prec prec_unary min_prec ("-" ^ pprint_expr cfg operand prec_power)
  | EUnary (_, op, operand, _) -> (
      match op with
      | UNot Word | UBitNot Word ->
          (* `not` binds as loosely as Python's: below a comparison, so
             `not a == b` is `not (a == b)`. *)
          wrap_prec prec_not min_prec ("not " ^ pprint_expr cfg operand prec_not)
      | UNot Symbol ->
          wrap_prec prec_unary min_prec ("!" ^ pprint_expr cfg operand prec_power)
      | UBitNot Symbol ->
          wrap_prec prec_unary min_prec ("~" ^ pprint_expr cfg operand prec_power))
  | EBinary (_, BPow, l, r, _) ->
      (* `^` associates to the right, and its right operand may be a
         negation: `2 ^ -1`. *)
      wrap_prec prec_power min_prec
        (pprint_expr cfg l prec_atom ^ " ^ " ^ pprint_expr cfg r prec_unary)
  | EBinary (_, BNeq, l, r, _) -> comparison l "!=" r
  | EBinary (_, op, l, r, _) -> infix (binop_prec op) l (binop_text op) r
  | ELessThan (_, l, r, _) -> comparison l "<" r
  | ELessThanEq (_, l, r, _) -> comparison l "<=" r
  | EGreatThan (_, l, r, _) -> comparison l ">" r
  | EGreatThanEq (_, l, r, _) -> comparison l ">=" r
  | EEq (_, l, r, _) -> comparison l "==" r
  | ECall (_, f, args, _) ->
      (* The callee prints as an atom so a negated one keeps its parens:
         `(-f)(x)` calls the negation, `-f(x)` negates the result. *)
      Printf.sprintf "%s(%s)" (pprint_expr cfg f prec_atom) (pprint_args cfg args)
  | EList (_, elements, _) ->
      "["
      ^ String.concat ", " (List.map (fun x -> pprint_expr cfg x 0) elements)
      ^ "]"
  | EListComp (_, expr, clauses, _) ->
      let clauses_str =
        String.concat " " (List.map (pprint_comp_clause cfg) clauses)
      in
      Printf.sprintf "[%s %s]" (pprint_expr cfg expr 0) clauses_str
  | ETuple (_, elements, _) -> (
      (* Canonical printed form is always fully parenthesized, with a
         trailing comma for the singleton case. *)
      match elements with
      | [ single ] -> "(" ^ pprint_expr cfg single 0 ^ ",)"
      | _ ->
          "("
          ^ String.concat ", "
              (List.map (fun x -> pprint_expr cfg x 0) elements)
          ^ ")")
  | EIf (_, cond, then_expr, else_expr, _) ->
      (* Precedence 0: lower than every operator. cond/then_expr print
         at 1 so a nested if expression there is parenthesized too; the
         else branch prints at 0 so an `else if` chain stays flat. *)
      wrap_prec 0 min_prec
        (Printf.sprintf "if %s then %s else %s" (pprint_expr cfg cond prec_or)
           (pprint_expr cfg then_expr prec_or)
           (pprint_expr cfg else_expr 0))
  | ELambda (_, params, body, _) ->
      (* The parameter list is always parenthesized, which is the form
         the parser reads whatever was written. The body prints at the
         lowest level -- a lambda reaches as far right as it can, so
         `lam x. lam y. e` stays flat. *)
      wrap_prec prec_low min_prec
        (Printf.sprintf "lam (%s). %s"
           (String.concat ", " (List.map (pprint_param cfg) params))
           (pprint_expr cfg body 0))
  | ELet (_, TargetTuple (_, parts, _), None, owner, EVar (_, picked, _), _)
    when parts <> []
         && List.for_all (function TargetName (_, n, _) -> is_tuple_part_name n | _ -> false) parts ->
      (* `a[2]`, which Elaborate takes apart as `let (_, _, p) = a in p`,
         printed as written. *)
      let rec position j = function
        | TargetName (_, n, _) :: _ when n = picked -> j
        | _ :: rest -> position (j + 1) rest
        | [] -> 0
      in
      pprint_expr cfg owner prec_atom ^ "[" ^ string_of_int (position 0 parts) ^ "]"
  | ELet (_, target, type_, value, body, _) ->
      (* Lowest precedence, like a lambda: the body reaches as far right
         as it can. *)
      wrap_prec 0 min_prec
        (Printf.sprintf "let %s%s = %s in %s" (pprint_target cfg target)
           (annotation cfg (target_sym target) type_)
           (pprint_expr cfg value 0) (pprint_expr cfg body 0))

(** Formats a call's arguments, each with the name it was written with.
    config -> [(String?, expr)] -> string *)
and pprint_args cfg args =
  String.concat ", "
    (List.map
       (fun (name, a) ->
         match name with
         | None -> pprint_expr cfg a 0
         | Some n when n = spread_label -> ".." ^ pprint_expr cfg a 0
         | Some n -> n ^ " = " ^ pprint_expr cfg a 0)
       args)

(** Formats one parameter. config -> param -> string *)
and pprint_param cfg (Param (_, name, type_, default, sym)) =
  let text =
    match node_type cfg sym type_ with
    | None -> name
    | Some t ->
        (* A parameter's own `all` is not the signature's outermost one,
           so it is printed. *)
        let printed =
          match t with
          | TForall _ -> grouped cfg t
          | _ -> pprint_annotation_type cfg t
        in
        name ^ ":" ^ printed
  in
  let text =
    match default with
    | None -> text
    | Some e -> text ^ " = " ^ pprint_expr cfg e 0
  in
  with_sym cfg sym false text

(** Formats one list-comprehension clause. config -> comp_clause -> string *)
and pprint_comp_clause cfg c =
  with_sym cfg (comp_sym c) false (pprint_comp_clause_body cfg c)

and pprint_comp_clause_body cfg c =
  (* Both sub-expressions print at min_prec 1 so that an `EIf` is
     parenthesized here: in a comprehension the surrounding grammar
     already spells `for`/`in`/`if`, so an unparenthesized if expression
     would run straight into it. *)
  match c with
  | CompFor (_, pattern, sequence, _) ->
      Printf.sprintf "for %s in %s" (pprint_pattern cfg pattern)
        (pprint_expr cfg sequence prec_or)
  | CompIf (_, condition, _) -> "if " ^ pprint_expr cfg condition prec_or

(** Formats one pattern. config -> pattern -> string *)
and pprint_pattern cfg p =
  with_sym cfg (pattern_sym p) (pattern_self_delimited p)
    (pprint_pattern_body cfg p)

and pprint_pattern_body cfg p =
  match p with
  | PInt (_, v, _) -> string_of_int v
  | PString (_, s, _) -> quote_string s
  | PChar (_, c, _) -> Builtin.quote_char c
  | PBool (_, v, _) -> if v then "true" else "false"
  | PWildcard _ -> "_"
  | PCapture (_, name, _) -> name
  | PTuple (_, elements, _) -> (
      match elements with
      | [ single ] -> "(" ^ pprint_pattern cfg single ^ ",)"
      | _ ->
          "("
          ^ String.concat ", " (List.map (pprint_pattern cfg) elements)
          ^ ")")
  | PList (_, prefix, rest, suffix, _) ->
      let parts = List.map (pprint_pattern cfg) prefix in
      let parts =
        match rest with
        | None -> parts
        | Some r -> (
            parts
            @ [ (match rest_name r with Some n -> ".." ^ n | None -> "..") ])
      in
      let parts = parts @ List.map (pprint_pattern cfg) suffix in
      "[" ^ String.concat ", " parts ^ "]"
  | PText (_, prefix, rest, suffix, _) ->
      (* Printed in the `+` form it is written in. *)
      let parts = if prefix <> "" then [ quote_string prefix ] else [] in
      let parts =
        parts @ [ (match rest with Some name -> name | None -> "_") ]
      in
      let parts = parts @ (if suffix <> "" then [ quote_string suffix ] else []) in
      String.concat " + " parts
  | PConstructor (_, module_, name, positional, named, _) ->
      let reached =
        match module_ with Some m -> m ^ "." ^ name | None -> local_name cfg name
      in
      let parts =
        List.map (pprint_pattern cfg) positional
        @ List.map (fun (n, p) -> n ^ " = " ^ pprint_pattern cfg p) named
      in
      if parts = [] then reached
      else reached ^ "(" ^ String.concat ", " parts ^ ")"
  | POr (_, alternatives, _) ->
      String.concat " | " (List.map (pprint_alternative cfg) alternatives)
  | PAs (_, inner, name, _) -> pprint_alternative cfg inner ^ " as " ^ name
  | PTyped (_, name, t, _) -> name ^ ": " ^ pprint_type cfg t

(** Formats a pattern where `|` or `as` follows or surrounds it, which
    parenthesizes one that is itself an `|` or an `as`.
    config -> pattern -> string *)
and pprint_alternative cfg p =
  match p with
  | POr _ | PAs _ -> "(" ^ pprint_pattern cfg p ^ ")"
  | _ -> pprint_pattern cfg p

(** Formats ` -> Type` for a function whose return type is known, ""
    otherwise. config -> int -> typ option -> string *)
let return_annotation cfg sym return_type =
  let return_type =
    match cfg.tmap with
    | None -> return_type
    | Some m -> (
        (* tmap holds the function's whole type; only its result is
           printed here. An `all` around it binds the whole signature,
           so it is stepped through. *)
        match IntMap.find_opt sym m with
        | None -> None
        | Some t -> (
            let t = match t with TForall (_, _, body, _) -> body | _ -> t in
            match t with
            | TFunction (_, _, result, _, _, _, _) -> Some result
            | _ -> Some t))
  in
  match return_type with
  | None -> ""
  | Some t -> if spellable t then " -> " ^ pprint_annotation_type cfg t else ""

(** The `public ` prefix a statement that exports its name carries, or
    "". bool -> string *)
let public_prefix public = if public then "public " else ""

(** The `implicit ` prefix a definition an implicit argument may resolve
    to carries, or "". bool -> string *)
let implicit_prefix implicit = if implicit then "implicit " else ""

(** Formats `def name(params) -> result`, from tmap where given.
    config -> string -> int -> string -> [param] -> typ option -> bool
    -> string *)
let function_header cfg pad sym name params return_type public implicits
    implicit =
  (* A definition whose type is on a `def name : type` line of its own
     says its type in one place or the other: printing both would give a
     program the checker refuses. *)
  let cfg = if IntSet.mem sym cfg.signed then { cfg with tmap = None } else cfg in
  let written =
    List.map (pprint_param cfg) params
    @ List.map (fun p -> "implicit " ^ pprint_param cfg p) implicits
  in
  Printf.sprintf "%s%s%sdef %s(%s)%s" pad (public_prefix public)
    (implicit_prefix implicit) name
    (String.concat ", " written)
    (return_annotation cfg sym return_type)

let split_lines text = String.split_on_char '\n' text

let head_and_rest text =
  match split_lines text with
  | head :: rest -> (head, rest)
  | [] -> ("", [])

let strip s =
  let is_space c = c = ' ' || c = '\t' || c = '\n' || c = '\r' in
  let n = String.length s in
  let rec first i = if i < n && is_space s.[i] then first (i + 1) else i in
  let rec last i = if i > 0 && is_space s.[i - 1] then last (i - 1) else i in
  let b = first 0 in
  let e = last n in
  if e <= b then "" else String.sub s b (e - b)

(** The value a `break`/`continue` carries, as written after its keyword,
    or nothing. config -> expr option -> string *)
let jump_value cfg value =
  match value with None -> "" | Some e -> " " ^ pprint_expr cfg e 0

(** Formats one statement, indented to level. A multi-line statement's
    symbol (under --symbols) goes on its header line.
    config -> stmt -> int -> string *)
let rec pprint_stmt cfg s level =
  let text = pprint_stmt_body cfg s level in
  if not cfg.symbols then text
  else
    let head, rest = head_and_rest text in
    String.concat "\n" ((head ^ Printf.sprintf "  @%d" (stmt_sym s)) :: rest)

and pprint_stmt_body cfg s level =
  let pad = String.concat "" (List.init level (fun _ -> "    ")) in
  match s with
  | SLet (_, target, expr, type_, sym, public, implicit) ->
      Printf.sprintf "%s%s%s%s%s = %s" pad (public_prefix public)
        (implicit_prefix implicit) (pprint_target cfg target)
        (annotation cfg sym type_)
        (pprint_expr cfg expr 0)
  | SLetStmt (_, target, stmt, type_, sym, public) ->
      (* The bound statement prints exactly as it would on its own; only
         its header line gains the `target = ` prefix. *)
      let head, rest = head_and_rest (pprint_stmt cfg stmt level) in
      let prefix =
        Printf.sprintf "%s%s%s%s = " pad (public_prefix public)
          (pprint_target cfg target) (annotation cfg sym type_)
      in
      String.concat "\n" ((prefix ^ strip head) :: rest)
  | SVar (_, name, expr, type_, _) ->
      (* Only the type the program wrote: a `var` written without one
         prints without one, typed or not. *)
      let written = match type_ with Some t -> ": " ^ pprint_annotation_type cfg t | None -> "" in
      Printf.sprintf "%svar %s%s = %s" pad name written (pprint_expr cfg expr 0)
  | SMutate (_, name, expr, _) -> (
      match compound_parts s with
      | Some (op, right) ->
          Printf.sprintf "%s%s %s= %s" pad name op (pprint_expr cfg right 0)
      | None -> Printf.sprintf "%s%s := %s" pad name (pprint_expr cfg expr 0))
  | SMutateTuple (_, target, expr, _) ->
      Printf.sprintf "%s%s := %s" pad (pprint_target cfg target) (pprint_expr cfg expr 0)
  | SSetIndex (_, owner, index, value, _) -> (
      let element = pprint_expr cfg owner prec_atom ^ "[" ^ pprint_expr cfg index prec_low ^ "]" in
      match index_compound_parts s with
      | Some (op, right) -> Printf.sprintf "%s%s %s= %s" pad element op (pprint_expr cfg right 0)
      | None -> Printf.sprintf "%s%s := %s" pad element (pprint_expr cfg value 0))
  | SSetDeref (_, pointer, value, _) -> (
      let place = "*" ^ pprint_expr cfg pointer prec_atom in
      match index_compound_parts s with
      | Some (op, right) -> Printf.sprintf "%s%s %s= %s" pad place op (pprint_expr cfg right 0)
      | None -> Printf.sprintf "%s%s := %s" pad place (pprint_expr cfg value 0))
  | SSetField (_, owner, field, value, _) -> (
      let place = pprint_expr cfg owner prec_atom ^ "." ^ field in
      match index_compound_parts s with
      | Some (op, right) -> Printf.sprintf "%s%s %s= %s" pad place op (pprint_expr cfg right 0)
      | None -> Printf.sprintf "%s%s := %s" pad place (pprint_expr cfg value 0))
  | SReturn (info, expr, _) when is_bare_return info expr -> pad ^ "return"
  | SReturn (_, expr, _) ->
      Printf.sprintf "%sreturn %s" pad (pprint_expr cfg expr 0)
  | SReturnStmt (_, stmt, _) ->
      let head, rest = head_and_rest (pprint_stmt cfg stmt level) in
      String.concat "\n" ((pad ^ "return " ^ strip head) :: rest)
  | SExprStmt (_, expr, _) -> pad ^ pprint_expr cfg expr 0
  | SLoop (_, target, init, type_, iterate, body, sym) ->
      (* Printed in the form it was written: the accumulator half where
         one was written -- annotation and all -- and then the iteration
         half, if any. *)
      let head =
        match (target, init) with
        | Some t, Some e ->
            Printf.sprintf "loop %s%s = %s" (pprint_target cfg t)
              (annotation cfg sym type_) (pprint_expr cfg e 0)
        | Some t, None ->
            Printf.sprintf "loop %s%s = " (pprint_target cfg t)
              (annotation cfg sym type_)
        | None, _ -> ""
      in
      (* A `for (a, b) in xs` that Elaborate lowered to a made-up element
         name taken apart first thing in the body is printed as written. *)
      let iterate, body =
        match (iterate, body) with
        | ( Some (ForIn (fi, TargetName (_, name, _), sequence, fs)),
            SLet (_, target, EVar (_, taken, _), None, _, _, _) :: rest )
          when is_for_element_name name && taken = name ->
            (Some (ForIn (fi, target, sequence, fs)), rest)
        | _ -> (iterate, body)
      in
      let turn =
        match iterate with
        | Some (ForIn (_, target, sequence, _)) ->
            Printf.sprintf "for %s in %s" (pprint_target cfg target)
              (pprint_expr cfg sequence 0)
        | Some (WhileTest (_, condition, _)) ->
            "while " ^ pprint_expr cfg condition 0
        | None -> if head <> "" then "" else "loop"
      in
      let header =
        String.concat " " (List.filter (fun p -> p <> "") [ head; turn ])
      in
      String.concat "\n"
        ((pad ^ header ^ ":")
        :: List.map (fun st -> pprint_stmt cfg st (level + 1)) body)
  | SBreak (_, value, _) -> pad ^ "break" ^ jump_value cfg value
  | SContinue (_, value, _) -> pad ^ "continue" ^ jump_value cfg value
  | SIf (_, cond, then_body, else_body, _) ->
      let lines =
        (pad ^ "if " ^ pprint_expr cfg cond 0 ^ ":")
        :: List.map (fun st -> pprint_stmt cfg st (level + 1)) then_body
      in
      (* An else body that is exactly one if statement prints flat, as
         the `else if` ladder form -- which is what the parser desugars
         an `else if` into, so this re-parses to the same AST. *)
      let rec ladder lines else_body =
        match else_body with
        | Some [ SIf (_, elif_cond, elif_body, else_body2, _) ] ->
            let lines =
              lines
              @ ((pad ^ "else if " ^ pprint_expr cfg elif_cond 0 ^ ":")
                 :: List.map (fun st -> pprint_stmt cfg st (level + 1)) elif_body)
            in
            ladder lines else_body2
        | None -> lines
        | Some body ->
            lines
            @ ((pad ^ "else:")
               :: List.map (fun st -> pprint_stmt cfg st (level + 1)) body)
      in
      String.concat "\n" (ladder lines else_body)
  | SFunctionSig (_, name, type_, _, public) ->
      Printf.sprintf "%s%sdef %s : %s" pad (public_prefix public) name
        (pprint_type_nested cfg type_)
  | SFunctionDef
      (_, name, params, body, return_type, sym, public, implicits, implicit) ->
      let header =
        function_header cfg pad sym name params return_type public implicits
          implicit
      in
      String.concat "\n"
        ((header ^ ":")
        :: List.map (fun st -> pprint_stmt cfg st (level + 1)) body)
  | SMatch (_, subject, cases, _) ->
      let lines = [ pad ^ "match " ^ pprint_expr cfg subject 0 ^ ":" ] in
      let case_lines (MatchCase (_, pattern, guard, body, _)) =
        let guard =
          match guard with
          | None -> ""
          | Some g -> " if " ^ pprint_expr cfg g prec_or
        in
        (pad ^ "    case " ^ pprint_pattern cfg pattern ^ guard ^ ":")
        :: List.map (fun st -> pprint_stmt cfg st (level + 2)) body
      in
      String.concat "\n" (lines @ List.concat_map case_lines cases)
  | SDatatype (_, name, _, [ (Constructor (_, cname, _, _) as c) ], _, public, true) ->
      (* A `mutable struct` is written as one -- its name, then its one
         constructor's fields -- since a datatype has no way to say its
         fields are written in place. *)
      let constructor = pprint_constructor cfg c in
      let fields = String.sub constructor (String.length cname) (String.length constructor - String.length cname) in
      Printf.sprintf "%s%smutable struct %s%s" pad (public_prefix public) name fields
  | SDatatype (_, name, params, constructors, _, public, _) ->
      let params =
        if params = [] then "" else "(" ^ String.concat ", " params ^ ")"
      in
      String.concat "\n"
        (Printf.sprintf "%s%sdatatype %s%s:" pad (public_prefix public) name
           params
        :: List.map
             (fun c -> pad ^ "    " ^ pprint_constructor cfg c)
             constructors)
  | SClass (_, c, _) -> pprint_class cfg pad c
  | SImport (_, module_name, name, selected, fields, _) ->
      if selected then
        let taken =
          String.concat ", "
            (List.map
               (fun (field, local) ->
                 if field = local then field else field ^ " as " ^ local)
               fields)
        in
        Printf.sprintf "%sfrom %s import %s" pad module_name taken
      else if name = module_name then Printf.sprintf "%simport %s" pad module_name
      else Printf.sprintf "%simport %s as %s" pad module_name name

(** Formats a class, an abstract class or an interface, its header and
    then its members. config -> string -> class_decl -> string *)
and pprint_class cfg pad c =
  (* A parent class is written with its constructor's arguments, its
     type arguments being the checker's to work out; an interface with
     its type arguments. *)
  let ref_text parent (ClassRef (_, module_, name, args, ctor, _)) =
    let reached = match module_ with Some m -> m ^ "." ^ name | None -> local_name cfg name in
    if parent then reached ^ "(" ^ pprint_args cfg ctor ^ ")"
    else if args = [] then reached
    else reached ^ "(" ^ String.concat ", " (List.map (pprint_type cfg) args) ^ ")"
  in
  let field (MemberField (_, name, type_, default, var, private_, _)) =
    let text =
      (if private_ then "private " else "") ^ (if var then "var " else "") ^ name
      ^ (match type_ with Some t -> ": " ^ pprint_type cfg t | None -> "")
    in
    match default with None -> text | Some e -> text ^ " = " ^ pprint_expr cfg e 0
  in
  let keyword =
    match c.c_kind with
    | ClassPlain -> "class"
    | ClassAbstract -> "abstract class"
    | ClassInterface -> "interface"
  in
  let header =
    match c.c_kind with
    | ClassInterface ->
        if c.c_params = [] then "" else "(" ^ String.concat ", " c.c_params ^ ")"
    | _ ->
        (* A type parameter no header field names is written in the
           header bare, ahead of the fields: `class Stack(a):`. *)
        let rec vars t =
          match t with
          | TVar (_, n, _, _) -> [ n ]
          | TList (_, t, _) -> vars t
          | TTuple (_, ts, _) | TCon (_, _, ts, _) -> List.concat_map vars ts
          | TFunction (_, ps, r, _, _, _, _) -> List.concat_map vars ps @ vars r
          | _ -> []
        in
        let named = List.concat_map (fun (MemberField (_, _, t, _, _, _, _)) -> match t with Some t -> vars t | None -> []) c.c_header in
        let bare = List.filter (fun p -> not (List.mem p named)) c.c_params in
        "(" ^ String.concat ", " (bare @ List.map field c.c_header) ^ ")"
  in
  let extends =
    match c.c_kind, c.c_extends, c.c_implements with
    | ClassInterface, _, [] -> ""
    | ClassInterface, _, is -> " extends " ^ String.concat ", " (List.map (ref_text false) is)
    | _, parent, is ->
        (match parent with Some p -> " extends " ^ ref_text true p | None -> "")
        ^ (if is = [] then "" else " implements " ^ String.concat ", " (List.map (ref_text false) is))
  in
  let inner = pad ^ "    " in
  let method_ (MethodDecl (_, name, params, return_type, body, override, private_, sym)) =
    let cfg' = { cfg with tmap = None } in
    let params = "self" :: List.map (pprint_param cfg') params in
    let ret = match return_type with Some t -> " -> " ^ pprint_annotation_type cfg' t | None -> "" in
    let abstract_ = body = None && c.c_kind = ClassAbstract in
    let head =
      Printf.sprintf "%s%s%s%sdef %s(%s)%s" inner
        (if private_ then "private " else "")
        (if override then "override " else "")
        (if abstract_ then "abstract " else "")
        name (String.concat ", " params) ret
    in
    ignore sym;
    match body with
    | None -> head
    | Some body ->
        String.concat "\n" ((head ^ ":") :: List.map (fun st -> pprint_stmt cfg st (String.length inner / 4 + 1)) body)
  in
  let members =
    List.map (fun f -> inner ^ field f) c.c_fields @ List.map method_ c.c_methods
  in
  String.concat "\n"
    (Printf.sprintf "%s%s%s %s%s%s%s" pad (public_prefix c.c_public) keyword c.c_name header extends
       (if members = [] then "" else ":")
    :: members)

(** Formats one constructor of a datatype. config -> constructor -> string *)
and pprint_constructor cfg (Constructor (_, name, fields, _)) =
  if fields = [] then name
  else
    let field (Field (_, label, type_, default, sym)) =
      (* A field written without its type prints the one the checker
         took from its default, where there is a tmap to say. *)
      let type_ = match type_ with Some _ -> type_ | None -> node_type cfg sym None in
      let text =
        match (label, type_) with
        | None, Some t -> pprint_type cfg t
        | Some n, Some t -> n ^ ": " ^ pprint_type cfg t
        | Some n, None -> n
        | None, None -> "_"
      in
      match default with
      | None -> text
      | Some e -> text ^ " = " ^ pprint_expr cfg e 0
    in
    name ^ "(" ^ String.concat ", " (List.map field fields) ^ ")"

(** The symbols of definitions that a signature line in their own block
    describes. Those print no annotations, since writing both is a
    program the checker refuses. [stmt] -> IntSet.t *)
let signed_defs stmts =
  let rec block stmts =
    let names =
      List.fold_left
        (fun acc s ->
          match s with
          | SFunctionSig (_, name, _, _, _) -> StringSet.add name acc
          | _ -> acc)
        StringSet.empty stmts
    in
    let here =
      List.fold_left
        (fun acc s ->
          match s with
          | SFunctionDef (_, name, _, _, _, sym, _, _, _)
            when StringSet.mem name names ->
              IntSet.add sym acc
          | _ -> acc)
        IntSet.empty stmts
    in
    List.fold_left (fun acc s -> IntSet.union acc (inside s)) here stmts
  and inside s =
    match s with
    | SLoop (_, _, _, _, _, body, _) -> block body
    | SIf (_, _, then_body, else_body, _) ->
        IntSet.union (block then_body)
          (match else_body with None -> IntSet.empty | Some b -> block b)
    | SFunctionDef (_, _, _, body, _, _, _, _, _) -> block body
    | SMatch (_, _, cases, _) ->
        List.fold_left
          (fun acc c -> IntSet.union acc (block (case_body c)))
          IntSet.empty cases
    | SLetStmt (_, _, inner, _, _, _) -> inside inner
    | SReturnStmt (_, inner, _) -> inside inner
    | _ -> IntSet.empty
  in
  block stmts

(** Formats a whole program as Pyking source. symbols=true appends each
    node's symbol as @n. tmap, if given, is the type checker's symbol ->
    type table; every annotation then comes from it instead of from the
    source. [stmt] -> bool -> typ IntMap.t option -> string *)
let pprint_program stmts symbols tmap =
  let local_names =
    List.concat_map
      (function
        | SImport (_, module_, _, true, fields, _) ->
            List.map (fun (field, local) -> (module_ ^ "." ^ field, local)) fields
        | SImport (_, module_, alias, false, _, _) -> [ (module_ ^ ".", alias ^ ".") ]
        | _ -> [])
      stmts
  in
  let cfg = { symbols; tmap; signed = signed_defs stmts; local_names } in
  String.concat "\n" (List.map (fun s -> pprint_stmt cfg s 0) stmts)
