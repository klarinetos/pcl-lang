(* Three-address-code interpreter ("tci") - executes the exact quadruples
   Tac.generate produces, rather than the AST (that's what interp.ml, on
   the interpreter-phase1-2/interpreter-phase3 branches, already does).
   The point of this one is different: it verifies that the GENERATED
   INSTRUCTION STREAM ITSELF is runnable and correct, which a hand-trace
   of the .imm text (done once already - see guide/TAC_WALKTHROUGH.md)
   can't fully rule out on its own. See guide/TCI_WALKTHROUGH.md for the
   full design writeup, especially why a quadruple interpreter still
   needs a small amount of information *alongside* the flat instruction
   stream (per-unit parameter/local metadata), not purely derivable from
   the quadruples' own text - the same thing a real Phase 6 backend would
   also need from its own symbol-table pass, not something invented just
   to make this interpreter's life easier. *)

open Tac

(* --- Values and storage --------------------------------------------------
   Deliberately the same shape as interp.ml's: "address" in this
   interpreter means an OCaml value ref (a cell), not a byte offset - a
   faithful reading of Tac.ml's intentionally symbolic `array`/`addr`
   opcodes (no byte-stride is ever baked into the quadruples; a real
   backend would compute one, but a structured-value interpreter doesn't
   need to - see the walkthrough).

   There is no boolean variant: the TAC emits true/false as 1/0 (SPEC.md
   §3's representation), and nil as 0, so booleans are plain VInt and a
   VInt 0 found where a pointer is expected means nil. *)
type value =
  | VInt of int
  | VReal of float
  | VChar of char
  | VArray of cell array
  | VPtr of cell option

and cell = value ref

exception Runtime_error of string

let error msg = raise (Runtime_error msg)

let rec default_value (t : Ast.typ) : value =
  match t with
  | Ast.TInteger -> VInt 0
  | Ast.TReal -> VReal 0.0
  | Ast.TBoolean -> VInt 0
  | Ast.TChar -> VChar '\000'
  | Ast.TArray (Some n, elem) -> VArray (Array.init n (fun _ -> ref (default_value elem)))
  | Ast.TArray (None, _) -> error "cannot default-initialize an unsized array type"
  | Ast.TPointer _ -> VPtr None

let coerce_to (target : Ast.typ) (v : value) : value =
  match (target, v) with Ast.TReal, VInt n -> VReal (float_of_int n) | _ -> v

(* --- Per-unit metadata (params/locals/return type) ------------------------
   NOT derivable from the flat quadruple text alone - Tac.ml deliberately
   leaves parameter binding and local-variable allocation implicit in the
   instruction stream (see the walkthrough), the same way a real backend
   consults its own symbol-table pass rather than re-deriving
   declarations from assembly text. This walks the *same* AST
   tci_main.ml already parsed, purely for this structural metadata - it
   does not re-derive or trust any computed VALUE from that walk, only
   shapes (names/types/by-ref), so this isn't "cheating" by reusing
   precomputed results. *)
type unit_meta = {
  uparams : (string * bool * Ast.typ) list; (* name, by_ref, type - in declaration order *)
  ulocals : (string * Ast.typ) list;
  uret : Ast.typ option;
  uparent : string option; (* immediately-enclosing unit's name; None only for the top level *)
}

let flat_params (hdr : Ast.header) =
  List.concat_map (fun pm -> List.map (fun n -> (n, pm.Ast.by_ref, pm.Ast.ptyp)) pm.Ast.pnames) hdr.Ast.hparams

let flat_locals (b : Ast.body) =
  List.concat_map
    (function
      | Ast.LVar groups -> List.concat_map (fun g -> List.map (fun n -> (n, g.Ast.vtyp)) g.Ast.vnames) groups
      | _ -> [])
    b.Ast.locals

(* Collects every structural unit's metadata by name, including each
   one's immediately-enclosing unit (uparent) - needed because a nested
   unit CAN read/write a variable declared in an enclosing one
   (test/reverse.pcl's own "procedure reverse" does exactly this,
   reading/writing the top-level "var r" - a real case this interpreter
   initially got wrong, not a hypothetical; see
   guide/TCI_WALKTHROUGH.md's "what building this actually found"
   section). If two different scopes each declare their own nested unit
   with the same name, later entries overwrite earlier ones here,
   exactly mirroring the same ambiguity Tac.ml's own flat
   begin_block/end_block naming already has - not introduced by this
   interpreter, inherited from it; not hit by any of the 6 canonical
   test files. *)
let collect_units (prog : Ast.program) : (string, unit_meta) Hashtbl.t =
  let tbl = Hashtbl.create 16 in
  let rec walk_body (parent_name : string) (b : Ast.body) =
    List.iter
      (function
        | Ast.LSub sub ->
            Hashtbl.replace tbl sub.Ast.shdr.Ast.hname
              { uparams = flat_params sub.Ast.shdr;
                ulocals = flat_locals sub.Ast.sbody;
                uret = sub.Ast.shdr.Ast.hret;
                uparent = Some parent_name };
            walk_body sub.Ast.shdr.Ast.hname sub.Ast.sbody
        | _ -> ())
      b.Ast.locals
  in
  (* Keyed by Tac.main_block_name (the reserved word "program"), not
     prog.pname - see Tac.ml's own comment on why: the program's own
     name is just another identifier, free to collide with a nested
     unit's name declared inside it (test/reverse.pcl does exactly
     this). *)
  Hashtbl.replace tbl Tac.main_block_name { uparams = []; ulocals = flat_locals prog.Ast.pbody; uret = None; uparent = None };
  walk_body Tac.main_block_name prog.Ast.pbody;
  tbl

(* --- Locating each unit's own instruction span -----------------------------
   A stack-based scan (begin_block pushes, end_block pops) handles
   NESTING correctly (hanoi.pcl's own quadruples textually CONTAIN
   move's begin_block..end_block before hanoi's own statements), pairing
   markers by stack discipline rather than by name. *)
type layout = {
  quads : quad array;
  begin_idx : (string, int) Hashtbl.t; (* unit name -> index of its own begin_block *)
  match_end : (int, int) Hashtbl.t; (* begin_block index -> its matching end_block index *)
}

let build_layout (quads : quad list) : layout =
  let quads = Array.of_list quads in
  let begin_idx = Hashtbl.create 16 and match_end = Hashtbl.create 16 in
  let stack = ref [] in
  Array.iteri
    (fun i q ->
      match (q.op, q.res) with
      | "begin_block", Some name ->
          Hashtbl.replace begin_idx name i;
          stack := i :: !stack
      | "end_block", Some _ -> (
          match !stack with
          | top :: rest ->
              Hashtbl.replace match_end top i;
              stack := rest
          | [] -> failwith "internal error: end_block with no matching begin_block")
      | _ -> ())
    quads;
  { quads; begin_idx; match_end }

let entry_of layout name =
  match Hashtbl.find_opt layout.begin_idx name with
  | Some i -> i + 1
  | None -> error (Printf.sprintf "internal error: no begin_block for unit '%s'" name)

let span_of layout name =
  let b = Hashtbl.find layout.begin_idx name in
  (b, Hashtbl.find layout.match_end b)

(* Labels are unique only within one unit's own span (Tac.ml's $L<n>
   counter restarts per unit), so scan just that span and skip any nested
   unit's sub-span. *)
let build_label_table (layout : layout) (name : string) : (string, int) Hashtbl.t =
  let b, e = span_of layout name in
  let tbl = Hashtbl.create 8 in
  let i = ref (b + 1) in
  while !i < e do
    (match (layout.quads.(!i).op, layout.quads.(!i).res) with
    | "label", Some l -> Hashtbl.replace tbl l !i
    | "begin_block", Some _ -> i := Hashtbl.find layout.match_end !i
    | _ -> ());
    incr i
  done;
  tbl

(* --- Activation records and the call stack --------------------------------
   An activation's own "result" (for a function) lives in `vars` under
   the name "result" like any other variable, rather than as a separate
   field - so `addr "result"`/ordinary reads-and-writes of it (exactly
   as SPEC.md §5.1 describes "result" as an ordinary l-value) go through
   the same name-lookup path as everything else, with no risk of a
   second, disconnected copy.

   `parent` is the LEXICAL (static) enclosing activation, captured at
   call time by walking the CALLER's own parent chain up to the unit's
   statically-known enclosing unit (see make_frame) - the same idea as
   interp.ml's `proc.penv`, needed for exactly the same reason: a nested
   unit can read/write a variable declared in an enclosing one
   (test/reverse.pcl's "procedure reverse" reads/writes the top-level
   "var r" - see the module comment on collect_units). This is lexical,
   not dynamic, scoping: the parent is who STATICALLY encloses this
   unit's declaration, not whoever happens to have called it. *)
type frame = {
  uname : string;
  vars : (string, cell) Hashtbl.t;
  labels : (string, int) Hashtbl.t;
  has_result : bool;
  return_into : cell option; (* where to deposit this call's result in the CALLER's frame, if any *)
  parent : frame option;
  mutable pc : int;
}

(* Temps ($t<n>) are local to the unit that created them, and every
   unit's counter restarts at 0 - so a temp must never be looked up in an
   enclosing activation, unlike a declared variable. *)
let is_temp (name : string) : bool = name.[0] = '$'

let rec find_cell (fr : frame) (name : string) : cell option =
  match Hashtbl.find_opt fr.vars name with
  | Some c -> Some c
  | None -> if is_temp name then None else Option.bind fr.parent (fun p -> find_cell p name)

let cell_for_write (fr : frame) (name : string) : cell =
  match find_cell fr name with
  | Some c -> c
  | None ->
      (* Only reached for a temp's first write (every declared name is
         pre-populated in the right frame at make_frame time, found above
         via find_cell) - so always created in THIS frame, never a
         parent's. *)
      let c = ref (VInt 0) in
      Hashtbl.replace fr.vars name c;
      c

let cell_for_read (fr : frame) (name : string) : cell =
  match find_cell fr name with
  | Some c -> c
  | None -> error (Printf.sprintf "internal error: read of '%s' before it was ever written, in this activation or any enclosing one" name)

let is_literal (s : string) : bool =
  String.length s > 0 && (match s.[0] with '0' .. '9' | '\'' | '"' -> true | _ -> false)

(* Inverse of Tac.ml's render_int/render_real/render_char - reuses
   OCaml's own Scanf %C for chars rather than re-implementing PCL's
   escape table a third time (lexer.mll and interp.ml each already have
   their own copy). *)
let parse_literal (s : string) : value =
  if s.[0] = '\'' then VChar (Scanf.sscanf s "%C" (fun c -> c))
  else if String.contains s '.' || String.contains s 'e' || String.contains s 'E' then VReal (float_of_string s)
  else VInt (int_of_string s)

let eval_operand (fr : frame) (s : string) : value = if is_literal s then parse_literal s else !(cell_for_read fr s)
let req = function Some s -> s | None -> error "internal error: expected an operand, found none"

(* --- Array-value dispatch --------------------------------------------------
   `array base idx -> result` (address of base[idx]): base's CURRENT
   VALUE decides whether it is a plain array variable (holds VArray
   directly) or a pointer-to-array (holds VPtr (Some c) where !c is
   VArray) - both look identical as plain TAC operand text (base is just
   a name either way; Tac.ml's gen_lvalue_base deliberately renders both
   forms the same way), disambiguated here purely by what value is
   actually found at runtime. *)
let array_cells (fr : frame) (base_name : string) : cell array =
  match eval_operand fr base_name with
  | VArray cells -> cells
  | VPtr (Some c) -> ( match !c with VArray cells -> cells | _ -> error "array base is a pointer to a non-array value")
  | VPtr None | VInt 0 -> error "dereference of nil pointer"
  | _ -> error "array base is neither an array nor a pointer to one"

let as_ptr_cell = function
  | VPtr (Some c) -> c
  | VPtr None | VInt 0 -> error "dereference of nil pointer"
  | _ -> error "expected a pointer value"

(* --- Arithmetic / relational evaluation ------------------------------------ *)

let as_real = function VInt n -> float_of_int n | VReal f -> f | _ -> error "expected a number"

let arith op a b =
  match (op, a, b) with
  | "+", VInt x, VInt y -> VInt (x + y)
  | "+", _, _ -> VReal (as_real a +. as_real b)
  | "-", VInt x, VInt y -> VInt (x - y)
  | "-", _, _ -> VReal (as_real a -. as_real b)
  | "*", VInt x, VInt y -> VInt (x * y)
  | "*", _, _ -> VReal (as_real a *. as_real b)
  | "/", _, _ -> VReal (as_real a /. as_real b)
  | "div", VInt x, VInt y -> if y = 0 then error "division by zero (div)" else VInt (x / y)
  | "mod", VInt x, VInt y -> if y = 0 then error "division by zero (mod)" else VInt (x mod y)
  | _ -> error (Printf.sprintf "internal error: '%s' is not a value-producing arithmetic opcode for these operands" op)

let values_equal a b =
  match (a, b) with
  | (VInt _ | VReal _), (VInt _ | VReal _) -> as_real a = as_real b
  | VChar x, VChar y -> x = y
  | VPtr None, (VPtr None | VInt 0) | VInt 0, VPtr None -> true
  | VPtr (Some _), VInt 0 | VInt 0, VPtr (Some _) -> false
  | VPtr (Some x), VPtr (Some y) -> x == y
  | VPtr _, VPtr _ -> false
  | _ -> error "= / <> require two comparable values"

let relop op a b =
  match op with
  | "=" -> values_equal a b
  | "<>" -> not (values_equal a b)
  | "<" -> as_real a < as_real b
  | "<=" -> as_real a <= as_real b
  | ">" -> as_real a > as_real b
  | ">=" -> as_real a >= as_real b
  | _ -> error (Printf.sprintf "internal error: '%s' is not a relational opcode" op)

(* --- The standard library ---------------------------------------------------
   Consumes already-evaluated arguments collected from `par` instructions
   - unlike interp.ml's try_builtin, there is no AST expression left to
   evaluate here. A by-reference argument's "value" is the already-
   resolved target CELL itself (Either.Right); by-value is a plain value
   (Either.Left) - matching exactly how `par`'s own two modes (REF/CV)
   are interpreted below in `do_par`. *)
(* All reads share one buffer holding the unread rest of the current line,
   newline included. Mixing Scanf with input_line would not work: Scanf
   reads ahead, so a readString after a readInteger would see nothing. *)
let input_rest = ref ""

let fill () = if !input_rest = "" then try input_rest := input_line stdin ^ "\n" with End_of_file -> ()
let drop n = input_rest := String.sub !input_rest n (String.length !input_rest - n)
let is_space c = c = ' ' || c = '\t' || c = '\r' || c = '\n'

(* The next whitespace-delimited word; if nothing but whitespace follows
   it on its line, the rest of the line is consumed too. *)
let rec read_word () : string =
  fill ();
  if !input_rest = "" then error "unexpected end of input";
  if is_space !input_rest.[0] then (drop 1; read_word ())
  else begin
    let len = String.length !input_rest in
    let rec stop i = if i < len && not (is_space !input_rest.[i]) then stop (i + 1) else i in
    let n = stop 0 in
    let word = String.sub !input_rest 0 n in
    drop n;
    if String.for_all is_space !input_rest then input_rest := "";
    word
  end

let read_char () : char =
  fill ();
  if !input_rest = "" then error "unexpected end of input";
  let c = !input_rest.[0] in
  drop 1;
  c

(* SPEC.md §8.1: up to the next newline, which is consumed but not stored;
   anything beyond [max_chars] is left for the next read. *)
let read_line (max_chars : int) : string =
  fill ();
  let len = String.length !input_rest in
  let eol = match String.index_opt !input_rest '\n' with Some i -> i | None -> len in
  let n = min eol max_chars in
  let line = String.sub !input_rest 0 n in
  drop (if n = eol && eol < len then n + 1 else n);
  line

let read_number convert what =
  let w = read_word () in
  match convert w with Some v -> v | None -> error (Printf.sprintf "expected %s, got '%s'" what w)

let char_array_cells (v : value) : cell array = match v with VArray cells -> cells | _ -> error "expected a char array argument"

let try_builtin (name : string) (raw_args : (value, cell) Either.t list) : value option option =
  let varg n = match List.nth raw_args n with Either.Left v -> v | Either.Right c -> !c in
  let carg n = match List.nth raw_args n with Either.Right c -> c | Either.Left _ -> error (name ^ ": expected a by-reference argument") in
  match name with
  | "writeInteger" -> ( match varg 0 with VInt n -> print_string (string_of_int n) | _ -> error "writeInteger: not an integer"); Some None
  | "writeBoolean" -> ( match varg 0 with VInt b -> print_string (if b <> 0 then "true" else "false") | _ -> error "writeBoolean: not a boolean"); Some None
  | "writeChar" -> ( match varg 0 with VChar c -> print_char c | _ -> error "writeChar: not a char"); Some None
  | "writeReal" -> (
      match varg 0 with
      | VReal f -> Printf.printf "%g" f
      | VInt n -> Printf.printf "%g" (float_of_int n)
      | _ -> error "writeReal: not a real");
      Some None
  | "writeString" ->
      let cells = char_array_cells !(carg 0) in
      (try
         let i = ref 0 in
         while !(cells.(!i)) <> VChar '\000' do
           (match !(cells.(!i)) with VChar c -> print_char c | _ -> error "writeString: not a char array");
           incr i
         done
       with Invalid_argument _ -> ());
      Some None
  | "readInteger" -> Some (Some (VInt (read_number int_of_string_opt "an integer")))
  | "readBoolean" -> Some (Some (VInt (if read_word () = "true" then 1 else 0)))
  | "readChar" -> Some (Some (VChar (read_char ())))
  | "readReal" -> Some (Some (VReal (read_number float_of_string_opt "a real")))
  | "readString" ->
      let size = match varg 0 with VInt n -> n | _ -> error "readString: size not an integer" in
      if size < 1 then error "readString: size must be positive";
      let cells = char_array_cells !(carg 1) in
      let line = read_line (size - 1) in
      let n = String.length line in
      for i = 0 to n - 1 do
        cells.(i) := VChar line.[i]
      done;
      cells.(n) := VChar '\000';
      Some None
  | "abs" -> ( match varg 0 with VInt n -> Some (Some (VInt (abs n))) | _ -> error "abs: not an integer")
  | "fabs" -> Some (Some (VReal (Float.abs (as_real (varg 0)))))
  | "sqrt" -> Some (Some (VReal (sqrt (as_real (varg 0)))))
  | "sin" -> Some (Some (VReal (sin (as_real (varg 0)))))
  | "cos" -> Some (Some (VReal (cos (as_real (varg 0)))))
  | "tan" -> Some (Some (VReal (tan (as_real (varg 0)))))
  | "arctan" -> Some (Some (VReal (atan (as_real (varg 0)))))
  | "exp" -> Some (Some (VReal (exp (as_real (varg 0)))))
  | "ln" -> Some (Some (VReal (log (as_real (varg 0)))))
  | "pi" -> Some (Some (VReal (4.0 *. atan 1.0)))
  | "trunc" -> Some (Some (VInt (int_of_float (Float.trunc (as_real (varg 0))))))
  | "round" -> Some (Some (VInt (int_of_float (Float.round (as_real (varg 0))))))
  | "ord" -> ( match varg 0 with VChar c -> Some (Some (VInt (Char.code c))) | _ -> error "ord: not a char")
  | "chr" -> ( match varg 0 with VInt n -> Some (Some (VChar (Char.chr n))) | _ -> error "chr: not an integer")
  | _ -> None

(* --- The main interpreter loop --------------------------------------------- *)

let run (prog : Ast.program) (quads : quad list) : unit =
  let units = collect_units prog in
  let layout = build_layout quads in
  let label_cache : (string, (string, int) Hashtbl.t) Hashtbl.t = Hashtbl.create 16 in
  let labels_of name =
    match Hashtbl.find_opt label_cache name with
    | Some t -> t
    | None ->
        let t = build_label_table layout name in
        Hashtbl.replace label_cache name t;
        t
  in
  let unit_meta name =
    match Hashtbl.find_opt units name with
    | Some m -> m
    | None -> error (Printf.sprintf "internal error: no declaration metadata for unit '%s'" name)
  in
  let call_stack : frame list ref = ref [] in
  let current () = match !call_stack with f :: _ -> f | [] -> error "internal error: no active call frame" in
  (* A stack, not a list the next `call` drains: in f(a, g(b)) the TAC is
     "par a; par b; call g; par t; call f", so each call must take only
     its own argument count (its a2 field) off the top. *)
  let pending_args : (value, cell) Either.t list ref = ref [] in
  let take_args (n : int) =
    let rec go n acc rest =
      if n = 0 then (acc, rest)
      else match rest with a :: tl -> go (n - 1) (a :: acc) tl | [] -> error "internal error: 'call' without enough 'par'"
    in
    let args, rest = go n [] !pending_args in
    pending_args := rest;
    args
  in
  let rec lexical_ancestor (fr : frame) (name : string) : frame =
    if fr.uname = name then fr
    else match fr.parent with
      | Some p -> lexical_ancestor p name
      | None -> error (Printf.sprintf "internal error: enclosing unit '%s' is not active" name)
  in
  let make_frame ?return_into ?caller (name : string) (meta : unit_meta) (args : (value, cell) Either.t list) : frame =
    let vars = Hashtbl.create 16 in
    (try
       List.iter2
         (fun (pname, by_ref, ptyp) arg ->
           match (by_ref, arg) with
           | true, Either.Right c -> Hashtbl.replace vars pname c
           | true, Either.Left _ -> error (Printf.sprintf "internal error: by-ref formal '%s' bound to a bare value" pname)
           | false, Either.Left v -> Hashtbl.replace vars pname (ref (coerce_to ptyp v))
           | false, Either.Right c -> Hashtbl.replace vars pname (ref (coerce_to ptyp !c)))
         meta.uparams args
     with Invalid_argument _ -> error (Printf.sprintf "internal error: '%s': argument count does not match formal count" name));
    List.iter (fun (lname, ltyp) -> Hashtbl.replace vars lname (ref (default_value ltyp))) meta.ulocals;
    let has_result = meta.uret <> None in
    if has_result then Hashtbl.replace vars "result" (ref (default_value (Option.get meta.uret)));
    let parent =
      match (meta.uparent, caller) with Some p, Some c -> Some (lexical_ancestor c p) | _ -> None
    in
    { uname = name; vars; labels = labels_of name; has_result; return_into; parent; pc = entry_of layout name }
  in
  let do_par (fr : frame) (q : quad) : unit =
    let v =
      match q.a2 with
      | Some "REF" -> Either.Right (as_ptr_cell (eval_operand fr (req q.a1)))
      | Some "CV" -> Either.Left (eval_operand fr (req q.a1))
      | _ -> error "internal error: 'par' with an unrecognized mode"
    in
    pending_args := v :: !pending_args;
    fr.pc <- fr.pc + 1
  in
  let do_call (fr : frame) (name : string) : unit =
    let args = take_args (int_of_string (req layout.quads.(fr.pc).a2)) in
    (* A user unit shadows a built-in of the same name (SPEC.md §8). *)
    match if Hashtbl.mem units name then None else try_builtin name args with
    | Some result ->
        (match (result, (layout.quads.(fr.pc)).res) with Some v, Some dest -> (cell_for_write fr dest) := v | _ -> ());
        fr.pc <- fr.pc + 1
    | None ->
        let meta = unit_meta name in
        let dest = match (layout.quads.(fr.pc)).res with Some d -> Some (cell_for_write fr d) | None -> None in
        fr.pc <- fr.pc + 1;
        (* fr now correctly resumes right after this `call` once the
           callee frame below finishes and is popped. *)
        let callee = make_frame ?return_into:dest ~caller:fr name meta args in
        call_stack := callee :: !call_stack
  in
  (* One step: execute the instruction at the current frame's pc. *)
  let step () : unit =
    let fr = current () in
    let q = layout.quads.(fr.pc) in
    match q.op with
    | "begin_block" ->
        (* Reached by falling through from the ENCLOSING unit's own
           instructions (never via a call's jump-in, which targets
           entry_of = one past this index) - a nested declaration,
           entered only via its own explicit `call`, never inline. *)
        fr.pc <- Hashtbl.find layout.match_end fr.pc + 1
    | "end_block" ->
        if fr.has_result then Option.iter (fun dest -> dest := !(cell_for_read fr "result")) fr.return_into;
        call_stack := List.tl !call_stack
    | ":=" -> (cell_for_write fr (req q.res)) := eval_operand fr (req q.a1); fr.pc <- fr.pc + 1
    | "+" | "-" | "*" | "/" | "div" | "mod" ->
        let a = eval_operand fr (req q.a1) and b = eval_operand fr (req q.a2) in
        (cell_for_write fr (req q.res)) := arith q.op a b;
        fr.pc <- fr.pc + 1
    | "uminus" ->
        let r = match eval_operand fr (req q.a1) with VInt n -> VInt (-n) | VReal f -> VReal (-.f) | _ -> error "uminus: not a number" in
        (cell_for_write fr (req q.res)) := r;
        fr.pc <- fr.pc + 1
    | "addr" -> (cell_for_write fr (req q.res)) := VPtr (Some (cell_for_write fr (req q.a1))); fr.pc <- fr.pc + 1
    | "array" ->
        let cells = array_cells fr (req q.a1) in
        let idx = match eval_operand fr (req q.a2) with VInt n -> n | _ -> error "array index is not an integer" in
        if idx < 0 || idx >= Array.length cells then
          error (Printf.sprintf "array index %d out of bounds (size %d)" idx (Array.length cells));
        (cell_for_write fr (req q.res)) := VPtr (Some cells.(idx));
        fr.pc <- fr.pc + 1
    | "=*" -> (cell_for_write fr (req q.res)) := !(as_ptr_cell (eval_operand fr (req q.a1))); fr.pc <- fr.pc + 1
    | "*=" -> (as_ptr_cell (eval_operand fr (req q.a1))) := eval_operand fr (req q.a2); fr.pc <- fr.pc + 1
    | "data" ->
        let s = Scanf.sscanf (req q.a1) "%S" (fun s -> s) in
        let with_nul = s ^ "\000" in
        (cell_for_write fr (req q.res)) := VArray (Array.init (String.length with_nul) (fun i -> ref (VChar with_nul.[i])));
        fr.pc <- fr.pc + 1
    | "=" | "<>" | "<" | "<=" | ">" | ">=" ->
        let a = eval_operand fr (req q.a1) and b = eval_operand fr (req q.a2) in
        fr.pc <- (if relop q.op a b then Hashtbl.find fr.labels (req q.res) else fr.pc + 1)
    | "jump" -> fr.pc <- Hashtbl.find fr.labels (req q.res)
    | "label" -> fr.pc <- fr.pc + 1
    | "par" -> do_par fr q
    | "call" -> do_call fr (req q.a1)
    | "new" ->
        (cell_for_write fr (req q.res)) := VPtr (Some (ref (VInt 0)));
        (* The pointee's contents are deliberately an arbitrary
           placeholder - SPEC.md §6 doesn't promise new's object starts
           with any particular value, and Tac.ml's own SNew codegen never
           emits an initializing write either (see guide/TAC_WALKTHROUGH.md
           and guide/TCI_WALKTHROUGH.md). *)
        fr.pc <- fr.pc + 1
    | "newarr" ->
        let n = match eval_operand fr (req q.a2) with VInt n -> n | _ -> error "newarr: count is not an integer" in
        if n <= 0 then error "newarr: size must be positive";
        (cell_for_write fr (req q.res)) := VPtr (Some (ref (VArray (Array.init n (fun _ -> ref (VInt 0))))));
        fr.pc <- fr.pc + 1
    | "dispose" | "disposearr" ->
        (* No observable effect of its own in a garbage-collected host
           language - the pointer variable's own nil-ing is a SEPARATE
           `*=` instruction Tac.ml always emits right after this one. *)
        fr.pc <- fr.pc + 1
    | other -> error (Printf.sprintf "internal error: unknown opcode '%s'" other)
  in
  let meta = unit_meta Tac.main_block_name in
  let root = make_frame Tac.main_block_name meta [] in
  call_stack := [ root ];
  while !call_stack <> [] do
    step ()
  done
