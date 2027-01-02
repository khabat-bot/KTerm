#include "crash_guard.h"
#include "litehook.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#ifdef __APPLE__
#include <sys/ttycom.h>
#endif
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
static pthread_mutex_t g_interrupt_mutex = PTHREAD_MUTEX_INITIALIZER;

static int g_fallback_tty_active = 0;
static int g_fallback_rows = 24;
static int g_fallback_columns = 80;

__attribute__((constructor))
static void kterm_install_base_signal_handlers(void) {
    // KTerm stops programs by sending SIGINT to the loaded program's thread.
    // A stray SIGINT or SIGPIPE must never terminate the app itself.
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = SIG_IGN;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGPIPE, &action, NULL);
}

static void kterm_program_exit(int status) {
    if (!g_program_active) {
        // An exit handler from an unloaded program image can run during
        // dlclose(); do not let it terminate KTerm.
        return;
    }
    if (!pthread_equal(pthread_self(), g_program_thread)) {
        g_exit_status = status;
        g_exit_requested = 1;
        kterm_interrupt_program();
        return;
    }
    fflush(NULL);
    g_exit_status = status;
    g_exit_requested = 1;
    siglongjmp(g_jmp, 1);
}

static int kterm_program_atexit(void (*function)(void)) {
    (void)function;
    return 0;
}

static int kterm_program_cxa_atexit(void (*function)(void *), void *argument, void *dso) {
    (void)function;
    (void)argument;
    (void)dso;
    return 0;
}

static void kterm_program_tlv_atexit(void (*function)(void *), void *argument) {
    (void)function;
    (void)argument;
}

int kterm_rebind_program_exit(const void *imageHeader) {
    if (imageHeader == NULL) {
        return -1;
    }
    void *realExit = dlsym(RTLD_DEFAULT, "exit");
    void *realUnderscoreExit = dlsym(RTLD_DEFAULT, "_exit");
    void *realAtexit = dlsym(RTLD_DEFAULT, "atexit");
    void *realCxaAtexit = dlsym(RTLD_DEFAULT, "__cxa_atexit");
    void *realTlvAtexit = dlsym(RTLD_DEFAULT, "__tlv_atexit");
    if (realExit != NULL) {
        litehook_rebind_symbol((const mach_header_u *)imageHeader, realExit,
                               (void *)kterm_program_exit, NULL);
    }
    if (realUnderscoreExit != NULL) {
        litehook_rebind_symbol((const mach_header_u *)imageHeader, realUnderscoreExit,
                               (void *)kterm_program_exit, NULL);
    }
    // Keep program cleanup handlers out of libc's atexit list: KTerm returns
    // from the program's exit() itself, so otherwise dlclose() would run
    // close_stdout() and other handlers against KTerm's restored descriptors.
    if (realAtexit != NULL) {
        litehook_rebind_symbol((const mach_header_u *)imageHeader, realAtexit,
                               (void *)kterm_program_atexit, NULL);
    }
    if (realCxaAtexit != NULL) {
        litehook_rebind_symbol((const mach_header_u *)imageHeader, realCxaAtexit,
                               (void *)kterm_program_cxa_atexit, NULL);
    }
    if (realTlvAtexit != NULL) {
        litehook_rebind_symbol((const mach_header_u *)imageHeader, realTlvAtexit,
                               (void *)kterm_program_tlv_atexit, NULL);
    }
    return 0;
}

static void kterm_crash_handler(int sig) {
    g_crash_signal = sig;
    siglongjmp(g_jmp, 1);
}

void kterm_interrupt_program(void) {
    pthread_mutex_lock(&g_interrupt_mutex);
    if (!g_program_active) {
        g_pending_interrupt = 1;
        pthread_mutex_unlock(&g_interrupt_mutex);
        return;
    }
    // A program may have installed its own SIGINT handler or reset it while
    // running. Restore KTerm's handler so Ctrl-C always unwinds only the
    // program instead of falling through to the default process-killing action.
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = kterm_crash_handler;
    sigemptyset(&action.sa_mask);
    action.sa_flags = SA_ONSTACK | SA_NODEFER;
    sigaction(SIGINT, &action, NULL);
    pthread_kill(g_program_thread, SIGINT);
    pthread_mutex_unlock(&g_interrupt_mutex);
}

