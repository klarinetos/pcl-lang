/* PCL standard library (docs/SPEC.md §8). Plain C ABI, so any backend can
   call it. integer = 8 bytes, real = double, char and boolean = 1 byte. */
#define __USE_MINGW_ANSI_STDIO 1 /* C99 printf formats on Windows */
#include <inttypes.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

static void die(const char *msg) {
  fprintf(stderr, "runtime error: %s\n", msg);
  exit(1);
}

void pcl_writeInteger(int64_t n) { printf("%" PRId64, n); }
void pcl_writeBoolean(unsigned char b) { fputs(b ? "true" : "false", stdout); }
void pcl_writeChar(unsigned char c) { putchar(c); }
/* C's %g, except that a whole number keeps a ".0" (2.0, not 2), so a real
   never prints like an integer. SPEC.md fixes no format; the course's
   tests expect both "2.72035" and "1.0", which this matches. */
void pcl_writeReal(double r) {
  char buf[64];
  snprintf(buf, sizeof buf, "%g", r);
  fputs(buf, stdout);
  if (isfinite(r) && !strpbrk(buf, ".e")) fputs(".0", stdout);
}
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

int64_t pcl_readInteger(void) {
  char w[128], *end;
  read_word(w, sizeof w);
  int64_t v = strtoll(w, &end, 10);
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
void pcl_readString(int64_t size, char *s) {
  int64_t n = 0;
  int c = 0;
  while (n < size - 1 && (c = next_char()) != EOF && c != '\n') s[n++] = (char)c;
  if (n == size - 1) {
    c = getchar();
    if (c != '\n' && c != EOF) ungetc(c, stdin);
  }
  if (size > 0) s[n] = '\0';
}

int64_t pcl_abs(int64_t n) { return llabs(n); }
double pcl_fabs(double r) { return fabs(r); }
double pcl_sqrt(double r) { return sqrt(r); }
double pcl_sin(double r) { return sin(r); }
double pcl_cos(double r) { return cos(r); }
double pcl_tan(double r) { return tan(r); }
double pcl_arctan(double r) { return atan(r); }
double pcl_exp(double r) { return exp(r); }
double pcl_ln(double r) { return log(r); }
double pcl_pi(void) { return acos(-1.0); }
int64_t pcl_trunc(double r) { return (int64_t)trunc(r); }
int64_t pcl_round(double r) { return llround(r); }
int64_t pcl_ord(unsigned char c) { return c; }
unsigned char pcl_chr(int64_t n) { return (unsigned char)n; }

void *pcl_new(int64_t bytes) {
  void *p = calloc(1, bytes > 0 ? (size_t)bytes : 1);
  if (!p) die("out of memory");
  return p;
}
void pcl_dispose(void *p) { free(p); }
