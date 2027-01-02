// CI test for KTerm's pseudo terminal setup.
//
// Verifies that kterm_open_output_pty() creates a real terminal, that its
// window size updates, that a child sees stdin/stdout/stderr as terminals,
// and that vim starts without "not a terminal" warnings on those fds.
//
// Built by .github/workflows/build.yml with app/KTerm/crash_guard.c.

#include "crash_guard.h"
#include "litehook.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/time.h>
#ifdef __APPLE__
#include <sys/ttycom.h>
#endif
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

// crash_guard.c references litehook's symbol rebinder; the pty test does not
// load program images, so an empty stub is enough to link.
void litehook_rebind_symbol(const mach_header_u *targetHeader,
                            void *replacee,
                            void *replacement,
                            bool (*exceptionFilter)(const mach_header_u *header)) {
    (void)targetHeader;
    (void)replacee;
    (void)replacement;
    (void)exceptionFilter;
}

static void fail(const char *message) {
    fprintf(stderr, "pty test failed: %s\n", message);
    exit(1);
}

static void check(int condition, const char *message) {
    if (!condition) {
        fail(message);
    }
}

static double now_seconds(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1000000.0;
}

static void sleep_milliseconds(int milliseconds) {
    struct timespec ts;
    ts.tv_sec = milliseconds / 1000;
    ts.tv_nsec = (long)(milliseconds % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}

static void setup_child_stdio(int master, int slave) {
    if (master >= 0) {
        close(master);
    }
    dup2(slave, STDIN_FILENO);
    dup2(slave, STDOUT_FILENO);
    dup2(slave, STDERR_FILENO);
    if (slave > STDERR_FILENO) {
        close(slave);
    }
}

static void setup_child_terminal(int master, int slave) {
    if (master >= 0) {
        close(master);
    }
    setsid();
    ioctl(slave, TIOCSCTTY, 0);
    dup2(slave, STDIN_FILENO);
    dup2(slave, STDOUT_FILENO);
    dup2(slave, STDERR_FILENO);
    if (slave > STDERR_FILENO) {
        close(slave);
    }
}

static void append_output(char *buffer, size_t capacity, size_t *used, const char *chunk, size_t length) {
    if (*used >= capacity - 1) {
        return;
    }
    size_t room = capacity - 1 - *used;
    if (length > room) {
        length = room;
    }
    memcpy(buffer + *used, chunk, length);
    *used += length;
    buffer[*used] = '\0';
}

static void drain_output(int master, char *buffer, size_t capacity, size_t *used) {
    char chunk[4096];
    for (;;) {
        ssize_t count = read(master, chunk, sizeof(chunk));
        if (count > 0) {
            append_output(buffer, capacity, used, chunk, (size_t)count);
            continue;
        }
        if (count < 0 && errno == EINTR) {
            continue;
        }
        break;
    }
}

static const char *find_executable(const char *first, const char *second) {
    if (access(first, X_OK) == 0) {
        return first;
    }
    if (access(second, X_OK) == 0) {
        return second;
    }
    return NULL;
}

static volatile sig_atomic_t g_test_winch = 0;

static void test_winch_handler(int sig) {
    (void)sig;
    g_test_winch = 1;
}

static void *resize_thread(void *argument) {
    int master = *(int *)argument;
    sleep_milliseconds(100);
    kterm_set_pty_size(master, 30, 100);
    return NULL;
}

static int winch_entry(int argc, char **argv) {
    (void)argc;
    (void)argv;
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = test_winch_handler;
    sigemptyset(&action.sa_mask);
    sigaction(SIGWINCH, &action, NULL);
    for (int waited = 0; waited < 300 && !g_test_winch; waited++) {
        sleep_milliseconds(10);
    }
    return g_test_winch ? 0 : 3;
}

static int interrupt_entry(int argc, char **argv) {
    (void)argc;
    (void)argv;
    for (;;) {
        sleep_milliseconds(10);
    }
}

static int flood_entry(int argc, char **argv) {
    (void)argc;
    (void)argv;
    char buffer[1024];
    for (size_t i = 0; i < sizeof(buffer); i += 2) {
        buffer[i] = 'y';
        buffer[i + 1] = '\n';
    }
    for (;;) {
        if (write(STDOUT_FILENO, buffer, sizeof(buffer)) <= 0) {
            return 2;
        }
    }
}

static void *interrupt_thread(void *argument) {
    (void)argument;
    sleep_milliseconds(100);
    kterm_interrupt_program();
    return NULL;
}

int main(void) {
    int master = -1;
    int slave = -1;
    if (kterm_open_output_pty(&master, &slave, 17, 42) != 0) {
        fail("kterm_open_output_pty failed");
    }
    check(isatty(slave) == 1, "slave is not a terminal");
    struct termios attributes;
    check(tcgetattr(slave, &attributes) == 0, "tcgetattr on slave failed");

    struct winsize size;
    memset(&size, 0, sizeof(size));
    check(ioctl(slave, TIOCGWINSZ, &size) == 0, "TIOCGWINSZ on slave failed");
    check(size.ws_row == 17 && size.ws_col == 42, "initial pty size is wrong");
    check(kterm_set_pty_size(master, 9, 31) == 0, "kterm_set_pty_size failed");
    memset(&size, 0, sizeof(size));
    check(ioctl(slave, TIOCGWINSZ, &size) == 0, "TIOCGWINSZ after resize failed");
    if (size.ws_row != 9 || size.ws_col != 31) {
        char message[96];
        snprintf(message, sizeof(message), "resized pty size is wrong: %u x %u", size.ws_row, size.ws_col);
        fail(message);
    }

    int testMaster = master;
    g_test_winch = 0;
    pthread_t resizer;
    check(pthread_create(&resizer, NULL, resize_thread, &testMaster) == 0, "pthread_create failed");
    int signalOut = 0;
    int winchResult = kterm_run_guarded(winch_entry, 0, NULL, &signalOut);
    pthread_join(resizer, NULL);
    check(winchResult == 0 && signalOut == 0, "resize did not deliver SIGWINCH");
    memset(&size, 0, sizeof(size));
    check(ioctl(slave, TIOCGWINSZ, &size) == 0, "TIOCGWINSZ after SIGWINCH resize failed");
    if (size.ws_row != 30 || size.ws_col != 100) {
        char message[96];
        snprintf(message, sizeof(message), "resize thread did not update pty size: %u x %u", size.ws_row, size.ws_col);
        fail(message);
    }

    // SIGINT stops the running entry and returns to the caller without
    // taking the test process down.
    pthread_t interrupter;
    check(pthread_create(&interrupter, NULL, interrupt_thread, NULL) == 0, "pthread_create failed for SIGINT");
    int interruptSignal = 0;
    int interruptResult = kterm_run_guarded(interrupt_entry, 0, NULL, &interruptSignal);
    pthread_join(interrupter, NULL);
    check(interruptResult == -1 && interruptSignal == SIGINT, "Ctrl-C did not stop the program cleanly");

    // A program flooding a pipe blocks in write(); Ctrl-C must still stop only
    // that program and leave the process alive.
    int floodPipe[2];
    check(pipe(floodPipe) == 0, "pipe failed for flood test");
    int savedStdout = dup(STDOUT_FILENO);
    check(savedStdout >= 0, "dup of stdout failed");
    check(dup2(floodPipe[1], STDOUT_FILENO) == STDOUT_FILENO, "dup2 for flood test failed");
    close(floodPipe[1]);
    pthread_t floodInterrupter;
    check(pthread_create(&floodInterrupter, NULL, interrupt_thread, NULL) == 0, "pthread_create failed for flood");
    int floodSignal = 0;
    int floodResult = kterm_run_guarded(flood_entry, 0, NULL, &floodSignal);
    pthread_join(floodInterrupter, NULL);
    check(dup2(savedStdout, STDOUT_FILENO) == STDOUT_FILENO, "could not restore stdout after flood test");
    close(savedStdout);
    check(floodResult == -1 && floodSignal == SIGINT, "Ctrl-C did not stop a program flooding its output");
    char floodDrain[4096];
    while (read(floodPipe[0], floodDrain, sizeof(floodDrain)) > 0) {
    }
    close(floodPipe[0]);

    pid_t child = fork();
    if (child < 0) {
        fail("fork failed");
    }
    if (child == 0) {
        setup_child_stdio(master, slave);
        if (!isatty(STDIN_FILENO) || !isatty(STDOUT_FILENO) || !isatty(STDERR_FILENO)) {
            _exit(11);
        }
        struct winsize childSize;
        memset(&childSize, 0, sizeof(childSize));
        if (ioctl(STDIN_FILENO, TIOCGWINSZ, &childSize) != 0
            || childSize.ws_row != 30 || childSize.ws_col != 100) {
            _exit(12);
        }
        struct termios childAttributes;
        if (tcgetattr(STDIN_FILENO, &childAttributes) != 0) {
            _exit(13);
        }
        _exit(0);
    }
    int status = 0;
    check(waitpid(child, &status, 0) == child, "waitpid failed for tty child");
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "child did not see stdio as a terminal");

    const char *vimPath = find_executable("/usr/bin/vim", "/usr/bin/vi");
    check(vimPath != NULL, "vim was not found on this machine");

    char homeTemplate[] = "/tmp/kterm-pty-home-XXXXXX";
    char *home = mkdtemp(homeTemplate);
    check(home != NULL, "mkdtemp failed");

    // Use a fresh pty for vim; the first child exited without making the pty
    // its controlling terminal, and vim gets its own session on this one.
    close(master);
    close(slave);
    master = -1;
    slave = -1;
    check(kterm_open_output_pty(&master, &slave, 24, 80) == 0, "second pty open failed");

    child = fork();
    if (child < 0) {
        fail("fork failed for vim");
    }
    if (child == 0) {
        setup_child_terminal(master, slave);
        setenv("TERM", "xterm-256color", 1);
        setenv("HOME", home, 1);
        execl(vimPath, "vim", "-N", "-u", "NONE", "-n", "-i", "NONE", (char *)NULL);
        _exit(127);
    }

    close(slave);
    slave = -1;
    int flags = fcntl(master, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(master, F_SETFL, flags | O_NONBLOCK);
    }

    char output[65536];
    output[0] = '\0';
    size_t outputLength = 0;
    double start = now_seconds();
    double firstOutput = 0.0;
    bool sentQuit = false;
    bool childExited = false;
    int childStatus = 0;

    while (!childExited) {
        drain_output(master, output, sizeof(output), &outputLength);
        if (!sentQuit && outputLength > 0) {
            if (firstOutput == 0.0) {
                firstOutput = now_seconds();
            }
            if (now_seconds() - firstOutput > 0.5) {
                const char quitSequence[] = "\x1b:q!\r";
                ssize_t written = write(master, quitSequence, sizeof(quitSequence) - 1);
                (void)written;
                sentQuit = true;
            }
        }
        pid_t waitResult = waitpid(child, &childStatus, WNOHANG);
        if (waitResult == child) {
            childExited = true;
            break;
        }
        if (waitResult < 0 && errno != EINTR) {
            break;
        }
        if (now_seconds() - start > 10.0) {
            kill(child, SIGKILL);
            waitpid(child, &childStatus, 0);
            fail("vim did not exit on :q!");
        }
        sleep_milliseconds(10);
    }

    drain_output(master, output, sizeof(output), &outputLength);

    if (strstr(output, "Output is not to a terminal") != NULL
        || strstr(output, "Input is not from a terminal") != NULL
        || strstr(output, "not a terminal") != NULL) {
        fprintf(stderr, "vim output:\n%s\n", output);
        fail("vim saw stdio as non-terminals");
    }
    if (!WIFEXITED(childStatus) || WEXITSTATUS(childStatus) != 0) {
        if (WIFEXITED(childStatus)) {
            fprintf(stderr, "vim=%s output=%zu exited with code %d\n", vimPath, outputLength, WEXITSTATUS(childStatus));
        } else if (WIFSIGNALED(childStatus)) {
            fprintf(stderr, "vim=%s output=%zu killed by signal %d\n", vimPath, outputLength, WTERMSIG(childStatus));
        } else {
            fprintf(stderr, "vim=%s output=%zu status=%d\n", vimPath, outputLength, childStatus);
        }
        fprintf(stderr, "vim output:\n%s\n", output);
        fail("vim did not exit cleanly");
    }

    close(master);
    rmdir(home);
    printf("pty test ok\n");
    return 0;
}
