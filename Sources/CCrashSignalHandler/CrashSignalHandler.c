/*
 * CrashSignalHandler.c
 * CCrashSignalHandler
 *
 * Async-signal-safe POSIX fatal signal handler for Linux (x86_64 & ARM64).
 *
 * Design invariants:
 * - Zero external dependencies (standard POSIX + glibc <execinfo.h> when present).
 * - Inside the signal handler, ONLY async-signal-safe primitives are invoked:
 *   open(), write(), fsync(), close(), sigaction(), pthread_sigmask(), raise(),
 *   clock_gettime(), atomic flag ops, and pre-warmed backtrace()/backtrace_symbols_fd().
 * - Zero heap allocations (malloc/free), zero locks, zero stdio/snprintf/getenv
 *   inside the signal handler. All metadata and path prefixes are copied into
 *   fixed static buffers at install time.
 * - Runs on an alternate signal stack (SA_ONSTACK), so a stack overflow SIGSEGV, which
 *   leaves no room on the thread's own stack, is still recorded. sigaltstack() is per
 *   thread: the installing thread (normally the main thread) uses a static 64 KiB stack,
 *   and every thread started later gets its own from the pthread_create() below.
 * - Restores the previous/default signal disposition and re-raises the fatal
 *   signal so exit code and core dump generation are preserved.
 */

#if !defined(__wasi__)

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "CCrashSignalHandler.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#if defined(__GLIBC__) || defined(__APPLE__)
#include <execinfo.h>
#define AFTERTALK_HAS_EXECINFO 1
#else
#define AFTERTALK_HAS_EXECINFO 0
#endif

#define AFTERTALK_MAX_PATH_PREFIX 512
#define AFTERTALK_MAX_META_FIELD 128
#define AFTERTALK_MAX_FRAMES 64
#define AFTERTALK_ALT_STACK_SIZE (64 * 1024)

static const int kFatalSignals[] = {
    SIGSEGV,
    SIGABRT,
    SIGILL,
    /* Swift's traps (a failed precondition, an index out of range) are `brk #1` on arm64, which Linux reports as
       SIGTRAP. On x86_64 they are `ud2`, a SIGILL. */
    SIGTRAP,
    SIGBUS,
    SIGFPE
};
#define AFTERTALK_FATAL_SIGNAL_COUNT (sizeof(kFatalSignals) / sizeof(kFatalSignals[0]))

static struct sigaction g_prev_actions[AFTERTALK_FATAL_SIGNAL_COUNT];
static unsigned char g_alt_stack_mem[AFTERTALK_ALT_STACK_SIZE];
static bool g_alt_stack_installed = false;

static atomic_bool g_is_installed = false;
static atomic_flag g_in_signal_handler = ATOMIC_FLAG_INIT;
/* The thread that writes the report; 0 before it has said so. */
static atomic_uintptr_t g_handling_thread = 0;
static atomic_uint_fast32_t g_crash_seq = 0;

/* Pre-formatted buffers populated at install time (read-only inside signal handler). */
static char g_path_prefix[AFTERTALK_MAX_PATH_PREFIX];
static size_t g_path_prefix_len = 0;

static char g_component[AFTERTALK_MAX_META_FIELD];
static char g_app_version[AFTERTALK_MAX_META_FIELD];
static char g_build_number[AFTERTALK_MAX_META_FIELD];
static char g_os_version[AFTERTALK_MAX_META_FIELD];
static char g_arch[AFTERTALK_MAX_META_FIELD];

/* Copy a C string safely into a fixed buffer, stripping CR/LF to keep line format intact. */
static size_t copy_sanitized_field(char *dst, size_t dst_cap, const char *src, const char *fallback) {
    const char *input = (src != NULL && src[0] != '\0') ? src : fallback;
    size_t i = 0;
    if (dst_cap == 0) {
        return 0;
    }
    while (input[i] != '\0' && i + 1 < dst_cap) {
        char c = input[i];
        if (c == '\n' || c == '\r') {
            c = ' ';
        }
        dst[i] = c;
        i++;
    }
    dst[i] = '\0';
    return i;
}

