(* Debug dumps as SVG pictures: the syntax tree the parser built, and the
   scopes semantic analysis worked with (plus any errors it found).
   Driven by pclc --ast-svg FILE and --scope-svg FILE. Nothing here is on
   the compile path. *)

open Ast

(* ---------- small printers ---------- *)

let rec typ_str = function
  | TInteger -> "integer"
  | TReal -> "real"
  | TBoolean -> "boolean"
  | TChar -> "char"
  | TArray (None, t) -> "array of " ^ typ_str t
  | TArray (Some n, t) -> Printf.sprintf "array [%d] of %s" n (typ_str t)
  | TPointer t -> "^" ^ typ_str t

let binop_str = function
  | Add -> "+" | Sub -> "-" | Mul -> "*" | Div -> "/" | DivInt -> "div" | Mod -> "mod"
  | Or -> "or" | And -> "and"
  | Eq -> "=" | Neq -> "<>" | Lt -> "<" | Le -> "<=" | Gt -> ">" | Ge -> ">="

let unop_str = function UPlus -> "+" | UMinus -> "-" | UNot -> "not"

let params_str ps =
  String.concat "; "
    (List.map
       (fun p -> (if p.by_ref then "var " else "") ^ String.concat ", " p.pnames ^ " : " ^ typ_str p.ptyp)
       ps)

let header_str h =
  (match h.hret with None -> "procedure " | Some _ -> "function ")
  ^ h.hname ^ "(" ^ params_str h.hparams ^ ")"
  ^ match h.hret with Some t -> " : " ^ typ_str t | None -> ""

let shorten n s = if String.length s > n then String.sub s 0 (n - 1) ^ "~" else s

let escape s =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | '&' -> Buffer.add_string b "&amp;"
      | '"' -> Buffer.add_string b "&quot;"
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

(* ---------- a generic picture tree ---------- *)

type node = {
  kind : string;          (* picks the colour *)
  lines : string list;    (* text, first line bold for units *)
  tag : string;           (* small grey text after the first line, e.g. a line number *)
  kids : node list;
}

let mk ?(tag = "") kind lines kids = { kind; lines; tag; kids }

let char_w = 7.8
let line_h = 19.

let dims n =
  let longest =
    List.mapi
      (fun i l -> String.length l + if i = 0 && n.tag <> "" then String.length n.tag + 1 else 0)
      n.lines
    |> List.fold_left max 1
  in
  (Float.max 44. ((float longest *. char_w) +. 22.), (float (List.length n.lines) *. line_h) +. 14.)

(* ---------- AST -> picture tree ---------- *)

let rec expr_node e =
  match e with
  | EInt i -> mk "leaf" [ string_of_int i ] []
  | EReal r -> mk "leaf" [ Printf.sprintf "%g" r ] []
  | EChar c -> mk "leaf" [ "'" ^ Char.escaped c ^ "'" ] []
  | EString s -> mk "leaf" [ "\"" ^ shorten 22 (String.escaped s) ^ "\"" ] []
  | EBool b -> mk "leaf" [ string_of_bool b ] []
  | ENil -> mk "leaf" [ "nil" ] []
  | EId x -> mk "leaf" [ x ] []
  | EResult -> mk "leaf" [ "result" ] []
  | EIndex (a, i) -> mk "expr" [ "[ ]" ] [ expr_node a; expr_node i ]
  | EDeref a -> mk "expr" [ "^" ] [ expr_node a ]
  | EAddr a -> mk "expr" [ "@" ] [ expr_node a ]
  | ECall (f, args) -> mk "expr" [ f ^ "( )" ] (List.map expr_node args)
  | EUnop (op, a) -> mk "expr" [ unop_str op ] [ expr_node a ]
  | EBinop (op, a, b) -> mk "expr" [ binop_str op ] [ expr_node a; expr_node b ]

