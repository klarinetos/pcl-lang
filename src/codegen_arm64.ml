(* -O0 code generation for AArch64: the same scheme as codegen.ml (every
   value in memory), for Apple Silicon Macs and, with [mac] unset, ARM
   Linux.

   sp must stay 16-byte aligned, so each pushed argument takes 16 bytes.
   Inside a unit:
     [x29+16]                static link
     [x29+32+16*(n-1-i)]     argument i of n
     [x29-...]               locals, result, temporaries
   x0/x1 and d0/d1 are scratch, x9 builds large offsets, x10 walks static
   links, x11 holds the address being accessed. x18 is never touched
   (reserved by Apple). *)

open Ast
open Tac
open Codegen

let mac = ref true

let symbol s = if !mac then "_" ^ s else s
let local_prefix () = if !mac then "L" else ".L"
let unit_symbol u = symbol (unit_label u)

(* A jump to quadruple n lands on a label of that number. *)
let target n = Printf.sprintf "%s%d" (local_prefix ()) n
let user_label fr l = Printf.sprintf "%s%d_u_%s" (local_prefix ()) fr.index l
let ret_label fr = Printf.sprintf "%s%d_ret" (local_prefix ()) fr.index

(* --- Small helpers --------------------------------------------------------- *)

let mov_imm (reg : string) (v : int64) =
  let chunk k = Int64.to_int (Int64.logand (Int64.shift_right_logical v (16 * k)) 0xffffL) in
  ins "movz" (Printf.sprintf "%s, #%d" reg (chunk 0));
  for k = 1 to 3 do
    if chunk k <> 0 then ins "movk" (Printf.sprintf "%s, #%d, lsl #%d" reg (chunk k) (16 * k))
  done

(* reg := base + off. Immediates only reach 4095, so bigger ones go via x9. *)
let add_off (reg : string) (base : string) (off : int) =
  let op = if off < 0 then "sub" else "add" in
  let n = abs off in
  if n < 4096 then ins op (Printf.sprintf "%s, %s, #%d" reg base n)
  else begin
    mov_imm "x9" (Int64.of_int n);
    ins op (Printf.sprintf "%s, %s, x9" reg base)
  end

let symbol_address (reg : string) (sym : string) =
  if !mac then begin
    ins "adrp" (Printf.sprintf "%s, %s@PAGE" reg sym);
    ins "add" (Printf.sprintf "%s, %s, %s@PAGEOFF" reg reg sym)
  end
  else begin
    ins "adrp" (Printf.sprintf "%s, %s" reg sym);
    ins "add" (Printf.sprintf "%s, %s, :lo12:%s" reg reg sym)
  end

let push reg = ins "str" (reg ^ ", [sp, #-16]!")
let pop reg = ins "ldr" (reg ^ ", [sp], #16")
let w reg = "w" ^ String.sub reg 1 (String.length reg - 1)

(* --- Operands -------------------------------------------------------------- *)

let frame_of fr level reg =
  if level = fr.u.level then ins "mov" (reg ^ ", x29")
  else begin
    ins "ldr" (reg ^ ", [x29, #16]");
    for _ = level + 2 to fr.u.level do
      ins "ldr" (Printf.sprintf "%s, [%s, #16]" reg reg)
    done
  end

(* Put into [reg] the address of the object [name] denotes: a variable, a
   temporary, "$$", a string constant, or "[p]" (the address p holds). *)
