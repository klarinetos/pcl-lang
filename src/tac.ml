(* Phase 4: Intermediate Code Generation. Lowers an already-checked AST
   (Semantic.check_program must have returned [] errors first - see
   main.ml) into the quadruples of the course book (Papaspyrou and
   Skordalakis, "Metaglottistes"), numbered from 1 over the whole program:

     unit, p, -, -  /  endu, p, -, -       start / end of structural unit p
     :=, x, -, z                            z := x
     +, -, *, /, %  x, y, z                 z := x op y   ("/" on integers is div)
     array, x, y, z                         z := address of x[y]
     =, <>, <, <=, >, >=  x, y, n           if x op y jump to quadruple n
     ifb, x, -, n                           if boolean x jump to quadruple n
     jump, -, -, n                          jump to quadruple n
     label, -, -, l  /  jumpl, -, -, l      define / jump to a user label
     par, x, V|R|RET, -                     pass x by value / by reference / result
     call, -, -, p                          call unit p
     ret, -, -, -                           return from the current unit

   Operands: constants, names, temporaries $1, $2, ... (numbered per unit),
   the function result $$, "[x]" (the object whose address is x), "{x}" (the
   address of x) and string constants in double quotes.

   The book has no quadruples for new/dispose or unary minus, so the
   generator adds new, newarr, dispose and disposearr, and writes -x as
   -, 0, x, z.

   Each unit's quadruples are contiguous, and a nested unit comes before the
   unit that declares it. Jump targets are quadruple numbers: while a unit is
   generated they are symbolic ($L1, ...) and finish_unit backpatches them.

   The quadruples carry no types and no addressing for enclosing units'
   variables; a backend gets both from the unit_info side table that
   generate_full returns. A by-reference parameter is referenced by name
   like any local; only the call site passes an address (mode R). See
   guide/TAC_WALKTHROUGH.md for the earlier design notes. *)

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
  mutable quads_rev : quad list; (* the unit being generated, reversed, for O(1) append *)
  mutable finished_rev : quad list; (* units already numbered, reversed *)
  mutable count : int; (* quadruples in finished_rev *)
  mutable temp_n : int; (* reset per structural unit *)
  mutable label_n : int; (* reset per structural unit *)
  st : Symtab.t; (* re-walked here exactly as Semantic walks it, so call sites can resolve a name to its ESub signature (formal by-ref flags, return-or-not) - see the module comment above for why plain variable reads don't need this *)
}

let new_unit ~id ~parent ~params ~ret =
  let level, visible =
    match parent with
    | Some p -> (p.level + 1, Hashtbl.copy p.visible)
    | None -> (0, Hashtbl.create 16)
  in
  let u = { id; parent; level; params; ret; locals = []; visible; temps = Hashtbl.create 16 } in
  List.iter (fun (n, _, _) -> Hashtbl.replace u.visible n u) params;
  u

let emit st op a1 a2 res = st.quads_rev <- { op; a1; a2; res } :: st.quads_rev

let new_temp st (ty : typ) =
  let t = Printf.sprintf "$%d" st.temp_n in
  st.temp_n <- st.temp_n + 1;
  Hashtbl.replace st.cur.temps t ty;
  t

(* --- Operands --------------------------------------------------------------
   Shared with the backends. [name_type] gives the type of a variable or
   parameter; a temporary, the function result and constants need no lookup. *)

let is_real_literal op = (match op.[0] with '0' .. '9' -> true | _ -> false) && (String.contains op '.' || String.contains op 'e')

(* The value of an integer, char, boolean or nil constant. *)
let const_int (op : string) : int64 option =
  match op.[0] with
  | '\'' -> Some (Int64.of_int (Char.code (Scanf.sscanf op "%C" Fun.id)))
  | '0' .. '9' when not (is_real_literal op) -> Some (Int64.of_string op)
  | _ -> if op = "true" then Some 1L else if op = "false" || op = "nil" then Some 0L else None

let is_const op = const_int op <> None || is_real_literal op

let inner op = String.sub op 1 (String.length op - 2)