let rec stmt_node s =
  let tag = string_of_int s.sline in
  match s.sdesc with
  | SEmpty -> mk ~tag "stmt" [ "empty" ] []
  | SAssign (l, r) -> mk ~tag "stmt" [ ":=" ] [ expr_node l; expr_node r ]
  | SBlock ss -> mk ~tag "stmt" [ "begin..end" ] (List.map stmt_node ss)
  | SCall (f, args) -> mk ~tag "stmt" [ "call " ^ f ] (List.map expr_node args)
  | SIf (c, t, e) ->
      mk ~tag "stmt" [ "if" ]
        ([ expr_node c; stmt_node t ] @ match e with Some e -> [ stmt_node e ] | None -> [])
  | SWhile (c, b) -> mk ~tag "stmt" [ "while" ] [ expr_node c; stmt_node b ]
  | SLabel (l, b) -> mk ~tag "stmt" [ l ^ ":" ] [ stmt_node b ]
  | SGoto l -> mk ~tag "stmt" [ "goto " ^ l ] []
  | SReturn -> mk ~tag "stmt" [ "return" ] []
  | SNew (size, target) ->
      mk ~tag "stmt" [ "new" ]
        ((match size with Some e -> [ expr_node e ] | None -> []) @ [ expr_node target ])
  | SDispose (arr, e) -> mk ~tag "stmt" [ (if arr then "dispose []" else "dispose") ] [ expr_node e ]

let rec local_node = function
  | LVar groups ->
      List.map
        (fun g -> mk ~tag:(string_of_int g.vline) "decl" [ "var " ^ String.concat ", " g.vnames ^ " : " ^ typ_str g.vtyp ] [])
        groups
  | LLabel (line, names) -> [ mk ~tag:(string_of_int line) "decl" [ "label " ^ String.concat ", " names ] [] ]
  | LForward h -> [ mk ~tag:(string_of_int h.hline) "decl" [ "forward " ^ header_str h ] [] ]
  | LSub sp -> [ mk ~tag:(string_of_int sp.shdr.hline) "decl" [ header_str sp.shdr ] (body_nodes sp.sbody) ]

and body_nodes b =
  List.concat_map local_node b.locals @ [ mk "stmt" [ "begin..end" ] (List.map stmt_node b.block) ]

let ast_tree (p : program) = mk "unit" [ "program " ^ p.pname ] (body_nodes p.pbody)

(* ---------- scopes -> picture tree ---------- *)

let rec unit_node title (params : param list) (ret : typ option) (b : body) =
  let sec name items = if items = [] then [] else (name ^ ":") :: List.map (fun s -> "  " ^ s) items in
  let param_lines =
    List.concat_map
      (fun p ->
        List.map (fun n -> Printf.sprintf "%s : %s (%s)" n (typ_str p.ptyp) (if p.by_ref then "var" else "value")) p.pnames)
      params
  in
  let var_lines =
    List.concat_map
      (function LVar gs -> List.concat_map (fun g -> List.map (fun n -> n ^ " : " ^ typ_str g.vtyp) g.vnames) gs | _ -> [])
      b.locals
  in
  let label_lines = List.concat_map (function LLabel (_, ns) -> ns | _ -> []) b.locals in
  let fwd_lines = List.filter_map (function LForward h -> Some h.hname | _ -> None) b.locals in
  let sub_lines = List.filter_map (function LSub sp -> Some sp.shdr.hname | _ -> None) b.locals in
  let ret_lines = match ret with Some t -> [ "result : " ^ typ_str t ] | None -> [] in
  let lines =
    (title :: sec "params" param_lines) @ sec "returns" ret_lines @ sec "vars" var_lines
    @ sec "labels" label_lines @ sec "forward" fwd_lines @ sec "subprograms" sub_lines
  in
  let kids =
    List.filter_map
      (function
        | LSub sp ->
            Some (unit_node (header_str sp.shdr) sp.shdr.hparams sp.shdr.hret sp.sbody)
        | _ -> None)
      b.locals
  in
  mk "unit" lines kids

