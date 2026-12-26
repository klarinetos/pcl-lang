(* Phase 5: optimization of the intermediate code (pclc -O1 / -O2 / -O).

   It rewrites the quadruples that Tac produces and the backends then read,
   so the .imm file shows what was really optimized. Nothing here looks at
   the AST or at the target.

   -O1  constant folding, constant and copy propagation inside basic blocks,
        removal of unused temporaries, and clean-up of jumps (jumps to
        jumps, jumps to the next quadruple, code after a jump, a condition
        followed by a jump over the code it guards).
   -O2  everything in -O1, plus local common-subexpression elimination
        (a repeated x op y or array address in one basic block is computed
        once) and algebraic identities (x+0, x*1, x*0 on integers).

   How it works. Each unit is turned back into a list in which a jump
   target is a marker quadruple ("$label", $L<n>) instead of a number, so
   quadruples can be deleted freely; at the end every unit is numbered
   again, the way Tac.finish_unit numbers it. A pass never moves a quadruple
   across a marker or a user label, and never assumes anything about a
   variable that a call, a store through a pointer or an assignment to some
   other variable might have changed (a by-reference parameter can alias
   any other variable, so only the most recent assignment is remembered).
   Only integer arithmetic is folded; reals are left alone. *)

open Ast
open Tac

let marker = Tac.marker

type value = Const of string | Copy of string

let is_cond_op = function "=" | "<>" | "<" | "<=" | ">" | ">=" -> true | _ -> false

let is_jumpish q =
  (q.op = "jump" || q.op = "ifb" || is_cond_op q.op)
  && match q.res with Some l -> String.length l > 2 && l.[0] = '$' && l.[1] = 'L' | None -> false

let is_temp s = String.length s > 1 && s.[0] = '$' && s <> "$$" && s.[1] <> 'L'

(* A variable, parameter, temporary or the function result - not a literal
   or an [x] / {x} / "string" operand. *)
let plain s =
  s <> "" && s <> "true" && s <> "false" && s <> "nil"
  && match s.[0] with 'a' .. 'z' | 'A' .. 'Z' | '_' | '$' -> true | _ -> false

let bracketed s = s <> "" && (s.[0] = '[' || s.[0] = '{')

let int_literal s = (match s with "" -> false | _ -> (match s.[0] with '0' .. '9' -> not (is_real_literal s) | _ -> false))

let type_of (u : unit_info) (op : string) : typ option =
  try
    Some
      (operand_type ~temps:u.temps ~ret:u.ret op ~name_type:(fun name ->
           let owner = Hashtbl.find u.visible name in
           match List.find_opt (fun (n, _, _) -> n = name) owner.params with
           | Some (_, _, t) -> t
           | None -> List.assoc name owner.locals))
  with _ -> None

let is_array = function Some (TArray _) -> true | _ -> false

(* --- Pass 1: folding, propagation, common subexpressions ------------------ *)

