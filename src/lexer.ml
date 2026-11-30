(** Turns source text into a list of tokens. Also defines info, the
    source-position type every later stage (parser, analyses, type
    checker) attaches to its own nodes.
    See docs/architecture.md for the pipeline this feeds into and the
    indentation rules.

    Data structures:
      info -- a source span (file, row1, col1, row2, col2).
      Lex_error -- a lexical failure, with the source position.
      token -- the token ADT; one constructor per kind (below).

    Functions:
      lexing file chars -- lexes a character list into a list of tokens.
      pprint_info info -- formats a source span as 'file' row:col-row:col.
      pprint_token tok -- formats one token for display.
      keyword_token name info -- the keyword token for a reserved word.
      string_until pred chars -- splits off the longest prefix matching pred.
      leading_spaces chars -- the spaces a line starts with, U+00A0 too.
      indent_width line -- how many spaces a line starts with.
      trim line -- a line without spaces of any kind at either end.
      blank line -- whether a line holds only spaces of any kind.
      scan_string file r c quote chars -- reads a string literal body.
      is_digit x / is_letter x / is_digit_letter x -- character classes.
      token_info tok -- the source span a token carries.
      chars_of_string s -- a string as the character list the lexer reads. *)

(* --- info --- *)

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

(** Formats a source span. info -> string *)
let pprint_info i =
  Printf.sprintf "'%s' %d:%d-%d:%d" i.file i.row1 i.col1 i.row2 i.col2

