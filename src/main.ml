(* pclc driver. Growing incrementally into the real CLI contract
   (docs/SPEC.md §9) as each phase lands: parse -> semantic-check (Phase 3)
   -> generate + emit intermediate code (Phase 4, this file's new part).
   -f (final code to stdout) and the ".asm" half of default mode aren't
   implemented yet - Phase 6 doesn't exist - so they're clearly stubbed
   rather than silently skipped. -o/-O are accepted now (parsed, currently
   unused) so the flag surface won't need to change again once Phase 6
   does land. *)

let report_errors label (errors : Semantic.error list) =
  let errors = List.sort (fun a b -> compare a.Semantic.line b.Semantic.line) errors in
  List.iter (fun (e : Semantic.error) -> Printf.eprintf "%s: line %d: %s\n" label e.line e.msg) errors

(* Parses and semantic-checks; on any failure (lex/parse/semantic error),
   reports it in the same "<label>: line N: msg" shape used throughout the
   project and returns None - the caller just needs to know whether to
   proceed to codegen, not which stage failed. *)
let parse_and_check (label : string) (lexbuf : Lexing.lexbuf) : Ast.program option =
  try
    let ast = Parser.program Lexer.token lexbuf in
    let errors = Semantic.check_program ast in
    if errors = [] then Some ast
    else begin
      report_errors label errors;
      None
    end
  with
  | Lexer.Lex_error msg ->
      Printf.eprintf "%s: %s\n" label msg;
      None
  | Parsing.Parse_error ->
      Printf.eprintf "%s: line %d: syntax error\n" label (Lexer.current_line ());
      None

let () =
  let args = List.tl (Array.to_list Sys.argv) in
  let has_flag f = List.mem f args in
  let positional = List.filter (fun a -> String.length a = 0 || a.[0] <> '-') args in
  if has_flag "-f" then begin
    prerr_endline "pclc: -f (final code generation) is not implemented yet (Phase 6)";
    exit 1
  end
  else if has_flag "-i" then begin
    let lexbuf = Lexing.from_channel stdin in
    match parse_and_check "stdin" lexbuf with
    | None -> exit 1
    | Some ast -> (
        match Tac.generate ast with
        | quads -> Tac.print_quads quads
        | exception Tac.Not_supported msg ->
            Printf.eprintf "pclc: stdin: %s\n" msg;
            exit 1)
  end
  else
    match positional with
    | [] ->
        prerr_endline "usage: pclc <file.pcl> [-o file] [-O] [-f] [-i]";
        exit 1
    | filename :: _ -> (
        match open_in filename with
        | exception Sys_error msg ->
            Printf.eprintf "pclc: %s\n" msg;
            exit 1
        | ic -> (
            let lexbuf = Lexing.from_channel ic in
            let result = parse_and_check filename lexbuf in
            close_in ic;
            match result with
            | None -> exit 1
            | Some ast -> (
                match Tac.generate ast with
                | exception Tac.Not_supported msg ->
                    Printf.eprintf "pclc: %s: %s\n" filename msg;
                    exit 1
                | quads ->
                    let base = Filename.remove_extension filename in
                    let oc = open_out (base ^ ".imm") in
                    Tac.write_quads oc quads;
                    close_out oc;
                    prerr_endline "pclc: note: final code generation (.asm) is not implemented yet (Phase 6)")))
