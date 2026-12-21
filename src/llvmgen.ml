(* Phase 5, first version: optimization by LLVM. With -O, this module lowers
   the quadruples to LLVM IR; main.ml then runs LLVM's "opt -O2" on it and
   "llc" to get the assembly. Without -O, codegen.ml / codegen_arm64.ml are
   used exactly as before. See guide/LLVM_WALKTHROUGH.md.

   The lowering is as naive as the -O0 backends: every variable and
   temporary has a memory slot, and each quadruple loads its operands and
   stores its result. LLVM's mem2reg/SROA passes turn the slots into
   registers, which is where most of the speed-up comes from, so the IR
   here stays easy to check against the quadruples.

   Storage:
   - Main's variables are internal globals @"g.<name>" (as in codegen.ml,
     which puts them in .bss), so main has no frame.
   - Every other unit has a frame struct
       %"frame.<id>" = type { ptr, <params...>, <locals...> }
     Field 0 is the static link: the frame of the enclosing unit, or null
     for a unit declared directly in main. Then the parameters in order (a
     by-reference parameter's field holds the address it refers to), then
     the locals. A nested unit reaches an enclosing unit's variable by
     loading field 0 once per level, then a getelementptr.
   - Temporaries and "result" are separate allocas: no other unit ever
     refers to them, so LLVM can always keep them in registers.
   - A string literal is a private, writable global (SPEC.md §5.1 makes a
     literal an l-value, and readString may write into one).

   Units become "define internal <ret> @"u.<id>"(ptr %sl, <params...>)";
   the C runtime (runtime/pclrt.c) is called with its own C signature.
   Types: integer i64, real double, boolean and char i8, pointers ptr,
   array [n] of t [n x t] - the sizes Tac.sizeof already assumes. *)

open Ast
open Tac

let out = Buffer.create 65536
let emit fmt = Printf.ksprintf (fun s -> Buffer.add_string out ("  " ^ s ^ "\n")) fmt

(* LLVM names are quoted, so '$' and '.' need no mangling. *)
let quote s = "\"" ^ s ^ "\""

let rec lltype = function
  | TInteger -> "i64"
  | TReal -> "double"
  | TBoolean | TChar -> "i8"
  | TPointer _ -> "ptr"
  | TArray (Some n, t) -> Printf.sprintf "[%d x %s]" n (lltype t)
  | TArray (None, _) -> invalid_arg "Llvmgen.lltype: array of unknown size"

let ret_type = function None -> "void" | Some t -> lltype t
let param_type (_, by_ref, t) = if by_ref then "ptr" else lltype t
let fn_name (u : unit_info) = if u.level = 0 then "@main" else "@" ^ quote ("u." ^ u.id)
let frame_type (u : unit_info) = "%" ^ quote ("frame." ^ u.id)
let global_name n = "@" ^ quote ("g." ^ n)
let temp_slot t = "%" ^ quote ("t." ^ t)

(* Generated labels start with '$'; user labels get a prefix so that none
   can clash with "entry" or the blocks made up here. *)
let block_name l = if l.[0] = '$' then "g." ^ l else "u." ^ l

(* [name]'s field in [u]'s frame struct. *)
let field_index (u : unit_info) name =
  match Codegen.param_index u name with
  | Some (i, _, _) -> 1 + i
  | None ->
      let rec go i = function
        | [] -> failwith ("internal error: no frame field for " ^ name)
        | (n, _) :: _ when n = name -> i
        | _ :: rest -> go (i + 1) rest
      in
      go (1 + List.length u.params) u.locals

(* --- String literals ------------------------------------------------------ *)

let strings : string list ref = ref [] (* most recent first *)

let string_global s =
  let k = List.length !strings in
  strings := s :: !strings;
  "@" ^ quote (Printf.sprintf "s.%d" k)

let llvm_bytes s =
  String.concat ""
    (List.map
       (fun c ->
         if c >= ' ' && c <= '~' && c <> '"' && c <> '\\' then String.make 1 c
         else Printf.sprintf "\\%02X" (Char.code c))
       (List.of_seq (String.to_seq s)))

