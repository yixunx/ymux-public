// ymuxd's crash log (#429); see include/CYmuxdCrashLog.h and docs/ymuxd.md, "Crash records".
//
// Everything the handler does is async-signal-safe: raw system calls (write, open, read,
// close, sigaction, tgkill, chdir, clock_gettime) and reads of memory it has
// checked is mapped. It allocates nothing and takes no lock. What needs allocation or locks
// (the binary's modules and build ID) is gathered by ymuxd_crash_log_install beforehand.
//
// An alternate signal stack belongs to one thread, and a thread whose stack overflowed can
// only run a handler on one: the kernel can't push the signal frame onto the full stack, so
// it kills the process silently. ymuxd links with --wrap=pthread_create, so every thread
// created through pthread_create (libdispatch's workers, Swift concurrency, Foundation's
// Thread, in the static build all of them) starts in thread_start below, which gives it one.

#include "CYmuxdCrashLog.h"

#if defined(__linux__)

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <link.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

// MARK: alternate signal stacks

// The handler's own use is a few KiB (its buffers are static); the rest is for the kernel's
// signal frame, which on arm64 with SVE or x86_64 with AVX-512 state is several KiB.
#define ALT_STACK_SIZE (64 * 1024)

static size_t page_size(void) {
    long size = sysconf(_SC_PAGESIZE);
    return size > 0 ? (size_t)size : 4096;
}

/// Maps an alternate signal stack with a guard page below it and makes it the calling
/// thread's. Returns the mapping (to unmap at thread exit), or NULL.
static void *install_alternate_stack(void) {
    stack_t current;
    if (sigaltstack(NULL, &current) == 0 && !(current.ss_flags & SS_DISABLE) && current.ss_size >= ALT_STACK_SIZE) return NULL;
    size_t guard = page_size();
    char *base = mmap(NULL, guard + ALT_STACK_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (base == MAP_FAILED) return NULL;
    mprotect(base, guard, PROT_NONE);
    stack_t stack = { .ss_sp = base + guard, .ss_size = ALT_STACK_SIZE, .ss_flags = 0 };
    if (sigaltstack(&stack, NULL) != 0) { munmap(base, guard + ALT_STACK_SIZE); return NULL; }
    return base;
}

static pthread_key_t alternate_stack_key;
static pthread_once_t alternate_stack_key_once = PTHREAD_ONCE_INIT;

/// At thread exit: stop using the alternate stack, then unmap it.
static void release_alternate_stack(void *base) {
    stack_t off = { .ss_sp = NULL, .ss_size = 0, .ss_flags = SS_DISABLE };
    sigaltstack(&off, NULL);
    munmap(base, page_size() + ALT_STACK_SIZE);
}
static void make_alternate_stack_key(void) { pthread_key_create(&alternate_stack_key, release_alternate_stack); }

struct thread_start_args { void *(*start)(void *); void *argument; };

static void *thread_start(void *raw) {
    struct thread_start_args args = *(struct thread_start_args *)raw;
    free(raw);
    void *stack = install_alternate_stack();
    if (stack) pthread_setspecific(alternate_stack_key, stack);
    return args.start(args.argument);
}

int __real_pthread_create(pthread_t *thread, const pthread_attr_t *attributes, void *(*start)(void *), void *argument);

/// Every pthread_create in ymuxd (see the top of this file).
int __wrap_pthread_create(pthread_t *thread, const pthread_attr_t *attributes, void *(*start)(void *), void *argument) {
    pthread_once(&alternate_stack_key_once, make_alternate_stack_key);
    struct thread_start_args *args = malloc(sizeof *args);
    if (!args) return __real_pthread_create(thread, attributes, start, argument);
    args->start = start; args->argument = argument;
    int status = __real_pthread_create(thread, attributes, thread_start, args);
    if (status != 0) free(args);
    return status;
}

int ymuxd_crash_log_thread_has_alternate_stack(void) {
    stack_t current;
    return sigaltstack(NULL, &current) == 0 && !(current.ss_flags & SS_DISABLE) && current.ss_size >= ALT_STACK_SIZE;
}

// MARK: what install gathers

#define MAX_MODULES 32
struct module { uintptr_t bias, low, high; char name[96]; };
static struct module modules[MAX_MODULES];
static int module_count;
static char build_id[65];
static char executable[256];
static char version_text[96];
static char core_directory[256];
static int crash_signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE, SIGABRT };
#define CRASH_SIGNAL_COUNT ((int)(sizeof crash_signals / sizeof crash_signals[0]))

