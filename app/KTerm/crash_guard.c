#include "crash_guard.h"

#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <string.h>

static sigjmp_buf g_jmp;
static volatile sig_atomic_t g_crash_signal = 0;
static volatile sig_atomic_t g_program_active = 0;
static volatile sig_atomic_t g_pending_interrupt = 0;
static pthread_t g_program_thread;

static void kterm_crash_handler(int sig) {
    g_crash_signal = sig;
    siglongjmp(g_jmp, 1);
}

void kterm_interrupt_program(void) {
    if (g_program_active) {
        pthread_kill(g_program_thread, SIGINT);
    } else {
        g_pending_interrupt = 1;
    }
}

void kterm_clear_pending_interrupt(void) {
    g_pending_interrupt = 0;
}

int kterm_run_guarded(int (*entry)(int, char **), int argc, char **argv, int *out_signal) {
    static const int handled[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGINT };
    const int count = (int)(sizeof(handled) / sizeof(handled[0]));
    struct sigaction sa;
    struct sigaction old[7];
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

    g_program_thread = pthread_self();
    g_program_active = 1;
    g_crash_signal = 0;
    if (sigsetjmp(g_jmp, 1) == 0) {
        if (g_pending_interrupt) {
            g_pending_interrupt = 0;
            raise(SIGINT);
        }
        int rc = entry(argc, argv);
        g_program_active = 0;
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
        g_program_active = 0;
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
