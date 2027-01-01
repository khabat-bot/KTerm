#include <stdio.h>
#include <stddef.h>

extern int kterm_tcc_compile(const char *sourcePath, const char *outputPath, const char *tccDir,
                             char *message, size_t messageLen);

int main(int argc, char **argv)
{
    if (argc != 4) {
        fprintf(stderr, "usage: %s <source.c> <output.dylib> <tcc-dir>\n", argv[0]);
        return 2;
    }
    char message[65536];
    message[0] = '\0';
    int rc = kterm_tcc_compile(argv[1], argv[2], argv[3], message, sizeof(message));
    if (message[0] != '\0') {
        fputs(message, stdout);
    }
    return rc;
}