/* Async-signal-safe write-all loop. */
static void write_all_fd(int fd, const char *buf, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, buf + written, len - written);
        if (n > 0) {
            written += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

static void write_cstr_fd(int fd, const char *s) {
    size_t len = 0;
    while (s[len] != '\0') {
        len++;
    }
    write_all_fd(fd, s, len);
}

/* Async-signal-safe unsigned decimal formatter; returns length written (no NUL). */
static size_t format_u64_dec(uint64_t value, char *buf, size_t cap) {
    char tmp[24];
    size_t count = 0;
    if (cap == 0) {
        return 0;
    }
    if (value == 0) {
        buf[0] = '0';
        return 1;
    }
    while (value > 0 && count < sizeof(tmp)) {
        tmp[count++] = (char)('0' + (value % 10));
        value /= 10;
    }
    size_t out = 0;
    while (count > 0 && out < cap) {
        buf[out++] = tmp[--count];
    }
    return out;
}

/* Async-signal-safe hex pointer formatter ("0x..."); returns length written (no NUL). */
static size_t format_u64_hex(uint64_t value, char *buf, size_t cap) {
    static const char kHex[] = "0123456789abcdef";
    char tmp[16];
    size_t count = 0;
    if (cap < 3) {
        return 0;
    }
    buf[0] = '0';
    buf[1] = 'x';
    if (value == 0) {
        buf[2] = '0';
        return 3;
    }
    while (value > 0 && count < sizeof(tmp)) {
        tmp[count++] = kHex[value & 0x0f];
        value >>= 4;
    }
    size_t out = 2;
    while (count > 0 && out < cap) {
        buf[out++] = tmp[--count];
    }
    return out;
}

static void write_kv_str_fd(int fd, const char *key, const char *val) {
    write_cstr_fd(fd, key);
    write_all_fd(fd, "=", 1);
    write_cstr_fd(fd, val);
    write_all_fd(fd, "\n", 1);
}

static void write_kv_u64_fd(int fd, const char *key, uint64_t val) {
    char num[24];
    size_t len = format_u64_dec(val, num, sizeof(num));
    write_cstr_fd(fd, key);
    write_all_fd(fd, "=", 1);
    write_all_fd(fd, num, len);
    write_all_fd(fd, "\n", 1);
}

static void write_kv_hex_fd(int fd, const char *key, uint64_t val) {
    char hex[20];
    size_t len = format_u64_hex(val, hex, sizeof(hex));
    write_cstr_fd(fd, key);
    write_all_fd(fd, "=", 1);
    write_all_fd(fd, hex, len);
    write_all_fd(fd, "\n", 1);
}

static const char *signal_name_for_number(int sig) {
    switch (sig) {
        case SIGSEGV: return "SIGSEGV";
        case SIGABRT: return "SIGABRT";
        case SIGILL:  return "SIGILL";
        case SIGTRAP: return "SIGTRAP";
        case SIGBUS:  return "SIGBUS";
        case SIGFPE:  return "SIGFPE";
        default:      return "UNKNOWN";
    }
}

static void restore_default_and_reraise(int sig) {
    struct sigaction dfl;
    memset(&dfl, 0, sizeof(dfl));
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    sigaction(sig, &dfl, NULL);

    /* The kernel blocks `sig` while its handler runs (no SA_NODEFER), so raise()
     * alone would only mark it pending and the _exit() below would end the process
     * normally: no core dump, and WIFSIGNALED false for the parent. */
    sigset_t unblock;
    sigemptyset(&unblock);
    sigaddset(&unblock, sig);
    pthread_sigmask(SIG_UNBLOCK, &unblock, NULL);

    raise(sig);
    _exit(128 + (sig & 0x7f));
}

static void aftertalk_fatal_signal_handler(int sig, siginfo_t *info, void *ucontext) {
    (void)ucontext;

    if (atomic_flag_test_and_set(&g_in_signal_handler)) {
        /* Either the handler itself crashed, or a second thread did. Re-raising ends the process, so
         * a second thread first gives the one that is writing the report up to five seconds; that
         * one ends the process when it is done. nanosleep() is async-signal-safe. */
        if (atomic_load(&g_handling_thread) != (uintptr_t)pthread_self()) {
            const struct timespec pause = { .tv_sec = 0, .tv_nsec = 50 * 1000 * 1000 };
            for (int i = 0; i < 100; i++) {
                (void)nanosleep(&pause, NULL);
            }
        }
        restore_default_and_reraise(sig);
        return;
    }
    atomic_store(&g_handling_thread, (uintptr_t)pthread_self());

    /* Build unique pending crash file path on stack without stdio/malloc:
     * <crash_dir>/crash-<pid>-<timestamp>-<seq>.crash */
    char path[AFTERTALK_MAX_PATH_PREFIX + 64];
    size_t pos = 0;

    if (g_path_prefix_len > 0 && g_path_prefix_len < AFTERTALK_MAX_PATH_PREFIX) {
        memcpy(path, g_path_prefix, g_path_prefix_len);
        pos = g_path_prefix_len;

        struct timespec ts;
        uint64_t epoch_sec = 0;
        if (clock_gettime(CLOCK_REALTIME, &ts) == 0 && ts.tv_sec > 0) {
            epoch_sec = (uint64_t)ts.tv_sec;
        }

        uint32_t seq = atomic_fetch_add(&g_crash_seq, 1) + 1;
        pos += format_u64_dec(epoch_sec, path + pos, sizeof(path) - pos - 16);
        path[pos++] = '-';
        pos += format_u64_dec((uint64_t)seq, path + pos, sizeof(path) - pos - 8);

        static const char kExt[] = ".crash";
        memcpy(path + pos, kExt, sizeof(kExt)); /* includes NUL terminator */

        int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        if (fd >= 0) {
            write_kv_u64_fd(fd, "FORMAT", 1);
            write_kv_u64_fd(fd, "TIMESTAMP", epoch_sec);
            write_kv_u64_fd(fd, "SIGNAL", (uint64_t)(sig > 0 ? sig : 0));
            write_kv_str_fd(fd, "SIGNAL_NAME", signal_name_for_number(sig));
            if (info != NULL) {
                write_kv_hex_fd(fd, "FAULT_ADDR", (uint64_t)(uintptr_t)info->si_addr);
                write_kv_u64_fd(fd, "SI_CODE", (uint64_t)(info->si_code > 0 ? info->si_code : 0));
            }
            write_kv_str_fd(fd, "COMPONENT", g_component);
            write_kv_str_fd(fd, "APP_VERSION", g_app_version);
            write_kv_str_fd(fd, "BUILD_NUMBER", g_build_number);
            write_kv_str_fd(fd, "OS", g_os_version);
            write_kv_str_fd(fd, "ARCH", g_arch);

#if AFTERTALK_HAS_EXECINFO
            void *frames[AFTERTALK_MAX_FRAMES];
            int frame_count = backtrace(frames, AFTERTALK_MAX_FRAMES);
            if (frame_count > 0) {
                write_cstr_fd(fd, "FRAMES_RAW:\n");
                for (int i = 0; i < frame_count; i++) {
                    char hex[24];
                    size_t n = format_u64_hex((uint64_t)(uintptr_t)frames[i], hex, sizeof(hex) - 1);
                    hex[n++] = '\n';
                    write_all_fd(fd, hex, n);
                }
                write_cstr_fd(fd, "FRAMES_SYMBOLS:\n");
                backtrace_symbols_fd(frames, frame_count, fd);
            }
#endif
            write_cstr_fd(fd, "END\n");
            (void)fsync(fd);
            (void)close(fd);
        }
    }

    restore_default_and_reraise(sig);
}

bool aftertalk_crash_install_handler(
    const char *crash_dir,
    const char *component,
    const char *app_version,
    const char *build_number,
    const char *os_version,
    const char *arch
) {
    if (crash_dir == NULL || crash_dir[0] == '\0') {
        return false;
    }

    bool expected = false;
    if (!atomic_compare_exchange_strong(&g_is_installed, &expected, true)) {
        return true; /* Already installed (idempotent). */
    }

    /* Pre-copy metadata fields into static buffers. */
    copy_sanitized_field(g_component, sizeof(g_component), component, "unknown");
    copy_sanitized_field(g_app_version, sizeof(g_app_version), app_version, "dev");
    copy_sanitized_field(g_build_number, sizeof(g_build_number), build_number, "");
    copy_sanitized_field(g_os_version, sizeof(g_os_version), os_version, "Linux");
    copy_sanitized_field(g_arch, sizeof(g_arch), arch, "unknown");

    /* Pre-format "<crash_dir>/crash-<pid>-" into g_path_prefix. */
    size_t dir_len = strlen(crash_dir);
    if (dir_len + 32 >= AFTERTALK_MAX_PATH_PREFIX) {
        atomic_store(&g_is_installed, false);
        return false;
    }
    memcpy(g_path_prefix, crash_dir, dir_len);
    size_t pos = dir_len;
    if (pos > 0 && g_path_prefix[pos - 1] != '/') {
        g_path_prefix[pos++] = '/';
    }
    static const char kPrefix[] = "crash-";
    memcpy(g_path_prefix + pos, kPrefix, sizeof(kPrefix) - 1);
    pos += sizeof(kPrefix) - 1;
    pid_t pid = getpid();
    pos += format_u64_dec((uint64_t)(pid > 0 ? pid : 0), g_path_prefix + pos, AFTERTALK_MAX_PATH_PREFIX - pos - 2);
    g_path_prefix[pos++] = '-';
    g_path_prefix[pos] = '\0';
    g_path_prefix_len = pos;

    /* Pre-warm libgcc_s / backtrace() outside signal context so invoking
     * backtrace() inside the signal handler never triggers dlopen(). */
#if AFTERTALK_HAS_EXECINFO
    {
        void *warmup[4];
        (void)backtrace(warmup, 4);
    }
#endif

    /* Install an alternate signal stack so a stack-overflow SIGSEGV on this thread can be recorded. */
    stack_t alt;
    memset(&alt, 0, sizeof(alt));
    alt.ss_sp = g_alt_stack_mem;
    alt.ss_size = sizeof(g_alt_stack_mem);
    alt.ss_flags = 0;
    if (sigaltstack(&alt, NULL) == 0) {
        g_alt_stack_installed = true;
    }

    atomic_flag_clear(&g_in_signal_handler);
    atomic_store(&g_handling_thread, 0);

    struct sigaction act;
    memset(&act, 0, sizeof(act));
    act.sa_sigaction = aftertalk_fatal_signal_handler;
    sigemptyset(&act.sa_mask);
    /* No SA_RESETHAND: with it, the same signal in a second thread would end the process while the first
     * still writes. A repeat in the same thread can't recurse, because the signal is blocked meanwhile. */
    act.sa_flags = SA_SIGINFO;
    if (g_alt_stack_installed) {
        act.sa_flags |= SA_ONSTACK;
    }

    for (size_t i = 0; i < AFTERTALK_FATAL_SIGNAL_COUNT; i++) {
        (void)sigaction(kFatalSignals[i], &act, &g_prev_actions[i]);
    }

    return true;
}

void aftertalk_crash_uninstall_handler(void) {
    bool expected = true;
    if (!atomic_compare_exchange_strong(&g_is_installed, &expected, false)) {
        return;
    }

    for (size_t i = 0; i < AFTERTALK_FATAL_SIGNAL_COUNT; i++) {
        (void)sigaction(kFatalSignals[i], &g_prev_actions[i], NULL);
    }
    atomic_flag_clear(&g_in_signal_handler);
    atomic_store(&g_handling_thread, 0);
}

bool aftertalk_crash_is_installed(void) {
    return atomic_load(&g_is_installed);
}

/* MARK: - Alternate signal stacks for all threads */

/* The sanitizers replace pthread_create() themselves and need theirs to be the one called. */
#if defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer) || __has_feature(memory_sanitizer)
#define AFTERTALK_SANITIZED 1
#endif
#endif

#if defined(__linux__) && !defined(AFTERTALK_SANITIZED)

typedef int (*pthread_create_fn)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);

