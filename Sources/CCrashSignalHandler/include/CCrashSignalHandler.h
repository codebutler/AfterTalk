#ifndef AFTERTALK_CRASH_SIGNAL_HANDLER_H
#define AFTERTALK_CRASH_SIGNAL_HANDLER_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Installs async-signal-safe POSIX fatal signal handlers (SIGSEGV, SIGABRT,
/// SIGILL, SIGBUS, SIGFPE) that write a minimal crash record and backtrace
/// under `crash_dir`, then restore the default disposition and re-raise the
/// signal so process exit status and core dump behavior are preserved.
///
/// Safe to call multiple times (subsequent calls are no-ops until uninstalled).
/// Returns true if the handlers were installed (or were already installed).
bool aftertalk_crash_install_handler(
    const char *crash_dir,
    const char *component,
    const char *app_version,
    const char *build_number,
    const char *os_version,
    const char *arch
);

/// Restores the original signal handlers installed prior to
/// `aftertalk_crash_install_handler`.
void aftertalk_crash_uninstall_handler(void);

/// Returns true if the POSIX fatal signal handlers are currently installed.
bool aftertalk_crash_is_installed(void);

#ifdef __cplusplus
}
#endif

#endif /* AFTERTALK_CRASH_SIGNAL_HANDLER_H */