let forward ~(level : int) (u : unit_info) (body : quad list) : quad list =
  let env : (string, value) Hashtbl.t = Hashtbl.create 32 in
  let avail : (string * string * string, string) Hashtbl.t = Hashtbl.create 32 in
  let clear () = Hashtbl.reset env; Hashtbl.reset avail in
  let ty = type_of u in
  let kill z =
    Hashtbl.remove env z;
    let drop = Hashtbl.fold (fun k v acc -> match v with Copy s when s = z -> k :: acc | _ -> acc) env [] in
    List.iter (Hashtbl.remove env) drop;
    let dropa = Hashtbl.fold (fun ((_, a, b) as k) t acc -> if a = z || b = z || t = z then k :: acc else acc) avail [] in
    List.iter (Hashtbl.remove avail) dropa
  in
  (* Something may have changed any variable (a call, a store through a pointer). *)
  let kill_vars () =
    let drop =
      Hashtbl.fold
        (fun k v acc ->
          let var_src = match v with Copy s -> not (is_temp s) | Const _ -> false in
          if (not (is_temp k)) || var_src then k :: acc else acc)
        env []
    in
    List.iter (Hashtbl.remove env) drop;
    let dropa =
      Hashtbl.fold
        (fun ((_, a, b) as k) _ acc ->
          if (plain a && not (is_temp a)) || (plain b && not (is_temp b)) then k :: acc else acc)
        avail []
    in
    List.iter (Hashtbl.remove avail) dropa
  in
  let sub o =
    if plain o then (match Hashtbl.find_opt env o with Some (Const c) -> c | Some (Copy s) -> s | None -> o)
    else if o <> "" && o.[0] = '[' && plain (inner o) then
      match Hashtbl.find_opt env (inner o) with Some (Copy s) -> "[" ^ s ^ "]" | _ -> o
    else o
  in
  let out = ref [] in
  let emit q = out := q :: !out in
  let some = Option.some in
  let record r x =
    (* r now holds the same value as x *)
    if plain r && ty r <> None && ty r = ty x && not (is_array (ty r)) then
      if is_const x then Hashtbl.replace env r (Const x) else if plain x && x <> r then Hashtbl.replace env r (Copy x)
  in
  let assign r x =
    (* emit  r := x  for a plain destination r *)
    if x <> r then begin
      emit { op = ":="; a1 = some x; a2 = None; res = some r };
      kill r;
      if not (is_temp r) then kill_vars ();
      record r x
    end
  in
  let cmp op x y =
    match (op, x, y) with
    | "=", a, b -> a = b | "<>", a, b -> a <> b | "<", a, b -> a < b | "<=", a, b -> a <= b | ">", a, b -> a > b
    | _, a, b -> a >= b
  in
  let arith op a b =
    match op with
    | "+" -> Some (Int64.add a b)
    | "-" -> Some (Int64.sub a b)
    | "*" -> Some (Int64.mul a b)
    | "/" -> if b = 0L then None else Some (Int64.div a b)
    | "%" -> if b = 0L then None else Some (Int64.rem a b)
    | _ -> None
  in
  List.iter
    (fun q ->
      let a1 = Option.map sub q.a1 and a2 = Option.map sub q.a2 in
      match q.op with
      | op when op = marker || op = "label" -> clear (); emit q
      | "jump" | "jumpl" | "ret" -> emit q; clear ()
      | "call" -> emit q; kill_vars ()
      | "par" -> (
          match q.a2 with
          | Some "V" -> emit { q with a1 }
          | Some "RET" -> emit q; Option.iter kill q.a1
          | _ -> emit q)
      | ":=" -> (
          let x = Option.get a1 in
          match q.res with
          | Some r when plain r -> assign r x
          | Some r when bracketed r ->
              emit { q with a1; res = Some (sub r) };
              kill_vars ()
          | _ -> emit q)
      | ("+" | "-" | "*" | "/" | "%") as op -> (
          let x = Option.get a1 and y = Option.get a2 and r = Option.get q.res in
          let integer = ty r = Some TInteger in
          let folded =
            if integer && int_literal x && int_literal y then
              match arith op (Int64.of_string x) (Int64.of_string y) with
              | Some v when v >= 0L -> Some (Int64.to_string v)
              | _ -> None
            else None
          in
          let simple =
            if level >= 2 && integer then
              match (op, x, y) with
              | "+", _, "0" | "-", _, "0" | "*", _, "1" | "/", _, "1" -> Some x
              | "+", "0", _ | "*", "1", _ -> Some y
              | "*", _, "0" | "*", "0", _ -> Some "0"
              | _ -> None
            else None
          in
          match (folded, simple) with
          | Some v, _ | None, Some v -> if plain r then assign r v else emit { q with a1; a2 }
          | None, None ->
              let key = (op, x, y) in
              let memory = bracketed x || bracketed y in
              (match if level >= 2 && not memory then Hashtbl.find_opt avail key else None with
               | Some t when t <> r -> assign r t
               | _ ->
                   emit { q with a1; a2 };
                   kill r;
                   if level >= 2 && not memory && x <> r && y <> r then Hashtbl.replace avail key r))
      | "array" -> (
          let b = Option.get q.a1 and y = Option.get a2 and r = Option.get q.res in
          let key = ("array", b, y) in
          let memory = bracketed b || bracketed y in
          match if level >= 2 && not memory then Hashtbl.find_opt avail key else None with
          | Some t when t <> r -> assign r t
          | _ ->
              emit { q with a2 };
              kill r;
              if level >= 2 && not memory && b <> r && y <> r then Hashtbl.replace avail key r)
      | op when is_cond_op op -> (
          let x = Option.get a1 and y = Option.get a2 in
          match (const_int x, const_int y) with
          | Some i, Some j when not (is_real_literal x || is_real_literal y) ->
              if cmp op i j then (emit { op = "jump"; a1 = None; a2 = None; res = q.res }; clear ())
          | _ -> emit { q with a1; a2 })
      | "ifb" -> (
          match Option.bind a1 const_int with
          | Some 0L -> ()
          | Some _ -> emit { op = "jump"; a1 = None; a2 = None; res = q.res }; clear ()
          | None -> emit { q with a1 })
      | "new" | "newarr" ->
          emit { q with a1 };
          Option.iter kill q.res
      | "dispose" | "disposearr" -> emit { q with a1 }
      | _ -> clear (); emit q)
    body;
  List.rev !out

