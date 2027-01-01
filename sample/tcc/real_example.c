#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdbool.h>
#include <limits.h>
#include <ctype.h>
#include <math.h>
#include <time.h>
#include <errno.h>
#include <assert.h>
#include <float.h>
#include <inttypes.h>
#include <unistd.h>
#include <sys/types.h>
#include <sys/stat.h>

static int compare_int(const void *a, const void *b)
{
    int left = *(const int *)a;
    int right = *(const int *)b;
    if (left < right) {
        return -1;
    }
    if (left > right) {
        return 1;
    }
    return 0;
}

int kterm_main(int argc, char **argv)
{
    (void)argc;
    (void)argv;

    int count = 8;
    int *values = (int *)malloc((size_t)count * sizeof(int));
    if (values == NULL) {
        puts("malloc failed");
        return 1;
    }
    for (int i = 0; i < count; i++) {
        values[i] = (count - i) * (count - i);
    }
    qsort(values, (size_t)count, sizeof(int), compare_int);

    char line[128];
    snprintf(line, sizeof(line), "sorted %d, %d, %d, %d", values[0], values[1], values[2], values[3]);
    puts(line);

    double root = sqrt((double)values[count - 1]);
    printf("sqrt(%d) = %.2f\n", values[count - 1], root);
    printf("bool=%d intmax=%" PRIdMAX " char=%c errno=%d\n", true ? 1 : 0, (intmax_t)INT_MAX, toupper('a'), errno);
    printf("limits: %d %d %d %d\n", CHAR_BIT, INT_MAX == 2147483647, (int)strlen("abc"), (assert(1), 1));

    free(values);
    return 0;
}
