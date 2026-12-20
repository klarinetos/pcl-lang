(* pclc driver (docs/SPEC.md §9): parse, semantic-check, generate the
   intermediate code, then the x86-64 assembly, then link with the runtime
   library. -O is accepted but does nothing yet. *)

let usage = "usage: pclc [-O] [-o file] <file.pcl>  |  pclc -i < file.pcl  |  pclc -f < file.pcl"

let die fmt = Printf.ksprintf (fun s -> prerr_endline ("pclc: " ^ s); exit 1) fmt

type options = { mutable intermediate : bool; mutable final : bool; mutable output : string; mutable file : string option }

let parse_args () =
  let o = { intermediate = false; final = false; output = "a.out"; file = None } in
  let rec go = function
    | [] -> o
    | "-i" :: rest -> o.intermediate <- true; go rest
    | "-f" :: rest -> o.final <- true; go rest
    | "-O" :: rest -> go rest
    | "-o" :: f :: rest -> o.output <- f; go rest
    | a :: rest when a <> "" && a.[0] <> '-' && o.file = None -> o.file <- Some a; go rest
    | _ -> die "%s" usage
  in
  go (List.tl (Array.to_list Sys.argv))

(* Parse, check and lower; errors are reported as "<label>: line N: msg". *)
let front_end (label : string) (ic : in_channel) =
  try
    let ast = Parser.program Lexer.token (Lexing.from_channel ic) in
    match Semantic.check_program ast with
    | [] -> Tac.generate_full ast
    | errors ->
        List.sort (fun a b -> compare a.Semantic.line b.Semantic.line) errors
        |> List.iter (fun (e : Semantic.error) -> Printf.eprintf "%s: line %d: %s\n" label e.line e.msg);
        exit 1
  with
  | Lexer.Lex_error msg -> die "%s: %s" label msg
  | Parsing.Parse_error -> die "%s: line %d: syntax error" label (Lexer.current_line ())
  | Tac.Not_supported msg -> die "%s: %s" label msg

let final_code label (quads, units) =
  try Codegen.generate quads units with Tac.Not_supported msg -> die "%s: %s" label msg

let write path text =
  try
    let oc = open_out path in
    output_string oc text;
    close_out oc
  with Sys_error msg -> die "%s" msg

(* libpclrt.a is built next to the pclc executable. *)
let link asm output =
  let runtime = Filename.concat (Filename.dirname Sys.executable_name) "libpclrt.a" in
  let cmd = Filename.quote_command "gcc" [ "-o"; output; asm; runtime; "-lm" ] in
  if Sys.command cmd <> 0 then die "assembling/linking failed"

let () =
  let o = parse_args () in
  if o.intermediate then Tac.print_quads (fst (front_end "stdin" stdin))
  else if o.final then print_string (final_code "stdin" (front_end "stdin" stdin))
  else
    match o.file with
    | None -> die "%s" usage
    | Some file ->
        let ic = try open_in file with Sys_error msg -> die "%s" msg in
        let ((quads, _) as ir) = front_end file ic in
        close_in ic;
        let asm = final_code file ir in
        let base = Filename.remove_extension file in
        let imm = open_out (base ^ ".imm") in
        Tac.write_quads imm quads;
        close_out imm;
        write (base ^ ".asm") asm;
        (* gcc picks the input language by suffix, and does not know .asm *)
        let s = Filename.temp_file "pclc" ".s" in
        write s asm;
        link s o.output;
        Sys.remove s