let rec operand_type ~(name_type : string -> typ) ~(temps : (string, typ) Hashtbl.t) ~(ret : typ option) (op : string) : typ =
  let ty = operand_type ~name_type ~temps ~ret in
  match op.[0] with
  | '[' -> ( match ty (inner op) with TPointer t -> t | _ -> failwith ("internal error: not an address: " ^ op))
  | '{' -> TPointer (ty (inner op))
  | '"' -> TArray (Some (String.length (Scanf.sscanf op "%S" Fun.id) + 1), TChar)
  | '\'' -> TChar
  | '0' .. '9' -> if is_real_literal op then TReal else TInteger
  | '$' -> if op = "$$" then Option.get ret else Hashtbl.find temps op
  | _ ->
      if op = "true" || op = "false" then TBoolean
      else if op = "nil" then TPointer TInteger
      else name_type op

(* The static type of any operand: temp, variable or literal. *)
let type_of st (op : string) : typ =
  operand_type ~temps:st.cur.temps ~ret:st.cur.ret op
    ~name_type:(fun n ->
      match Symtab.lookup st.st n with
      | Some (Symtab.EVar t) | Some (Symtab.EParam (_, t)) -> t
      | _ -> failwith ("internal error: no type for operand " ^ n))

let pointee st op =
  match type_of st op with TPointer t -> t | _ -> failwith ("internal error: not an address: " ^ op)

(* "[v]" is the object v points to; "{x}" is the address of x, so "[{x}]" is x. *)
let deref v = if v.[0] = '{' then inner v else "[" ^ v ^ "]"
let address_of o = if o.[0] = '[' then inner o else "{" ^ o ^ "}"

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

(* A symbolic jump target is only a placeholder while a unit is generated;
   finish_unit replaces each by the number of the next quadruple. *)
let marker = "$label"
let mark st l = emit st marker None None (Some l)

let is_jump_op = function
  | "jump" | "ifb" | "=" | "<>" | "<" | "<=" | ">" | ">=" -> true
  | _ -> false

(* A user label is safe to emit verbatim: generated temps and labels are
   prefixed with '$', which no PCL identifier can contain. *)
let user_label name = name

(* --- Literal rendering --------------------------------------------------
   Constants are written as in the source: true/false and nil, the integer's
   digits, a real with a decimal point, a char as OCaml's %C (as main.ml's
   own AST printer does). *)
let render_int n = string_of_int n
let render_real f = string_of_float f
let render_char c = Printf.sprintf "%C" c
let render_bool b = if b then "true" else "false"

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
  | Add -> "+" | Sub -> "-" | Mul -> "*" | Div -> "/" | DivInt -> "/" | Mod -> "%"
  | Or | And | Eq | Neq | Lt | Le | Gt | Ge ->
      invalid_arg "arith_mnemonic: not an arithmetic operator"

let is_relop = function Eq | Neq | Lt | Le | Gt | Ge -> true | _ -> false

let rec has_call = function
  | ECall _ -> true
  | EIndex (a, b) | EBinop (_, a, b) -> has_call a || has_call b
  | EDeref a | EAddr a | EUnop (_, a) -> has_call a
  | EInt _ | EReal _ | EChar _ | EString _ | EBool _ | ENil | EId _ | EResult -> false

(* A string constant is an operand of its own, "text" (SPEC.md §5.1: each
   occurrence is its own array [n] of char object, auto-'\0'-terminated; a
   backend gives each occurrence its own storage). *)
let string_const s = Printf.sprintf "%S" s

(* gen_lvalue: the operand that names the object an l-value denotes - a name,
   the result "$$", a string constant, or "[t]" where t holds the object's
   address (an element, or what a pointer points to). Indexing computes
   that address with `array`; the base of the index is itself an l-value of
   array type, so nested indexing and (p^)[i] need no special case. Used
   as the target of `:=`, as a by-reference argument, under `@` and as the
   base of `array`. *)