static void copy_text(char *to, size_t size, const char *from) {
    size_t i = 0;
    for (; from && from[i] && i + 1 < size; i++) to[i] = from[i];
    to[i] = 0;
}

static const char *base_name(const char *path) {
    const char *name = path;
    for (const char *p = path; *p; p++) if (*p == '/') name = p + 1;
    return name;
}

static void hex_bytes(char *to, size_t size, const unsigned char *bytes, size_t count) {
    static const char digits[] = "0123456789abcdef";
    size_t n = 0;
    for (size_t i = 0; i < count && n + 2 < size; i++) { to[n++] = digits[bytes[i] >> 4]; to[n++] = digits[bytes[i] & 15]; }
    to[n] = 0;
}

static int add_module(struct dl_phdr_info *info, size_t size, void *context) {
    (void)size; (void)context;
    if (module_count >= MAX_MODULES) return 1;
    struct module *module = &modules[module_count];
    int main_binary = module_count == 0;
    module->bias = info->dlpi_addr; module->low = UINTPTR_MAX; module->high = 0;
    for (int i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *header = &info->dlpi_phdr[i];
        if (header->p_type == PT_LOAD && (header->p_flags & PF_X)) {
            uintptr_t low = info->dlpi_addr + header->p_vaddr, high = low + header->p_memsz;
            if (low < module->low) module->low = low;
            if (high > module->high) module->high = high;
        }
        // The main binary's build ID ties a crash record to the unstripped build that symbolizes it.
        if (main_binary && header->p_type == PT_NOTE && !build_id[0]) {
            const char *note = (const char *)(info->dlpi_addr + header->p_vaddr), *end = note + header->p_memsz;
            while (note + sizeof(ElfW(Nhdr)) <= end) {
                const ElfW(Nhdr) *nh = (const ElfW(Nhdr) *)note;
                const char *name = note + sizeof *nh, *desc = name + ((nh->n_namesz + 3) & ~3u);
                if (desc + nh->n_descsz > end) break;
                if (nh->n_type == NT_GNU_BUILD_ID && nh->n_namesz == 4 && memcmp(name, "GNU", 4) == 0) {
                    hex_bytes(build_id, sizeof build_id, (const unsigned char *)desc, nh->n_descsz);
                    break;
                }
                note = desc + ((nh->n_descsz + 3) & ~3u);
            }
        }
    }
    if (module->high == 0) return 0;  // nothing executable (the vDSO's data, say)
    copy_text(module->name, sizeof module->name, main_binary ? base_name(executable) : base_name(info->dlpi_name ? info->dlpi_name : "?"));
    if (!module->name[0]) copy_text(module->name, sizeof module->name, "?");
    module_count++;
    return 0;
}

static void crash_handler(int number, siginfo_t *info, void *context);