let scope_tree (p : program) = unit_node ("program " ^ p.pname) [] None p.pbody

(* ---------- layout and drawing ---------- *)

let hgap = 18.
let vgap = 46.
let margin = 24.

type placed = { n : node; x : float; y : float; w : float; h : float; ks : placed list }

let rec slot n =
  let kw =
    match n.kids with
    | [] -> 0.
    | ks -> List.fold_left (fun a k -> a +. slot k) 0. ks +. (hgap *. float (List.length ks - 1))
  in
  Float.max (fst (dims n)) kw

let layout (root : node) : placed * float * float =
  let level_h = Hashtbl.create 16 in
  let rec scan d n =
    let cur = try Hashtbl.find level_h d with Not_found -> 0. in
    Hashtbl.replace level_h d (Float.max cur (snd (dims n)));
    List.iter (scan (d + 1)) n.kids
  in
  scan 0 root;
  let level_y d =
    let y = ref 0. in
    for i = 0 to d - 1 do
      y := !y +. Hashtbl.find level_h i +. vgap
    done;
    !y
  in
  let rec place n d x0 =
    let total = slot n in
    let w, h = dims n in
    let kids_total =
      match n.kids with
      | [] -> 0.
      | ks -> List.fold_left (fun a k -> a +. slot k) 0. ks +. (hgap *. float (List.length ks - 1))
    in
    let run = ref (x0 +. ((total -. kids_total) /. 2.)) in
    let ks =
      List.map
        (fun k ->
          let p = place k (d + 1) !run in
          run := !run +. slot k +. hgap;
          p)
        n.kids
    in
    let cx =
      match ks with
      | [] -> x0 +. (total /. 2.)
      | first :: _ ->
          let last = List.nth ks (List.length ks - 1) in
          ((first.x +. (first.w /. 2.)) +. (last.x +. (last.w /. 2.))) /. 2.
    in
    { n; x = cx -. (w /. 2.); y = level_y d; w; h; ks }
  in
  let root_p = place root 0 0. in
  let max_y = level_y (Hashtbl.length level_h - 1) +. Hashtbl.find level_h (Hashtbl.length level_h - 1) in
  (root_p, slot root, max_y)

let fill_of = function
  | "unit" -> ("#fff7e6", "#d98e04")
  | "decl" -> ("#e8f0fe", "#3b6fd4")
  | "stmt" -> ("#e7f6ec", "#2f9e5a")
  | "expr" -> ("#f3e8fd", "#8e44ad")
  | _ -> ("#f3f4f6", "#6b7280")

let css =
  "    .bg { fill: #ffffff; }\n\
  \    text { font-family: Consolas, Menlo, monospace; font-size: 13px; fill: #111827; }\n\
  \    .b { font-weight: 700; }\n\
  \    .tag { fill: #6b7280; font-size: 11px; }\n\
  \    .title { font-family: Segoe UI, Helvetica, Arial, sans-serif; font-size: 16px; font-weight: 600; }\n\
  \    .note { font-family: Segoe UI, Helvetica, Arial, sans-serif; font-size: 13px; fill: #374151; }\n\
  \    .edge { stroke: #9ca3af; stroke-width: 1.5; fill: none; }\n"

