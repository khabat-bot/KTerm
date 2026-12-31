#ifndef KTERM_CRASH_GUARD_H
#define KTERM_CRASH_GUARD_H

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Calls entry(argc, argv) and catches common fatal signals with sigsetjmp /
 * siglongjmp. Returns the entry return value and sets *out_signal to 0 on a
 * normal return. On a caught crash it returns -1 and sets *out_signal to the
 * signal number.
 *
 * Best effort only: a crash that holds a lock, corrupts the heap, or is not
 * one of the handled signals can still take the process down.
 */
int kterm_run_guarded(int (*entry)(int, char **), int argc, char **argv, int *out_signal);

#ifdef __cplusplus
}
#endif

#endif
