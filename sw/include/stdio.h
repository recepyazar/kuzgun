#ifndef KZ_STDIO_H
#define KZ_STDIO_H
#include <stddef.h>
#include <stdarg.h>
int printf(const char *fmt, ...);
int sprintf(char *str, const char *fmt, ...);
int putchar(int c);
int puts(const char *s);
#endif
