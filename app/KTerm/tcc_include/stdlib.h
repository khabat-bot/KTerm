#ifndef KTERM_STDLIB_H
#define KTERM_STDLIB_H

#include <stddef.h>

void *malloc(size_t size);
void *calloc(size_t count, size_t size);
void *realloc(void *ptr, size_t size);
void free(void *ptr);
void exit(int status);
int atoi(const char *s);
long strtol(const char *s, char **end, int base);
int abs(int x);

#endif
