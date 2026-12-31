#include "crash_guard.h"

#include <setjmp.h>
#include <signal.h>
#include <string.h>

static sigjmp_buf g_jmp;
static volatile sig_atomic_t g_crash_signal = 0;

static void kterm_crash_handler(int sig) {
    g_crash_signal = sig;
    siglongjmp(g_jmp, 1);
}

int kterm_run_guarded(int (*entry)(int, char **), int argc, char **argv, int *out_signal) {
    static const int handled[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP };
    const int count = (int)(sizeof(handled) / sizeof(handled[0]));
    struct sigaction sa;
    struct sigaction old[6];
    stack_t old_stack;
    stack_t new_stack;
    static char alt_stack_memory[64 * 1024];

    memset(&new_stack, 0, sizeof(new_stack));
    new_stack.ss_sp = alt_stack_memory;
    new_stack.ss_size = sizeof(alt_stack_memory);
    new_stack.ss_flags = 0;
    sigaltstack(&new_stack, &old_stack);

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = kterm_crash_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_ONSTACK | SA_NODEFER;
    for (int i = 0; i < count; i++) {
        sigaction(handled[i], &sa, &old[i]);
    }

    g_crash_signal = 0;
    if (sigsetjmp(g_jmp, 1) == 0) {
        int rc = entry(argc, argv);
        for (int i = 0; i < count; i++) {
            sigaction(handled[i], &old[i], NULL);
        }
        sigaltstack(&old_stack, NULL);
        if (out_signal) {
            *out_signal = 0;
        }
        return rc;
    } else {
        int sig = (int)g_crash_signal;
        for (int i = 0; i < count; i++) {
            sigaction(handled[i], &old[i], NULL);
        }
        sigaltstack(&old_stack, NULL);
        if (out_signal) {
            *out_signal = sig;
        }
        return -1;
    }
}
