(** Turns source text into a list of tokens. Also defines info, the
    source-position type every later stage (parser, analyses, type
    checker) attaches to its own nodes. See docs/architecture.md for
    the pipeline this feeds into and the indentation rules.

    The scanning itself is private: `lexing` is the whole of what a
    caller does with this module, and the character classes, the
    escape decoding and the literal bound it enforces are its own.

    Data structures:
      info -- a source span (file, row1, col1, row2, col2).
      Lex_error -- a lexical failure, with the source position.
      token -- the token ADT; one constructor per kind (below).

    Functions:
      lexing file chars -- lexes a character list into a list of tokens.
      chars_of_string s -- a string as the character list `lexing` reads.
      token_info tok -- the source span a token carries.
      pprint_token tok -- formats one token for display.
      pprint_info info -- formats a source span as 'file' row:col-row:col.
      keywords -- every reserved word, for an editor or a page that
        highlights Pyking. *)

(** A source span. Rows count from 1, columns from 0. *)
type info = {
  file : string;
  row1 : int;
  col1 : int;
  row2 : int;
  col2 : int;
}

(** A lexical failure, with the source position. *)
exception Lex_error of info * string

(* One constructor per token kind, each carrying its source info. *)
type token =
  | TokInt of info * int
  | TokFloat of info * float
  | TokString of info * string
  | TokInterp of info * interp_part list
      (* a String with `${e}` or `$b` in it: a String with interpolations, in order; the
         parser makes it `+` and `string(...)` (PYKING.md, "String
         interpolation") *)
  | TokChar of info * int (* 'a': one Unicode code point *)
  | TokAdd of info (* '+' user defined *)
  | TokConcat of info (* '++' (no longer an operator: `+` joins) *)
  | TokSub of info (* '-' user defined *)
  | TokArrow of info (* '->' (single-expression `case` clause) *)
  | TokFatArrow of info (* '=>' (no longer a lambda: `lam x. e` is) *)
  | TokMul of info (* '*' user defined *)
  | TokLineStar of info (* '*' starting a line outside brackets: a pointer's *)
  | TokLineAmp of info (* '&' starting a line outside brackets: an address *)
  | TokDiv of info (* '/' user defined *)
  | TokPercent of info (* '%' (remainder) *)
  | TokQuestion of info (* '?' after an Option or a Result: its value, or leave *)
  | TokQuestionQuestion of info (* '??' (the value, or a default) *)
  | TokCaret of info (* '^' (power) *)
  | TokStarStar of info (* '**' (not an operator: `^` is power) *)
  | TokNotEq of info (* '!=' *)
  | TokBang of info (* '!' (another spelling of `not`) *)
  | TokAmpAmp of info (* '&&' (another spelling of `and`) *)
  | TokBarBar of info (* '||' (another spelling of `or`) *)
  | TokAmp of info (* '&' (bitwise and) *)
  | TokTilde of info (* '~' (bitwise not) *)
  | TokShiftLeft of info (* '<<' *)
  | TokShiftRight of info (* '>>' *)
  | TokLessThanEq of info (* '<=' *)
  | TokLessThan of info (* '<' *)
  | TokGreatThanEq of info (* '>=' *)
  | TokGreatThan of info (* '>' *)
  | TokEqEq of info (* '==' *)
  | TokColon of info (* ':' *)
  | TokIndent of info (* start of an indented scope *)
  | TokDedent of info (* end of an indented scope *)
  | TokEq of info (* '=' *)
  | TokLParen of info (* '(' *)
  | TokRParen of info (* ')' *)
  | TokDot of info (* '.' *)
  | TokDotDot of info (* '..' (list-pattern "rest" marker: `..`/`..name`) *)
  | TokComma of info (* ',' *)
  | TokBar of info (* '|' (or-pattern: `case 1 | 2:`; bitwise or) *)
  | TokLBracket of info (* '[' *)
  | TokRBracket of info (* ']' *)
  | TokDef of info (* 'def' *)
  | TokDatatype of info (* 'datatype' (an algebraic data type) *)
  | TokStruct of info (* 'struct' (a datatype of one constructor) *)
  | TokReturn of info (* 'return' *)
  | TokFor of info (* 'for' *)
  | TokIn of info (* 'in' *)
  | TokIf of info (* 'if' *)
  | TokWhile of info (* 'while' *)
  | TokLoop of info (* 'loop' (accumulator loop: `loop x = e:`) *)
  | TokBreak of info (* 'break' (ends the enclosing `loop`) *)
  | TokContinue of info (* 'continue' (next turn of the enclosing `loop`) *)
  | TokThen of info (* 'then' (if expression: `if e then e else e`) *)
  | TokLet of info (* 'let' (let expression: `let x = e in e`) *)
  | TokElse of info (* 'else' *)
  | TokVar of info (* 'var' *)
  | TokMutable of info (* 'mutable' (before `struct`) *)
  | TokPublic of info (* 'public' (module export marker) *)
  | TokImplicit of info (* 'implicit' (an implicit definition or parameter) *)
  | TokImport of info (* 'import' *)
  | TokFrom of info (* 'from' (`from module import name`) *)
  | TokAs of info (* 'as' (renaming an import) *)
  | TokMatch of info (* 'match' *)
  | TokCase of info (* 'case' *)
  | TokAssign of info (* ':=' (mutation of a `var`) *)
  | TokCompound of info * string
      (* '+=', '<<=', ...: compound assignment, carrying the operator
         it applies (`+`, `<<`, ...). `xor=` is lexed as `xor` and `=`. *)
  | TokTypeInt of info (* 'Int' (type annotation) *)
  | TokTypeFloat of info (* 'Float' (type annotation) *)
  | TokTypeString of info (* 'String' (type annotation) *)
  | TokTypeChar of info (* 'Char' (type annotation) *)
  | TokTypeBool of info (* 'Bool' (type annotation) *)
  | TokTrue of info (* 'true' (boolean literal) *)
  | TokFalse of info (* 'false' (boolean literal) *)
  | TokUse of info (* 'use' (turns on a feature: `use mutation`) *)
  | TokLam of info (* 'lam' (lambda: `lam x. x + 1`) *)
  | TokAnd of info (* 'and' *)
  | TokOr of info (* 'or' *)
  | TokNot of info (* 'not' *)
  | TokXor of info (* 'xor' (bitwise exclusive or) *)
  | TokReserved of info * string
      (* a word kept for a later part of the language: 'class',
         'interface', 'extends', 'self', 'super' *)
  | TokIdent of info * string

(* One piece of an interpolated String: text as written (escapes
   decoded), or an expression -- the span of its `${...}` or `$name`,
   and its tokens. *)
and interp_part =
  | IText of string
  | IExpr of info * token list

(** The source span a token carries. token -> info *)
val token_info : token -> info

(** An interpolated String's tokens laid flat, in source order: its
    expressions' own tokens, and between them TokStrings (with empty
    text) spanning the String's literal stretches -- what a highlighter
    colours. Any other token, alone. token -> [token] *)
val flatten_interp : token -> token list

(** Formats one token for display, as `--tokens` prints it.
    token -> string *)
val pprint_token : token -> string

(** Formats a source span. info -> string *)
val pprint_info : info -> string

(** Every word the lexer reserves. [string] *)
val keywords : string list

(** The reserved words nothing in the language uses yet, kept for a
    later part of it. [string] *)
val reserved_words : string list

(** A string as the character list the lexer reads. string -> [char] *)
val chars_of_string : string -> char list

(** How many spaces a line starts with, a non-breaking space (U+00A0)
    counting as one, as the lexer counts indentation. string -> int *)
val indent_width : string -> int

(** A line without the spaces at either end, non-breaking spaces
    (U+00A0) and tabs included. string -> string *)
val trim : string -> string

(** Whether a line holds nothing but spaces, non-breaking spaces, tabs
    and a carriage return. string -> bool *)
val blank : string -> bool

(** Lexes a character list into a list of tokens, attributing every one
    of them to `file`. Raises Lex_error on the first character that
    cannot start a token, on a bad string escape, on an integer literal
    too large to hold, and on an indentation that matches no enclosing
    block. string -> [char] -> [token] *)
val lexing : string -> char list -> token list