int ymuxd_crash_log_install(const char *version, const char *core_dir) {
    copy_text(version_text, sizeof version_text, version);
    copy_text(core_directory, sizeof core_directory, core_dir);
    // As big a core as the hard limit allows, when there's somewhere to put it.
    struct rlimit limit;
    if (core_directory[0] && getrlimit(RLIMIT_CORE, &limit) == 0) { limit.rlim_cur = limit.rlim_max; setrlimit(RLIMIT_CORE, &limit); }
    ssize_t length = readlink("/proc/self/exe", executable, sizeof executable - 1);
    executable[length > 0 ? length : 0] = 0;
    if (!executable[0]) copy_text(executable, sizeof executable, "ymuxd");
    module_count = 0;
    dl_iterate_phdr(add_module, NULL);
    pthread_once(&alternate_stack_key_once, make_alternate_stack_key);
    void *stack = install_alternate_stack();
    if (stack) pthread_setspecific(alternate_stack_key, stack);
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_sigaction = crash_handler;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&action.sa_mask);
    for (int i = 0; i < CRASH_SIGNAL_COUNT; i++) sigaddset(&action.sa_mask, crash_signals[i]);
    for (int i = 0; i < CRASH_SIGNAL_COUNT; i++) sigaction(crash_signals[i], &action, NULL);
    return 0;
}

const char *ymuxd_crash_log_build_id(void) { return build_id; }

long long ymuxd_crash_log_core_size_limit(void) {
    struct rlimit limit;
    if (getrlimit(RLIMIT_CORE, &limit) != 0 || limit.rlim_cur == RLIM_INFINITY) return -1;
    return (long long)limit.rlim_cur;
}

// MARK: writing lines with write(2)

struct line { char text[1024]; size_t length; };
static int crash_tid;

static void put(struct line *line, const char *text) {
    while (*text && line->length < sizeof line->text - 2) line->text[line->length++] = *text++;
}
static void put_unsigned(struct line *line, uint64_t value) {
    char digits[24]; int n = 0;
    do { digits[n++] = (char)('0' + value % 10); value /= 10; } while (value);
    while (n && line->length < sizeof line->text - 2) line->text[line->length++] = digits[--n];
}
static void put_signed(struct line *line, int64_t value) {
    if (value < 0) { put(line, "-"); put_unsigned(line, (uint64_t)(-(value + 1)) + 1); } else put_unsigned(line, (uint64_t)value);
}
static void put_hex(struct line *line, uint64_t value, int width) {
    static const char digits[] = "0123456789abcdef";
    char text[17]; int n = 0;
    do { text[n++] = digits[value & 15]; value >>= 4; } while (value);
    while (n < width) text[n++] = '0';
    put(line, "0x");
    while (n && line->length < sizeof line->text - 2) line->text[line->length++] = text[--n];
}
static void put_two(struct line *line, unsigned value) {
    char text[3] = { (char)('0' + value / 10 % 10), (char)('0' + value % 10), 0 };
    put(line, text);
}
/// "yyyy-mm-ddThh:mm:ssZ ymuxd[pid] crash: ", like the rest of the log.
static void begin(struct line *line) {
    line->length = 0;
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    int64_t seconds = now.tv_sec, days = seconds / 86400, rest = seconds % 86400;
    if (rest < 0) { rest += 86400; days -= 1; }
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    int64_t z = days + 719468, era = (z >= 0 ? z : z - 146096) / 146097;
    unsigned doe = (unsigned)(z - era * 146097), yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    unsigned doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153;
    unsigned day = doy - (153 * mp + 2) / 5 + 1, month = mp < 10 ? mp + 3 : mp - 9;
    int64_t year = (int64_t)yoe + era * 400 + (month <= 2);
    put_unsigned(line, (uint64_t)year); put(line, "-"); put_two(line, month); put(line, "-"); put_two(line, day);
    put(line, "T"); put_two(line, (unsigned)(rest / 3600)); put(line, ":"); put_two(line, (unsigned)(rest / 60 % 60));
    put(line, ":"); put_two(line, (unsigned)(rest % 60)); put(line, "Z ymuxd[");
    put_unsigned(line, (uint64_t)getpid()); put(line, "] crash: ");
}
static void finish(struct line *line) {
    line->text[line->length++] = '\n';
    size_t done = 0;
    while (done < line->length) {
        ssize_t n = write(STDERR_FILENO, line->text + done, line->length - done);
        if (n > 0) done += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else break;
    }
    line->length = 0;
}