(* --- Pass 2: temporaries nobody reads -------------------------------------- *)

let base_temp o =
  if o = "" then None
  else if o.[0] = '[' || o.[0] = '{' then (let i = inner o in if is_temp i then Some i else None)
  else if is_temp o then Some o
  else None

let dead_temps (u : unit_info) (body : quad list) : quad list =
  let uses = Hashtbl.create 64 in
  let use o = Option.iter (fun t -> Hashtbl.replace uses t ()) (base_temp o) in
  List.iter
    (fun q ->
      match q.op with
      | op when op = marker || op = "label" || op = "jump" || op = "jumpl" || op = "ret" || op = "call" -> ()
      | "par" -> Option.iter use q.a1
      | op when is_cond_op op -> Option.iter use q.a1; Option.iter use q.a2
      | "ifb" -> Option.iter use q.a1
      | _ ->
          Option.iter use q.a1;
          Option.iter use q.a2;
          (match q.res with Some r when bracketed r -> use r | _ -> ()))
    body;
  let removable q =
    match (q.op, q.res) with
    | (":=" | "+" | "-" | "*" | "array"), Some r -> is_temp r && not (Hashtbl.mem uses r)
    | ("/" | "%"), Some r ->
        is_temp r && (not (Hashtbl.mem uses r))
        && (type_of u r = Some TReal || match q.a2 with Some d -> (match const_int d with Some v -> v <> 0L | None -> false) | None -> false)
    | _ -> false
  in
  List.filter (fun q -> not (removable q)) body

(* --- Pass 3: jumps ----------------------------------------------------------- *)

let rec skip_markers = function q :: rest when q.op = marker -> skip_markers rest | l -> l

let rec markers_follow l = function
  | q :: rest when q.op = marker -> q.res = Some l || markers_follow l rest
  | _ -> false

let inverse = function
  | "=" -> "<>" | "<>" -> "=" | "<" -> ">=" | ">=" -> "<" | "<=" -> ">" | _ -> "<="

