(* Phase 4: Intermediate Code Generation. Lowers an already-checked AST
   (Semantic.check_program must have returned [] errors first - see
   main.ml) into a flat list of three-address-code quadruples.

   SPEC.md §9 only fixes the OUTER format ("quadruples formatted
   equivalently to printf('%d: %s, %s, %s, %s\n', ...)"), deferring the
   actual opcode set to "the book and the lectures" - material this repo
   doesn't have access to. The op mnemonics below are therefore our own,
   chosen to match the classic Aho/Sethi/Ullman "quadruple" scheme (the
   same one the SPEC caveat is almost certainly pointing at), NOT
   confirmed against the actual course slides. If those turn out to use
   different names for the same operations, only the printer/opcode
   strings here need to change - the generation logic itself (what gets
   emitted, in what order) is independent of what the opcodes are called.
   See guide/TAC_WALKTHROUGH.md for the full design writeup and the
   opcode reference table.

   The quadruples carry no types and no addressing for enclosing units'
   variables; a backend gets both from the unit_info side table that
   generate_full returns. A by-reference parameter is referenced by name
   like any local; only the call site passes an address. *)

open Ast

exception Not_supported of string

(* The top-level program's own begin_block/end_block name. Deliberately
   NOT prog.pname: SPEC.md §4's grammar makes the program name just
   another identifier, free to collide with a nested unit's own name
   declared inside it (test/reverse.pcl does exactly this - "program
   reverse;" containing its own "procedure reverse"), which would make
   generate's two begin_block markers indistinguishable by name. "program"
   is a reserved keyword (SPEC.md §1), so no declared identifier can ever
   equal it - a safe sentinel with no actual collision risk, unlike
   reusing the program's own (user-chosen) name. *)
let main_block_name = "program"

type quad = { op : string; a1 : string option; a2 : string option; res : string option }

(* --- Per-unit side table -------------------------------------------------
   What the quadruples alone do not say, and a backend needs: each unit's
   place in the nesting, its variables, and the type of every temporary. *)
type unit_info = {
  id : string; (* unique across the program; the begin_block/call name *)
  name : string; (* as in the source: the program's name for main *)
  parent : unit_info option;
  level : int; (* 0 for the main program *)
  params : (string * bool * typ) list; (* name, by_ref, type *)
  ret : typ option;
  mutable locals : (string * typ) list;
  visible : (string, unit_info) Hashtbl.t; (* variable name -> declaring unit *)
  temps : (string, typ) Hashtbl.t;
}

(* --- Per-generation mutable state -------------------------------------- *)

type state = {
  mutable cur : unit_info;
  mutable units_rev : unit_info list;
  ids : (string, unit) Hashtbl.t; (* unit ids already taken *)
  mutable quads_rev : quad list; (* built up reversed, for O(1) append *)
  mutable temp_n : int; (* reset per structural unit *)
  mutable label_n : int; (* reset per structural unit *)
  st : Symtab.t; (* re-walked here exactly as Semantic walks it, so call sites can resolve a name to its ESub signature (formal by-ref flags, return-or-not) - see the module comment above for why plain variable reads don't need this *)
}

let new_unit ~id ~name ~parent ~params ~ret =
  let level, visible =
    match parent with
    | Some p -> (p.level + 1, Hashtbl.copy p.visible)
    | None -> (0, Hashtbl.create 16)
  in
  let u = { id; name; parent; level; params; ret; locals = []; visible; temps = Hashtbl.create 16 } in
  List.iter (fun (n, _, _) -> Hashtbl.replace u.visible n u) params;
  u

let emit st op a1 a2 res = st.quads_rev <- { op; a1; a2; res } :: st.quads_rev

let new_temp st (ty : typ) =
  let t = Printf.sprintf "$t%d" st.temp_n in
  st.temp_n <- st.temp_n + 1;
  Hashtbl.replace st.cur.temps t ty;
  t

(* The static type of any operand: temp, variable or literal. *)
let type_of st (op : string) : typ =
  match op.[0] with
  | '$' -> Hashtbl.find st.cur.temps op
  | '\'' -> TChar
  | '0' .. '9' -> if String.contains op '.' || String.contains op 'e' then TReal else TInteger
  | _ when op = "result" -> Option.get st.cur.ret
  | _ -> (
      match Symtab.lookup st.st op with
      | Some (Symtab.EVar t) | Some (Symtab.EParam (_, t)) -> t
      | _ -> failwith ("internal error: no type for operand " ^ op))

let pointee st op =
  match type_of st op with TPointer t -> t | _ -> failwith ("internal error: not an address: " ^ op)

let fresh_id st name =
  let rec go k =
    let id = if k = 0 then name else Printf.sprintf "%s$%d" name k in
    if Hashtbl.mem st.ids id then go (k + 1) else id
  in
  let id = go 0 in
  Hashtbl.replace st.ids id ();
  id

let new_label st =
  let l = Printf.sprintf "$L%d" st.label_n in
  st.label_n <- st.label_n + 1;
  l

(* A user label is safe to emit verbatim: generated temps and labels are
   prefixed with '$', which no PCL identifier can contain. *)
let user_label name = name

(* --- Literal rendering --------------------------------------------------
   Booleans render as "0"/"1" (not "true"/"false" text) to match SPEC.md
   §3's declared runtime representation (false = 0, true = 1) - the form
   a backend will want directly, rather than a symbolic name it would
   have to translate back. Chars reuse the exact %C convention main.ml's
   own AST printer already uses, for one consistent textual style across
   the project's debug output. *)
let render_int n = string_of_int n

(* The shortest text that reads back as exactly [f] (string_of_float keeps
   only 12 digits, so 3.14159265358979 would lose precision on the way to
   the backend). It always has a '.' or an 'e': that is how type_of, here
   and in the backends, tells a real literal from an integer one. *)
let render_real f =
  let s =
    List.find
      (fun s -> float_of_string s = f)
      [ Printf.sprintf "%.15g" f; Printf.sprintf "%.16g" f; Printf.sprintf "%.17g" f ]
  in
  if String.contains s '.' || String.contains s 'e' then s else s ^ ".0"
let render_char c = Printf.sprintf "%C" c
let render_bool b = if b then "1" else "0"

(* sizeof (SPEC.md §3's x86-64 size table): integer/real/pointer are all
   one 8-byte machine word here (the table only requires ">= 4"/">= 8" -
   using a uniform word size avoids alignment questions Phase 6 would
   otherwise have to solve on its own); boolean/char are 1 byte each;
   a fixed array is n * sizeof(element); an unsized array has no fixed
   size of its own (it only ever appears as a pointee, where the
   allocation size is a runtime value - see gen_stmt's SNew (Some _, _)
   case, which never calls sizeof on it). *)
let rec sizeof = function
  | TInteger | TReal | TPointer _ -> 8
  | TBoolean | TChar -> 1
  | TArray (Some n, t) -> n * sizeof t
  | TArray (None, _) -> invalid_arg "sizeof: unsized array has no static size"

(* --- Resolving a call site's formals (Symtab re-walk) ------------------- *)

let flat_params hdr =
  List.concat_map (fun pm -> List.map (fun n -> (n, pm.by_ref, pm.ptyp)) pm.pnames) hdr.hparams

let mk_std name params ret = { hline = 0; hname = name; hparams = params; hret = ret }
let p ?(by_ref = false) names typ = { by_ref; pnames = names; ptyp = typ }

(* Mirrors semantic.ml's stdlib_sigs exactly - needed here too, since a
   call to e.g. writeInteger needs its formal's by-ref flag (false) just
   like a call to any user procedure does. *)
let stdlib_sigs =
  [
    mk_std "writeInteger" [ p [ "n" ] TInteger ] None;
    mk_std "writeBoolean" [ p [ "b" ] TBoolean ] None;
    mk_std "writeChar" [ p [ "c" ] TChar ] None;
    mk_std "writeReal" [ p [ "r" ] TReal ] None;
    mk_std "writeString" [ p ~by_ref:true [ "s" ] (TArray (None, TChar)) ] None;
    mk_std "readInteger" [] (Some TInteger);
    mk_std "readBoolean" [] (Some TBoolean);
    mk_std "readChar" [] (Some TChar);
    mk_std "readReal" [] (Some TReal);
    mk_std "readString" [ p [ "size" ] TInteger; p ~by_ref:true [ "s" ] (TArray (None, TChar)) ] None;
    mk_std "abs" [ p [ "n" ] TInteger ] (Some TInteger);
    mk_std "fabs" [ p [ "r" ] TReal ] (Some TReal);
    mk_std "sqrt" [ p [ "r" ] TReal ] (Some TReal);
    mk_std "sin" [ p [ "r" ] TReal ] (Some TReal);
    mk_std "cos" [ p [ "r" ] TReal ] (Some TReal);
    mk_std "tan" [ p [ "r" ] TReal ] (Some TReal);
    mk_std "arctan" [ p [ "r" ] TReal ] (Some TReal);
    mk_std "exp" [ p [ "r" ] TReal ] (Some TReal);
    mk_std "ln" [ p [ "r" ] TReal ] (Some TReal);
    mk_std "pi" [] (Some TReal);
    mk_std "trunc" [ p [ "r" ] TReal ] (Some TInteger);
    mk_std "round" [ p [ "r" ] TReal ] (Some TInteger);
    mk_std "ord" [ p [ "c" ] TChar ] (Some TInteger);
    mk_std "chr" [ p [ "n" ] TInteger ] (Some TChar);
  ]

let lookup_sub st name =
  match Symtab.lookup st.st name with
  | Some (Symtab.ESub (hdr, _)) -> hdr
  | _ -> failwith (Printf.sprintf "internal error: '%s' is not a resolvable subprogram at a call site Semantic already accepted" name)

(* --- Expression codegen -------------------------------------------------- *)

let relop_mnemonic = function
  | Eq -> "=" | Neq -> "<>" | Lt -> "<" | Le -> "<=" | Gt -> ">" | Ge -> ">="
  | Add | Sub | Mul | Div | DivInt | Mod | Or | And ->
      invalid_arg "relop_mnemonic: not a relational operator"

let arith_mnemonic = function
  | Add -> "+" | Sub -> "-" | Mul -> "*" | Div -> "/" | DivInt -> "div" | Mod -> "mod"
  | Or | And | Eq | Neq | Lt | Le | Gt | Ge ->
      invalid_arg "arith_mnemonic: not an arithmetic operator"

let is_relop = function Eq | Neq | Lt | Le | Gt | Ge -> true | _ -> false

let rec has_call = function
  | ECall _ -> true
  | EIndex (a, b) | EBinop (_, a, b) -> has_call a || has_call b
  | EDeref a | EAddr a | EUnop (_, a) -> has_call a
  | EInt _ | EReal _ | EChar _ | EString _ | EBool _ | ENil | EId _ | EResult -> false

(* A fresh string-literal constant (SPEC.md §5.1: each occurrence is its
   own array [n] of char object, auto-'\0'-terminated). "data" is a
   pseudo-op: a backend lowers it to a label in a constants section and
   returns that label's address; here it just hands back a temp that
   behaves exactly like any other array-of-char base for later `array`/
   `addr` instructions (see gen_lvalue_base/addr below - nothing past
   this point needs to know the temp came from a literal rather than a
   declared variable). *)
let gen_string_const st s =
  let t = new_temp st (TArray (Some (String.length s + 1), TChar)) in
  emit st "data" (Some (Printf.sprintf "%S" s)) None (Some t);
  t

(* gen_lvalue_base: an operand usable as the BASE of an `array` addressing
   instruction - a plain name if the l-value already denotes a whole
   array by name (no instruction needed), or a computed address if it
   denotes one by way of a further indirection (nested indexing, or a
   pointer dereference). Distinct from gen_lvalue_addr below, which
   always produces an address: indexing a plain array variable should
   use the variable's own name as `array`'s base operand (there is
   nothing to "take the address of" first - that is `array`'s own job),
   while e.g. `arr[i][j]` needs arr[i]'s address, not the (nonsensical)
   address of "arr[i]'s address." *)
let rec gen_lvalue_base st (e : expr) : string =
  match e with
  | EId name -> name
  | EResult -> "result"
  | EString s -> gen_string_const st s
  | EIndex _ -> gen_lvalue_addr st e
  | EDeref inner -> gen_expr st inner
  | _ -> failwith "internal error: gen_lvalue_base called on a non-lvalue expression"

(* gen_lvalue_addr: the address of any l-value, for `@`, for a by-reference
   actual argument, and internally by gen_lvalue_base's EIndex case above. *)
and gen_lvalue_addr st (e : expr) : string =
  match e with
  | EId name ->
      let t = new_temp st (TPointer (type_of st name)) in
      emit st "addr" (Some name) None (Some t);
      t
  | EResult ->
      let t = new_temp st (TPointer (type_of st "result")) in
      emit st "addr" (Some "result") None (Some t);
      t
  | EString s ->
      let base = gen_string_const st s in
      let t = new_temp st (TPointer (type_of st base)) in
      emit st "addr" (Some base) None (Some t);
      t
  | EIndex (base_e, idx_e) ->
      let base = gen_lvalue_base st base_e in
      let idx = gen_expr st idx_e in
      let elem =
        match type_of st base with
        | TArray (_, e) | TPointer (TArray (_, e)) -> e
        | _ -> failwith "internal error: indexing a non-array"
      in
      let t = new_temp st (TPointer elem) in
      emit st "array" (Some base) (Some idx) (Some t);
      t
  | EDeref inner ->
      (* e^'s address IS inner's value - a pointer already holds an
         address, there is nothing further to compute. *)
      gen_expr st inner
  | _ -> failwith "internal error: gen_lvalue_addr called on a non-lvalue expression"

(* gen_bool: jumping code for the four AST shapes with no natural stored
   value of their own (and/or/not/relational comparison) - SPEC.md §5.3's
   mandatory and/or short-circuiting falls straight out of this: the
   right operand's code is only ever reached via the label the left
   operand's own jumping code decides to take. Anything else boolean
   (a variable, a call, an indexed/dereferenced element) already has a
   real stored 0/1 value, so it is loaded the ordinary way (gen_expr) and
   compared against 0 - no special form needed for those. *)
and gen_bool st (e : expr) ~(tl : string) ~(fl : string) : unit =
  match e with
  | EBool b -> emit st "jump" None None (Some (if b then tl else fl))
  | EUnop (UNot, a) -> gen_bool st a ~tl:fl ~fl:tl
  | EBinop (And, a, b) ->
      let lmid = new_label st in
      gen_bool st a ~tl:lmid ~fl;
      emit st "label" None None (Some lmid);
      gen_bool st b ~tl ~fl
  | EBinop (Or, a, b) ->
      let lmid = new_label st in
      gen_bool st a ~tl ~fl:lmid;
      emit st "label" None None (Some lmid);
      gen_bool st b ~tl ~fl
  | EBinop (op, a, b) when is_relop op ->
      let va, vb = gen_operands st a b in
      emit st (relop_mnemonic op) (Some va) (Some vb) (Some tl);
      emit st "jump" None None (Some fl)
  | _ ->
      (* "ifb, x, -, z": jump to z if the boolean x is true (the course
         book's quadruple for a condition that is a plain boolean value). *)
      let v = gen_expr st e in
      emit st "ifb" (Some v) None (Some tl);
      emit st "jump" None None (Some fl)

(* The inverse of gen_bool: materialize one of the four jumping-code-only
   shapes as an actual 0/1 value, for whenever a boolean expression is
   needed as a VALUE (assigned, passed as an argument, returned) rather
   than branched on directly. Everything else boolean never reaches this
   - see gen_expr's final case. *)
and materialize_bool st (e : expr) : string =
  let tl = new_label st and fl = new_label st and join = new_label st in
  let t = new_temp st TBoolean in
  gen_bool st e ~tl ~fl;
  emit st "label" None None (Some tl);
  emit st ":=" (Some "1") None (Some t);
  emit st "jump" None None (Some join);
  emit st "label" None None (Some fl);
  emit st ":=" (Some "0") None (Some t);
  emit st "label" None None (Some join);
  t

and gen_expr st (e : expr) : string =
  match e with
  | EInt n -> render_int n
  | EReal f -> render_real f
  | EChar c -> render_char c
  | EBool b -> render_bool b
  | ENil -> "0" (* SPEC.md §3: a pointer is 8 bytes, nil is the all-zero address *)
  | EId name -> name
  | EResult -> "result"
  | EString s -> gen_string_const st s (* an array value: only ':=' can use it *)
  | EIndex _ ->
      let addr = gen_lvalue_addr st e in
      let t = new_temp st (pointee st addr) in
      emit st "=*" (Some addr) None (Some t);
      t
  | EDeref inner ->
      let addr = gen_expr st inner in
      let t = new_temp st (pointee st addr) in
      emit st "=*" (Some addr) None (Some t);
      t
  | EAddr inner -> gen_lvalue_addr st inner
  | ECall (name, args) -> ( match gen_call st name args with Some t -> t | None -> "0")
  | EUnop (UPlus, a) -> gen_expr st a
  | EUnop (UMinus, a) ->
      let v = gen_expr st a in
      let t = new_temp st (type_of st v) in
      emit st "uminus" (Some v) None (Some t);
      t
  | EUnop (UNot, _) -> materialize_bool st e
  | EBinop ((And | Or), _, _) -> materialize_bool st e
  | EBinop (op, a, b) when is_relop op -> materialize_bool st e
  | EBinop (op, a, b) ->
      let va, vb = gen_operands st a b in
      let real = op = Div || type_of st va = TReal || type_of st vb = TReal in
      let t = new_temp st (if real then TReal else TInteger) in
      emit st (arith_mnemonic op) (Some va) (Some vb) (Some t);
      t

(* Operands are evaluated left to right (SPEC.md §5.3). A variable's name
   is only read when the instruction using it runs, so if the right
   operand makes a call (which may assign that variable), copy the left
   one into a temp first. *)
and gen_operands st (a : expr) (b : expr) : string * string =
  let va = gen_expr st a in
  let is_variable = match va.[0] with 'a' .. 'z' | 'A' .. 'Z' -> true | _ -> false in
  let va =
    if is_variable && has_call b then begin
      let t = new_temp st (type_of st va) in
      emit st ":=" (Some va) None (Some t);
      t
    end
    else va
  in
  (va, gen_expr st b)

(* One `par` instruction per actual argument, left to right (SPEC.md
   §5.4), immediately followed by `call`. A by-reference formal gets the
   argument's ADDRESS (gen_lvalue_addr); by-value gets its VALUE
   (gen_expr) - the one place by-ref-ness actually changes what gets
   evaluated, per the module comment at the top of this file. *)
and gen_args st (hdr : header) (args : expr list) : unit =
  let formals = flat_params hdr in
  List.iteri
    (fun i arg ->
      let _, by_ref, _ = List.nth formals i in
      if by_ref then
        let addr = gen_lvalue_addr st arg in
        emit st "par" (Some addr) (Some "REF") None
      else
        let v = gen_expr st arg in
        emit st "par" (Some v) (Some "CV") None)
    args

(* A plain Symtab.lookup, same as Semantic's own check_call - stdlib_sigs
   are declared into the outermost scope once, in generate below, exactly
   where Semantic puts them, so an innermost-first lookup here already
   resolves SPEC.md §8's "visible ... unless shadowed" correctly: a user
   declaration of the same name sits in an inner scope and is found
   first, with no separate builtin-priority special case needed. *)
and gen_call st (name : string) (args : expr list) : string option =
  let hdr = lookup_sub st name in
  gen_args st hdr args;
  let res = Option.map (new_temp st) hdr.hret in
  emit st "call" (Some hdr.hname) (Some (string_of_int (List.length args)))
    (match res with Some t -> Some t | None -> None);
  res

(* --- Statement codegen --------------------------------------------------- *)

let gen_assign st (l : expr) (e : expr) : unit =
  match l with
  | EId name ->
      let v = gen_expr st e in
      emit st ":=" (Some v) None (Some name)
  | EResult ->
      let v = gen_expr st e in
      emit st ":=" (Some v) None (Some "result")
  | EIndex _ | EDeref _ | EString _ ->
      (* Evaluate the VALUE before the address, matching the general rule
         that operands are evaluated left to right (SPEC.md §5.3) and the
         assignment's own source-before-target reading - the one place
         this choice is observable is if computing the address has a
         side effect, which none of our address-only forms (addr/array)
         ever do, so this is a convention rather than a behavior-changing
         choice, but a *consistent* one is still better than an
         unspecified one. A string literal is a writable array object of
         its own (SPEC.md §5.1), so assigning to one goes the same way:
         through its address. *)
      let v = gen_expr st e in
      let addr = gen_lvalue_addr st l in
      emit st "*=" (Some addr) (Some v) None
  | _ -> failwith "internal error: assignment target is not an lvalue shape"

let rec gen_stmt st ~(exit_lbl : string) (s : stmt) : unit =
  match s.sdesc with
  | SEmpty -> ()
  | SAssign (l, e) -> gen_assign st l e
  | SBlock stmts -> List.iter (gen_stmt st ~exit_lbl) stmts
  | SCall (name, args) -> ignore (gen_call st name args)
  | SIf (c, t, None) ->
      let lthen = new_label st and lend = new_label st in
      gen_bool st c ~tl:lthen ~fl:lend;
      emit st "label" None None (Some lthen);
      gen_stmt st ~exit_lbl t;
      emit st "label" None None (Some lend)
  | SIf (c, t, Some e) ->
      let lthen = new_label st and lelse = new_label st and lend = new_label st in
      gen_bool st c ~tl:lthen ~fl:lelse;
      emit st "label" None None (Some lthen);
      gen_stmt st ~exit_lbl t;
      emit st "jump" None None (Some lend);
      emit st "label" None None (Some lelse);
      gen_stmt st ~exit_lbl e;
      emit st "label" None None (Some lend)
  | SWhile (c, body) ->
      let lstart = new_label st and lbody = new_label st and lend = new_label st in
      emit st "label" None None (Some lstart);
      gen_bool st c ~tl:lbody ~fl:lend;
      emit st "label" None None (Some lbody);
      gen_stmt st ~exit_lbl body;
      emit st "jump" None None (Some lstart);
      emit st "label" None None (Some lend)
  | SLabel (name, s') ->
      emit st "label" None None (Some (user_label name));
      gen_stmt st ~exit_lbl s'
  | SGoto name -> emit st "jump" None None (Some (user_label name))
  | SReturn -> emit st "jump" None None (Some exit_lbl)
  | SNew (None, l) ->
      let target = gen_lvalue_addr st l in
      let t = match pointee st target with TPointer t -> t | _ -> failwith "internal error: 'new' target" in
      let addr = new_temp st (TPointer t) in
      emit st "new" (Some (string_of_int (sizeof t))) None (Some addr);
      emit st "*=" (Some target) (Some addr) None
  | SNew (Some size_e, l) ->
      let n = gen_expr st size_e in
      let target = gen_lvalue_addr st l in
      let elem =
        match pointee st target with
        | TPointer (TArray (None, e)) -> e
        | _ -> failwith "internal error: 'new [n]' target"
      in
      let addr = new_temp st (TPointer (TArray (None, elem))) in
      emit st "newarr" (Some (string_of_int (sizeof elem))) (Some n) (Some addr);
      emit st "*=" (Some target) (Some addr) None
  | SDispose (is_arr, l) ->
      let target = gen_lvalue_addr st l in
      let v = new_temp st (pointee st target) in
      emit st "=*" (Some target) None (Some v);
      emit st (if is_arr then "disposearr" else "dispose") (Some v) None None;
      emit st "*=" (Some target) (Some "0") None

(* --- Declarations / structural units ------------------------------------- *)

let rec gen_local st (l : local) : unit =
  match l with
  | LVar groups ->
      List.iter
        (fun g ->
          List.iter
            (fun n ->
              ignore (Symtab.declare st.st n (Symtab.EVar g.vtyp));
              st.cur.locals <- st.cur.locals @ [ (n, g.vtyp) ];
              Hashtbl.replace st.cur.visible n st.cur)
            g.vnames)
        groups
  | LLabel (_, _) -> ()
  | LForward hdr ->
      let named = { hdr with hname = fresh_id st hdr.hname } in
      ignore (Symtab.declare st.st hdr.hname (Symtab.ESub (named, ref false)))
  | LSub sub -> gen_sub st sub

(* The header kept in the symbol table carries the unit's unique id, so a
   call site resolves to the right unit even when two share a name. *)
and gen_sub st (sub : subprogram) : unit =
  let hdr = sub.shdr in
  let id =
    match Symtab.lookup_local st.st hdr.hname with
    | Some (Symtab.ESub (h, defined)) when not !defined ->
        defined := true;
        h.hname
    | _ ->
        let id = fresh_id st hdr.hname in
        ignore (Symtab.declare st.st hdr.hname (Symtab.ESub ({ hdr with hname = id }, ref true)));
        id
  in
  Symtab.push_scope st.st;
  List.iter (fun pm -> List.iter (fun n -> ignore (Symtab.declare st.st n (Symtab.EParam (pm.by_ref, pm.ptyp)))) pm.pnames) hdr.hparams;
  let outer = st.cur and saved_temp_n = st.temp_n and saved_label_n = st.label_n in
  st.cur <- new_unit ~id ~name:hdr.hname ~parent:(Some outer) ~params:(flat_params hdr) ~ret:hdr.hret;
  st.units_rev <- st.cur :: st.units_rev;
  st.temp_n <- 0;
  st.label_n <- 0;
  let exit_lbl = new_label st in
  emit st "begin_block" None None (Some id);
  gen_body st ~exit_lbl sub.sbody;
  emit st "label" None None (Some exit_lbl);
  emit st "end_block" None None (Some id);
  st.cur <- outer;
  st.temp_n <- saved_temp_n;
  st.label_n <- saved_label_n;
  Symtab.pop_scope st.st

and gen_body st ~exit_lbl (b : body) : unit =
  List.iter (gen_local st) b.locals;
  List.iter (gen_stmt st ~exit_lbl) b.block

(* The quadruples and the side table, main unit first. *)
let generate_full (prog : program) : quad list * unit_info list =
  let main = new_unit ~id:main_block_name ~name:prog.pname ~parent:None ~params:[] ~ret:None in
  let st =
    { cur = main; units_rev = [ main ]; ids = Hashtbl.create 16;
      quads_rev = []; temp_n = 0; label_n = 0; st = Symtab.create () }
  in
  (* Reserved: the main block and the builtins, so no user unit reuses them. *)
  Hashtbl.replace st.ids main_block_name ();
  Symtab.push_scope st.st;
  List.iter
    (fun hdr ->
      Hashtbl.replace st.ids hdr.hname ();
      ignore (Symtab.declare st.st hdr.hname (Symtab.ESub (hdr, ref true))))
    stdlib_sigs;
  Symtab.push_scope st.st;
  let exit_lbl = new_label st in
  emit st "begin_block" None None (Some main_block_name);
  gen_body st ~exit_lbl prog.pbody;
  emit st "label" None None (Some exit_lbl);
  emit st "end_block" None None (Some main_block_name);
  Symtab.pop_scope st.st;
  Symtab.pop_scope st.st;
  (List.rev st.quads_rev, List.rev st.units_rev)

let generate (prog : program) : quad list = fst (generate_full prog)

(* --- Units ------------------------------------------------------------------ *)

(* The flat quadruple list nests inner units inside outer ones; give each
   its own list, without its begin_block/end_block. Main comes first, and an
   inner unit before the unit that declares it in List.rev of the result. *)
let split (quads : quad list) : (string * quad list) list =
  let rec go stack finished = function
    | [] -> finished
    | q :: rest -> (
        match q.op, stack with
        | "begin_block", _ -> go ((Option.get q.res, ref []) :: stack) finished rest
        | "end_block", (id, body) :: outer -> go outer ((id, List.rev !body) :: finished) rest
        | _, (_, body) :: _ ->
            body := q :: !body;
            go stack finished rest
        | _ -> failwith "internal error: quadruple outside any unit")
  in
  go [] [] quads

(* --- Printing: the course's quadruple notation (SPEC.md §9) -----------------
   The quadruples above are what the backends read. -i and the .imm file show
   the same program in the notation of the course book (Papaspyrou and
   Skordalakis, "Μεταγλωττιστές") and its slides, as the PDF requires. Only
   the form differs:
   - Quadruples are numbered from 1 across the whole program. Each unit is
     contiguous, from "unit, p, -, -" to "endu, p, -, -", with inner units
     first, which is the order the book's scheme produces. Main is named
     after the program.
   - Jumps go to quadruple numbers, so generated labels disappear. A user
     label stays "label, -, -, l", and "goto l" is "jumpl, -, -, l". A
     return (a jump to the unit's exit label) is "ret, -, -, -".
   - Temporaries are $1, $2, ..., and the function result is $$.
   - Addresses are operands, not quadruples: "addr" and "data" disappear and
     their temporaries print as {x} and as the string literal. "=*, p, -, t"
     is ":=, [p], -, t" and "*=, p, v, -" is ":=, v, -, [p]". A
     by-reference argument is the l-value itself (x, or [p] for an array
     element or a pointee).
   - "par, x, CV|REF, -" is "par, x, V|R, -". "call, f, n, t" is
     "par, t, RET, -" (for a function) and then "call, -, -, f".
   - "div" and "mod" are the book's "/" and "%" (real "/" is "/" too; the
     operand types tell them apart). "uminus, x, -, t" is "-, 0, x, t".
   new, newarr, dispose and disposearr have no quadruple in the book and
   keep their own names. *)

type operand =
  | Name of string (* an operand of the quadruples above: name, temporary or literal *)
  | At of string (* [x]: the object whose address x holds *)
  | Text of string (* printed as is *)
  | Target of string (* a generated label, printed as a quadruple number *)

type item = Mark of string (* where a generated label was *) | Quad of string * operand * operand * operand

let book_format (quads : quad list) (units : unit_info list) : string list =
  let by_id = Hashtbl.create 16 in
  List.iter (fun u -> Hashtbl.replace by_id u.id u) units;
  let lines = ref [] and n = ref 0 in
  let temp_names = Hashtbl.create 64 and temp_n = ref 0 in
  let none = Text "-" in
  let opt = function Some s -> Name s | None -> none in
  List.iter
    (fun (id, body) ->
      let u = Hashtbl.find by_id id in
      let name = if u.level = 0 then u.name else u.id in
      let exit_label = match List.rev body with { op = "label"; res = Some l; _ } :: _ -> l | _ -> "" in
      let addr_of = Hashtbl.create 8 (* temporary -> what it is the address of *)
      and literal = Hashtbl.create 8 (* temporary -> its string literal *) in
      (* Pass 1: the book's quadruples, with markers where generated labels were. *)
      let items = ref [] in
      let q op a b c = items := Quad (op, a, b, c) :: !items in
      q "unit" (Text name) none none;
      List.iter
        (fun t ->
          let a1 () = Option.get t.a1 and a2 () = Option.get t.a2 and res () = Option.get t.res in
          match t.op with
          | "label" ->
              let l = res () in
              if l.[0] = '$' then items := Mark l :: !items else q "label" none none (Text l)
          | "jump" ->
              let l = res () in
              if l = exit_label then q "ret" none none none
              else if l.[0] = '$' then q "jump" none none (Target l)
              else q "jumpl" none none (Text l)
          | "=" | "<>" | "<" | "<=" | ">" | ">=" -> q t.op (Name (a1 ())) (Name (a2 ())) (Target (res ()))
          | "ifb" -> q "ifb" (Name (a1 ())) none (Target (res ()))
          | "addr" -> Hashtbl.replace addr_of (res ()) (a1 ())
          | "data" -> Hashtbl.replace literal (res ()) (a1 ())
          | "=*" -> q ":=" (At (a1 ())) none (Name (res ()))
          | "*=" -> q ":=" (Name (a2 ())) none (At (a1 ()))
          | "par" ->
              if a2 () = "REF" then q "par" (At (a1 ())) (Text "R") none
              else q "par" (Name (a1 ())) (Text "V") none
          | "call" ->
              Option.iter (fun r -> q "par" (Name r) (Text "RET") none) t.res;
              q "call" none none (Text (a1 ()))
          | "div" -> q "/" (Name (a1 ())) (Name (a2 ())) (Name (res ()))
          | "mod" -> q "%" (Name (a1 ())) (Name (a2 ())) (Name (res ()))
          | "uminus" -> q "-" (Text "0") (Name (a1 ())) (Name (res ()))
          | "new" -> q "new" (Text (a1 ())) none (Name (res ()))
          | "newarr" -> q "newarr" (Text (a1 ())) (Name (a2 ())) (Name (res ()))
          | "dispose" | "disposearr" -> q t.op (Name (a1 ())) none none
          | op -> q op (opt t.a1) (opt t.a2) (opt t.res) (* :=, + - * /, array *))
        body;
      q "endu" (Text name) none none;
      let items = List.rev !items in
      (* Pass 2: number the quadruples; a marker gets the number of the next one. *)
      let targets = Hashtbl.create 16 in
      ignore
        (List.fold_left
           (fun k -> function Mark l -> Hashtbl.replace targets l k; k | Quad _ -> k + 1)
           (!n + 1) items);
      (* Pass 3: print. A temporary gets its $n the first time it is printed. *)
      let rec show = function
        | Text s -> s
        | Target l -> string_of_int (Hashtbl.find targets l)
        | At x -> (
            match Hashtbl.find_opt addr_of x with
            | Some y -> show (Name y) (* [{y}] is y *)
            | None -> "[" ^ show (Name x) ^ "]")
        | Name "result" -> "$$"
        | Name x when x.[0] = '$' -> (
            match (Hashtbl.find_opt addr_of x, Hashtbl.find_opt literal x) with
            | Some y, _ -> "{" ^ show (Name y) ^ "}"
            | None, Some s -> s
            | None, None -> (
                match Hashtbl.find_opt temp_names (id, x) with
                | Some s -> s
                | None ->
                    incr temp_n;
                    let s = "$" ^ string_of_int !temp_n in
                    Hashtbl.replace temp_names (id, x) s;
                    s))
        | Name x -> x
      in
      List.iter
        (function
          | Mark _ -> ()
          | Quad (op, a, b, c) ->
              incr n;
              lines := Printf.sprintf "%d: %s, %s, %s, %s" !n op (show a) (show b) (show c) :: !lines)
        items)
    (List.rev (split quads));
  List.rev !lines

let print_quads quads units = List.iter print_endline (book_format quads units)

let write_quads oc quads units =
  List.iter (fun l -> output_string oc l; output_char oc '\n') (book_format quads units)

(* The quadruples exactly as the backends read them (pclc --raw-quads), for
   debugging a backend. *)
let print_raw_quads (quads : quad list) =
  let field = function Some s -> s | None -> "-" in
  List.iteri (fun i q -> Printf.printf "%d: %s, %s, %s, %s\n" i q.op (field q.a1) (field q.a2) (field q.res)) quads