let rec addr_of fr (name : string) (reg : string) =
  let local off = add_off reg "x29" (-off) in
  match name.[0] with
  | '[' -> load fr (inner name) reg
  | '"' ->
      let k = new_string (Scanf.sscanf name "%S" Fun.id) in
      symbol_address reg (Printf.sprintf "%sS%d" (local_prefix ()) k)
  | '$' -> local (Hashtbl.find fr.offsets name)
  | _ ->
      let owner = Hashtbl.find fr.u.visible name in
      let param = param_index owner name in
      if owner.level = 0 && param = None then symbol_address reg (symbol ("g_" ^ name))
      else
        let base =
          if owner.level = fr.u.level then "x29"
          else (frame_of fr owner.level "x10"; "x10")
        in
        match param with
        | Some (i, by_ref, _) ->
            let off = 32 + 16 * (List.length owner.params - 1 - i) in
            add_off reg base off;
            if by_ref then ins "ldr" (Printf.sprintf "%s, [%s]" reg reg)
        | None ->
            if owner.level = fr.u.level then local (Hashtbl.find fr.offsets name)
            else add_off reg base (- List.assoc name (local_offsets owner))

(* Load an integer, char, boolean or pointer into an x register. *)
and load fr (op : string) (reg : string) =
  match const_int op with
  | Some v -> mov_imm reg v
  | None ->
      if op.[0] = '{' then addr_of fr (inner op) reg
      else begin
        addr_of fr op "x11";
        if size_of (type_of fr op) = 1 then ins "ldrb" (w reg ^ ", [x11]")
        else ins "ldr" (reg ^ ", [x11]")
      end

(* Load a number into a d register, converting an integer (clobbers x0). *)
let load_real fr (op : string) (dreg : string) =
  if type_of fr op = TReal then
    if is_real_literal op then begin
      mov_imm "x0" (Int64.bits_of_float (float_of_string op));
      ins "fmov" (dreg ^ ", x0")
    end
    else begin
      addr_of fr op "x11";
      ins "ldr" (dreg ^ ", [x11]")
    end
  else begin
    load fr op "x0";
    ins "scvtf" (dreg ^ ", x0")
  end

(* Store x0 (or w0) into the variable or temporary [name]. *)
let store fr name =
  addr_of fr name "x11";
  if size_of (type_of fr name) = 1 then ins "strb" "w0, [x11]" else ins "str" "x0, [x11]"

let store_real fr name =
  addr_of fr name "x11";
  ins "str" "d0, [x11]"

(* x0 = destination, x1 = source. *)
let copy size =
  mov_imm "x2" (Int64.of_int size);
  ins "bl" (symbol "memcpy")

(* --- Calls ----------------------------------------------------------------- *)

let call fr units (name : string) (args : typ list) (res : string option) =
  let n = List.length args in
  (match Hashtbl.find_opt units name with
  | Some (callee : unit_info) ->
      List.iteri
        (fun i ((_, by_ref, formal), actual) ->
          if (not by_ref) && formal = TReal && actual <> TReal then begin
            let off = 16 * (n - 1 - i) in
            ins "ldr" (Printf.sprintf "x9, [sp, #%d]" off);
            ins "scvtf" "d0, x9";
            ins "str" (Printf.sprintf "d0, [sp, #%d]" off)
          end)
        (List.combine callee.params args);
      frame_of fr (callee.level - 1) "x10";
      push "x10";
      ins "bl" (unit_symbol callee);
      add_off "sp" "sp" (16 * (n + 1))
  | None ->
      let hdr = List.find (fun h -> h.hname = name) stdlib_sigs in
      let formals = flat_params hdr in
      List.iteri
        (fun k actual ->
          let i = n - 1 - k in
          let _, by_ref, formal = List.nth formals i in
          if formal = TReal && not by_ref then
            if actual = TReal then pop "d0"
            else (pop "x9"; ins "scvtf" "d0, x9")
          else pop (Printf.sprintf "x%d" i))
        (List.rev args);
      ins "bl" (symbol ("pcl_" ^ name));
      if hdr.hret = Some TReal then ins "fmov" "x0, d0");
  match res with Some t -> store fr t | None -> ()

(* --- One quadruple --------------------------------------------------------- *)

