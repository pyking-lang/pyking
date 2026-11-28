(** `?` and `??` removed, after the type checker and before elaborate.ml
    reads the program: each becomes a value-form `match`, so no backend
    and not the interpreter knows either operator exists. See PYKING.md,
    "The `?` and `??` operators". A conversion given a default,
    `int(s, -1)`, and one answering an Option, `int_option(s)`, become the
    one-argument conversion and a test, the same way.

    Functions:
      program qmap tmap stmts -- one module with `?` and `??` removed.
      generated_name name -- whether the pass made this name up. *)

val program :
  ?start:int ->
  Typesystem.resolution Syntax.IntMap.t ->
  Syntax.typ Syntax.IntMap.t ->
  Syntax.stmt list ->
  Syntax.stmt list * Syntax.typ Syntax.IntMap.t
(** One module with every `?` and `??` made a `match`, which the
    statement holding it is preceded by, and `tmap` extended with the
    types of the nodes built: each from what the checker recorded, the
    function's result under the `?`'s symbol in `qmap` (`Tried`). A
    module holding neither comes back as it was. The nodes built take
    symbols past `start` as well as past the module's own.
    ?start:int -> resolution IntMap.t -> typ IntMap.t -> [stmt] ->
    ([stmt], typ IntMap.t) *)

val generated_name : string -> bool
(** Whether this name is one the pass made up rather than one the
    program wrote. string -> bool *)