// MARK: memory map

#define MAX_MAPPINGS 4096
struct mapping { uintptr_t low, high; char permissions[5]; char name[48]; };
static struct mapping mappings[MAX_MAPPINGS];
static int mapping_count;
static char read_buffer[4096];

static int hex_value(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}
/// One line of /proc/self/maps: "low-high perms offset dev inode   name".
static void parse_mapping(const char *text, size_t length) {
    if (mapping_count >= MAX_MAPPINGS) return;
    struct mapping *m = &mappings[mapping_count];
    size_t i = 0; uintptr_t value = 0; int digit;
    while (i < length && (digit = hex_value(text[i])) >= 0) { value = value * 16 + (uintptr_t)digit; i++; }
    if (i >= length || text[i] != '-') return;
    m->low = value; value = 0; i++;
    while (i < length && (digit = hex_value(text[i])) >= 0) { value = value * 16 + (uintptr_t)digit; i++; }
    m->high = value;
    if (i + 5 > length || text[i] != ' ') return;
    memcpy(m->permissions, text + i + 1, 4); m->permissions[4] = 0;
    // The name is the sixth field, after perms, offset, dev and inode; keep its end, the most
    // telling part of a long path.
    int field = 0; i += 1;
    while (i < length && field < 4) {
        while (i < length && text[i] != ' ') i++;
        while (i < length && text[i] == ' ') i++;
        field++;
    }
    size_t start = i, count = length - start;
    if (count >= sizeof m->name) { start = length - (sizeof m->name - 1); count = sizeof m->name - 1; }
    memcpy(m->name, text + start, count); m->name[count] = 0;
    mapping_count++;
}
static void read_mappings(void) {
    mapping_count = 0;
    int fd = open("/proc/self/maps", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    static char line[512]; size_t used = 0;
    for (;;) {
        ssize_t n = read(fd, read_buffer, sizeof read_buffer);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        for (ssize_t i = 0; i < n; i++) {
            if (read_buffer[i] == '\n') { parse_mapping(line, used); used = 0; }
            else if (used < sizeof line) line[used++] = read_buffer[i];
        }
    }
    if (used) parse_mapping(line, used);
    close(fd);
}
static int mapping_at(uintptr_t address) {
    for (int i = 0; i < mapping_count; i++) if (address >= mappings[i].low && address < mappings[i].high) return i;
    return -1;
}
static int readable(int index) { return index >= 0 && mappings[index].permissions[0] == 'r'; }
static int inaccessible(int index) { return index >= 0 && mappings[index].permissions[0] == '-' && mappings[index].permissions[1] == '-' && mappings[index].permissions[2] == '-'; }
static void put_mapping(struct line *line, int index) {
    put_hex(line, mappings[index].low, 0); put(line, "-"); put_hex(line, mappings[index].high, 0);
    put(line, " "); put(line, mappings[index].permissions);
    if (mappings[index].name[0]) { put(line, " "); put(line, mappings[index].name); }
}

// MARK: the record

static const char *signal_name(int number) {
    switch (number) {
    case SIGSEGV: return "SIGSEGV"; case SIGBUS: return "SIGBUS"; case SIGILL: return "SIGILL";
    case SIGTRAP: return "SIGTRAP"; case SIGFPE: return "SIGFPE"; case SIGABRT: return "SIGABRT";
    default: return "signal";
    }
}
static const char *code_name(int number, int code) {
    switch (code) {
    case SI_USER: return "SI_USER, sent by kill"; case SI_TKILL: return "SI_TKILL, sent by tgkill or raise";
    case SI_QUEUE: return "SI_QUEUE"; case SI_KERNEL: return "SI_KERNEL";
    }
    if (number == SIGSEGV) switch (code) { case SEGV_MAPERR: return "SEGV_MAPERR, address not mapped"; case SEGV_ACCERR: return "SEGV_ACCERR, no permission for this access"; }
    if (number == SIGBUS) switch (code) { case BUS_ADRALN: return "BUS_ADRALN"; case BUS_ADRERR: return "BUS_ADRERR, past the end of a mapped file or no such physical address"; case BUS_OBJERR: return "BUS_OBJERR"; }
    if (number == SIGILL) switch (code) { case ILL_ILLOPC: return "ILL_ILLOPC"; case ILL_ILLOPN: return "ILL_ILLOPN"; case ILL_PRVOPC: return "ILL_PRVOPC"; }
    if (number == SIGTRAP) switch (code) { case TRAP_BRKPT: return "TRAP_BRKPT"; case TRAP_TRACE: return "TRAP_TRACE"; }
    if (number == SIGFPE) switch (code) { case FPE_INTDIV: return "FPE_INTDIV"; case FPE_INTOVF: return "FPE_INTOVF"; }
    return "";
}

struct registers { uintptr_t pc, sp, fp, link; };
static struct registers registers_of(void *context) {
    ucontext_t *uc = context;
    struct registers r = { 0, 0, 0, 0 };
#if defined(__aarch64__)
    r.pc = uc->uc_mcontext.pc; r.sp = uc->uc_mcontext.sp; r.fp = uc->uc_mcontext.regs[29]; r.link = uc->uc_mcontext.regs[30];
#elif defined(__x86_64__)
    r.pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP]; r.sp = (uintptr_t)uc->uc_mcontext.gregs[REG_RSP]; r.fp = (uintptr_t)uc->uc_mcontext.gregs[REG_RBP];
#else
    (void)uc;
#endif
    return r;
}

