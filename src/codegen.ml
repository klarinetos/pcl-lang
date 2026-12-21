(* Phase 6, -O0: x86-64 from the quadruples, Intel syntax for GNU as.

   No register allocation: every variable and temporary lives in memory,
   and each quadruple loads its operands, computes, and stores.

   Calls between PCL units use our own convention: arguments are pushed
   left to right (8 bytes each), then the static link (the frame pointer
   of the callee's enclosing unit), then `call`. So inside a unit:
     [rbp+16] static link, [rbp+24+8*(n-1-i)] argument i of n,
     [rbp-...] locals and temporaries. A result comes back in rax.
   Main's variables are static (.bss). Calls into the C runtime follow
   System V. rax, rcx, xmm0, xmm1 are scratch; r10 walks static links and
   r11 holds the address being accessed.

   With [windows] set, runtime calls follow the Win64 convention instead,
   large frames are probed, and main preserves rsi/rdi. With [intel_mac]
   set, the output is Mach-O: the same instructions, but symbols start
   with "_", local labels with "L", and zeroed data uses .zerofill. *)

open Ast
open Tac

type frame = {
  u : unit_info;
  index : int; (* makes labels unique *)
  offsets : (string, int) Hashtbl.t; (* locals, temps, "result": rbp - offset *)
  size : int;
}

let windows = ref false
let intel_mac = ref false

let symbol s = if !intel_mac then "_" ^ s else s
let local () = if !intel_mac then "L" else ".L"

(* Register for the i-th (0 or 1) integer argument of a runtime call. *)
let arg_reg i =
  if !windows then (if i = 0 then "rcx" else "rdx") else if i = 0 then "rdi" else "rsi"

let out = Buffer.create 65536
let ins op args = Printf.bprintf out "\t%s\t%s\n" op args
let ins0 op = Printf.bprintf out "\t%s\n" op
let label l = Printf.bprintf out "%s:\n" l

let asm_name s = String.map (fun c -> if c = '$' then '.' else c) s
let unit_label u = if u.level = 0 then "main" else "u_" ^ asm_name u.id

let jump_label fr l =
  if l.[0] = '$' then Printf.sprintf "%s%d__%s" (local ()) fr.index (String.sub l 1 (String.length l - 1))
  else Printf.sprintf "%s%d_u_%s" (local ()) fr.index l

let size_of = function
  | TArray (None, _) -> raise (Not_supported "copying an array of unknown size")
  | t -> sizeof t

let align8 n = (n + 7) / 8 * 8

(* --- Constants ------------------------------------------------------------ *)

let strings : (int * string) list ref = ref []
let reals : (int * float) list ref = ref []

let real_const (f : float) =
  let k = List.length !reals in
  reals := (k, f) :: !reals;
  Printf.sprintf "qword ptr [rip+%sC%d]" (local ()) k

(* --- Operands ------------------------------------------------------------- *)

let is_literal (op : string) = match op.[0] with '0' .. '9' | '\'' -> true | _ -> false

let param_index u name =
  let rec go i = function
    | [] -> None
    | (n, by_ref, t) :: _ when n = name -> Some (i, by_ref, t)
    | _ :: rest -> go (i + 1) rest
  in
  go 0 u.params

let type_of fr (op : string) : typ =
  match op.[0] with
  | '$' -> Hashtbl.find fr.u.temps op
  | '\'' -> TChar
  | '0' .. '9' -> if String.contains op '.' || String.contains op 'e' then TReal else TInteger
  | _ when op = "result" -> Option.get fr.u.ret
  | _ -> (
      let owner = Hashtbl.find fr.u.visible op in
      match param_index owner op with
      | Some (_, _, t) -> t
      | None -> List.assoc op owner.locals)

(* Put into [reg] the frame pointer of the enclosing unit at [level]. *)
let frame_of fr level reg =
  if level = fr.u.level then ins "mov" (reg ^ ", rbp")
  else begin
    ins "mov" (reg ^ ", qword ptr [rbp+16]");
    for _ = level + 2 to fr.u.level do
      ins "mov" (Printf.sprintf "%s, qword ptr [%s+16]" reg reg)
    done
  end

let strings_of_unit : (string, int) Hashtbl.t = Hashtbl.create 16

(* A unit's local variables, at fixed offsets below its frame pointer - a
   nested unit uses the same function to reach them. *)
let local_offsets (u : unit_info) : (string * int) list =
  let _, offs =
    List.fold_left
      (fun (used, acc) (n, t) ->
        let used = used + align8 (sizeof t) in
        (used, (n, used) :: acc))
      (0, []) u.locals
  in
  offs

(* Put into [reg] the address of the storage named [name]. *)
let addr_of fr (name : string) (reg : string) =
  let frame_slot off = ins "lea" (Printf.sprintf "%s, [rbp-%d]" reg off) in
  if name.[0] = '$' then
    match Hashtbl.find_opt strings_of_unit name with
    | Some k -> ins "lea" (Printf.sprintf "%s, [rip+%sS%d]" reg (local ()) k)
    | None -> frame_slot (Hashtbl.find fr.offsets name)
  else if name = "result" then frame_slot (Hashtbl.find fr.offsets name)
  else
    let owner = Hashtbl.find fr.u.visible name in
    let param = param_index owner name in
    if owner.level = 0 && param = None then
      ins "lea" (Printf.sprintf "%s, [rip+%s]" reg (symbol ("g_" ^ name)))
    else
      let base =
        if owner.level = fr.u.level then "rbp"
        else (frame_of fr owner.level "r10"; "r10")
      in
      match param with
      | Some (i, by_ref, _) ->
          let off = 24 + 8 * (List.length owner.params - 1 - i) in
          ins (if by_ref then "mov" else "lea")
            (Printf.sprintf "%s, %s[%s+%d]" reg (if by_ref then "qword ptr " else "") base off)
      | None ->
          if owner.level = fr.u.level then frame_slot (Hashtbl.find fr.offsets name)
          else
            (* an enclosing unit's local: its offset in that unit's frame *)
            ins "lea" (Printf.sprintf "%s, [%s-%d]" reg base (List.assoc name (local_offsets owner)))

(* Load an integer, char, boolean or pointer into a 64-bit register. *)
let load fr (op : string) (reg : string) =
  if is_literal op then
    if op.[0] = '\'' then ins "mov" (Printf.sprintf "%s, %d" reg (Char.code (Scanf.sscanf op "%C" Fun.id)))
    else ins "mov" (reg ^ ", " ^ op)
  else begin
    addr_of fr op "r11";
    if size_of (type_of fr op) = 1 then ins "movzx" (reg ^ ", byte ptr [r11]")
    else ins "mov" (reg ^ ", qword ptr [r11]")
  end

(* Load a number into an xmm register, converting an integer (clobbers rax). *)
let load_real fr (op : string) (xmm : string) =
  if type_of fr op = TReal then
    if is_literal op then ins "movsd" (xmm ^ ", " ^ real_const (float_of_string op))
    else begin
      addr_of fr op "r11";
      ins "movsd" (xmm ^ ", qword ptr [r11]")
    end
  else begin
    load fr op "rax";
    ins "cvtsi2sd" (xmm ^ ", rax")
  end

(* Store rax (or al) into the variable or temporary [name]. *)
let store fr (name : string) =
  addr_of fr name "r11";
  if size_of (type_of fr name) = 1 then ins "mov" "byte ptr [r11], al"
  else ins "mov" "qword ptr [r11], rax"

let store_real fr name =
  addr_of fr name "r11";
  ins "movsd" "qword ptr [r11], xmm0"

(* --- Calls ---------------------------------------------------------------- *)

(* A call into the C runtime, with the 16-byte alignment System V wants;
   pending arguments of an outer PCL call may have left rsp unaligned. *)
let c_call f =
  ins "mov" "rbx, rsp";
  ins "and" "rsp, -16";
  if !windows then ins "sub" "rsp, 32"; (* shadow space *)
  ins "call" (symbol f);
  ins "mov" "rsp, rbx"

(* [args] are the types of the pushed values, first argument first. *)
let call fr units (name : string) (args : typ list) (res : string option) =
  let n = List.length args in
  (match Hashtbl.find_opt units name with
  | Some (callee : unit_info) ->
      List.iteri
        (fun i ((_, by_ref, formal), actual) ->
          if (not by_ref) && formal = TReal && actual <> TReal then begin
            let off = 8 * (n - 1 - i) in
            ins "cvtsi2sd" (Printf.sprintf "xmm0, qword ptr [rsp+%d]" off);
            ins "movsd" (Printf.sprintf "qword ptr [rsp+%d], xmm0" off)
          end)
        (List.combine callee.params args);
      frame_of fr (callee.level - 1) "r10";
      ins "push" "r10";
      ins "call" (symbol (unit_label callee));
      ins "add" (Printf.sprintf "rsp, %d" (8 * (n + 1)))
  | None ->
      let hdr = List.find (fun h -> h.hname = name) stdlib_sigs in
      let formals = flat_params hdr in
      List.iteri
        (fun k actual ->
          let i = n - 1 - k in
          let _, by_ref, formal = List.nth formals i in
          if formal = TReal && not by_ref then begin
            if actual = TReal then ins "movsd" "xmm0, qword ptr [rsp]"
            else ins "cvtsi2sd" "xmm0, qword ptr [rsp]";
            ins "add" "rsp, 8"
          end
          else ins "pop" (arg_reg i))
        (List.rev args);
      c_call ("pcl_" ^ name);
      if hdr.hret = Some TReal then ins "movq" "rax, xmm0");
  match res with Some t -> store fr t | None -> ()

(* --- One quadruple -------------------------------------------------------- *)

let quad fr units (pushed : typ list ref) (q : quad) =
  let a1 () = Option.get q.a1 and a2 () = Option.get q.a2 and res () = Option.get q.res in
  let copy_array src_into_rsi size =
    src_into_rsi ();
    ins "mov" (Printf.sprintf "rcx, %d" size);
    ins0 "rep movsb"
  in
  match q.op with
  | ":=" -> (
      match type_of fr (res ()) with
      | TReal -> load_real fr (a1 ()) "xmm0"; store_real fr (res ())
      | TArray _ as t ->
          addr_of fr (res ()) "rdi";
          copy_array (fun () -> addr_of fr (a1 ()) "rsi") (size_of t)
      | _ -> load fr (a1 ()) "rax"; store fr (res ()))
  | "+" | "-" | "*" | "/" when type_of fr (res ()) = TReal ->
      load_real fr (a1 ()) "xmm0";
      load_real fr (a2 ()) "xmm1";
      ins (match q.op with "+" -> "addsd" | "-" -> "subsd" | "*" -> "mulsd" | _ -> "divsd") "xmm0, xmm1";
      store_real fr (res ())
  | "+" | "-" | "*" | "div" | "mod" ->
      load fr (a1 ()) "rax";
      load fr (a2 ()) "rcx";
      (match q.op with
      | "+" -> ins "add" "rax, rcx"
      | "-" -> ins "sub" "rax, rcx"
      | "*" -> ins "imul" "rax, rcx"
      | op ->
          ins0 "cqo";
          ins "idiv" "rcx";
          if op = "mod" then ins "mov" "rax, rdx");
      store fr (res ())
  | "uminus" ->
      if type_of fr (res ()) = TReal then begin
        load_real fr (a1 ()) "xmm0";
        ins "movq" "rax, xmm0";
        ins "btc" "rax, 63"
      end
      else (load fr (a1 ()) "rax"; ins "neg" "rax");
      store fr (res ())
  | "=" | "<>" | "<" | "<=" | ">" | ">=" ->
      let real = type_of fr (a1 ()) = TReal || type_of fr (a2 ()) = TReal in
      if real then begin
        load_real fr (a1 ()) "xmm0";
        load_real fr (a2 ()) "xmm1";
        ins "comisd" "xmm0, xmm1"
      end
      else begin
        load fr (a1 ()) "rax";
        load fr (a2 ()) "rcx";
        ins "cmp" "rax, rcx"
      end;
      let j =
        match q.op with
        | "=" -> "je"
        | "<>" -> "jne"
        | "<" -> if real then "jb" else "jl"
        | "<=" -> if real then "jbe" else "jle"
        | ">" -> if real then "ja" else "jg"
        | _ -> if real then "jae" else "jge"
      in
      ins j (jump_label fr (res ()))
  | "jump" -> ins "jmp" (jump_label fr (res ()))
  | "label" -> label (jump_label fr (res ()))
  | "addr" -> addr_of fr (a1 ()) "rax"; store fr (res ())
  | "array" ->
      let elem =
        match type_of fr (a1 ()) with
        | TArray (_, e) -> addr_of fr (a1 ()) "rax"; e
        | TPointer (TArray (_, e)) -> load fr (a1 ()) "rax"; e
        | _ -> failwith "internal error: 'array' on a non-array"
      in
      load fr (a2 ()) "rcx";
      ins "imul" (Printf.sprintf "rcx, rcx, %d" (size_of elem));
      ins "add" "rax, rcx";
      store fr (res ())
  | "=*" -> (
      match type_of fr (res ()) with
      | TArray _ as t ->
          (* A whole array read through an address (x := p^, m[0] := m[1]):
             copy it into the temporary's own frame slot, which a following
             := or *= then copies to its destination. *)
          addr_of fr (res ()) "rdi";
          copy_array (fun () -> load fr (a1 ()) "rsi") (size_of t)
      | t ->
          load fr (a1 ()) "rax";
          if size_of t = 1 then ins "movzx" "rax, byte ptr [rax]" else ins "mov" "rax, qword ptr [rax]";
          store fr (res ()))
  | "*=" -> (
      match type_of fr (a1 ()) with
      | TPointer TReal ->
          load_real fr (a2 ()) "xmm0";
          load fr (a1 ()) "rax";
          ins "movsd" "qword ptr [rax], xmm0"
      | TPointer (TArray _ as t) ->
          load fr (a1 ()) "rdi";
          copy_array (fun () -> addr_of fr (a2 ()) "rsi") (size_of t)
      | TPointer t ->
          load fr (a2 ()) "rcx";
          load fr (a1 ()) "rax";
          ins "mov" (if size_of t = 1 then "byte ptr [rax], cl" else "qword ptr [rax], rcx")
      | _ -> failwith "internal error: '*=' through a non-pointer")
  | "data" -> () (* the string is emitted in .data; see gen_unit *)
  | "par" ->
      let t =
        if a2 () = "CV" && type_of fr (a1 ()) = TReal then begin
          load_real fr (a1 ()) "xmm0";
          ins "movq" "rax, xmm0";
          TReal
        end
        else (load fr (a1 ()) "rax"; type_of fr (a1 ()))
      in
      ins "push" "rax";
      pushed := t :: !pushed
  | "call" ->
      (* A call takes only its own arguments: in f(a, g(b)), a is still pushed. *)
      let rec take n acc rest =
        if n = 0 then (acc, rest) else take (n - 1) (List.hd rest :: acc) (List.tl rest)
      in
      let args, rest = take (int_of_string (a2 ())) [] !pushed in
      pushed := rest;
      call fr units (a1 ()) args q.res
  | "new" ->
      ins "mov" (arg_reg 0 ^ ", " ^ a1 ());
      c_call "pcl_new";
      store fr (res ())
  | "newarr" ->
      load fr (a2 ()) (arg_reg 0);
      ins "imul" (Printf.sprintf "%s, %s, %s" (arg_reg 0) (arg_reg 0) (a1 ()));
      c_call "pcl_new";
      store fr (res ())
  | "dispose" | "disposearr" ->
      load fr (a1 ()) (arg_reg 0);
      c_call "pcl_dispose"
  | other -> failwith ("internal error: unknown opcode " ^ other)

(* --- Units ---------------------------------------------------------------- *)

let gen_unit units index (u : unit_info) (quads : quad list) =
  Hashtbl.reset strings_of_unit;
  List.iter
    (fun q ->
      if q.op = "data" then begin
        let k = List.length !strings in
        strings := (k, Scanf.sscanf (Option.get q.a1) "%S" Fun.id) :: !strings;
        Hashtbl.replace strings_of_unit (Option.get q.res) k
      end)
    quads;
  (* Locals first, at the offsets nested units expect (local_offsets),
     then the result, then the temporaries. *)
  let offsets = Hashtbl.create 32 in
  let used = ref 0 in
  if u.level > 0 then
    List.iter (fun (n, off) -> Hashtbl.replace offsets n off; used := max !used off) (local_offsets u)
  (* main returns to C, so it saves what it changes of C's registers: rbx
     (runtime calls), and on Windows rsi and rdi (array copies). *)
  else used := if !windows then 24 else 8;
  let slot name t =
    used := !used + align8 (sizeof t);
    Hashtbl.replace offsets name !used
  in
  Option.iter (slot "result") u.ret;
  Hashtbl.fold (fun n t acc -> (n, t) :: acc) u.temps []
  |> List.sort compare
  |> List.iter (fun (n, t) -> if not (Hashtbl.mem strings_of_unit n) then slot n t);
  let fr = { u; index; offsets; size = (!used + 15) / 16 * 16 } in
  label (symbol (unit_label u));
  ins "push" "rbp";
  ins "mov" "rbp, rsp";
  if !windows && fr.size >= 4096 then begin
    (* Windows grows the stack one guard page at a time, so touch each. *)
    ins "mov" (Printf.sprintf "rax, %d" fr.size);
    label (Printf.sprintf ".Lprobe%d" index);
    ins "sub" "rsp, 4096";
    ins "test" "qword ptr [rsp], rsp";
    ins "sub" "rax, 4096";
    ins "cmp" "rax, 4096";
    ins "jae" (Printf.sprintf ".Lprobe%d" index);
    ins "sub" "rsp, rax"
  end
  else if fr.size > 0 then ins "sub" (Printf.sprintf "rsp, %d" fr.size);
  if u.level = 0 then begin
    ins "mov" "qword ptr [rbp-8], rbx";
    if !windows then begin
      ins "mov" "qword ptr [rbp-16], rsi";
      ins "mov" "qword ptr [rbp-24], rdi"
    end
  end;
  let pushed = ref [] in
  List.iter (quad fr units pushed) quads;
  if u.level = 0 then begin
    ins "mov" "rbx, qword ptr [rbp-8]";
    if !windows then begin
      ins "mov" "rsi, qword ptr [rbp-16]";
      ins "mov" "rdi, qword ptr [rbp-24]"
    end;
    ins "xor" "eax, eax"
  end
  else if u.ret <> None then begin
    addr_of fr "result" "r11";
    if size_of (Option.get u.ret) = 1 then ins "movzx" "rax, byte ptr [r11]"
    else ins "mov" "rax, qword ptr [r11]"
  end;
  ins0 "leave";
  ins0 "ret"

(* The flat quadruple list nests inner units inside outer ones; give each
   its own list. *)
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

let generate (quads : quad list) (infos : unit_info list) : string =
  Buffer.clear out;
  strings := [];
  reals := [];
  let units = Hashtbl.create 16 in
  List.iter (fun u -> Hashtbl.replace units u.id u) infos;
  ins0 ".intel_syntax noprefix";
  ins0 ".text";
  ins ".globl" (symbol "main");
  List.iteri (fun i (id, body) -> gen_unit units i (Hashtbl.find units id) body) (split quads);
  ins0 ".data";
  List.iter
    (fun (k, s) ->
      label (Printf.sprintf "%sS%d" (local ()) k);
      let bytes = List.init (String.length s) (fun i -> string_of_int (Char.code s.[i])) in
      ins ".byte" (String.concat ", " (bytes @ [ "0" ])))
    (List.rev !strings);
  ins ".balign" "8";
  List.iter
    (fun (k, f) ->
      label (Printf.sprintf "%sC%d" (local ()) k);
      ins ".quad" (Printf.sprintf "0x%Lx" (Int64.bits_of_float f)))
    (List.rev !reals);
  if not !intel_mac then ins0 ".bss";
  List.iter
    (fun u ->
      if u.level = 0 then
        List.iter
          (fun (n, t) ->
            let name = symbol ("g_" ^ n) in
            if !intel_mac then
              ins ".zerofill" (Printf.sprintf "__DATA,__bss,%s,%d,3" name (sizeof t))
            else begin
              ins ".balign" "8";
              label name;
              ins ".zero" (string_of_int (sizeof t))
            end)
          u.locals)
    infos;
  if not (!windows || !intel_mac) then ins ".section" ".note.GNU-stack,\"\",@progbits";
  Buffer.contents out
