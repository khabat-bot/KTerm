#ifndef KTERM_CRASH_GUARD_H
#define KTERM_CRASH_GUARD_H

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Calls entry(argc, argv) and catches common fatal signals with sigsetjmp /
 * siglongjmp. Returns the entry return value and sets *out_signal to 0 on a
 * normal return. On a caught crash or SIGINT it returns -1 and sets
 * *out_signal to the signal number.
 *
 * Best effort only: a crash that holds a lock, corrupts the heap, or is not
 * one of the handled signals can still take the process down.
 */
int kterm_run_guarded(int (*entry)(int, char **), int argc, char **argv, int *out_signal);

/* Stop the running program with SIGINT. If no program is running yet, remember
 * the request and stop it as soon as it starts. */
void kterm_interrupt_program(void);

/* Forget a pending interrupt request that was not used. */
void kterm_clear_pending_interrupt(void);

/* Opens a pseudo terminal pair for a program's stdout and stderr, so programs
 * see a terminal with the given rows and columns and emit colors. Returns 0
 * on success and writes the fds. */
int kterm_open_output_pty(int *masterOut, int *slaveOut, int rows, int columns);

/* Sets the terminal window size on a pty file descriptor so programs that
 * query it see the current view size. Returns 0 on success. */
int kterm_set_pty_size(int fd, int rows, int columns);

/* Makes isatty report true for the standard fds in a loaded program image.
 * Used when stdout is a pipe fallback but the program should still see a
 * terminal and emit its colored output. Returns 0 on success. */
int kterm_program_force_tty(const void *imageHeader);

#ifdef __cplusplus
}
#endif

#endif