struct thread_start {
    void *(*routine)(void *);
    void *argument;
};

struct thread_alt_stack {
    unsigned char *mapping; /* NULL when there is none. */
    size_t length;
};

/* Runs when the thread returns, calls pthread_exit() or is cancelled. */
static void remove_alt_stack(void *context) {
    struct thread_alt_stack *stack = context;
    if (stack->mapping == NULL) {
        return;
    }
    stack_t disabled;
    memset(&disabled, 0, sizeof(disabled));
    disabled.ss_flags = SS_DISABLE;
    if (sigaltstack(&disabled, NULL) == 0) {
        (void)munmap(stack->mapping, stack->length);
    }
}

static void *run_with_alt_stack(void *context) {
    struct thread_start start = *(struct thread_start *)context;
    free(context);

    /* Address space only: the kernel supplies memory when a signal first uses the stack. The
     * lowest page stays inaccessible so that an overflow of this stack cannot corrupt others. */
    long page_size = sysconf(_SC_PAGESIZE);
    size_t guard = page_size > 0 ? (size_t)page_size : 4096;
    struct thread_alt_stack stack = {NULL, guard + AFTERTALK_ALT_STACK_SIZE};
    void *mapping = mmap(NULL, stack.length, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mapping != MAP_FAILED) {
        stack_t alt;
        memset(&alt, 0, sizeof(alt));
        alt.ss_sp = (unsigned char *)mapping + guard;
        alt.ss_size = AFTERTALK_ALT_STACK_SIZE;
        if (mprotect(alt.ss_sp, alt.ss_size, PROT_READ | PROT_WRITE) == 0 && sigaltstack(&alt, NULL) == 0) {
            stack.mapping = mapping;
        } else {
            (void)munmap(mapping, stack.length);
        }
    }

    void *result;
    pthread_cleanup_push(remove_alt_stack, &stack);
    result = start.routine(start.argument);
    pthread_cleanup_pop(1);
    return result;
}

