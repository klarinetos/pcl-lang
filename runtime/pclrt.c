/* PCL standard library (docs/SPEC.md §8). Plain C ABI, so any backend can
   call it. integer = 8 bytes, real = double, char and boolean = 1 byte. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

static void die(const char *msg) {
  fprintf(stderr, "runtime error: %s\n", msg);
  exit(1);
}

void pcl_writeInteger(long n) { printf("%ld", n); }
void pcl_writeBoolean(unsigned char b) { fputs(b ? "true" : "false", stdout); }
void pcl_writeChar(unsigned char c) { putchar(c); }
void pcl_writeReal(double r) { printf("%g", r); }
void pcl_writeString(const char *s) { fputs(s, stdout); }

static int next_char(void) {
  fflush(stdout);
  return getchar();
}

/* The next whitespace-delimited word; if only whitespace follows it on its
   line, the rest of the line is consumed too. */
static void read_word(char *buf, size_t cap) {
  int c = next_char();
  size_t n = 0;
  while (c != EOF && isspace(c)) c = getchar();
  if (c == EOF) die("unexpected end of input");
  while (c != EOF && !isspace(c)) {
    if (n + 1 < cap) buf[n++] = (char)c;
    c = getchar();
  }
  buf[n] = '\0';
  while (c == ' ' || c == '\t' || c == '\r') c = getchar();
  if (c != '\n' && c != EOF) ungetc(c, stdin);
}

long pcl_readInteger(void) {
  char w[128], *end;
  read_word(w, sizeof w);
  long v = strtol(w, &end, 10);
  if (*end) die("expected an integer");
  return v;
}

double pcl_readReal(void) {
  char w[128], *end;
  read_word(w, sizeof w);
  double v = strtod(w, &end);
  if (*end) die("expected a real");
  return v;
}

unsigned char pcl_readBoolean(void) {
  char w[128];
  read_word(w, sizeof w);
  return strcmp(w, "true") == 0;
}

unsigned char pcl_readChar(void) {
  int c = next_char();
  if (c == EOF) die("unexpected end of input");
  return (unsigned char)c;
}

/* At most size-1 characters; the newline is consumed but not stored. */
void pcl_readString(long size, char *s) {
  long n = 0;
  int c = 0;
  while (n < size - 1 && (c = next_char()) != EOF && c != '\n') s[n++] = (char)c;
  if (n == size - 1) {
    c = getchar();
    if (c != '\n' && c != EOF) ungetc(c, stdin);
  }
  if (size > 0) s[n] = '\0';
}

long pcl_abs(long n) { return labs(n); }
double pcl_fabs(double r) { return fabs(r); }
double pcl_sqrt(double r) { return sqrt(r); }
double pcl_sin(double r) { return sin(r); }
double pcl_cos(double r) { return cos(r); }
double pcl_tan(double r) { return tan(r); }
double pcl_arctan(double r) { return atan(r); }
double pcl_exp(double r) { return exp(r); }
double pcl_ln(double r) { return log(r); }
double pcl_pi(void) { return acos(-1.0); }
long pcl_trunc(double r) { return (long)trunc(r); }
long pcl_round(double r) { return lround(r); }
long pcl_ord(unsigned char c) { return c; }
unsigned char pcl_chr(long n) { return (unsigned char)n; }

void *pcl_new(long bytes) {
  void *p = calloc(1, bytes > 0 ? (size_t)bytes : 1);
  if (!p) die("out of memory");
  return p;
}
void pcl_dispose(void *p) { free(p); }