(* --- One function's state ------------------------------------------------- *)

(* An argument waiting for its "call": a literal (converted once the formal's
   type is known), a value already loaded, or an address for a var formal. *)
type arg = Lit of string | Val of typ * string | Ref of string

type fn = {
  u : unit_info;
  strs : (string, string) Hashtbl.t; (* "data" temporary -> its global *)
  mutable reg : int;
  mutable blocks : int;
  mutable open_ : bool; (* the current block has no terminator yet *)
  mutable pending : arg list; (* "par"s not yet taken by a "call", latest first *)
}

let fresh f =
  f.reg <- f.reg + 1;
  Printf.sprintf "%%r%d" f.reg

(* Emit "%rN = <instruction>" and return %rN. *)
let def f fmt = Printf.ksprintf (fun s -> let r = fresh f in emit "%s = %s" r s; r) fmt

let terminate f fmt = Printf.ksprintf (fun s -> emit "%s" s; f.open_ <- false) fmt

let start_block f name =
  if f.open_ then emit "br label %%%s" (quote name);
  Printf.bprintf out "%s:\n" (quote name);
  f.open_ <- true

let new_block_name f prefix =
  f.blocks <- f.blocks + 1;
  Printf.sprintf "%s.%d" prefix f.blocks

(* Code after a jump is reachable only through a later label, but LLVM
   still wants every instruction inside a block. *)
let ensure_open f = if not f.open_ then start_block f (new_block_name f "dead")

(* --- Operands --------------------------------------------------------------- *)

let type_of f (op : string) : typ =
  match op.[0] with
  | '$' -> Hashtbl.find f.u.temps op
  | '\'' -> TChar
  | '0' .. '9' -> if String.contains op '.' || String.contains op 'e' then TReal else TInteger
  | _ when op = "result" -> Option.get f.u.ret
  | _ -> (
      let owner = Hashtbl.find f.u.visible op in
      match Codegen.param_index owner op with
      | Some (_, _, t) -> t
      | None -> List.assoc op owner.locals)

(* A pointer to the frame of the enclosing unit at [level]: follow the
   static link (field 0, at offset 0) once per level. Main has no frame. *)
let frame_at f level =
  if level = 0 then "null"
  else begin
    let p = ref "%frame" in
    for _ = level + 1 to f.u.level do
      p := def f "load ptr, ptr %s" !p
    done;
    !p
  end

(* A pointer to the storage named [name]. *)
let addr_of f (name : string) : string =
  if name.[0] = '$' then
    match Hashtbl.find_opt f.strs name with Some g -> g | None -> temp_slot name
  else if name = "result" then "%result"
  else
    let owner = Hashtbl.find f.u.visible name in
    if owner.level = 0 then global_name name
    else
      let field =
        def f "getelementptr %s, ptr %s, i32 0, i32 %d" (frame_type owner) (frame_at f owner.level)
          (field_index owner name)
      in
      match Codegen.param_index owner name with
      | Some (_, true, _) -> def f "load ptr, ptr %s" field
      | _ -> field

(* A literal as a constant of type [want]: "0" is also nil, and integer
   literals also stand for booleans (Tac renders true/false as 1/0). *)
let literal want op =
  let code () = Char.code (Scanf.sscanf op "%C" Fun.id) in
  match want with
  | TReal ->
      let x = if op.[0] = '\'' then float_of_int (code ()) else float_of_string op in
      Printf.sprintf "0x%016LX" (Int64.bits_of_float x)
  | TPointer _ -> "null"
  | _ -> if op.[0] = '\'' then string_of_int (code ()) else op

let convert f from want v =
  if lltype from = lltype want then v
  else
    match (from, want) with
    | TInteger, TReal -> def f "sitofp i64 %s to double" v
    | _ -> failwith "internal error: no conversion between these types"

(* The value of [op] as type [want] (integer operands widen to real). *)
let value f want op =
  if Codegen.is_literal op then literal want op
  else
    let t = type_of f op in
    let v = def f "load %s, ptr %s" (lltype t) (addr_of f op) in
    convert f t want v

let store t v ptr = emit "store %s %s, ptr %s" (lltype t) v ptr
let memcpy dst src size = emit "call void @llvm.memcpy.p0.p0.i64(ptr %s, ptr %s, i64 %d, i1 false)" dst src size

let arg_value f want = function
  | Lit s -> literal want s
  | Val (t, v) -> convert f t want v
  | Ref p -> p

(* The C runtime's char and boolean parameters are unsigned char. *)
let c_type t = match t with TBoolean | TChar -> "i8 zeroext" | _ -> lltype t

(* --- One quadruple ---------------------------------------------------------- *)

let icond = function "=" -> "eq" | "<>" -> "ne" | "<" -> "slt" | "<=" -> "sle" | ">" -> "sgt" | _ -> "sge"
let fcond = function "=" -> "oeq" | "<>" -> "une" | "<" -> "olt" | "<=" -> "ole" | ">" -> "ogt" | _ -> "oge"

let call f units name n res =
  let rec take n acc rest = if n = 0 then (acc, rest) else take (n - 1) (List.hd rest :: acc) (List.tl rest) in
  let args, rest = take n [] f.pending in
  f.pending <- rest;
  let finish ret_t text =
    match (res, ret_t) with
    | Some r, Some t -> store t (def f "%s" text) (addr_of f r)
    | _ -> emit "%s" text
  in
  match Hashtbl.find_opt units name with
  | Some (callee : unit_info) ->
      let actuals =
        List.map2 (fun ((_, _, ft) as p) a -> param_type p ^ " " ^ arg_value f ft a) callee.params args
      in
      let sl = frame_at f (callee.level - 1) in
      finish callee.ret
        (Printf.sprintf "call %s %s(%s)" (ret_type callee.ret) (fn_name callee)
           (String.concat ", " (("ptr " ^ sl) :: actuals)))
  | None ->
      let hdr = List.find (fun h -> h.hname = name) stdlib_sigs in
      let actuals =
        List.map2
          (fun (_, by_ref, ft) a -> if by_ref then "ptr " ^ arg_value f ft a else c_type ft ^ " " ^ arg_value f ft a)
          (flat_params hdr) args
      in
      let ret = match hdr.hret with None -> "void" | Some (TBoolean | TChar) -> "zeroext i8" | Some t -> lltype t in
      finish hdr.hret (Printf.sprintf "call %s @pcl_%s(%s)" ret name (String.concat ", " actuals))

let quad f units (q : quad) =
  let a1 () = Option.get q.a1 and a2 () = Option.get q.a2 and res () = Option.get q.res in
  if q.op <> "label" then ensure_open f;
  match q.op with
  | ":=" -> (
      match type_of f (res ()) with
      | TArray _ as t -> memcpy (addr_of f (res ())) (addr_of f (a1 ())) (sizeof t)
      | t ->
          let v = value f t (a1 ()) in
          store t v (addr_of f (res ())))
  | ("+" | "-" | "*" | "/") when type_of f (res ()) = TReal ->
      let x = value f TReal (a1 ()) in
      let y = value f TReal (a2 ()) in
      let op = match q.op with "+" -> "fadd" | "-" -> "fsub" | "*" -> "fmul" | _ -> "fdiv" in
      store TReal (def f "%s double %s, %s" op x y) (addr_of f (res ()))
  | "+" | "-" | "*" | "div" | "mod" ->
      let x = value f TInteger (a1 ()) in
      let y = value f TInteger (a2 ()) in
      let op = match q.op with "+" -> "add" | "-" -> "sub" | "*" -> "mul" | "div" -> "sdiv" | _ -> "srem" in
      store TInteger (def f "%s i64 %s, %s" op x y) (addr_of f (res ()))
  | "uminus" ->
      let t = type_of f (res ()) in
      let x = value f t (a1 ()) in
      let v = if t = TReal then def f "fneg double %s" x else def f "sub i64 0, %s" x in
      store t v (addr_of f (res ()))
  | "=" | "<>" | "<" | "<=" | ">" | ">=" ->
      (* A conditional jump: to res if the comparison holds, else on. *)
      let a = a1 () and b = a2 () in
      let ta = type_of f a and tb = type_of f b in
      let real = ta = TReal || tb = TReal in
      let common = if real then TReal else if Codegen.is_literal a then tb else ta in
      let x = value f common a in
      let y = value f common b in
      let c =
        if real then def f "fcmp %s double %s, %s" (fcond q.op) x y
        else def f "icmp %s %s %s, %s" (icond q.op) (lltype common) x y
      in
      let next = new_block_name f "next" in
      terminate f "br i1 %s, label %%%s, label %%%s" c (quote (block_name (res ()))) (quote next);
      start_block f next
  | "ifb" ->
      (* jump to res if the boolean is true, else on *)
      let c = def f "icmp ne i8 %s, 0" (value f TBoolean (a1 ())) in
      let next = new_block_name f "next" in
      terminate f "br i1 %s, label %%%s, label %%%s" c (quote (block_name (res ()))) (quote next);
      start_block f next
  | "jump" -> terminate f "br label %%%s" (quote (block_name (res ())))
  | "label" -> start_block f (block_name (res ()))
  | "addr" -> store (TPointer TInteger) (addr_of f (a1 ())) (addr_of f (res ()))
  | "array" ->
      let base, elem =
        match type_of f (a1 ()) with
        | TArray (_, e) -> (addr_of f (a1 ()), e)
        | TPointer (TArray (_, e)) as t -> (value f t (a1 ()), e)
        | _ -> failwith "internal error: 'array' on a non-array"
      in
      let i = value f TInteger (a2 ()) in
      store (TPointer elem) (def f "getelementptr %s, ptr %s, i64 %s" (lltype elem) base i) (addr_of f (res ()))
  | "=*" -> (
      let p = value f (type_of f (a1 ())) (a1 ()) in
      match type_of f (res ()) with
      | TArray _ as t -> memcpy (addr_of f (res ())) p (sizeof t)
      | t -> store t (def f "load %s, ptr %s" (lltype t) p) (addr_of f (res ())))
  | "*=" -> (
      match type_of f (a1 ()) with
      | TPointer (TArray _ as t) -> memcpy (value f (TPointer t) (a1 ())) (addr_of f (a2 ())) (sizeof t)
      | TPointer t as pt ->
          let v = value f t (a2 ()) in
          store t v (value f pt (a1 ()))
      | _ -> failwith "internal error: '*=' through a non-pointer")
  | "data" -> () (* a global, made in gen_unit *)
  | "par" ->
      let x = a1 () in
      let arg =
        if a2 () = "REF" then Ref (value f (type_of f x) x)
        else if Codegen.is_literal x then Lit x
        else
          let t = type_of f x in
          Val (t, value f t x)
      in
      f.pending <- arg :: f.pending
  | "call" -> call f units (a1 ()) (int_of_string (a2 ())) q.res
  | "new" -> store (TPointer TInteger) (def f "call ptr @pcl_new(i64 %s)" (a1 ())) (addr_of f (res ()))
  | "newarr" ->
      let n = value f TInteger (a2 ()) in
      let bytes = def f "mul i64 %s, %s" n (a1 ()) in
      store (TPointer TInteger) (def f "call ptr @pcl_new(i64 %s)" bytes) (addr_of f (res ()))
  | "dispose" | "disposearr" -> emit "call void @pcl_dispose(ptr %s)" (value f (type_of f (a1 ())) (a1 ()))
  | other -> failwith ("internal error: unknown opcode " ^ other)

(* --- Units ------------------------------------------------------------------ *)

(* Copy incoming parameter [i] into its frame field. *)
let store_param ft i p =
  Printf.bprintf out "  %%a%d = getelementptr %s, ptr %%frame, i32 0, i32 %d\n" i ft (1 + i);
  Printf.bprintf out "  store %s %%p%d, ptr %%a%d\n" (param_type p) i i

let gen_unit units (u : unit_info) (quads : quad list) =
  let f = { u; strs = Hashtbl.create 8; reg = 0; blocks = 0; open_ = true; pending = [] } in
  List.iter
    (fun q -> if q.op = "data" then Hashtbl.replace f.strs (Option.get q.res) (string_global (Scanf.sscanf (Option.get q.a1) "%S" Fun.id)))
    quads;
  if u.level = 0 then Printf.bprintf out "define i32 @main() {\n"
  else
    Printf.bprintf out "define internal %s %s(%s) {\n" (ret_type u.ret) (fn_name u)
      (String.concat ", " ("ptr %sl" :: List.mapi (fun i p -> Printf.sprintf "%s %%p%d" (param_type p) i) u.params));
  Printf.bprintf out "entry:\n";
  if u.level > 0 then emit "%%frame = alloca %s" (frame_type u);
  Option.iter (fun t -> emit "%%result = alloca %s" (lltype t)) u.ret;
  Hashtbl.fold (fun n t acc -> (n, t) :: acc) u.temps []
  |> List.sort compare
  |> List.iter (fun (n, t) -> if not (Hashtbl.mem f.strs n) then emit "%s = alloca %s" (temp_slot n) (lltype t));
  if u.level > 0 then begin
    (* Locals start at zero, so a program that reads one before setting it
       behaves the same at every optimization level. *)
    let ft = frame_type u in
    emit "call void @llvm.memset.p0.i64(ptr %%frame, i8 0, i64 ptrtoint (ptr getelementptr (%s, ptr null, i32 1) to i64), i1 false)" ft;
    emit "store ptr %%sl, ptr %%frame";
    List.iteri (store_param ft) u.params
  end;
  List.iter (quad f units) quads;
  ensure_open f;
  (if u.level = 0 then terminate f "ret i32 0"
   else
     match u.ret with
     | None -> terminate f "ret void"
     | Some t -> terminate f "ret %s %s" (lltype t) (def f "load %s, ptr %%result" (lltype t)));
  Buffer.add_string out "}\n\n"

let generate (quads : quad list) (infos : unit_info list) : string =
  Buffer.clear out;
  strings := [];
  let units = Hashtbl.create 16 in
  List.iter (fun (u : unit_info) -> Hashtbl.replace units u.id u) infos;
  Printf.bprintf out "; PCL program, lowered from the quadruples by pclc (src/llvmgen.ml)\n\n";
  List.iter
    (fun (u : unit_info) ->
      if u.level > 0 then
        Printf.bprintf out "%s = type { %s }\n" (frame_type u)
          (String.concat ", " (("ptr" :: List.map param_type u.params) @ List.map (fun (_, t) -> lltype t) u.locals))
      else
        List.iter (fun (n, t) -> Printf.bprintf out "%s = internal global %s zeroinitializer\n" (global_name n) (lltype t)) u.locals)
    infos;
  Buffer.add_char out '\n';
  List.iter (fun (id, body) -> gen_unit units (Hashtbl.find units id) body) (split quads);
  List.iteri
    (fun k s ->
      Printf.bprintf out "@%s = private global [%d x i8] c\"%s\\00\"\n" (quote (Printf.sprintf "s.%d" k))
        (String.length s + 1) (llvm_bytes s))
    (List.rev !strings);
  Buffer.add_char out '\n';
  List.iter
    (fun h ->
      let ret = match h.hret with None -> "void" | Some (TBoolean | TChar) -> "zeroext i8" | Some t -> lltype t in
      let params = List.map (fun (_, by_ref, t) -> if by_ref then "ptr" else c_type t) (flat_params h) in
      Printf.bprintf out "declare %s @pcl_%s(%s)\n" ret h.hname (String.concat ", " params))
    stdlib_sigs;
  Printf.bprintf out "declare ptr @pcl_new(i64)\ndeclare void @pcl_dispose(ptr)\n";
  Printf.bprintf out "declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)\n";
  Printf.bprintf out "declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)\n";
  Buffer.contents out
