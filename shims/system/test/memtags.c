// SP_MEMORY_TAGS (../spmemtags.h) on the Mac, with memory of known kinds and sizes. Built and run by MemoryPartsTests:
//   clang -arch arm64 -O1 shims/system/test/memtags.c -o memtags && ./memtags    # exits 1 with a line on a failure
#include <pthread.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include "../spmemtags.h"

#define CHECK(ok, ...) do { bool good = (ok); printf(__VA_ARGS__); puts(good ? "" : ": FAIL"); if (!good) exit(1); } while (0)
#define MB (1ul << 20)

static char said[65536];
static void say(const char *line) { strlcat(said, line, sizeof said); strlcat(said, "\n", sizeof said); }
static int count(const char *what) {
    int n = 0;
    for (const char *s = said; (s = strstr(s, what)); s++) n++;
    return n;
}
static volatile char *map(size_t mb, int tag, int prot) {
    char *p = mmap(NULL, mb * MB, prot, MAP_ANON | MAP_PRIVATE, VM_MAKE_TAG(tag), 0);
    if (p == MAP_FAILED) CHECK(false, "mmap");
    return p;
}
// What's written to, wherever it is: macOS compresses some of it as soon as it's short of memory, which no longer counts as dirty.
static uint64_t written(const spt_look *l, int tag) { return l->tag[tag].dirty + l->tag[tag].compressed; }
static void touch(volatile char *p, size_t mb) { for (size_t i = 0; i < mb * MB; i += 4096) p[i] = 1; }

static _Atomic bool stop;
static void *churn(void *unused) {
    while (!stop) {
        volatile char *p = map(8, 242, PROT_READ | PROT_WRITE);
        touch(p, 8);
        munmap((void *)p, 8 * MB);
    }
    return unused;
}

static bool always(void) { return true; }
static int looks_left;  // the app leaves after that many
static bool leaving(void) { return looks_left-- > 0; }

int main(void) {
    alarm(50);
    // Off: the regular line and nothing else.
    unsetenv("SP_MEMORY_TAGS");
    pid_t child = fork();
    if (!child) {
        spm_window(1, true, always, say);
        spm_window(2, true, always, say);
        _exit(count("memory parts: ") == 2 && !count("memory tags"));
    }
    int status;
    waitpid(child, &status, 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status), "off by default");

    static spt_look before, after;
    spt_take(&before, 20, always);
    volatile char *half = map(200, 240, PROT_READ | PROT_WRITE);
    touch(half, 120);                       // 120 MB of 200 written
    map(300, 241, PROT_NONE);               // reserved only
    char *block = malloc(64 * MB);          // malloc's own tag
    touch(block, 64);
    volatile char *plain = map(32, 0, PROT_READ | PROT_WRITE);  // as the client's own mmap: no tag
    touch(plain, 32);
    spt_take(&after, 20, always);
#define GREW(t) ((long long)(written(&after, t) - written(&before, t)))
    CHECK(spt_mb(written(&after, 240)) == 120 && after.tag[240].mapped == 200 * MB, "a tag: %llu MB written of 200", spt_mb(written(&after, 240)));
    CHECK(after.tag[241].mapped == 300 * MB && !after.tag[241].resident, "reserved, and nothing in it");
    long long mallocs = 0;
    for (int t = VM_MEMORY_MALLOC; t <= VM_MEMORY_MALLOC_MEDIUM; t++) mallocs += GREW(t);
    CHECK(llabs(mallocs * (long long)vm_kernel_page_size / (long long)MB - 64) <= 2, "malloc's: %lld MB", mallocs * (long long)vm_kernel_page_size / (long long)MB);
    long long untagged = GREW(0) * (long long)vm_kernel_page_size / (long long)MB;
    CHECK(llabs(untagged - 32) <= 2, "untagged: %lld MB", untagged);
    CHECK(!after.cut, "the whole of it");
    CHECK(!madvise((void *)half, 40 * MB, MADV_FREE_REUSABLE), "madvise");
    spt_take(&after, 20, always);
    CHECK(spt_mb(written(&after, 240)) == 80, "less what's freed: %llu MB", spt_mb(written(&after, 240)));
    spt_take(&after, 0, always);
    CHECK(after.cut, "stopped when it takes too long");

    // Once, that long after the first frame and in play, with another thread mapping and unmapping meanwhile.
    pthread_t t;
    pthread_create(&t, NULL, churn, NULL);
    setenv("SP_MEMORY_TAGS", "2,malloc", 1);
    spm_window(0, true, always, say);
    sleep(3);
    spm_window(0, true, always, say);
    CHECK(!count("memory tags"), "not before a frame");
    int lines = count("\n");
    spm_window(1, false, NULL, say);  // the first frame, in a short window: its time counts from here
    CHECK(count("\n") == lines, "a short window has no line");
    spm_window(1, true, always, say);
    CHECK(!count("memory tags"), "nor at the first");
    sleep(2);
    spm_window(50, false, NULL, say);
    spm_window(60, true, NULL, say);
    CHECK(!count("memory tags"), "due, but not in play");
    for (looks_left = 0; looks_left < 40; ) {  // leaving at its start, and further on
        int n = looks_left;
        spm_window(70, true, leaving, say);
        CHECK(!count("memory tags"), "the app left after %d rests", n);
        looks_left = n + 20;
    }
    pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);  // as the stats' thread is
    spm_window(100, true, always, say);
    CHECK(qos_class_self() == QOS_CLASS_BACKGROUND, "in the background again");
    CHECK(count("s after the first frame, all: ") == 1 && count("memory tags: tag 240: dirty ") == 1 && count(", mapped 200 MB, ") == 1,
          "then the tags");
    CHECK(count("memory tags: malloc has ") == 1, "and malloc's");
    lines = count("\n");
    spm_window(200, true, always, say);
    stop = true;
    pthread_join(t, NULL);
    CHECK(count("\n") == lines + 1, "once");
    fputs(said, stdout);
    CHECK(!count("0x") && !count("/") && !count("stats: ") && !count("lifecycle: ") && !count("peak"),
          "no address or path, and nothing the summaries look for");
    return 0;
}