let quad fr units (pushed : typ list ref) (ret_to : string option ref) (q : quad) =
  let a1 () = Option.get q.a1 and a2 () = Option.get q.a2 and res () = Option.get q.res in
  let goto () = target (int_of_string (res ())) in
  match q.op with
  | "unit" | "endu" -> ()
  | ":=" -> (
      match type_of fr (res ()) with
      | TReal -> load_real fr (a1 ()) "d0"; store_real fr (res ())
      | TArray _ as t ->
          addr_of fr (res ()) "x0";
          addr_of fr (a1 ()) "x1";
          copy (size_of t)
      | _ -> load fr (a1 ()) "x0"; store fr (res ()))
  | "+" | "-" | "*" | "/" when type_of fr (res ()) = TReal ->
      load_real fr (a1 ()) "d0";
      load_real fr (a2 ()) "d1";
      ins (match q.op with "+" -> "fadd" | "-" -> "fsub" | "*" -> "fmul" | _ -> "fdiv") "d0, d0, d1";
      store_real fr (res ())
  | "+" | "-" | "*" | "/" | "%" ->
      load fr (a1 ()) "x0";
      load fr (a2 ()) "x1";
      (match q.op with
      | "+" -> ins "add" "x0, x0, x1"
      | "-" -> ins "sub" "x0, x0, x1"
      | "*" -> ins "mul" "x0, x0, x1"
      | op ->
          (* AArch64 returns 0 on division by zero; trap, as x86 does. *)
          ins "cbnz" "x1, 1f";
          ins "brk" "#1";
          label "1";
          if op = "/" then ins "sdiv" "x0, x0, x1"
          else (ins "sdiv" "x2, x0, x1"; ins "msub" "x0, x2, x1, x0"));
      store fr (res ())
  | "=" | "<>" | "<" | "<=" | ">" | ">=" ->
      let real = type_of fr (a1 ()) = TReal || type_of fr (a2 ()) = TReal in
      if real then begin
        load_real fr (a1 ()) "d0";
        load_real fr (a2 ()) "d1";
        ins "fcmp" "d0, d1"
      end
      else begin
        load fr (a1 ()) "x0";
        load fr (a2 ()) "x1";
        ins "cmp" "x0, x1"
      end;
      let cond =
        match q.op with
        | "=" -> "eq"
        | "<>" -> "ne"
        | "<" -> if real then "mi" else "lt"
        | "<=" -> if real then "ls" else "le"
        | ">" -> "gt"
        | _ -> "ge"
      in
      ins ("b." ^ cond) (goto ())
  | "ifb" ->
      load fr (a1 ()) "x0";
      ins "cbnz" ("x0, " ^ goto ())
  | "jump" -> ins "b" (goto ())
  | "label" -> label (user_label fr (res ()))
  | "jumpl" -> ins "b" (user_label fr (res ()))
  | "ret" -> ins "b" (ret_label fr)
  | "array" ->
      let elem =
        match type_of fr (a1 ()) with
        | TArray (_, e) -> addr_of fr (a1 ()) "x0"; e
        | _ -> failwith "internal error: 'array' on a non-array"
      in
      load fr (a2 ()) "x1";
      mov_imm "x2" (Int64.of_int (size_of elem));
      ins "madd" "x0, x1, x2, x0";
      store fr (res ())
  | "par" -> (
      match a2 () with
      | "V" ->
          let t =
            if type_of fr (a1 ()) = TReal then begin
              load_real fr (a1 ()) "d0";
              ins "fmov" "x0, d0";
              TReal
            end
            else (load fr (a1 ()) "x0"; type_of fr (a1 ()))
          in
          push "x0";
          pushed := t :: !pushed
      | "R" ->
          addr_of fr (a1 ()) "x0";
          push "x0";
          pushed := TPointer (type_of fr (a1 ())) :: !pushed
      | _ -> ret_to := Some (a1 ()))
  | "call" ->
      let rec take n acc rest =
        if n = 0 then (acc, rest) else take (n - 1) (List.hd rest :: acc) (List.tl rest)
      in
      let args, rest = take (arity units (res ())) [] !pushed in
      pushed := rest;
      let r = !ret_to in
      ret_to := None;
      call fr units (res ()) args r
  | "new" ->
      mov_imm "x0" (Int64.of_string (a1 ()));
      ins "bl" (symbol "pcl_new");
      store fr (res ())
  | "newarr" ->
      load fr (a2 ()) "x0";
      mov_imm "x1" (Int64.of_string (a1 ()));
      ins "mul" "x0, x0, x1";
      ins "bl" (symbol "pcl_new");
      store fr (res ())
  | "dispose" | "disposearr" ->
      load fr (a1 ()) "x0";
      ins "bl" (symbol "pcl_dispose")
  | other -> failwith ("internal error: unknown opcode " ^ other)