static void put_frame(struct line *line, uint64_t index, uintptr_t pc, const char *note) {
    put(line, "  #"); put_unsigned(line, index); put(line, " "); put_hex(line, pc, 16);
    for (int i = 0; i < module_count; i++) {
        if (pc >= modules[i].low && pc < modules[i].high) {
            put(line, " "); put(line, modules[i].name); put(line, "+"); put_hex(line, pc - modules[i].bias, 0);
            if (note) { put(line, " "); put(line, note); }
            return;
        }
    }
    int index_in_map = mapping_at(pc);
    if (index_in_map >= 0 && mappings[index_in_map].name[0]) { put(line, " in "); put(line, mappings[index_in_map].name); }
    else put(line, " (no module)");
    if (note) { put(line, " "); put(line, note); }
}

/// The thread's stack: the readable mapping that holds `sp`, or, when `sp` is already past
/// its end, the one just above it: a thread's guard page, or the unmapped gap below the main
/// thread's [stack], which the kernel couldn't grow any further (RLIMIT_STACK).
static int stack_mapping(uintptr_t sp) {
    int index = mapping_at(sp);
    if (readable(index)) return index;
    if (inaccessible(index)) {
        int above = mapping_at(mappings[index].high);
        if (readable(above)) return above;
    }
    if (index < 0) {
        int above = -1;
        for (int i = 0; i < mapping_count; i++)
            if (mappings[i].low > sp && (above < 0 || mappings[i].low < mappings[above].low)) above = i;
        if (above >= 0 && strcmp(mappings[above].name, "[stack]") == 0 && mappings[above].low - sp <= 1024 * 1024) return above;
    }
    return -1;
}

