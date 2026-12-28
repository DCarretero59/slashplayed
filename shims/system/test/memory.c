// The "memory parts" lines (../spmemory.h) on the Mac: the line itself, and the two libspSystem writes at the
// client's start, from the real library and a made-up client whose code is prepared, copied in through an alias,
// and rewritten as the real one's is. Built against shims/system/build.sh macos's output:
//   shims/system/build.sh macos <dir> @executable_path/
//   clang -arch arm64 -O1 shims/system/test/memory.c <dir>/libspSystem.dylib <dir>/libspdl.dylib -o <dir>/memory
//   <dir>/memory    # exits 1 with a line on stdout on a failure
#include <dlfcn.h>
#include <mach-o/loader.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "../spmemory.h"

#define PAGE 0x4000
#define PAGES 3328  // 52 MB
#define FIRST 3000  // in the first range; the rest are the second's

static FILE *out;
#define CHECK(ok, ...) do { fprintf(out, __VA_ARGS__); fputs((ok) ? "\n" : ": FAIL\n", out); if (!(ok)) exit(1); } while (0)

void sp_set_client(const struct mach_header *h, intptr_t slide, const char *name, uintptr_t alias);

// As the shim writes it: run from Xcode, os_log puts each line in stderr once more, with a time before it.
#define OURS "\n[sp:System] memory parts"
static char log_text[65536];
static const char *read_log(int fd) {
    ssize_t n = pread(fd, log_text, sizeof log_text - 1, 0);
    log_text[n > 0 ? n : 0] = 0;
    return log_text;
}
static int count(const char *s, const char *what) {
    int n = 0;
    for (; (s = strstr(s, what)); s++) n++;
    return n;
}
// The lines come from another thread, which a busy Mac may run late: up to 20 s.
static int wait_for(int fd, const char *what) {
    for (int i = 0; i < 400 && !count(read_log(fd), what); i++) usleep(50000);
    return count(log_text, what);
}
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static int footprint(const char *line) { return atoi(strstr(line, "footprint ") + 10); }

