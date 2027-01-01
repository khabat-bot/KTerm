/*
 * KTerm sample program.
 *
 * Build on a Mac with: sample/build_sample.sh
 * Entry symbol: kterm_main
 * C ABI: int kterm_main(int argc, char **argv)
 *
 * This file is compiled on a computer into an arm64 iOS dylib.
 * KTerm loads it with dlopen from the app's Documents folder.
 */

#include <stdio.h>
#include <string.h>

__attribute__((visibility("default")))
int kterm_main(int argc, char **argv) {
    const char *name = (argc > 0 && argv != NULL && argv[0] != NULL) ? argv[0] : "hello";

    printf("Hello from %s\n", name);
    printf("This is native arm64 code running inside KTerm.\n");
    printf("Type a line and press send: ");
    fflush(stdout);

    char buffer[256];
    if (fgets(buffer, (int)sizeof(buffer), stdin) == NULL) {
        printf("\nNo input received. Exiting with code 1.\n");
        return 1;
    }

    size_t length = strlen(buffer);
    while (length > 0 && (buffer[length - 1] == '\n' || buffer[length - 1] == '\r')) {
        buffer[--length] = '\0';
    }

    printf("You typed: %s\n", buffer);
    printf("Done. Exiting with code 0.\n");
    return 0;
}
