// Minimal streaming zstd decompressor wrapper for km .deb payloads.
// Uses the bundled single-file zstd decompressor (zstddeclib.c) so KTerm does
// not rely on an external zstd program, which iOS libarchive tries to run.

#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef struct ZSTD_DCtx_s ZSTD_DStream;
typedef struct {
    const void *src;
    size_t size;
    size_t pos;
} ZSTD_inBuffer;
typedef struct {
    void *dst;
    size_t size;
    size_t pos;
} ZSTD_outBuffer;

extern ZSTD_DStream *ZSTD_createDStream(void);
extern size_t ZSTD_freeDStream(ZSTD_DStream *zds);
extern size_t ZSTD_initDStream(ZSTD_DStream *zds);
extern size_t ZSTD_decompressStream(ZSTD_DStream *zds, ZSTD_outBuffer *output, ZSTD_inBuffer *input);
extern unsigned ZSTD_isError(size_t code);
extern const char *ZSTD_getErrorName(size_t code);
extern size_t ZSTD_DStreamOutSize(void);

static void setMessage(char *message, size_t messageLen, const char *text) {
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

// Decompress a zstd stream into a malloc'd buffer. Returns 0 on success.
int kterm_km_zstd_decompress(const void *src, size_t srcSize,
                             unsigned char **outData, size_t *outSize,
                             char *message, size_t messageLen) {
    if (outData) {
        *outData = NULL;
    }
    if (outSize) {
        *outSize = 0;
    }
    if (message && messageLen > 0) {
        message[0] = '\0';
    }
    if (src == NULL || srcSize == 0 || outData == NULL || outSize == NULL) {
        setMessage(message, messageLen, "missing zstd input");
        return 1;
    }

    ZSTD_DStream *stream = ZSTD_createDStream();
    if (stream == NULL) {
        setMessage(message, messageLen, "could not create zstd stream");
        return 1;
    }
    size_t initResult = ZSTD_initDStream(stream);
    if (ZSTD_isError(initResult)) {
        setMessage(message, messageLen, ZSTD_getErrorName(initResult));
        ZSTD_freeDStream(stream);
        return 1;
    }

    size_t chunk = ZSTD_DStreamOutSize();
    if (chunk == 0 || chunk > (1u << 24)) {
        chunk = 128 * 1024;
    }
    size_t capacity = chunk * 8;
    if (capacity < 1024 * 1024) {
        capacity = 1024 * 1024;
    }
    unsigned char *out = (unsigned char *)malloc(capacity);
    if (out == NULL) {
        setMessage(message, messageLen, "out of memory");
        ZSTD_freeDStream(stream);
        return 1;
    }

    ZSTD_inBuffer input = { src, srcSize, 0 };
    size_t outputSize = 0;
    const size_t maxOutput = 512u * 1024u * 1024u;
    int ok = 0;

    while (1) {
        if (capacity - outputSize < chunk) {
            if (capacity >= maxOutput) {
                setMessage(message, messageLen, "decompressed data is too large");
                break;
            }
            size_t nextCapacity = capacity * 2;
            if (nextCapacity < outputSize + chunk) {
                nextCapacity = outputSize + chunk;
            }
            if (nextCapacity > maxOutput) {
                nextCapacity = maxOutput;
            }
            unsigned char *grown = (unsigned char *)realloc(out, nextCapacity);
            if (grown == NULL) {
                setMessage(message, messageLen, "out of memory");
                break;
            }
            out = grown;
            capacity = nextCapacity;
        }

        ZSTD_outBuffer output = { out + outputSize, capacity - outputSize, 0 };
        size_t beforeInput = input.pos;
        size_t beforeOutput = output.pos;
        size_t result = ZSTD_decompressStream(stream, &output, &input);
        if (ZSTD_isError(result)) {
            setMessage(message, messageLen, ZSTD_getErrorName(result));
            break;
        }
        outputSize += output.pos;
        if (result == 0) {
            if (input.pos >= input.size) {
                ok = 1;
                break;
            }
            continue;
        }
        if (input.pos == beforeInput && output.pos == beforeOutput) {
            setMessage(message, messageLen, input.pos >= input.size ? "truncated zstd data" : "zstd decoder made no progress");
            break;
        }
    }

    ZSTD_freeDStream(stream);
    if (!ok) {
        free(out);
        return 1;
    }
    *outData = out;
    *outSize = outputSize;
    return 0;
}

void kterm_km_free(void *ptr) {
    free(ptr);
}