int main(void) {
    alarm(60);
    out = fdopen(dup(1), "w");
    task_vm_info_data_t vm = {.phys_footprint = 4312ull << 20, .internal = 2400ull << 20, .compressed = 100ull << 20, .external = 300ull << 20,
                              .reusable = 7ull << 20, .ledger_tag_graphics_footprint = 1785ll << 20,
                              .ledger_tag_graphics_footprint_compressed = 5ll << 20, .ledger_purgeable_nonvolatile = -1};
    char line[320];
    spm_text(&vm, "", line, sizeof line);
    CHECK(!strcmp(line, "memory parts: footprint 4312 MB | graphics 1785 (compressed 5), internal 2400, compressed 100, "
                        "purgeable in use 0 | not in it: external 300, reusable 7"), "%s", line);
    memset(&vm, 0x7f, sizeof vm);
    spm_text(&vm, "client loaded (99999999 MB of code)", line, sizeof line);
    CHECK(strstr(line, "reusable 8") && strlen(line) < sizeof line - 1, "the widest figures fit, %zu bytes", strlen(line));
    CHECK(spm_read(&vm) && vm.phys_footprint && vm.internal, "task_info answers");

    char path[1024];
    snprintf(path, sizeof path, "%s/spmemory.XXXXXX", getenv("TMPDIR") ?: "/tmp");
    int fd = mkstemp(path);
    CHECK(fd >= 0 && dup2(fd, 2) == 2, "a log");
    unlink(path);

    // __TEXT, prepared as the helper does (a byte to each page before the alias is made), then copied in.
    size_t size = PAGES * PAGE;
    uint8_t *text = mmap(NULL, size, PROT_READ | PROT_EXEC, MAP_ANON | MAP_PRIVATE, -1, 0);
    for (size_t i = 0; i < size; i += PAGE) {
        char zero = 0;
        mach_vm_address_t p = (mach_vm_address_t)text + i;
        mach_vm_protect(mach_task_self(), p, PAGE, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
        mach_vm_write(mach_task_self(), p, (vm_offset_t)&zero, 1);
        mach_vm_protect(mach_task_self(), p, PAGE, 0, VM_PROT_READ | VM_PROT_EXECUTE);
    }
    vm_address_t w = 0;
    vm_prot_t cur, max;
    kern_return_t kr = vm_remap(mach_task_self(), &w, size, 0, VM_FLAGS_ANYWHERE, mach_task_self(), (vm_address_t)text, 0, &cur, &max,
                                VM_INHERIT_NONE);
    CHECK(!kr && !vm_protect(mach_task_self(), w, size, 0, VM_PROT_READ | VM_PROT_WRITE), "the alias");
    struct { struct mach_header_64 h; struct segment_command_64 s; } head = {
        {MH_MAGIC_64, CPU_TYPE_ARM64, 0, MH_EXECUTE, 1, sizeof head.s}, {LC_SEGMENT_64, sizeof head.s, "__TEXT", (uint64_t)text, size}};
    memcpy((void *)w, &head, sizeof head);
    sp_set_client((const void *)text, 0, "toy", w);
    CHECK(wait_for(fd, OURS ", client loaded (52 MB of code): footprint ") == 1, "the first line");
    int before = footprint(strstr(log_text, "memory parts, client loaded"));

    // The rewrite, in two ranges, through what the client gets from dlsym.
    int (*protect)(void *, size_t, int) = (int (*)(void *, size_t, int))dlsym(RTLD_DEFAULT, "mprotect");
    void *(*copy)(void *, const void *, size_t) = (void *(*)(void *, const void *, size_t))dlsym(RTLD_DEFAULT, "memcpy");
    CHECK((void *)protect != (void *)mprotect && (void *)copy != (void *)memcpy, "dlsym hands out the shim's");
    volatile uint8_t sum = 0;
    for (int part = 0; part < 2; part++) {
        size_t from = part ? FIRST : 1, to = part ? PAGES : FIRST;
        CHECK(!protect(text + from * PAGE, (to - from) * PAGE, PROT_READ | PROT_WRITE | PROT_EXEC), "range %d opened", part);
        static uint8_t page[PAGE];
        memset(page, part + 1, sizeof page);
        for (size_t i = from; i < to; i++) {
            copy(text + i * PAGE, page, PAGE);
            sum += text[i * PAGE];
        }
        if (!part) usleep(700000);  // longer than the wait for another range, while this one is open
        CHECK(!count(read_log(fd), "rewritten"), "nothing said while it's open");
        uint64_t t = now();
        CHECK(!protect(text + from * PAGE, (to - from) * PAGE, PROT_READ | PROT_EXEC), "range %d closed in %llu us", part, (now() - t) / 1000);
    }
    CHECK(wait_for(fd, OURS ", client's code rewritten: footprint ") == 1, "the second line, once");
    int after = footprint(strstr(log_text, "memory parts, client's code rewritten"));
    // Not the rewrite's mappings changed by the look at them: what's there is what was written.
    CHECK(text[PAGE] == 1 && text[size - 1] == 2, "the code is as written");
    fprintf(out, "footprint %d MB loaded, %d MB rewritten, for 52 MB of code\n", before, after);
    protect(text, PAGE, PROT_READ | PROT_WRITE);
    protect(text, PAGE, PROT_READ | PROT_EXEC);
    usleep(700000);
    CHECK(count(read_log(fd), OURS) == 2, "a later write says nothing more");
    for (char *l = strtok(log_text, "\n"); l; l = strtok(NULL, "\n"))
        if (!strncmp(l, &OURS[1], strlen(OURS) - 1)) {
            CHECK(!strstr(l, "0x") && !strchr(l, '/') && !strstr(l, "toy"), "no address, path, or name: %s", l);
            CHECK(!strstr(l, "stats: ") && !strstr(l, "lifecycle: ") && !strstr(l, "peak"), "nothing the summaries look for");
        }
    return 0;
}
