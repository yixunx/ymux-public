#ifndef CYMUXD_CRASH_LOG_H
#define CYMUXD_CRASH_LOG_H

// ymuxd's crash log (#429): handlers for the signals a crash raises (SIGSEGV, SIGBUS, SIGILL,
// SIGTRAP, SIGFPE, SIGABRT) that run on an alternate signal stack, write what crashed to
// stderr (which is ymuxd.log for `serve`) with nothing but write(2), and then let the signal
// end the process as before, so its supervisor still sees it and a core is still dumped.
// Linux only; elsewhere ymuxd_crash_log_install does nothing and returns -1.

#ifdef __cplusplus
extern "C" {
#endif

/// Installs the handlers and an alternate signal stack for the calling thread. Other threads
/// get theirs when they start (ymuxd links with --wrap=pthread_create). `version` goes into
/// every crash record; `core_directory`, if not NULL or empty, becomes the working directory
/// just before the core is dumped, for a core_pattern that names a relative file, and the core
/// size limit is raised to the hard limit. Returns 0, or -1 where this isn't supported.
int ymuxd_crash_log_install(const char *version, const char *core_directory);

/// The running binary's GNU build ID as hex, or "" without one. Valid after install.
const char *ymuxd_crash_log_build_id(void);

/// The core size limit (RLIMIT_CORE) in bytes, or -1 for no limit. Install raises it to the
/// hard limit when it's given a core directory.
long long ymuxd_crash_log_core_size_limit(void);

/// Whether the calling thread has an alternate signal stack big enough for the handler.
int ymuxd_crash_log_thread_has_alternate_stack(void);

/// For tests only (YMUXD_TEST_CRASH): crashes this process in the named way. Returns only if
/// `kind` is unknown. Kinds: "wild" (a load from an unmapped address), "null" (a store
/// through a null pointer), "bus" (SIGBUS: a load past the end of a truncated mapped file),
/// "pthread-overflow" (unbounded recursion on a new pthread), "overflow" (unbounded recursion
/// on the calling thread), "raise" (SIGSEGV sent to itself with tgkill).
void ymuxd_crash_log_test_crash(const char *kind);

#ifdef __cplusplus
}
#endif

#endif
