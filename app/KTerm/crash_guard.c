#include "crash_guard.h"
#include "litehook.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

extern int posix_openpt(int);
extern int grantpt(int);
extern int unlockpt(int);
extern char *ptsname(int);

static sigjmp_buf g_jmp;
static volatile sig_atomic_t g_crash_signal = 0;
static volatile sig_atomic_t g_exit_requested = 0;
static volatile sig_atomic_t g_exit_status = 0;
static volatile sig_atomic_t g_program_active = 0;
static volatile sig_atomic_t g_pending_interrupt = 0;
static pthread_t g_program_thread;

static void kterm_program_exit(int status) {
    fflush(NULL);
    g_exit_status = status;
    g_exit_requested = 1;
    if (g_program_active) {
        siglongjmp(g_jmp, 1);
    }
    _exit(status);
}

int kterm_rebind_program_exit(const void *imageHeader) {
    if (imageHeader == NULL) {
        return -1;
    }
    void *realExit = dlsym(RTLD_DEFAULT, "exit");
    void *realUnderscoreExit = dlsym(RTLD_DEFAULT, "_exit");
    if (realExit != NULL) {
        litehook_rebind_symbol((const mach_header_u *)imageHeader, realExit,
                               (void *)kterm_program_exit, NULL);
    }
    if (realUnderscoreExit != NULL) {
        litehook_rebind_symbol((const mach_header_u *)imageHeader, realUnderscoreExit,
                               (void *)kterm_program_exit, NULL);
    }
    return 0;
}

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

int kterm_set_pty_size(int fd, int rows, int columns) {
    if (fd < 0) {
        return -1;
    }
    if (rows < 1) {
        rows = 1;
    } else if (rows > 65535) {
        rows = 65535;
    }
    if (columns < 1) {
        columns = 1;
    } else if (columns > 65535) {
        columns = 65535;
    }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)rows;
    ws.ws_col = (unsigned short)columns;
    return ioctl(fd, TIOCSWINSZ, &ws);
}

int kterm_open_output_pty(int *masterOut, int *slaveOut, int rows, int columns) {
    if (masterOut == NULL || slaveOut == NULL) {
        return -1;
    }
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) {
        master = open("/dev/ptmx", O_RDWR | O_NOCTTY);
    }
    if (master < 0) {
        return -1;
    }
    /* Some libc implementations provide these as no-ops or return an error
     * even when the pty is usable, so try to open the slave regardless. */
    grantpt(master);
    unlockpt(master);
    const char *name = ptsname(master);
    if (name == NULL) {
        close(master);
        return -1;
    }
    int slave = open(name, O_RDWR | O_NOCTTY);
    if (slave < 0) {
        close(master);
        return -1;
    }
    struct termios tio;
    if (tcgetattr(slave, &tio) == 0) {
        tio.c_iflag &= ~(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON);
        tio.c_oflag &= ~OPOST;
        tio.c_lflag &= ~(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
        tio.c_cflag &= ~(CSIZE | PARENB);
        tio.c_cflag |= CS8;
        tcsetattr(slave, TCSANOW, &tio);
    }
    kterm_set_pty_size(slave, rows, columns);
    *masterOut = master;
    *slaveOut = slave;
    return 0;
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
    g_exit_requested = 0;
    g_exit_status = 0;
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
        if (g_exit_requested) {
            g_exit_requested = 0;
            return (int)g_exit_status;
        }
        return rc;
    } else {
        int sig = (int)g_crash_signal;
        g_program_active = 0;
        for (int i = 0; i < count; i++) {
            sigaction(handled[i], &old[i], NULL);
        }
        sigaltstack(&old_stack, NULL);
        if (g_exit_requested) {
            g_exit_requested = 0;
            if (out_signal) {
                *out_signal = 0;
            }
            return (int)g_exit_status;
        }
        if (out_signal) {
            *out_signal = sig;
        }
        return -1;
    }
}
