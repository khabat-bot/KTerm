#ifndef KTERM_STDIO_H
#define KTERM_STDIO_H

#include <stddef.h>
#include <stdarg.h>

typedef struct __FILE FILE;

extern FILE *stdin;
extern FILE *stdout;
extern FILE *stderr;

#define EOF (-1)

int printf(const char *format, ...);
int fprintf(FILE *stream, const char *format, ...);
int sprintf(char *str, const char *format, ...);
int snprintf(char *str, size_t size, const char *format, ...);
int puts(const char *s);
int putchar(int c);
int fputs(const char *s, FILE *stream);
int fputc(int c, FILE *stream);
int getchar(void);
int getc(FILE *stream);
int fflush(FILE *stream);
char *fgets(char *s, int size, FILE *stream);
int rename(const char *oldpath, const char *newpath);
int remove(const char *path);
FILE *fopen(const char *path, const char *mode);
int fclose(FILE *stream);
size_t fwrite(const void *ptr, size_t size, size_t nmemb, FILE *stream);
size_t fread(void *ptr, size_t size, size_t nmemb, FILE *stream);

#endif