let cleanup (u : unit_info) (body : quad list) : quad list =
  (* code that can never run: after a jump or return, up to the next marker or label *)
  let rec unreachable acc dead = function
    | [] -> List.rev acc
    | q :: rest ->
        if q.op = marker || q.op = "label" then unreachable (q :: acc) false rest
        else if dead then unreachable acc true rest
        else unreachable (q :: acc) (q.op = "jump" || q.op = "ret" || q.op = "jumpl") rest
  in
  let body = unreachable [] false body in
  (* a jump whose target is another jump goes straight to the end *)
  let next = Hashtbl.create 16 in
  let rec index = function
    | [] -> ()
    | q :: rest ->
        if q.op = marker then Hashtbl.replace next (Option.get q.res) (match skip_markers rest with n :: _ -> Some n | [] -> None);
        index rest
  in
  index body;
  let rec follow l n =
    if n > 20 then l
    else match Hashtbl.find_opt next l with Some (Some { op = "jump"; res = Some l' }) when l' <> l -> follow l' (n + 1) | _ -> l
  in
  let body = List.map (fun q -> if is_jumpish q then { q with res = Some (follow (Option.get q.res) 0) } else q) body in
  (* jump to the next quadruple *)
  let rec next_jump = function
    | ({ op = "jump"; res = Some l } as _q) :: rest when markers_follow l rest -> next_jump rest
    | q :: rest -> q :: next_jump rest
    | [] -> []
  in
  let body = next_jump body in
  (* if x op y goto L1; goto L2; L1:  ==>  if x (inverse op) y goto L2; L1: *)
  let nonreal q =
    match (Option.bind q.a1 (type_of u), Option.bind q.a2 (type_of u)) with
    | Some a, Some b -> a <> TReal && b <> TReal
    | _ -> false
  in
  let rec invert = function
    | q1 :: { op = "jump"; res = Some l2; _ } :: rest
      when is_cond_op q1.op && nonreal q1 && (match q1.res with Some l1 -> markers_follow l1 rest | None -> false) ->
        { q1 with op = inverse q1.op; res = Some l2 } :: invert rest
    | q :: rest -> q :: invert rest
    | [] -> []
  in
  let body = invert body in
  (* markers nobody jumps to *)
  let used = Hashtbl.create 16 in
  List.iter (fun q -> if is_jumpish q then Hashtbl.replace used (Option.get q.res) ()) body;
  List.filter (fun q -> q.op <> marker || Hashtbl.mem used (Option.get q.res)) body

(* --- Driver ---------------------------------------------------------------- *)

let optimize_unit ~level u body =
  let rec go n body =
    let body' = body |> forward ~level u |> dead_temps u |> cleanup u in
    if body' = body || n >= 12 then body' else go (n + 1) body'
  in
  go 0 body

(* Optimize a whole program: [level] 0 returns it unchanged. *)
let optimize ~(level : int) ((quads, units) : quad list * unit_info list) : quad list * unit_info list =
  if level <= 0 then (quads, units)
  else begin
    let info = Hashtbl.create 16 in
    List.iter (fun (u : unit_info) -> Hashtbl.replace info u.id u) units;
    let optimized =
      List.map
        (fun (id, numbered) ->
          let u = Hashtbl.find info id in
          let targets = Hashtbl.create 16 in
          List.iter
            (fun (_, q) -> match q.res with Some n when is_jump_op q.op -> Hashtbl.replace targets (int_of_string n) () | _ -> ())
            numbered;
          let label n = Printf.sprintf "$L%d" n in
          let body =
            List.concat_map
              (fun (n, q) ->
                if q.op = "unit" || q.op = "endu" then []
                else
                  let q = match q.res with Some t when is_jump_op q.op -> { q with res = Some (label (int_of_string t)) } | _ -> q in
                  if Hashtbl.mem targets n then [ { op = marker; a1 = None; a2 = None; res = Some (label n) }; q ] else [ q ])
              numbered
          in
          (* a jump to the endu: the marker belongs at the end of the body *)
          let last = fst (List.nth numbered (List.length numbered - 1)) in
          let body = if Hashtbl.mem targets last then body @ [ { op = marker; a1 = None; a2 = None; res = Some (label last) } ] else body in
          (id, optimize_unit ~level u body))
        (split quads)
    in
    (* number again, unit after unit *)
    let result = ref [] and count = ref 0 in
    List.iter
      (fun (id, body) ->
        let q op = { op; a1 = Some id; a2 = None; res = None } in
        let all = (q "unit" :: body) @ [ q "endu" ] in
        let target = Hashtbl.create 16 in
        let n = ref !count in
        List.iter (fun x -> if x.op = marker then Hashtbl.replace target (Option.get x.res) (!n + 1) else incr n) all;
        List.iter
          (fun x ->
            if x.op <> marker then begin
              let x =
                match x.res with
                | Some l when is_jumpish x -> { x with res = Some (string_of_int (Hashtbl.find target l)) }
                | _ -> x
              in
              result := x :: !result;
              incr count
            end)
          all)
      optimized;
    (List.rev !result, units)
  end