let rec gen_lvalue st (e : expr) : string =
  match e with
  | EId name -> name
  | EResult -> "$$"
  | EString s -> string_const s
  | EIndex (base_e, idx_e) ->
      let base = gen_lvalue st base_e in
      let idx = gen_expr st idx_e in
      let elem =
        match type_of st base with
        | TArray (_, e) -> e
        | _ -> failwith "internal error: indexing a non-array"
      in
      let t = new_temp st (TPointer elem) in
      emit st "array" (Some base) (Some idx) (Some t);
      deref t
  | EDeref inner ->
      (* e^ lives at the address inner's value holds. *)
      deref (gen_expr st inner)
  | _ -> failwith "internal error: gen_lvalue called on a non-lvalue expression"

(* gen_bool: jumping code for the four AST shapes with no natural stored
   value of their own (and/or/not/relational comparison) - SPEC.md §5.3's
   mandatory and/or short-circuiting falls straight out of this: the
   right operand's code is only ever reached via the label the left
   operand's own jumping code decides to take. Anything else boolean
   (a variable, a call, an indexed/dereferenced element) already has a
   real stored 0/1 value, so it is loaded the ordinary way (gen_expr) and
   tested with `ifb`. *)
and gen_bool st (e : expr) ~(tl : string) ~(fl : string) : unit =
  match e with
  | EBool b -> emit st "jump" None None (Some (if b then tl else fl))
  | EUnop (UNot, a) -> gen_bool st a ~tl:fl ~fl:tl
  | EBinop (And, a, b) ->
      let lmid = new_label st in
      gen_bool st a ~tl:lmid ~fl;
      mark st lmid;
      gen_bool st b ~tl ~fl
  | EBinop (Or, a, b) ->
      let lmid = new_label st in
      gen_bool st a ~tl ~fl:lmid;
      mark st lmid;
      gen_bool st b ~tl ~fl
  | EBinop (op, a, b) when is_relop op ->
      let va, vb = gen_operands st a b in
      emit st (relop_mnemonic op) (Some va) (Some vb) (Some tl);
      emit st "jump" None None (Some fl)
  | _ ->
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
  mark st tl;
  emit st ":=" (Some "true") None (Some t);
  emit st "jump" None None (Some join);
  mark st fl;
  emit st ":=" (Some "false") None (Some t);
  mark st join;
  t

and gen_expr st (e : expr) : string =
  match e with
  | EInt n -> render_int n
  | EReal f -> render_real f
  | EChar c -> render_char c
  | EBool b -> render_bool b
  | ENil -> "nil"
  | EId name -> name
  | EResult -> "$$"
  | EString s -> string_const s (* an array value: only ':=' can use it *)
  | EIndex _ | EDeref _ ->
      (* Copy the object into a temporary, so a later call in the same
         expression cannot change it before it is used. *)
      let lv = gen_lvalue st e in
      let t = new_temp st (type_of st lv) in
      emit st ":=" (Some lv) None (Some t);
      t
  | EAddr inner -> address_of (gen_lvalue st inner)
  | ECall (name, args) -> ( match gen_call st name args with Some t -> t | None -> "0")
  | EUnop (UPlus, a) -> gen_expr st a
  | EUnop (UMinus, a) ->
      (* The book has no unary minus: -x is 0 - x. *)
      let v = gen_expr st a in
      let ty = type_of st v in
      let t = new_temp st ty in
      emit st "-" (Some (if ty = TReal then render_real 0. else "0")) (Some v) (Some t);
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
  let is_variable = (match va.[0] with 'a' .. 'z' | 'A' .. 'Z' -> true | _ -> false) && not (is_const va) in
  let va =
    if is_variable && has_call b then begin
      let t = new_temp st (type_of st va) in
      emit st ":=" (Some va) None (Some t);
      t
    end
    else va
  in
  (va, gen_expr st b)

(* One `par` quadruple per actual argument, left to right (SPEC.md §5.4).
   By value (V) passes the argument's value; by reference (R) passes the
   object itself, and the backend takes its address - the one place
   by-ref-ness changes what gets evaluated. *)
and gen_args st (hdr : header) (args : expr list) : unit =
  let formals = flat_params hdr in
  List.iteri
    (fun i arg ->
      let _, by_ref, _ = List.nth formals i in
      if by_ref then
        let lv = gen_lvalue st arg in
        emit st "par" (Some lv) (Some "R") None
      else
        let v = gen_expr st arg in
        emit st "par" (Some v) (Some "V") None)
    args

(* A plain Symtab.lookup, same as Semantic's own check_call - stdlib_sigs
   are declared into the outermost scope once, in generate below, exactly
   where Semantic puts them, so an innermost-first lookup here already
   resolves SPEC.md §8's "visible ... unless shadowed" correctly: a user
   declaration of the same name sits in an inner scope and is found
   first, with no separate builtin-priority special case needed.
   A function's result goes to a temporary named by `par, t, RET, -`. *)
and gen_call st (name : string) (args : expr list) : string option =
  let hdr = lookup_sub st name in
  gen_args st hdr args;
  let res = Option.map (new_temp st) hdr.hret in
  Option.iter (fun t -> emit st "par" (Some t) (Some "RET") None) res;
  emit st "call" None None (Some hdr.hname);
  res

(* --- Statement codegen --------------------------------------------------- *)

let gen_assign st (l : expr) (e : expr) : unit =
  match l with
  | EString _ ->
      raise (Not_supported "cannot assign to a string-literal l-value (legal per the grammar, pointless in practice; not lowered here)")
  | _ ->
      (* Evaluate the VALUE before the target's address, matching the
         general rule that operands are evaluated left to right (SPEC.md
         §5.3) and the assignment's own source-before-target reading. *)
      let v = gen_expr st e in
      let lv = gen_lvalue st l in
      emit st ":=" (Some v) None (Some lv)

let rec gen_stmt st (s : stmt) : unit =
  match s.sdesc with
  | SEmpty -> ()
  | SAssign (l, e) -> gen_assign st l e
  | SBlock stmts -> List.iter (gen_stmt st) stmts
  | SCall (name, args) -> ignore (gen_call st name args)
  | SIf (c, t, None) ->
      let lthen = new_label st and lend = new_label st in
      gen_bool st c ~tl:lthen ~fl:lend;
      mark st lthen;
      gen_stmt st t;
      mark st lend
  | SIf (c, t, Some e) ->
      let lthen = new_label st and lelse = new_label st and lend = new_label st in
      gen_bool st c ~tl:lthen ~fl:lelse;
      mark st lthen;
      gen_stmt st t;
      emit st "jump" None None (Some lend);
      mark st lelse;
      gen_stmt st e;
      mark st lend
  | SWhile (c, body) ->
      let lstart = new_label st and lbody = new_label st and lend = new_label st in
      mark st lstart;
      gen_bool st c ~tl:lbody ~fl:lend;
      mark st lbody;
      gen_stmt st body;
      emit st "jump" None None (Some lstart);
      mark st lend
  | SLabel (name, s') ->
      emit st "label" None None (Some (user_label name));
      gen_stmt st s'
  | SGoto name -> emit st "jumpl" None None (Some (user_label name))
  | SReturn -> emit st "ret" None None None
  | SNew (None, l) ->
      let target = gen_lvalue st l in
      let t = match type_of st target with TPointer t -> t | _ -> failwith "internal error: 'new' target" in
      let addr = new_temp st (TPointer t) in
      emit st "new" (Some (string_of_int (sizeof t))) None (Some addr);
      emit st ":=" (Some addr) None (Some target)
  | SNew (Some size_e, l) ->
      let n = gen_expr st size_e in
      let target = gen_lvalue st l in
      let elem =
        match type_of st target with
        | TPointer (TArray (None, e)) -> e
        | _ -> failwith "internal error: 'new [n]' target"
      in
      let addr = new_temp st (TPointer (TArray (None, elem))) in
      emit st "newarr" (Some (string_of_int (sizeof elem))) (Some n) (Some addr);
      emit st ":=" (Some addr) None (Some target)
  | SDispose (is_arr, l) ->
      let target = gen_lvalue st l in
      emit st (if is_arr then "disposearr" else "dispose") (Some target) None None;
      emit st ":=" (Some "nil") None (Some target)

(* --- Declarations / structural units ------------------------------------- *)

(* Wrap the unit just generated in `unit` / `endu`, number its quadruples
   (continuing from the units finished before it) and replace each symbolic
   jump target by the number of the quadruple it stood in front of. *)
let finish_unit st (id : string) =
  let q op = { op; a1 = Some id; a2 = None; res = None } in
  let all = (q "unit" :: List.rev st.quads_rev) @ [ q "endu" ] in
  let target = Hashtbl.create 16 in
  let n = ref st.count in
  List.iter (fun x -> if x.op = marker then Hashtbl.replace target (Option.get x.res) (!n + 1) else incr n) all;
  let resolved =
    List.filter_map
      (fun x ->
        if x.op = marker then None
        else
          match x.res with
          | Some l when is_jump_op x.op && l.[0] = '$' -> Some { x with res = Some (string_of_int (Hashtbl.find target l)) }
          | _ -> Some x)
      all
  in
  st.finished_rev <- List.rev_append resolved st.finished_rev;
  st.count <- st.count + List.length resolved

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
  let outer = st.cur and saved_quads = st.quads_rev and saved_temp_n = st.temp_n and saved_label_n = st.label_n in
  st.cur <- new_unit ~id ~parent:(Some outer) ~params:(flat_params hdr) ~ret:hdr.hret;
  st.units_rev <- st.cur :: st.units_rev;
  st.quads_rev <- [];
  st.temp_n <- 1;
  st.label_n <- 0;
  gen_body st sub.sbody;
  finish_unit st id;
  st.cur <- outer;
  st.quads_rev <- saved_quads;
  st.temp_n <- saved_temp_n;
  st.label_n <- saved_label_n;
  Symtab.pop_scope st.st

and gen_body st (b : body) : unit =
  List.iter (gen_local st) b.locals;
  List.iter (gen_stmt st) b.block

(* The quadruples and the side table, main unit first. The quadruples list
   the units innermost first, so the main program is last. *)
let generate_full (prog : program) : quad list * unit_info list =
  let main = new_unit ~id:main_block_name ~parent:None ~params:[] ~ret:None in
  let st =
    { cur = main; units_rev = [ main ]; ids = Hashtbl.create 16;
      quads_rev = []; finished_rev = []; count = 0; temp_n = 1; label_n = 0; st = Symtab.create () }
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
  gen_body st prog.pbody;
  finish_unit st main_block_name;
  Symtab.pop_scope st.st;
  Symtab.pop_scope st.st;
  (List.rev st.finished_rev, List.rev st.units_rev)

let generate (prog : program) : quad list = fst (generate_full prog)

(* --- For the backends ----------------------------------------------------- *)

(* Quadruples are numbered from 1, in list order. *)

(* Each unit's quadruples, from its `unit` to its `endu` inclusive, with
   their numbers. Units are contiguous, so no nesting to untangle. *)
let split (quads : quad list) : (string * (int * quad) list) list =
  let rec go finished cur n = function
    | [] -> List.rev finished
    | q :: rest -> (
        let cur = (n, q) :: cur in
        match q.op with
        | "endu" -> go ((Option.get q.a1, List.rev cur) :: finished) [] (n + 1) rest
        | _ -> go finished cur (n + 1) rest)
  in
  go [] [] 1 quads

(* The numbers some jump, conditional jump or `ifb` goes to. *)
let jump_targets (quads : quad list) : (int, unit) Hashtbl.t =
  let t = Hashtbl.create 64 in
  List.iter
    (fun q -> match q.res with Some n when is_jump_op q.op -> Hashtbl.replace t (int_of_string n) () | _ -> ())
    quads;
  t

(* --- Printing (SPEC.md §9's printf-equivalent quadruple format) --------- *)

let field = function Some s -> s | None -> "-"

let write_quads (oc : out_channel) (quads : quad list) : unit =
  List.iteri
    (fun i q -> Printf.fprintf oc "%d: %s, %s, %s, %s\n" (i + 1) q.op (field q.a1) (field q.a2) (field q.res))
    quads

let print_quads (quads : quad list) : unit = write_quads stdout quads