/*
 * Takes the place of the C library's pthread_create() in the whole process: a definition in the
 * executable comes before those in shared libraries (ld.so(8), "symbol interposition"). It is the
 * only way to reach the threads that Dispatch, SwiftNIO and Swift concurrency start themselves.
 * It starts the thread with the real function and gives it an alternate signal stack first.
 */
__attribute__((visibility("default")))
int pthread_create(
    pthread_t *restrict thread,
    const pthread_attr_t *restrict attributes,
    void *(*routine)(void *),
    void *restrict argument
) {
    static _Atomic(pthread_create_fn) cached = NULL;
    pthread_create_fn real = atomic_load(&cached);
    if (real == NULL) {
        real = (pthread_create_fn)dlsym(RTLD_NEXT, "pthread_create");
        if (real == NULL) {
            return EAGAIN;
        }
        atomic_store(&cached, real);
    }

    struct thread_start *start = malloc(sizeof(*start));
    if (start == NULL) {
        return real(thread, attributes, routine, argument);
    }
    start->routine = routine;
    start->argument = argument;
    int error = real(thread, attributes, run_with_alt_stack, start);
    if (error != 0) {
        free(start);
    }
    return error;
}

#endif /* defined(__linux__) && !defined(AFTERTALK_SANITIZED) */

#endif /* !defined(__wasi__) */
