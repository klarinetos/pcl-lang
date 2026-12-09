(* tci - three-address-code interpreter entry point. Parses a file with
   the same lexer/parser/semantic-checker as pclc, runs it through
   Tac.generate (the exact same code pclc itself uses to produce a
   .imm file), and then EXECUTES that generated quadruple stream
   directly - see guide/TCI_WALKTHROUGH.md for why this is a stronger
   check on Phase 4 than reading the .imm text by hand. Not part of the
   graded pipeline (SPEC.md §9 wants x86-64, not this), same reasoning
   as the interpreter-phase1-2/interpreter-phase3 branches' own pcli. *)

let () =
  if Array.length Sys.argv < 2 then begin
    prerr_endline "usage: tci <file.pcl>";
    exit 1
  end;
  let filename = Sys.argv.(1) in
  let ic = open_in filename in
  let lexbuf = Lexing.from_channel ic in
  try
    let ast = Parser.program Lexer.token lexbuf in
    close_in ic;
    let errors = Semantic.check_program ast in
    let errors = List.sort (fun a b -> compare a.Semantic.line b.Semantic.line) errors in
    if errors <> [] then begin
      List.iter (fun (e : Semantic.error) -> Printf.eprintf "%s: line %d: %s\n" filename e.line e.msg) errors;
      exit 1
    end;
    let quads = Tac.generate ast in
    Tci.run ast quads
  with
  | Lexer.Lex_error msg ->
      close_in ic;
      Printf.eprintf "%s: %s\n" filename msg;
      exit 1
  | Parsing.Parse_error ->
      close_in ic;
      Printf.eprintf "%s: line %d: syntax error\n" filename (Lexer.current_line ());
      exit 1
  | Tac.Not_supported msg ->
      Printf.eprintf "%s: %s\n" filename msg;
      exit 1
  | Tci.Runtime_error msg ->
      Printf.eprintf "%s: runtime error: %s\n" filename msg;
      exit 1