(* --- token ADT --- *)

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
  | TokLineStar of info
      (* '*' starting a line outside brackets: a pointer read through,
         `*p := v`, never `*` continuing the line before *)
  | TokLineAmp of info
      (* '&' starting a line outside brackets: an address, `&n` as a
         block's value, never `&` continuing the line before *)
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
let token_info tok =
  match tok with
  | TokInt (i, _) -> i
  | TokFloat (i, _) -> i
  | TokString (i, _) -> i
  | TokInterp (i, _) -> i
  | TokChar (i, _) -> i
  | TokAdd i -> i
  | TokConcat i -> i
  | TokSub i -> i
  | TokArrow i -> i
  | TokFatArrow i -> i
  | TokMul i -> i
  | TokLineStar i -> i
  | TokLineAmp i -> i
  | TokDiv i -> i
  | TokPercent i -> i
  | TokQuestion i -> i
  | TokQuestionQuestion i -> i
  | TokCaret i -> i
  | TokStarStar i -> i
  | TokNotEq i -> i
  | TokBang i -> i
  | TokAmpAmp i -> i
  | TokBarBar i -> i
  | TokAmp i -> i
  | TokTilde i -> i
  | TokShiftLeft i -> i
  | TokShiftRight i -> i
  | TokLessThanEq i -> i
  | TokLessThan i -> i
  | TokGreatThanEq i -> i
  | TokGreatThan i -> i
  | TokEqEq i -> i
  | TokColon i -> i
  | TokIndent i -> i
  | TokDedent i -> i
  | TokEq i -> i
  | TokLParen i -> i
  | TokRParen i -> i
  | TokDot i -> i
  | TokDotDot i -> i
  | TokComma i -> i
  | TokBar i -> i
  | TokLBracket i -> i
  | TokRBracket i -> i
  | TokDef i -> i
  | TokDatatype i -> i
  | TokStruct i -> i
  | TokReturn i -> i
  | TokFor i -> i
  | TokIn i -> i
  | TokIf i -> i
  | TokWhile i -> i
  | TokLoop i -> i
  | TokBreak i -> i
  | TokContinue i -> i
  | TokThen i -> i
  | TokLet i -> i
  | TokElse i -> i
  | TokVar i -> i
  | TokMutable i -> i
  | TokPublic i -> i
  | TokImplicit i -> i
  | TokImport i -> i
  | TokFrom i -> i
  | TokAs i -> i
  | TokMatch i -> i
  | TokCase i -> i
  | TokAssign i -> i
  | TokCompound (i, _) -> i
  | TokTypeInt i -> i
  | TokTypeFloat i -> i
  | TokTypeString i -> i
  | TokTypeChar i -> i
  | TokTypeBool i -> i
  | TokTrue i -> i
  | TokFalse i -> i
  | TokUse i -> i
  | TokLam i -> i
  | TokAnd i -> i
  | TokOr i -> i
  | TokNot i -> i
  | TokXor i -> i
  | TokReserved (i, _) -> i
  | TokIdent (i, _) -> i

(** Formats one token for display. token -> string *)
let rec pprint_token tok =
  match tok with
  | TokInt (_, x) -> Printf.sprintf "TokInt(%d)" x
  | TokFloat (_, x) -> Printf.sprintf "TokFloat(%s)" (Builtin.float_text x)
  | TokString (_, s) -> Printf.sprintf "TokString('%s')" s
  | TokInterp (_, parts) ->
      Printf.sprintf "TokInterp(%s)"
        (String.concat ", "
           (List.map
              (function
                | IText s -> Printf.sprintf "'%s'" s
                | IExpr (_, tokens) ->
                    "${" ^ String.concat " " (List.map pprint_token tokens) ^ "}")
              parts))
  | TokChar (_, c) -> Printf.sprintf "TokChar(%d)" c
  | TokAdd _ -> "TokAdd"
  | TokConcat _ -> "TokConcat"
  | TokSub _ -> "TokSub"
  | TokArrow _ -> "TokArrow"
  | TokFatArrow _ -> "TokFatArrow"
  | TokMul _ -> "TokMul"
  | TokLineStar _ -> "TokLineStar"
  | TokLineAmp _ -> "TokLineAmp"
  | TokDiv _ -> "TokDiv"
  | TokPercent _ -> "TokPercent"
  | TokQuestion _ -> "TokQuestion"
  | TokQuestionQuestion _ -> "TokQuestionQuestion"
  | TokCaret _ -> "TokCaret"
  | TokStarStar _ -> "TokStarStar"
  | TokNotEq _ -> "TokNotEq"
  | TokBang _ -> "TokBang"
  | TokAmpAmp _ -> "TokAmpAmp"
  | TokBarBar _ -> "TokBarBar"
  | TokAmp _ -> "TokAmp"
  | TokTilde _ -> "TokTilde"
  | TokShiftLeft _ -> "TokShiftLeft"
  | TokShiftRight _ -> "TokShiftRight"
  | TokLessThanEq _ -> "TokLessThanEq"
  | TokLessThan _ -> "TokLessThan"
  | TokGreatThanEq _ -> "TokGreatThanEq"
  | TokGreatThan _ -> "TokGreatThan"
  | TokEqEq _ -> "TokEqEq"
  | TokColon _ -> "TokColon"
  | TokIndent _ -> "TokIndent"
  | TokDedent _ -> "TokDedent"
  | TokEq _ -> "TokEq"
  | TokLParen _ -> "TokLParen"
  | TokRParen _ -> "TokRParen"
  | TokDot _ -> "TokDot"
  | TokDotDot _ -> "TokDotDot"
  | TokComma _ -> "TokComma"
  | TokBar _ -> "TokBar"
  | TokLBracket _ -> "TokLBracket"
  | TokRBracket _ -> "TokRBracket"
  | TokDef _ -> "TokDef"
  | TokDatatype _ -> "TokDatatype"
  | TokStruct _ -> "TokStruct"
  | TokReturn _ -> "TokReturn"
  | TokFor _ -> "TokFor"
  | TokIn _ -> "TokIn"
  | TokIf _ -> "TokIf"
  | TokWhile _ -> "TokWhile"
  | TokLoop _ -> "TokLoop"
  | TokBreak _ -> "TokBreak"
  | TokContinue _ -> "TokContinue"
  | TokThen _ -> "TokThen"
  | TokLet _ -> "TokLet"
  | TokElse _ -> "TokElse"
  | TokVar _ -> "TokVar"
  | TokMutable _ -> "TokMutable"
  | TokPublic _ -> "TokPublic"
  | TokImplicit _ -> "TokImplicit"
  | TokImport _ -> "TokImport"
  | TokFrom _ -> "TokFrom"
  | TokAs _ -> "TokAs"
  | TokMatch _ -> "TokMatch"
  | TokCase _ -> "TokCase"
  | TokAssign _ -> "TokAssign"
  | TokCompound (_, op) -> "TokCompound(" ^ op ^ ")"
  | TokTypeInt _ -> "TokTypeInt"
  | TokTypeFloat _ -> "TokTypeFloat"
  | TokTypeString _ -> "TokTypeString"
  | TokTypeChar _ -> "TokTypeChar"
  | TokTypeBool _ -> "TokTypeBool"
  | TokTrue _ -> "TokTrue"
  | TokFalse _ -> "TokFalse"
  | TokUse _ -> "TokUse"
  | TokLam _ -> "TokLam"
  | TokAnd _ -> "TokAnd"
  | TokOr _ -> "TokOr"
  | TokNot _ -> "TokNot"
  | TokXor _ -> "TokXor"
  | TokReserved (_, s) -> Printf.sprintf "TokReserved('%s')" s
  | TokIdent (_, s) -> Printf.sprintf "TokIdent('%s')" s

(* --- lexer --- *)

(** Whether x is one decimal digit. char -> bool *)
let is_digit x = x >= '0' && x <= '9'

(** Whether x is a letter or underscore. char -> bool *)
let is_letter x =
  x = '_' || (x >= 'a' && x <= 'z') || (x >= 'A' && x <= 'Z')

(** Whether x is a digit, letter, or underscore. char -> bool *)
let is_digit_letter x = is_digit x || is_letter x

(* The largest integer literal a program may write. A negative literal
   is unary minus applied to one of these, so the lower bound needs no
   constant of its own: -2147483648 is `-` on 2147483648, which this
   refuses, and PYKING.md says so. *)
let max_int_literal = 2147483647

(* The words of objects (PYKING.md, "Classes and interfaces"), which no
   program may bind. They come out as TokReserved, and the parser reads
   them where a class, a method or `self` may stand. *)
let reserved_words =
  [ "class"; "interface"; "extends"; "self"; "super"; "implements"; "override"; "abstract"; "private" ]

let keywords =
  [
    "for"; "in"; "if"; "while"; "loop"; "break"; "continue"; "then"; "let";
    "else"; "var"; "mutable"; "def"; "return"; "match"; "case"; "public"; "implicit";
    "import";
    "from"; "as"; "datatype"; "struct"; "Int"; "Float"; "String"; "Char"; "Bool"; "true"; "false";
    "use"; "lam"; "and"; "or"; "not"; "xor";
  ]
    @ reserved_words

(** The keyword token `name` denotes, or None where it names no keyword.
    string -> info -> token option *)
let keyword_token name i =
  match name with
  | "for" -> Some (TokFor i)
  | "in" -> Some (TokIn i)
  | "if" -> Some (TokIf i)
  | "while" -> Some (TokWhile i)
  | "loop" -> Some (TokLoop i)
  | "break" -> Some (TokBreak i)
  | "continue" -> Some (TokContinue i)
  | "then" -> Some (TokThen i)
  | "let" -> Some (TokLet i)
  | "else" -> Some (TokElse i)
  | "var" -> Some (TokVar i)
  | "mutable" -> Some (TokMutable i)
  | "def" -> Some (TokDef i)
  | "return" -> Some (TokReturn i)
  | "match" -> Some (TokMatch i)
  | "case" -> Some (TokCase i)
  | "public" -> Some (TokPublic i)
  | "implicit" -> Some (TokImplicit i)
  | "import" -> Some (TokImport i)
  | "from" -> Some (TokFrom i)
  | "as" -> Some (TokAs i)
  | "datatype" -> Some (TokDatatype i)
  | "struct" -> Some (TokStruct i)
  | "Int" -> Some (TokTypeInt i)
  | "Float" -> Some (TokTypeFloat i)
  | "String" -> Some (TokTypeString i)
  | "Char" -> Some (TokTypeChar i)
  | "Bool" -> Some (TokTypeBool i)
  | "true" -> Some (TokTrue i)
  | "false" -> Some (TokFalse i)
  | "use" -> Some (TokUse i)
  | "lam" -> Some (TokLam i)
  | "and" -> Some (TokAnd i)
  | "or" -> Some (TokOr i)
  | "not" -> Some (TokNot i)
  | "xor" -> Some (TokXor i)
  | word when List.mem word reserved_words -> Some (TokReserved (i, word))
  | _ -> None

(** A character list as a string. [char] -> string *)
let string_of_chars chars = String.of_seq (List.to_seq chars)

(** A string as the character list the lexer reads. string -> [char] *)
let chars_of_string s = List.of_seq (String.to_seq s)

(** Splits off the longest prefix of chars matching pred.
    (char -> bool) -> [char] -> (string, [char]) *)
let string_until pred chars =
  let rec take taken rest =
    match rest with
    | x :: xs when pred x -> take (x :: taken) xs
    | _ -> (string_of_chars (List.rev taken), rest)
  in
  take [] chars

(** The fractional part of a float literal, or "" where there is none.
    A point needs a digit on each side, so `1.` is an Int followed by a
    point and `x.field` is never read as a number.
    [char] -> (string, [char]) *)
let scan_fraction chars =
  match chars with
  | '.' :: y :: _ when is_digit y ->
      let digits, rest = string_until is_digit (List.tl chars) in
      ("." ^ digits, rest)
  | _ -> ("", chars)

(** The exponent of a float literal, or "" where there is none. An `e`
    with no digits after it is not one, so `1e` is an Int followed by a
    name. [char] -> (string, [char]) *)
let scan_exponent chars =
  match chars with
  | (('e' | 'E') as marker) :: after -> (
      match after with
      | (('+' | '-') as sign) :: y :: _ when is_digit y ->
          let digits, rest = string_until is_digit (List.tl after) in
          (Printf.sprintf "%c%c%s" marker sign digits, rest)
      | y :: _ when is_digit y ->
          let digits, rest = string_until is_digit after in
          (Printf.sprintf "%c%s" marker digits, rest)
      | _ -> ("", chars))
  | _ -> ("", chars)

(** The character a backslash escape denotes, or None where it denotes
    none. char -> char option *)
let escape_char e =
  match e with
  | 'n' -> Some '\n'
  | 't' -> Some '\t'
  | 'r' -> Some '\r'
  | '\\' -> Some '\\'
  | '\'' -> Some '\''
  | '"' -> Some '"'
  | '$' -> Some '$'
  | '0' -> Some '\000'
  | _ -> None

(** Reads a string literal body up to and including the closing quote,
    decoding backslash escapes. `r`/`c` is the position of the opening
    quote, for error reporting. The int returned counts source
    characters consumed, including the closing quote.
    string -> int -> int -> char -> [char] -> (string, int, [char]) *)
let scan_string file r c quote chars =
  let rec scan value length rest =
    match rest with
    | [] ->
        let i =
          { file; row1 = r; col1 = c + 1 + length; row2 = r;
            col2 = c + 1 + length }
        in
        raise (Lex_error (i, "unexpected end of string literal"))
    | '\\' :: e :: xs when escape_char e <> None ->
        let decoded = match escape_char e with Some d -> d | None -> e in
        scan (decoded :: value) (length + 2) xs
    | '\\' :: e :: _ when e <> '\n' && e <> '\r' ->
        let i =
          { file; row1 = r; col1 = c + 1 + length; row2 = r;
            col2 = c + 3 + length }
        in
        raise
          (Lex_error (i, Printf.sprintf "unknown escape sequence '\\%c'" e))
    (* A literal ends on the line it starts on. Left to run on, a quote
       forgotten on one line would take the lines below it as text, up
       to the next quote in the file, and the rows of everything after
       would be miscounted. *)
    | ('\n' | '\r') :: _ ->
        let i = { file; row1 = r; col1 = c; row2 = r; col2 = c + 1 + length } in
        raise
          (Lex_error
             ( i,
               Printf.sprintf
                 "this %s literal is not closed before the end of the line: \
                  a line break inside one is written \\n"
                 (if quote = '"' then "String" else "Char") ))
    | c2 :: xs when c2 = quote ->
        (string_of_chars (List.rev value), length + 1, xs)
    | c2 :: xs -> scan (c2 :: value) (length + 1) xs
  in
  scan [] 0 chars

(** The spaces a line starts with: how many there are, each a space or a
    non-breaking space (U+00A0, two bytes in UTF-8), the bytes they take,
    and what follows them. [char] -> (int, int, [char]) *)
let leading_spaces chars =
  let rec go count bytes rest =
    match rest with
    | ' ' :: xs -> go (count + 1) (bytes + 1) xs
    | '\xC2' :: '\xA0' :: xs -> go (count + 1) (bytes + 2) xs
    | _ -> (count, bytes, rest)
  in
  go 0 0 chars

let indent_width line =
  let count, _, _ = leading_spaces (chars_of_string line) in
  count

let trim line =
  let n = String.length line in
  let rec from i =
    if i < n && (line.[i] = ' ' || line.[i] = '\t' || line.[i] = '\r' || line.[i] = '\n') then from (i + 1)
    else if i + 1 < n && line.[i] = '\xC2' && line.[i + 1] = '\xA0' then from (i + 2)
    else i
  in
  let rec upto j =
    if j > 0 && (line.[j - 1] = ' ' || line.[j - 1] = '\t' || line.[j - 1] = '\r' || line.[j - 1] = '\n') then upto (j - 1)
    else if j > 1 && line.[j - 2] = '\xC2' && line.[j - 1] = '\xA0' then upto (j - 2)
    else j
  in
  let a = from 0 in
  let b = upto n in
  if b <= a then "" else String.sub line a (b - a)

let blank line =
  let rec go = function
    | (' ' | '\t' | '\r') :: xs -> go xs
    | '\xC2' :: '\xA0' :: xs -> go xs
    | [] -> true
    | _ -> false
  in
  go (chars_of_string line)

(** The characters of a `${...}` after its `${`, up to the `}` that
    closes it, and what follows that `}`; None where nothing closes it.
    A String or Char literal inside is skipped whole, so a `}` in one --
    or in an interpolation of a String inside -- does not close it.
    [char] -> ([char] * [char]) option *)
let rec interpolation_body chars =
  let rec find acc rest =
    match rest with
    | [] -> None
    | '}' :: xs -> Some (List.rev acc, xs)
    | (('"' | '\'') as quote) :: xs -> (
        match skip_literal quote xs with
        | None -> None
        | Some (taken, ys) -> find (List.rev_append (quote :: taken) acc) ys)
    | ch :: xs -> find (ch :: acc) xs
  in
  find [] chars

(** A literal's characters after its opening quote, through its closing
    one, and what follows; None where it does not close.
    char -> [char] -> ([char] * [char]) option *)
and skip_literal quote chars =
  let rec go acc rest =
    match rest with
    | [] -> None
    | '\\' :: e :: xs -> go (e :: '\\' :: acc) xs
    | ch :: xs when ch = quote -> Some (List.rev (ch :: acc), xs)
    | '$' :: '{' :: xs when quote = '"' -> (
        match interpolation_body xs with
        | None -> None
        | Some (body, ys) -> go ('}' :: List.rev_append body ('{' :: '$' :: acc)) ys)
    | ch :: xs -> go (ch :: acc) xs
  in
  go [] chars

(** See lexer.mli. token -> [token] *)
let rec flatten_interp tok =
  match tok with
  | TokInterp (i, parts) ->
      let groups =
        List.filter_map
          (function
            | IExpr (_, tokens) -> Some (List.concat_map flatten_interp tokens)
            | IText _ -> None)
          parts
      in
      let text a b = if b > a then [ TokString ({ i with col1 = a; col2 = b; row2 = i.row1 }, "") ] else [] in
      let rec go at groups =
        match groups with
        | [] -> text at i.col2
        | [] :: rest -> go at rest
        | group :: rest ->
            let first = token_info (List.hd group) in
            let last = token_info (List.nth group (List.length group - 1)) in
            text at first.col1 @ group @ go last.col2 rest
      in
      go i.col1 groups
  | tok -> [ tok ]

(** Lexes a character list into a list of tokens.
    string -> [char] -> [token] *)
let lexing file chars =
  let fi r c length =
    { file; row1 = r; col1 = c; row2 = r; col2 = c + length }
  in
  (* The lexer's whole state is carried here rather than mutated: the
     tokens produced so far (reversed), the row and column, the stack of
     indentation levels, the number of brackets left open (a line break
     inside one continues the line rather than starting a new one), and
     whether nothing but spaces has been seen on this line yet. *)
  let rec lex rest r c stack depth line_start tokens =
    match rest with
    | x :: _ when line_start && x <> '\n' && x <> '#' ->
        (* A non-breaking space counts as one space, as it shows. *)
        let count, width, ys = leading_spaces rest in
        (match ys with
        | y :: _ when y <> '\n' && y <> '#' ->
            if count mod 4 <> 0 then
              raise
                (Lex_error
                   (fi r c width, "indentation must be a multiple of 4 spaces"));
            let level = count / 4 in
            let top = List.hd stack in
            if level > top then
              lex ys r (c + width) (level :: stack) depth false
                (TokIndent (fi r c 0) :: tokens)
            else
              let rec dedent stack tokens =
                match stack with
                | top :: outer when level < top ->
                    dedent outer (TokDedent (fi r c 0) :: tokens)
                | _ -> (stack, tokens)
              in
              let stack, tokens = dedent stack tokens in
              if level <> List.hd stack then
                raise
                  (Lex_error
                     ( fi r c width,
                       "unindent does not match any outer indentation level" ));
              lex ys r (c + width) stack depth false tokens
        | _ -> lex ys r (c + width) stack depth line_start tokens)
    (* Hexadecimal or binary integer: `0xff8800`, `0b0001_0101` *)
    | '0' :: (('x' | 'X' | 'b' | 'B') as base) :: after ->
        let word, ys = string_until (fun ch -> is_digit_letter ch || ch = '_') after in
        let width = 2 + String.length word in
        let text = String.make 1 '0' ^ String.make 1 base ^ word in
        let hex = base = 'x' || base = 'X' in
        let digit ch =
          match ch with
          | '0' .. '9' -> Some (Char.code ch - Char.code '0')
          | 'a' .. 'f' when hex -> Some (Char.code ch - Char.code 'a' + 10)
          | 'A' .. 'F' when hex -> Some (Char.code ch - Char.code 'A' + 10)
          | _ -> None
        in
        let radix = if hex then 16 else 2 in
        let fail message = raise (Lex_error (fi r c width, message)) in
        let kind = if hex then "hexadecimal" else "binary" in
        if word = "" then fail (Printf.sprintf "'%s' has no %s digits after it" text kind);
        if word.[0] = '_' || word.[String.length word - 1] = '_' then
          fail (Printf.sprintf "in '%s', '_' may only stand between two digits" text);
        let rec contains_double i =
          i + 1 < String.length word && ((word.[i] = '_' && word.[i + 1] = '_') || contains_double (i + 1))
        in
        if contains_double 0 then
          fail (Printf.sprintf "in '%s', '_' may only stand between two digits" text);
        let value =
          String.fold_left
            (fun acc ch ->
              if ch = '_' then acc
              else
                match digit ch with
                | Some d when d < radix ->
                    let next = (acc * radix) + d in
                    if next > max_int_literal then
                      fail (Printf.sprintf "integer literal '%s' is too large" text)
                    else next
                | _ -> fail (Printf.sprintf "'%c' is not a %s digit, in '%s'" ch kind text))
            0 word
        in
        lex ys r (c + width) stack depth line_start (TokInt (fi r c width, value) :: tokens)
    (* Integer, or float *)
    | x :: _ when is_digit x ->
        let y, ys = string_until is_digit rest in
        let fraction, after_fraction = scan_fraction ys in
        let exponent, after_exponent = scan_exponent after_fraction in
        if fraction = "" && exponent = "" then
          let width = String.length y in
          (* What a program may write down is fixed at the signed 32-bit
             range, whatever the host's own int is, so the front end
             refuses the same literals wherever it runs. What arithmetic
             may *produce* is a separate question the language leaves
             undefined (see PYKING.md, "Integers"). *)
          let value =
            match int_of_string_opt y with
            | Some value when value <= max_int_literal -> value
            | _ ->
                raise
                  (Lex_error
                     ( fi r c width,
                       Printf.sprintf "integer literal '%s' is too large" y ))
          in
          lex ys r (c + width) stack depth line_start
            (TokInt (fi r c width, value) :: tokens)
        else
          let text = y ^ fraction ^ exponent in
          let width = String.length text in
          (* No bound the way an integer literal has one: a literal past
             binary64's range is an infinity, which is IEEE's own answer
             and the same on every host and in both builds. *)
          lex after_exponent r (c + width) stack depth line_start
            (TokFloat (fi r c width, float_of_string text) :: tokens)
    (* Line comment *)
    | '#' :: xs ->
        let text, ys = string_until (fun ch -> ch <> '\n') xs in
        lex ys r (c + 1 + String.length text) stack depth line_start tokens
    (* String: plain, or with interpolations (`${e}`, `$name`) *)
    | '"' :: xs ->
        let parts, length, ys = scan_interpolated r c xs in
        let info = fi r c length in
        let tok =
          match parts with
          | [] -> TokString (info, "")
          | [ IText text ] -> TokString (info, text)
          | parts -> TokInterp (info, parts)
        in
        lex ys r (c + length) stack depth line_start (tok :: tokens)
    (* Raw String: every character as written -- no escapes, no
       interpolation -- up to the next double quote. *)
    | 'r' :: '"' :: xs ->
        let text, after = string_until (fun ch -> ch <> '"') xs in
        (match after with
        | [] ->
            raise
              (Lex_error
                 ( fi r (c + 2 + String.length text) 0,
                   "unexpected end of string literal" ))
        | _ -> ());
        let length = 3 + String.length text in
        lex (List.tl after) r (c + length) stack depth line_start
          (TokString (fi r c length, text) :: tokens)
    (* Char: one code point between single quotes *)
    | '\'' :: xs -> (
        let text, body_length, ys = scan_string file r c '\'' xs in
        let length = 1 + body_length in
        match Builtin.code_points text with
        | [ code ] ->
            lex ys r (c + length) stack depth line_start
              (TokChar (fi r c length, code) :: tokens)
        | [] ->
            raise
              (Lex_error
                 ( fi r c length,
                   "a Char literal holds one character, and '' holds none" ))
        | _ ->
            raise
              (Lex_error
                 ( fi r c length,
                   Printf.sprintf
                     "a Char literal holds one character; a String is \
                      written in double quotes: %s"
                     (Builtin.quote_string text) )))
    (* Operators that are user defined in real pyking. `++` is read as one
       token so that the parser can say `+` joins now. *)
    (* Compound assignment, read before the operators it starts with. *)
    | '<' :: '<' :: '=' :: xs ->
        lex xs r (c + 3) stack depth line_start (TokCompound (fi r c 3, "<<") :: tokens)
    | '>' :: '>' :: '=' :: xs ->
        lex xs r (c + 3) stack depth line_start (TokCompound (fi r c 3, ">>") :: tokens)
    | (('+' | '-' | '*' | '/' | '%' | '^' | '&' | '|') as op) :: '=' :: xs ->
        lex xs r (c + 2) stack depth line_start
          (TokCompound (fi r c 2, String.make 1 op) :: tokens)
    | '+' :: '+' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokConcat (fi r c 2) :: tokens)
    | '+' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokAdd (fi r c 1) :: tokens)
    | '-' :: '>' :: xs ->
        (* Pyking extension: single-expression `case` clauses *)
        lex xs r (c + 2) stack depth line_start (TokArrow (fi r c 2) :: tokens)
    | '-' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokSub (fi r c 1) :: tokens)
    | '*' :: xs
      when depth = 0
           && (match tokens with
              | [] -> true
              | (TokIndent _ | TokDedent _) :: _ -> true
              | t :: _ -> (token_info t).row2 < r) ->
        (* A statement starting `*p := v` (or `**pp := v`): each `*` a
           pointer's, since nothing before it on the line could be
           multiplied. *)
        let rec stars xs c tokens =
          match xs with
          | '*' :: more -> stars more (c + 1) (TokLineStar (fi r c 1) :: tokens)
          | _ -> lex xs r c stack depth line_start tokens
        in
        stars xs (c + 1) (TokLineStar (fi r c 1) :: tokens)
    | '*' :: '*' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokStarStar (fi r c 2) :: tokens)
    | '*' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokMul (fi r c 1) :: tokens)
    | '/' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokDiv (fi r c 1) :: tokens)
    | '%' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokPercent (fi r c 1) :: tokens)
    | '^' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokCaret (fi r c 1) :: tokens)
    | '!' :: '=' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokNotEq (fi r c 2) :: tokens)
    | '!' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokBang (fi r c 1) :: tokens)
    | '&' :: '&' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokAmpAmp (fi r c 2) :: tokens)
    | '&' :: xs
      when depth = 0
           && (match tokens with
              | [] -> true
              | (TokIndent _ | TokDedent _) :: _ -> true
              | t :: _ -> (token_info t).row2 < r) ->
        lex xs r (c + 1) stack depth line_start (TokLineAmp (fi r c 1) :: tokens)
    | '&' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokAmp (fi r c 1) :: tokens)
    | '?' :: '?' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokQuestionQuestion (fi r c 2) :: tokens)
    | '?' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokQuestion (fi r c 1) :: tokens)
    | '~' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokTilde (fi r c 1) :: tokens)
    | '<' :: '<' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokShiftLeft (fi r c 2) :: tokens)
    | '>' :: '>' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokShiftRight (fi r c 2) :: tokens)
    | '<' :: '=' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokLessThanEq (fi r c 2) :: tokens)
    | '<' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokLessThan (fi r c 1) :: tokens)
    | '>' :: '=' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokGreatThanEq (fi r c 2) :: tokens)
    | '>' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokGreatThan (fi r c 1) :: tokens)
    | '=' :: '=' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokEqEq (fi r c 2) :: tokens)
    | '=' :: '>' :: xs ->
        (* Not an operator: read so that the parser can say a lambda is
           now written `lam x. x + 1`. *)
        lex xs r (c + 2) stack depth line_start
          (TokFatArrow (fi r c 2) :: tokens)
    (* Language lex items *)
    | ':' :: '=' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokAssign (fi r c 2) :: tokens)
    | ':' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokColon (fi r c 1) :: tokens)
    | '=' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokEq (fi r c 1) :: tokens)
    | '(' :: xs ->
        lex xs r (c + 1) stack (depth + 1) line_start
          (TokLParen (fi r c 1) :: tokens)
    | ')' :: xs ->
        lex xs r (c + 1) stack (max 0 (depth - 1)) line_start
          (TokRParen (fi r c 1) :: tokens)
    | '[' :: xs ->
        lex xs r (c + 1) stack (depth + 1) line_start
          (TokLBracket (fi r c 1) :: tokens)
    | ']' :: xs ->
        lex xs r (c + 1) stack (max 0 (depth - 1)) line_start
          (TokRBracket (fi r c 1) :: tokens)
    | '.' :: '.' :: xs ->
        (* list-pattern rest marker: `..` / `..name` *)
        lex xs r (c + 2) stack depth line_start (TokDotDot (fi r c 2) :: tokens)
    | '.' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokDot (fi r c 1) :: tokens)
    | ',' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokComma (fi r c 1) :: tokens)
    | '|' :: '|' :: xs ->
        lex xs r (c + 2) stack depth line_start (TokBarBar (fi r c 2) :: tokens)
    | '|' :: xs ->
        lex xs r (c + 1) stack depth line_start (TokBar (fi r c 1) :: tokens)
    | ' ' :: xs -> lex xs r (c + 1) stack depth line_start tokens
    (* A non-breaking space (U+00A0) is a space, as text pasted from a
       slide or a web page writes one. *)
    | '\xC2' :: '\xA0' :: xs -> lex xs r (c + 2) stack depth line_start tokens
    | '\n' :: xs -> lex xs (r + 1) 0 stack depth (depth = 0) tokens
    (* Keywords and identifiers *)
    | x :: _ when is_letter x ->
        let word, after = string_until is_digit_letter rest in
        (* A qualified name -- `int::str` -- is one identifier that holds
           a `::`, so nothing after the lexer has to take one apart
           (docs/overloading.md). No space is allowed on either side,
           which is what keeps it clear of the block `:` and the
           annotation `:`. *)
        let y, ys, halves =
          match after with
          | ':' :: ':' :: (c :: _ as base_chars) when is_letter c ->
              let b, zs = string_until is_digit_letter base_chars in
              (word ^ "::" ^ b, zs, Some (word, b))
          | _ -> (word, after, None)
        in
        let length = String.length y in
        let tok =
          match halves with
          | Some (q, b) ->
              let reserved = if List.mem q keywords then q else b in
              if List.mem q keywords || List.mem b keywords then
                raise
                  (Lex_error
                     ( fi r c length,
                       Printf.sprintf
                         "'%s' is not a name: '%s' is a keyword, and a \
                          qualified name is made of two ordinary names"
                         y reserved ))
              else TokIdent (fi r c length, y)
          | None ->
              if List.mem y keywords then
                match keyword_token y (fi r c length) with
                | Some t -> t
                | None -> TokIdent (fi r c length, y)
              else TokIdent (fi r c length, y)
        in
        lex ys r (c + length) stack depth line_start (tok :: tokens)
    | [] ->
        let rec close stack tokens =
          match stack with
          | top :: outer when top > 0 -> close outer (TokDedent (fi r c 0) :: tokens)
          | _ -> tokens
        in
        List.rev (close stack tokens)
    | x :: _ ->
        raise
          (Lex_error (fi r c 1, Printf.sprintf "unexpected character '%c'" x))
  (* An interpolated String's body, after its opening quote at r/c: its
     pieces in order, the source characters it takes (both quotes
     counted), and what follows it. A `${...}` is lexed as an
     expression, on its own and as if inside brackets, so it may hold
     any expression -- a String of its own included. *)
  and scan_interpolated r c chars =
    let text = Buffer.create 16 in
    let flush parts =
      if Buffer.length text = 0 then parts
      else (
        let piece = IText (Buffer.contents text) in
        Buffer.clear text;
        piece :: parts)
    in
    let rec scan consumed parts rest =
      let col = c + 1 + consumed in
      match rest with
      | [] -> raise (Lex_error (fi r col 0, "unexpected end of string literal"))
      | '\\' :: e :: xs when escape_char e <> None ->
          Buffer.add_char text (Option.get (escape_char e));
          scan (consumed + 2) parts xs
      | '\\' :: e :: _ ->
          raise (Lex_error (fi r col 2, Printf.sprintf "unknown escape sequence '\\%c'" e))
      | '"' :: xs -> (List.rev (flush parts), consumed + 2, xs)
      | '$' :: '{' :: xs -> (
          match interpolation_body xs with
          | None ->
              raise
                (Lex_error
                   ( fi r col 2,
                     "this '${' is not closed: an interpolation ends with '}' \
                      before the String's closing quote" ))
          | Some (body, after) ->
              let width = 3 + List.length body in
              let inner = lex body r (col + 2) [ 0 ] 1 false [] in
              if inner = [] then
                raise
                  (Lex_error
                     ( fi r col width,
                       "'${}' holds no expression: write one inside it, or '\\$' \
                        for a '$' of its own" ));
              scan (consumed + width) (IExpr (fi r col width, inner) :: flush parts) after)
      | '$' :: (x :: _ as name) when is_letter x -> (
          let word, after = string_until is_digit_letter name in
          let width = 1 + String.length word in
          match lex (chars_of_string word) r (col + 1) [ 0 ] 1 false [] with
          | [ (TokIdent _ as name) ] ->
              scan (consumed + width) (IExpr (fi r col width, [ name ]) :: flush parts) after
          | _ ->
              raise
                (Lex_error
                   ( fi r col width,
                     Printf.sprintf
                       "'$%s' interpolates no name: '%s' is a keyword. Write \
                        '${...}' for an expression, or '\\$' for a '$' of its own"
                       word word )))
      | ch :: xs ->
          Buffer.add_char text ch;
          scan (consumed + 1) parts xs
    in
    scan 0 [] chars
  in
  lex chars 1 0 [ 0 ] 0 true []