/// Says whether the fault was a stack overflow: an address in the inaccessible page(s)
/// right below the faulting thread's stack, or in the unmapped gap below a stack that grows
/// down ([stack], the main thread's). Also names what else is at the address.
static void classify(struct line *line, int number, int code, uintptr_t address, struct registers r, int stack) {
    // A signal that was sent (kill, tgkill) has no fault address.
    if ((number != SIGSEGV && number != SIGBUS) || code <= 0) return;
    begin(line); put(line, "where: ");
    int at = mapping_at(address);
    if (stack >= 0) {
        uintptr_t low = mappings[stack].low;
        int below = mapping_at(low - 1);
        int is_main_stack = strcmp(mappings[stack].name, "[stack]") == 0;
        if (address < low && ((inaccessible(below) && address >= mappings[below].low) || (is_main_stack && at < 0 && low - address <= 1024 * 1024))) {
            put(line, "STACK OVERFLOW: the address is "); put_unsigned(line, low - address);
            put(line, " bytes below this thread's stack ");
            put_mapping(line, stack); put(line, " ("); put_unsigned(line, (mappings[stack].high - low) / 1024); put(line, " KiB)");
            if (below >= 0) { put(line, ", in its guard "); put_mapping(line, below); }
            else put(line, ", in the gap below the main thread's stack");
            put(line, "; sp is ");
            if (r.sp >= address) { put_unsigned(line, r.sp - address); put(line, " bytes above the address"); }
            else { put_unsigned(line, address - r.sp); put(line, " bytes below the address"); }
            finish(line);
            return;
        }
    }
    put(line, "not a stack overflow: ");
    if (at < 0) {
        put(line, "the address is in no mapping");
        if (address < (uintptr_t)page_size() * 16) put(line, " (near null)");
    } else {
        put(line, "the address is in "); put_mapping(line, at);
        if (inaccessible(at)) {
            int above = mapping_at(mappings[at].high);
            if (readable(above)) { put(line, ", the guard below "); put_mapping(line, above); put(line, " (another thread's stack?)"); }
        }
    }
    if (stack >= 0) { put(line, "; this thread's stack is "); put_mapping(line, stack); }
    finish(line);
}

#define FIRST_FRAMES 64
#define LAST_FRAMES 32
static uintptr_t last_frames[LAST_FRAMES];

/// The return addresses on the frame-pointer chain from `fp` up, staying in the thread's stack
/// mapping: each frame record is { caller's fp, return address } and each caller's is higher.
static void backtrace_from(struct line *line, struct registers r, int stack) {
    uint64_t index = 0;
    begin(line); put_frame(line, index++, r.pc, "(pc)"); finish(line);
    if (stack < 0) {
        begin(line); put(line, "  (no frames past pc: sp isn't in a readable mapping)"); finish(line);
        return;
    }
    uintptr_t low = mappings[stack].low, high = mappings[stack].high;
    uintptr_t fp = r.fp;
    int fp_ok = fp >= low && fp + 2 * sizeof(uintptr_t) <= high && (fp & (sizeof(uintptr_t) - 1)) == 0;
    uintptr_t first_saved = fp_ok ? ((uintptr_t *)fp)[1] : 0;
#if defined(__aarch64__)
    // A leaf function, or one stopped in its prologue, hasn't saved lr: it's its caller.
    if (r.link && r.link != first_saved) { begin(line); put_frame(line, index++, r.link, "(lr)"); finish(line); }
#elif defined(__x86_64__)
    // The same for x86_64, from the top of the stack: a guess, as anything could be there.
    if (r.sp >= low && r.sp + sizeof(uintptr_t) <= high) {
        uintptr_t top = *(uintptr_t *)r.sp;
        for (int i = 0; i < module_count && top != first_saved; i++)
            if (top >= modules[i].low && top < modules[i].high) { begin(line); put_frame(line, index++, top, "(top of stack, may be stale)"); finish(line); break; }
    }
#endif
    if (!fp_ok) {
        begin(line); put(line, "  (no more frames: fp "); put_hex(line, fp, 0); put(line, " isn't in this thread's stack)"); finish(line);
        return;
    }
    uint64_t walked = 0;
    for (uint64_t steps = 0; steps < 4000000; steps++) {
        uintptr_t next = ((uintptr_t *)fp)[0], pc = ((uintptr_t *)fp)[1];
        if (!pc) break;
        if (walked < FIRST_FRAMES) { begin(line); put_frame(line, index, pc, NULL); finish(line); }
        else last_frames[walked % LAST_FRAMES] = pc;
        index++; walked++;
        if (next <= fp || next + 2 * sizeof(uintptr_t) > high || (next & (sizeof(uintptr_t) - 1))) break;
        fp = next;
    }
    if (walked > FIRST_FRAMES) {
        uint64_t kept = walked - FIRST_FRAMES < LAST_FRAMES ? walked - FIRST_FRAMES : LAST_FRAMES;
        uint64_t skipped = walked - FIRST_FRAMES - kept;
        if (skipped) { begin(line); put(line, "  ... "); put_unsigned(line, skipped); put(line, " frames not shown ..."); finish(line); }
        for (uint64_t k = walked - kept; k < walked; k++) {
            begin(line); put_frame(line, index - walked + k, last_frames[k % LAST_FRAMES], NULL); finish(line);
        }
    }
    begin(line); put(line, "  ("); put_unsigned(line, index); put(line, " frames)"); finish(line);
}