(* --- Units ----------------------------------------------------------------- *)

let gen_unit units targets index (u : unit_info) (quads : (int * quad) list) =
  let offsets = Hashtbl.create 32 in
  let used = ref 0 in
  if u.level > 0 then
    List.iter (fun (n, off) -> Hashtbl.replace offsets n off; used := max !used off) (local_offsets u);
  let slot name t =
    used := !used + align8 (sizeof t);
    Hashtbl.replace offsets name !used
  in
  Option.iter (slot "$$") u.ret;
  Hashtbl.fold (fun n t acc -> (n, t) :: acc) u.temps []
  |> List.sort compare
  |> List.iter (fun (n, t) -> slot n t);
  let fr = { u; index; offsets; size = (!used + 15) / 16 * 16 } in
  ins ".p2align" "2";
  label (unit_symbol u);
  ins "stp" "x29, x30, [sp, #-16]!";
  ins "mov" "x29, sp";
  if fr.size > 0 then add_off "sp" "sp" (- fr.size);
  let pushed = ref [] and ret_to = ref None in
  List.iter
    (fun (n, q) ->
      if Hashtbl.mem targets n then label (target n);
      quad fr units pushed ret_to q)
    quads;
  label (ret_label fr);
  if u.level = 0 then ins "mov" "x0, #0"
  else if u.ret <> None then begin
    addr_of fr "$$" "x11";
    if size_of (Option.get u.ret) = 1 then ins "ldrb" "w0, [x11]" else ins "ldr" "x0, [x11]"
  end;
  ins "mov" "sp, x29";
  ins "ldp" "x29, x30, [sp], #16";
  ins0 "ret"

let generate (quads : quad list) (infos : unit_info list) : string =
  Buffer.clear out;
  strings := [];
  let units = Hashtbl.create 16 in
  List.iter (fun u -> Hashtbl.replace units u.id u) infos;
  ins0 ".text";
  ins ".globl" (symbol "main");
  let targets = jump_targets quads in
  List.iteri (fun i (id, body) -> gen_unit units targets i (Hashtbl.find units id) body) (split quads);
  ins0 ".data";
  List.iter
    (fun (k, s) ->
      label (Printf.sprintf "%sS%d" (local_prefix ()) k);
      let bytes = List.init (String.length s) (fun i -> string_of_int (Char.code s.[i])) in
      ins ".byte" (String.concat ", " (bytes @ [ "0" ])))
    (List.rev !strings);
  if not !mac then ins0 ".bss";
  List.iter
    (fun u ->
      if u.level = 0 then
        List.iter
          (fun (n, t) ->
            if !mac then ins ".zerofill" (Printf.sprintf "__DATA,__bss,%s,%d,3" (symbol ("g_" ^ n)) (sizeof t))
            else begin
              ins ".balign" "8";
              label (symbol ("g_" ^ n));
              ins ".zero" (string_of_int (sizeof t))
            end)
          u.locals)
    infos;
  if not !mac then ins ".section" ".note.GNU-stack,\"\",@progbits";
  Buffer.contents out
