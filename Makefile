OCAMLOPT = ocamlopt
OCAMLYACC = ocamlyacc
OCAMLLEX = ocamllex
OCAMLC = ocamlc

FLAGS = -w -20

SRCDIR = src
OBJDIR = _build

# Source files
LEXER = $(SRCDIR)/lexer.mll
PARSER = $(SRCDIR)/parser.mly
SOURCES = $(SRCDIR)/main.ml $(SRCDIR)/symtab.ml $(SRCDIR)/semantic.ml $(SRCDIR)/tac.ml $(SRCDIR)/codegen.ml

# Generated files
LEXER_ML = $(SRCDIR)/lexer.ml
PARSER_ML = $(SRCDIR)/parser.ml
PARSER_MLI = $(SRCDIR)/parser.mli

# Object files
OBJS = $(SRCDIR)/ast.cmx $(SRCDIR)/parser.cmx $(SRCDIR)/lexer.cmx $(SRCDIR)/symtab.cmx $(SRCDIR)/semantic.cmx $(SRCDIR)/tac.cmx $(SRCDIR)/codegen.cmx $(SRCDIR)/codegen_arm64.cmx $(SRCDIR)/llvmgen.cmx $(SRCDIR)/host.cmx $(SRCDIR)/main.cmx
PARSER_CMI = $(SRCDIR)/parser.cmi
AST_CMI = $(SRCDIR)/ast.cmi

# Executable
EXECUTABLE = pclc
RUNTIME = libpclrt.a
CC = gcc
DEFAULT_RUNTIME = $(RUNTIME)
WINCC = x86_64-w64-mingw32-gcc
WINAR = x86_64-w64-mingw32-ar

# A native Windows build: pclc.exe only ever needs the Windows runtime.
ifeq ($(OS),Windows_NT)
EXECUTABLE = pclc.exe
DEFAULT_RUNTIME = libpclrt-win.a
WINAR = ar
endif

.PHONY: all windows arm64 test clean distclean

all: $(EXECUTABLE) $(DEFAULT_RUNTIME)

# Downloads the course tests into test/ntua on first use.
test: all
	bash test/run_tests.sh

# Runtime for "pclc --windows"; needs gcc-mingw-w64-x86-64, so not in "all".
windows: all libpclrt-win.a

libpclrt-win.a: runtime/pclrt.c
	$(WINCC) -O2 -c -o runtime/pclrt-win.o $<
	$(WINAR) rcs $@ runtime/pclrt-win.o

# Runtime for "pclc --arm64-linux"; needs gcc-aarch64-linux-gnu.
arm64: all libpclrt-arm64.a

libpclrt-arm64.a: runtime/pclrt.c
	aarch64-linux-gnu-gcc -O2 -c -o runtime/pclrt-arm64.o $<
	aarch64-linux-gnu-ar rcs $@ runtime/pclrt-arm64.o

# The standard library that compiled PCL programs link against.
$(RUNTIME): runtime/pclrt.c
	$(CC) -O2 -c -o runtime/pclrt.o $<
	ar rcs $@ runtime/pclrt.o

$(EXECUTABLE): $(LEXER_ML) $(PARSER_ML) $(OBJS)
	$(OCAMLOPT) $(FLAGS) -o $@ $(OBJS)

$(LEXER_ML): $(LEXER) $(PARSER_MLI)
	$(OCAMLLEX) -o $@ $<

$(PARSER_ML) $(PARSER_MLI): $(PARSER)
	$(OCAMLYACC) -v -b $(SRCDIR)/parser $<

$(SRCDIR)/main.cmx: $(SRCDIR)/main.ml $(PARSER_CMI) $(AST_CMI) $(LEXER_ML) $(SRCDIR)/semantic.cmx $(SRCDIR)/tac.cmx $(SRCDIR)/codegen.cmx $(SRCDIR)/codegen_arm64.cmx $(SRCDIR)/llvmgen.cmx $(SRCDIR)/host.cmx
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

$(SRCDIR)/symtab.cmx: $(SRCDIR)/symtab.ml $(AST_CMI)
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

$(SRCDIR)/semantic.cmx: $(SRCDIR)/semantic.ml $(SRCDIR)/symtab.cmx $(AST_CMI)
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

$(SRCDIR)/tac.cmx: $(SRCDIR)/tac.ml $(SRCDIR)/symtab.cmx $(AST_CMI)
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

# The machine pclc is built on, which is its default target.
$(SRCDIR)/host.ml:
	printf 'let os = "%s"\nlet arch = "%s"\n' "$$(uname -s)" "$$(uname -m)" > $@

$(SRCDIR)/host.cmx: $(SRCDIR)/host.ml
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

$(SRCDIR)/codegen_arm64.cmx: $(SRCDIR)/codegen_arm64.ml $(SRCDIR)/codegen.cmx
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

# -O: the quadruples as LLVM IR, for LLVM's opt and llc (Phase 5).
$(SRCDIR)/llvmgen.cmx: $(SRCDIR)/llvmgen.ml $(SRCDIR)/codegen.cmx $(SRCDIR)/tac.cmx
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

$(SRCDIR)/codegen.cmx: $(SRCDIR)/codegen.ml $(SRCDIR)/tac.cmx $(AST_CMI)
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

$(AST_CMI) $(SRCDIR)/ast.cmx: $(SRCDIR)/ast.ml
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $(SRCDIR)/ast.cmx $<

$(PARSER_CMI): $(PARSER_MLI) $(AST_CMI)
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

$(SRCDIR)/parser.cmx: $(PARSER_ML) $(PARSER_CMI)
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

$(SRCDIR)/lexer.cmx: $(LEXER_ML) $(PARSER_CMI)
	$(OCAMLOPT) $(FLAGS) -c -I $(SRCDIR) -o $@ $<

clean:
	$(RM) $(SRCDIR)/*.cmx $(SRCDIR)/*.cmi $(SRCDIR)/*.o
	$(RM) $(LEXER_ML) $(PARSER_ML) $(PARSER_MLI) $(SRCDIR)/host.ml
	$(RM) $(SRCDIR)/parser.output runtime/pclrt.o runtime/pclrt-win.o runtime/pclrt-arm64.o

distclean: clean
	$(RM) $(EXECUTABLE) $(RUNTIME) libpclrt-win.a libpclrt-arm64.a