void kterm_clear_pending_interrupt(void) {
    g_pending_interrupt = 0;
}

static int kterm_clamp_dimension(int value) {
    if (value < 1) {
        return 1;
    }
    if (value > 65535) {
        return 65535;
    }
    return value;
}

static int kterm_set_winsize_raw(int fd, int rows, int columns) {
    if (fd < 0) {
        return -1;
    }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)kterm_clamp_dimension(rows);
    ws.ws_col = (unsigned short)kterm_clamp_dimension(columns);
    return ioctl(fd, TIOCSWINSZ, &ws);
}

int kterm_set_pty_size(int fd, int rows, int columns) {
    if (fd < 0) {
        return -1;
    }
    int clampedRows = kterm_clamp_dimension(rows);
    int clampedColumns = kterm_clamp_dimension(columns);
    if (g_fallback_tty_active) {
        g_fallback_rows = clampedRows;
        g_fallback_columns = clampedColumns;
        if (g_program_active) {
            pthread_kill(g_program_thread, SIGWINCH);
        }
        return 0;
    }
    int result = kterm_set_winsize_raw(fd, clampedRows, clampedColumns);
    if (result == 0 && g_program_active) {
        pthread_kill(g_program_thread, SIGWINCH);
    }
    return result;
}

static int kterm_pty_slave_name(int master, char *buffer, size_t length) {
    if (buffer == NULL || length < 128) {
        return -1;
    }
#ifdef TIOCPTYGNAME
    /* Apple's ptsname_r() calls stat() on the slave path after this ioctl,
     * which the iOS sandbox refuses. Ask the kernel for the name directly. */
    memset(buffer, 0, length);
    if (ioctl(master, TIOCPTYGNAME, buffer) == 0 && buffer[0] != '\0') {
        buffer[length - 1] = '\0';
        return 0;
    }
#endif
    const char *name = ptsname(master);
    if (name == NULL || name[0] == '\0') {
        return -1;
    }
    snprintf(buffer, length, "%s", name);
    return 0;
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
    char name[128];
    if (kterm_pty_slave_name(master, name, sizeof(name)) != 0) {
        close(master);
        return -1;
    }
    int slave = open(name, O_RDWR | O_NOCTTY);
    if (slave < 0 || !isatty(slave)) {
        if (slave >= 0) {
            close(slave);
        }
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
    kterm_set_winsize_raw(master, rows, columns);
    kterm_set_winsize_raw(slave, rows, columns);
    *masterOut = master;
    *slaveOut = slave;
    return 0;
}

/* When no pty could be opened, KTerm falls back to pipes. Make the loaded
 * program image see fds 0-2 as a terminal so editors such as vim and nano
 * run with their normal full-screen UI and colors. */

static int (*g_real_isatty)(int) = NULL;
static int (*g_real_tcgetattr)(int, struct termios *) = NULL;
static int (*g_real_tcsetattr)(int, int, const struct termios *) = NULL;
static int (*g_real_tcflush)(int, int) = NULL;
static int (*g_real_tcdrain)(int) = NULL;
static int (*g_real_ioctl)(int, unsigned long, ...) = NULL;

static int kterm_program_isatty(int fd) {
    if (g_fallback_tty_active && fd >= 0 && fd <= 2) {
        return 1;
    }
    if (g_real_isatty == NULL) {
        g_real_isatty = (int (*)(int))dlsym(RTLD_DEFAULT, "isatty");
    }
    return g_real_isatty ? g_real_isatty(fd) : 0;
}

static int kterm_program_tcgetattr(int fd, struct termios *termiosPointer) {
    if (g_fallback_tty_active && fd >= 0 && fd <= 2) {
        if (termiosPointer == NULL) {
            errno = EINVAL;
            return -1;
        }
        memset(termiosPointer, 0, sizeof(*termiosPointer));
        memset(termiosPointer->c_cc, 0xFF, sizeof(termiosPointer->c_cc));
        termiosPointer->c_cflag = CS8 | CREAD | CLOCAL;
#ifdef VEOF
        termiosPointer->c_cc[VEOF] = 0x04;
#endif
#ifdef VERASE
        /* Match the DEL byte KTerm sends for the keyboard delete key and the
         * default erase character of a Darwin pty. */
        termiosPointer->c_cc[VERASE] = 0x7F;
#endif
#ifdef VWERASE
        termiosPointer->c_cc[VWERASE] = 0x17;
#endif
#ifdef VKILL
        termiosPointer->c_cc[VKILL] = 0x15;
#endif
#ifdef VREPRINT
        termiosPointer->c_cc[VREPRINT] = 0x12;
#endif
#ifdef VINTR
        termiosPointer->c_cc[VINTR] = 0x03;
#endif
#ifdef VQUIT
        termiosPointer->c_cc[VQUIT] = 0x1C;
#endif
#ifdef VSUSP
        termiosPointer->c_cc[VSUSP] = 0x1A;
#endif
#ifdef VSTART
        termiosPointer->c_cc[VSTART] = 0x11;
#endif
#ifdef VSTOP
        termiosPointer->c_cc[VSTOP] = 0x13;
#endif
#ifdef VLNEXT
        termiosPointer->c_cc[VLNEXT] = 0x16;
#endif
#ifdef VDISCARD
        termiosPointer->c_cc[VDISCARD] = 0x0F;
#endif
#ifdef VSTATUS
        termiosPointer->c_cc[VSTATUS] = 0x14;
#endif
#ifdef VMIN
        termiosPointer->c_cc[VMIN] = 1;
#endif
#ifdef VTIME
        termiosPointer->c_cc[VTIME] = 0;
#endif
        return 0;
    }
    if (g_real_tcgetattr == NULL) {
        g_real_tcgetattr = (int (*)(int, struct termios *))dlsym(RTLD_DEFAULT, "tcgetattr");
    }
    return g_real_tcgetattr ? g_real_tcgetattr(fd, termiosPointer) : -1;
}

static int kterm_program_tcsetattr(int fd, int optionalActions, const struct termios *termiosPointer) {
    if (g_fallback_tty_active && fd >= 0 && fd <= 2) {
        return 0;
    }
    if (g_real_tcsetattr == NULL) {
        g_real_tcsetattr = (int (*)(int, int, const struct termios *))dlsym(RTLD_DEFAULT, "tcsetattr");
    }
    return g_real_tcsetattr ? g_real_tcsetattr(fd, optionalActions, termiosPointer) : -1;
}

static int kterm_program_tcflush(int fd, int queueSelector) {
    if (g_fallback_tty_active && fd >= 0 && fd <= 2) {
        return 0;
    }
    if (g_real_tcflush == NULL) {
        g_real_tcflush = (int (*)(int, int))dlsym(RTLD_DEFAULT, "tcflush");
    }
    return g_real_tcflush ? g_real_tcflush(fd, queueSelector) : -1;
}

static int kterm_program_tcdrain(int fd) {
    if (g_fallback_tty_active && fd >= 0 && fd <= 2) {
        return 0;
    }
    if (g_real_tcdrain == NULL) {
        g_real_tcdrain = (int (*)(int))dlsym(RTLD_DEFAULT, "tcdrain");
    }
    return g_real_tcdrain ? g_real_tcdrain(fd) : -1;
}

static int kterm_program_ioctl(int fd, unsigned long request, ...) {
    va_list arguments;
    va_start(arguments, request);
    void *argument = va_arg(arguments, void *);
    va_end(arguments);
    if (g_fallback_tty_active && fd >= 0 && fd <= 2) {
        if (request == TIOCGWINSZ) {
            if (argument != NULL) {
                struct winsize ws;
                memset(&ws, 0, sizeof(ws));
                ws.ws_row = (unsigned short)kterm_clamp_dimension(g_fallback_rows);
                ws.ws_col = (unsigned short)kterm_clamp_dimension(g_fallback_columns);
                memcpy(argument, &ws, sizeof(ws));
            }
            return 0;
        }
        if (request == TIOCSWINSZ) {
            return 0;
        }
    }
    if (g_real_ioctl == NULL) {
        g_real_ioctl = (int (*)(int, unsigned long, ...))dlsym(RTLD_DEFAULT, "ioctl");
    }
    if (g_real_ioctl == NULL) {
        errno = ENOTTY;
        return -1;
    }
    return g_real_ioctl(fd, request, argument);
}

int kterm_program_force_tty(const void *imageHeader) {
    if (imageHeader == NULL) {
        return -1;
    }
    g_fallback_tty_active = 1;
    static const struct {
        const char *name;
        void *replacement;
    } hooks[] = {
        { "isatty", (void *)kterm_program_isatty },
        { "tcgetattr", (void *)kterm_program_tcgetattr },
        { "tcsetattr", (void *)kterm_program_tcsetattr },
        { "tcflush", (void *)kterm_program_tcflush },
        { "tcdrain", (void *)kterm_program_tcdrain },
        { "ioctl", (void *)kterm_program_ioctl },
    };
    for (size_t i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        void *realSymbol = dlsym(RTLD_DEFAULT, hooks[i].name);
        if (realSymbol == NULL) {
            continue;
        }
        litehook_rebind_symbol((const mach_header_u *)imageHeader, realSymbol,
                               hooks[i].replacement, NULL);
    }
    return 0;
}

void kterm_program_clear_forced_tty(void) {
    g_fallback_tty_active = 0;
}

int kterm_run_guarded(int (*entry)(int, char **), int argc, char **argv, int *out_signal) {
    static const int handled[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGINT };
    const int count = (int)(sizeof(handled) / sizeof(handled[0]));
    struct sigaction sa;
    struct sigaction old[7];
    struct sigaction oldWinch;
    int haveOldWinch;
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
    memset(&oldWinch, 0, sizeof(oldWinch));
    haveOldWinch = sigaction(SIGWINCH, NULL, &oldWinch) == 0;

    g_program_thread = pthread_self();
    g_crash_signal = 0;
    g_exit_requested = 0;
    g_exit_status = 0;
    if (sigsetjmp(g_jmp, 1) == 0) {
        pthread_mutex_lock(&g_interrupt_mutex);
        g_program_active = 1;
        int hadPendingInterrupt = g_pending_interrupt;
        g_pending_interrupt = 0;
        pthread_mutex_unlock(&g_interrupt_mutex);
        if (hadPendingInterrupt) {
            raise(SIGINT);
        }
        int rc = entry(argc, argv);
        pthread_mutex_lock(&g_interrupt_mutex);
        g_program_active = 0;
        for (int i = 0; i < count; i++) {
            sigaction(handled[i], &old[i], NULL);
        }
        if (haveOldWinch) {
            sigaction(SIGWINCH, &oldWinch, NULL);
        }
        sigaltstack(&old_stack, NULL);
        pthread_mutex_unlock(&g_interrupt_mutex);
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
        pthread_mutex_lock(&g_interrupt_mutex);
        g_program_active = 0;
        for (int i = 0; i < count; i++) {
            sigaction(handled[i], &old[i], NULL);
        }
        if (haveOldWinch) {
            sigaction(SIGWINCH, &oldWinch, NULL);
        }
        sigaltstack(&old_stack, NULL);
        pthread_mutex_unlock(&g_interrupt_mutex);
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