static atomic_int crashing;

static void crash_handler(int number, siginfo_t *info, void *context) {
    int saved_errno = errno;
    int tid = (int)syscall(SYS_gettid);
    int expected = 0;
    if (!atomic_compare_exchange_strong(&crashing, &expected, tid)) {
        // Another thread is writing its record; give it time to end the process.
        if (expected != tid) for (int i = 0; i < 100; i++) { struct timespec wait = { 0, 50 * 1000 * 1000 }; nanosleep(&wait, NULL); }
    } else {
        crash_tid = tid;
        static struct line line;
        struct registers r = registers_of(context);
        uintptr_t address = (uintptr_t)info->si_addr;
        read_mappings();
        int stack = stack_mapping(r.sp);

        begin(&line); put(&line, signal_name(number)); put(&line, " (signal "); put_unsigned(&line, (uint64_t)number);
        put(&line, "), si_code "); put_signed(&line, info->si_code);
        const char *code = code_name(number, info->si_code);
        if (*code) { put(&line, " ("); put(&line, code); put(&line, ")"); }
        if (info->si_code <= 0) { put(&line, " from pid "); put_unsigned(&line, (uint64_t)info->si_pid); }
        if ((number == SIGSEGV || number == SIGBUS) && info->si_code > 0) { put(&line, ", fault address "); put_hex(&line, address, 0); }
        finish(&line);

        begin(&line); put(&line, "thread "); put_unsigned(&line, (uint64_t)tid);
        if (tid == getpid()) put(&line, " (main)");
        char path[64] = "/proc/self/task/";
        struct line number_text = { .length = 0 }; put_unsigned(&number_text, (uint64_t)tid); number_text.text[number_text.length] = 0;
        size_t used = strlen(path); for (size_t i = 0; number_text.text[i] && used < sizeof path - 8; i++) path[used++] = number_text.text[i];
        memcpy(path + used, "/comm", 6);
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd >= 0) {
            char name[32]; ssize_t n = read(fd, name, sizeof name - 1); close(fd);
            if (n > 0) { if (name[n - 1] == '\n') n--; name[n] = 0; put(&line, " \""); put(&line, name); put(&line, "\""); }
        }
        put(&line, ", ymuxd "); put(&line, version_text);
        put(&line, ", binary "); put(&line, executable);
        if (build_id[0]) { put(&line, " build-id "); put(&line, build_id); }
        if (module_count) { put(&line, " loaded at bias "); put_hex(&line, modules[0].bias, 0); }
        finish(&line);

        begin(&line); put(&line, "registers: pc "); put_hex(&line, r.pc, 0); put(&line, " sp "); put_hex(&line, r.sp, 0);
        put(&line, " fp "); put_hex(&line, r.fp, 0);
#if defined(__aarch64__)
        put(&line, " lr "); put_hex(&line, r.link, 0);
#endif
        finish(&line);
        classify(&line, number, info->si_code, address, r, stack);
        begin(&line); put(&line, "backtrace (return addresses; symbolize the hex after \"+\" with the unstripped binary, see docs/ymuxd.md):"); finish(&line);
        backtrace_from(&line, r, stack);

        // For a core_pattern that names a file, which the kernel writes in the working directory.
        if (core_directory[0] && chdir(core_directory) != 0) { begin(&line); put(&line, "can't change to YMUXD_CORE_DIR"); finish(&line); }
        begin(&line); put(&line, "end of record; "); put(&line, signal_name(number)); put(&line, " goes on to end the process"); finish(&line);
    }
    // The default action, which ends the process (with a core where the system keeps one).
    struct sigaction fallback;
    memset(&fallback, 0, sizeof fallback);
    fallback.sa_handler = SIG_DFL;
    sigemptyset(&fallback.sa_mask);
    sigaction(number, &fallback, NULL);
    // Sent again to this thread, where it's blocked until the handler returns: then it ends the
    // process with the registers of the crash. (Returning alone would do for a fault, which
    // happens again, but not for a signal that was sent, or for x86_64's int3, which is past.)
    syscall(SYS_tgkill, getpid(), tid, number);
    errno = saved_errno;
}