(* Draws [root] under a heading and optional banner lines. banner: (colour, lines). *)
let render ~title ~(banner : (string * string * string list) option) (root : node) =
  let tree, tw, th = layout root in
  let banner_lines = match banner with Some (_, _, ls) -> ls | None -> [] in
  let banner_h = if banner = None then 0. else 36. +. (float (List.length banner_lines) *. 19.) in
  let banner_w =
    List.fold_left (fun a l -> Float.max a ((float (String.length l) *. char_w) +. 40.)) 0. banner_lines
  in
  let width = Float.max (tw +. (2. *. margin)) (Float.max banner_w 420.) in
  let top = margin +. 30. +. banner_h in
  let height = top +. th +. margin in
  let ox = ((width -. tw) /. 2.) in
  let b = Buffer.create 65536 in
  let add fmt = Printf.bprintf b fmt in
  add "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 %.0f %.0f\" width=\"%.0f\" height=\"%.0f\">\n" width height width height;
  add "  <title>%s</title>\n  <style>\n%s  </style>\n  <rect class=\"bg\" width=\"%.0f\" height=\"%.0f\"/>\n" (escape title) css width height;
  add "  <text class=\"title\" x=\"%.0f\" y=\"%.0f\">%s</text>\n" margin (margin +. 10.) (escape title);
  (match banner with
  | None -> ()
  | Some (bg, stroke, ls) ->
      add "  <rect x=\"%.0f\" y=\"%.0f\" width=\"%.0f\" height=\"%.0f\" rx=\"8\" fill=\"%s\" stroke=\"%s\" stroke-width=\"1.5\"/>\n"
        margin (margin +. 24.) (width -. (2. *. margin)) (banner_h -. 8.) bg stroke;
      List.iteri
        (fun i l -> add "  <text class=\"note\" x=\"%.0f\" y=\"%.0f\">%s</text>\n" (margin +. 14.) (margin +. 46. +. (float i *. 19.)) (escape l))
        ls);
  let rec edges (p : placed) =
    List.iter
      (fun (k : placed) ->
        let x1 = ox +. p.x +. (p.w /. 2.) and y1 = top +. p.y +. p.h in
        let x2 = ox +. k.x +. (k.w /. 2.) and y2 = top +. k.y in
        add "  <path class=\"edge\" d=\"M%.1f,%.1f C%.1f,%.1f %.1f,%.1f %.1f,%.1f\"/>\n" x1 y1 x1 (y1 +. 20.) x2 (y2 -. 20.) x2 y2;
        edges k)
      p.ks
  in
  edges tree;
  let rec nodes (p : placed) =
    let f, s = fill_of p.n.kind in
    add "  <rect x=\"%.1f\" y=\"%.1f\" width=\"%.1f\" height=\"%.1f\" rx=\"7\" fill=\"%s\" stroke=\"%s\" stroke-width=\"1.5\"/>\n"
      (ox +. p.x) (top +. p.y) p.w p.h f s;
    List.iteri
      (fun i l ->
        let bold = if i = 0 && p.n.kind = "unit" then " class=\"b\"" else "" in
        let tag =
          if i = 0 && p.n.tag <> "" then Printf.sprintf "<tspan class=\"tag\" dx=\"6\">%s</tspan>" (escape p.n.tag) else ""
        in
        add "  <text%s x=\"%.1f\" y=\"%.1f\">%s%s</text>\n" bold (ox +. p.x +. 11.) (top +. p.y +. 22. +. (float i *. line_h)) (escape l) tag)
      p.n.lines;
    List.iter nodes p.ks
  in
  nodes tree;
  add "</svg>\n";
  Buffer.contents b

let ast_svg (p : program) =
  render ~title:("Syntax tree: program " ^ p.pname) ~banner:None (ast_tree p)

let scopes_svg (p : program) (errors : (int * string) list) =
  let errors = List.sort compare errors in
  let banner =
    match errors with
    | [] -> Some ("#e7f6ec", "#2f9e5a", [ "Semantic analysis: no errors" ])
    | es ->
        Some
          ( "#fdecea",
            "#c0392b",
            Printf.sprintf "Semantic analysis: %d error%s" (List.length es) (if List.length es = 1 then "" else "s")
            :: List.map (fun (l, m) -> Printf.sprintf "  line %d: %s" l m) es )
  in
  render ~title:("Scopes: program " ^ p.pname ^ " (each box is one symbol-table frame)") ~banner (scope_tree p)
