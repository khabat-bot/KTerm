// C wrapper around libtcc for KTerm's `cc` command.
// Compiles one C file to an arm64 iOS executable with TCC_OUTPUT_EXE.
// No JIT is used: tcc only writes a Mach-O program file.

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "libtcc.h"

typedef struct TccCapture {
    char *buffer;
    size_t length;
    size_t capacity;
    int hadError;
} TccCapture;

static int captureIsError(const char *text)
{
    // libtcc sends both warnings and errors to the error callback.
    if (strstr(text, "warning:") != NULL) {
        return 0;
    }
    return 1;
}

static void captureAppend(TccCapture *capture, const char *text)
{
    if (capture == NULL || text == NULL || text[0] == '\0') {
        return;
    }
    if (captureIsError(text)) {
        capture->hadError = 1;
    }
    size_t n = strlen(text);
    while (capture->length + n + 2 > capture->capacity) {
        size_t newCapacity = capture->capacity ? capture->capacity * 2 : 1024;
        char *next = (char *)realloc(capture->buffer, newCapacity);
        if (next == NULL) {
            return;
        }
        capture->buffer = next;
        capture->capacity = newCapacity;
    }
    memcpy(capture->buffer + capture->length, text, n);
    capture->length += n;
    if (capture->buffer[capture->length - 1] != '\n') {
        capture->buffer[capture->length++] = '\n';
    }
    capture->buffer[capture->length] = '\0';
}

static void tccErrorCallback(void *opaque, const char *message)
{
    captureAppend((TccCapture *)opaque, message);
}

static void setMessage(char *message, size_t messageLen, const char *text)
{
    if (message == NULL || messageLen == 0) {
        return;
    }
    size_t n = text ? strlen(text) : 0;
    if (n >= messageLen) {
        n = messageLen - 1;
    }
    if (n > 0) {
        memcpy(message, text, n);
    }
    message[n] = '\0';
}

static void copyCapture(TccCapture *capture, char *message, size_t messageLen)
{
    if (message == NULL || messageLen == 0) {
        return;
    }
    size_t n = capture->length;
    if (n >= messageLen) {
        n = messageLen - 1;
    }
    if (n > 0 && capture->buffer != NULL) {
        memcpy(message, capture->buffer, n);
    }
    message[n] = '\0';
}

static void appendMessage(char *message, size_t messageLen, const char *text)
{
    if (message == NULL || messageLen == 0 || text == NULL) {
        return;
    }
    size_t current = strlen(message);
    size_t add = strlen(text);
    if (current + add >= messageLen) {
        add = messageLen - 1 - current;
    }
    if (add > 0) {
        memcpy(message + current, text, add);
        message[current + add] = '\0';
    }
}

// Compile sourcePath into outputPath as an arm64 iOS executable.
// tccDir is the bundled tcc folder (with include/, libc.tbd, libtcc1.a).
// message receives all compiler warnings and errors (file:line: error: ...).
// Returns 0 on success. On error returns 1 and leaves no file at outputPath.
int kterm_tcc_compile(const char *sourcePath, const char *outputPath, const char *tccDir,
                      char *message, size_t messageLen)
{
    if (message != NULL && messageLen > 0) {
        message[0] = '\0';
    }
    if (sourcePath == NULL || outputPath == NULL || tccDir == NULL) {
        setMessage(message, messageLen, "cc: missing source, output, or compiler path.\n");
        return 1;
    }

    TCCState *state = tcc_new();
    if (state == NULL) {
        setMessage(message, messageLen, "cc: could not start the C compiler.\n");
        return 1;
    }

    TccCapture capture = { NULL, 0, 0, 0 };
    tcc_set_error_func(state, &capture, tccErrorCallback);
    tcc_set_lib_path(state, tccDir);

    char includePath[PATH_MAX];
    int written = snprintf(includePath, sizeof(includePath), "%s/include", tccDir);
    if (written <= 0 || (size_t)written >= sizeof(includePath)) {
        tcc_delete(state);
        setMessage(message, messageLen, "cc: compiler path is too long.\n");
        return 1;
    }
    tcc_add_include_path(state, includePath);
    tcc_add_sysinclude_path(state, includePath);
    tcc_add_library_path(state, tccDir);

    if (tcc_set_output_type(state, TCC_OUTPUT_EXE) < 0) {
        capture.hadError = 1;
    }

    char tempPath[PATH_MAX];
    written = snprintf(tempPath, sizeof(tempPath), "%s.tmp.%ld", outputPath, (long)getpid());
    if (written <= 0 || (size_t)written >= sizeof(tempPath)) {
        tcc_delete(state);
        setMessage(message, messageLen, "cc: output path is too long.\n");
        return 1;
    }

    // Remove a stale output and any old temp file first, so a failed compile
    // never leaves a program at outputPath.
    unlink(outputPath);
    unlink(tempPath);

    if (!capture.hadError) {
        if (tcc_add_file(state, sourcePath) < 0) {
            capture.hadError = 1;
        }
    }
    if (!capture.hadError) {
        if (tcc_output_file(state, tempPath) < 0) {
            capture.hadError = 1;
        }
    }
    if (!capture.hadError) {
        if (rename(tempPath, outputPath) != 0) {
            char writeError[512];
            snprintf(writeError, sizeof(writeError), "cc: could not write %s: %s\n",
                     outputPath, strerror(errno));
            captureAppend(&capture, writeError);
            capture.hadError = 1;
        }
    }

    int result = 0;
    if (capture.hadError) {
        unlink(tempPath);
        unlink(outputPath);
        if (capture.length > 0) {
            copyCapture(&capture, message, messageLen);
        } else {
            setMessage(message, messageLen, "cc: compile failed.\n");
        }
        if (capture.buffer != NULL && strstr(capture.buffer, "undefined symbol") != NULL) {
            appendMessage(message, messageLen,
                "cc: hint: a function or variable is missing. Check its name, or use a function that iOS libSystem has.\n");
        } else {
            appendMessage(message, messageLen,
                "cc: hint: check the file and line above, fix the code, and run cc again.\n");
        }
        result = 1;
    } else {
        copyCapture(&capture, message, messageLen);
        result = 0;
    }

    free(capture.buffer);
    tcc_delete(state);
    return result;
}