// MARK: test crashes

int ymuxd_crash_log_recurse(volatile char *caller, int depth);
__attribute__((noinline)) int ymuxd_crash_log_recurse(volatile char *caller, int depth) {
    volatile char frame[512];
    frame[0] = (char)depth;
    frame[511] = caller ? caller[0] : 0;
    if (depth < 0) return 0;
    return ymuxd_crash_log_recurse(frame, depth + 1) + frame[1];
}
static void *recurse_on_thread(void *unused) { (void)unused; ymuxd_crash_log_recurse(NULL, 0); return NULL; }

void ymuxd_crash_log_test_crash(const char *kind) {
    if (strcmp(kind, "wild") == 0) {
        volatile char *wild = (volatile char *)(uintptr_t)0x7eadbeef0000ull;
        (void)*wild;
    } else if (strcmp(kind, "null") == 0) {
        volatile int *null = (volatile int *)(uintptr_t)0x10;
        *null = 1;
    } else if (strcmp(kind, "bus") == 0) {
        const char *folder = getenv("TMPDIR");
        char path[512] = { 0 };
        copy_text(path, sizeof path - 32, folder && *folder ? folder : "/tmp");
        strcat(path, "/ymuxd-test-bus-XXXXXX");
        int fd = mkstemp(path);
        if (fd < 0) return;
        size_t size = page_size() * 2;
        if (ftruncate(fd, (off_t)size) != 0) return;
        volatile char *mapped = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
        if (mapped == MAP_FAILED) return;
        if (ftruncate(fd, 0) != 0) return;
        unlink(path);
        (void)mapped[page_size()];
    } else if (strcmp(kind, "pthread-overflow") == 0) {
        pthread_t thread;
        if (pthread_create(&thread, NULL, recurse_on_thread, NULL) == 0) pthread_join(thread, NULL);
    } else if (strcmp(kind, "overflow") == 0) {
        ymuxd_crash_log_recurse(NULL, 0);
    } else if (strcmp(kind, "raise") == 0) {
        syscall(SYS_tgkill, getpid(), (int)syscall(SYS_gettid), SIGSEGV);
    }
}

#else

int ymuxd_crash_log_install(const char *version, const char *core_directory) { (void)version; (void)core_directory; return -1; }
const char *ymuxd_crash_log_build_id(void) { return ""; }
long long ymuxd_crash_log_core_size_limit(void) { return -1; }
int ymuxd_crash_log_thread_has_alternate_stack(void) { return 0; }
void ymuxd_crash_log_test_crash(const char *kind) { (void)kind; }

#endif
