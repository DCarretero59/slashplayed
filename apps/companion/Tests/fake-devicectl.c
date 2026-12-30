// devicectl for PlayTests: devices that are folders beside this file, and a log of what was asked.
//
// <udid>/data is a device's data container, <udid>/app its app's install number (none: not installed), and
// <udid>/pid a running client. calls.log has a line per call, ended.log one per finished call. hook-<n> is a
// shell script run before the nth call since calls.log was emptied (something changing on the device
// meanwhile). `short` is "<call> <last call> <what>": those listings succeed with files missing, `what` being
// "none" (no list at all), "empty", or how the paths left out begin. `fault` is "<first> <last> <text>": those calls fail with that text. `strange` is
// what's wrong with the files copied to Documents/Data/, by themselves or in a folder, which succeed all the same, or that
// "loses the delete list" sent, or its "lines" (an empty one arrives), or that a listing "doesn't list empty files" (several of
// these: with ", " between them). `latency` is the least
// seconds a call takes. `folder` is what goes wrong with a folder copied to a device: "nested" (it lands in the
// destination under its own name), "lose <prefix>" and "cut <prefix>" (files so named don't arrive, or arrive a byte
// short, with no error), "corrupt <prefix>" (they arrive with their size and date, but not their bytes), "stop <n> <text>"
// (once: the copy fails with that text after n files, the next cut short; "stop-corrupt": the next corrupt), or
// "clear [<text>]" (what the destination had is deleted first, and with a text the copy then fails with it).
// `room` is how many bytes of Documents/ the device has room for: a copy past that leaves its file short and fails.
// `kill` is "<when> <n> <call>": the companion (this process's parent) is killed at the nth such call, "before" it does
// anything, "during" it (a folder's: after 4 files, the next its whole size but not its bytes), or "after" its answer.
// `temp_error` is how every call for a temporary domain fails, and `unicode_form` (NFC or NFD) how a listing spells names.
//
// A folder copied to a device is assumed to work as `devicectl device copy to --help` and seed.sh have it: its files
// land in the destination, beside what's there, dates kept, ones of the same size and date skipped.
//
// In C because the tests make tens of thousands of these calls: a script's took 39 ms, nearly all of it Python starting,
// and that was over half of the whole suite's time. PlayHarness compiles it once a run and links each test's to it. A
// call lives for milliseconds, so nothing is freed.
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static double start;
static char *home, *verb, *line;
static char *data, *app, *pid, *device;

static void finish(int status, const char *error);
#define FAIL(...) finish(1, text("ERROR: " __VA_ARGS__))
/// What a call's own trouble with a file here says.
#define FAIL_ERRNO(path) FAIL("[Errno %d] %s: '%s'", errno, strerror(errno), path)

// ---- text

__attribute__((format(printf, 1, 2))) static char *text(const char *format, ...) {
    char *s = NULL;
    va_list args;
    va_start(args, format);
    if (vasprintf(&s, format, args) < 0) abort();
    va_end(args);
    return s;
}
static bool starts(const char *s, const char *with) { return !strncmp(s, with, strlen(with)); }
static bool ends(const char *s, const char *with) {
    size_t n = strlen(s), w = strlen(with);
    return n >= w && !strcmp(s + n - w, with);
}
static char *strip(char *s) {
    s += strspn(s, " \t\r\n");
    size_t n = strlen(s);
    while (n && strchr(" \t\r\n", s[n - 1])) s[--n] = 0;
    return s;
}
/// Cuts s at the first space; what's after it, or "".
static char *cut(char *s) {
    char *space = strchr(s, ' ');
    if (!space) return s + strlen(s);
    *space = 0;
    return space + 1;
}

typedef struct { char *bytes; size_t length, room; } buffer;
static void add(buffer *b, const char *bytes, size_t n) {
    if (b->length + n + 1 > b->room) {
        b->room = (b->length + n + 1) * 2;
        if (!(b->bytes = realloc(b->bytes, b->room))) abort();
    }
    memcpy(b->bytes + b->length, bytes, n);
    b->bytes[b->length += n] = 0;
}
static void adds(buffer *b, const char *s) { add(b, s, strlen(s)); }
/// s as JSON: only what's answered here (no control characters).
static void quote(buffer *b, const char *s) {
    adds(b, "\"");
    for (; *s; s++) {
        if (*s == '\\' || *s == '"') adds(b, "\\");
        add(b, s, 1);
    }
    adds(b, "\"");
}

typedef struct { char **names; size_t count, room; } list;
static void append(list *l, char *name) {
    if (l->count == l->room && !(l->names = realloc(l->names, (l->room = l->room * 2 + 16) * sizeof *l->names))) abort();
    l->names[l->count++] = name;
}
static int by_name(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
static void sort(list *l) { if (l->count) qsort(l->names, l->count, sizeof *l->names, by_name); }

// ---- files

/// As paths are joined: no second slash.
static char *join(const char *a, const char *b) { return text("%s%s%s", a, !*a || ends(a, "/") ? "" : "/", b); }
static char *folder_of(const char *path) {
    const char *slash = strrchr(path, '/');
    if (!slash) return text("%s", "");
    while (slash > path && slash[-1] == '/') slash--;
    return text("%.*s", slash == path ? 1 : (int)(slash - path), path);
}
static bool exists(const char *path) {
    struct stat s;
    return !stat(path, &s);
}
static bool is_folder(const char *path) {
    struct stat s;
    return !stat(path, &s) && S_ISDIR(s.st_mode);
}
static struct stat look(const char *path) {
    struct stat s;
    if (stat(path, &s)) FAIL_ERRNO(path);
    return s;
}
static double date_of(const struct stat *s) { return (double)s->st_mtimespec.tv_sec + 1e-9 * (double)s->st_mtimespec.tv_nsec; }

/// false: it can't be opened.
static bool load(const char *path, buffer *b) {
    int f = open(path, O_RDONLY);
    if (f < 0) return false;
    struct stat s;
    size_t size = !fstat(f, &s) && s.st_size > 0 ? (size_t)s.st_size : 0;
    *b = (buffer){malloc(size + 65536), 0, size + 65536};
    if (!b->bytes) abort();
    for (ssize_t n; (n = read(f, b->bytes + b->length, b->room - b->length - 1));) {
        if (n < 0) FAIL_ERRNO(path);
        b->length += (size_t)n;
        if (b->room - b->length < 2 && !(b->bytes = realloc(b->bytes, b->room *= 2))) abort();
    }
    b->bytes[b->length] = 0;
    close(f);
    return true;
}
/// With dates, unless they're NULL.
static void store_dated(const char *path, const void *bytes, size_t length, int how, const struct timespec dates[2]) {
    int f = open(path, O_WRONLY | O_CREAT | how, 0666);
    if (f < 0) FAIL_ERRNO(path);
    for (size_t at = 0; at < length;) {
        ssize_t n = write(f, (const char *)bytes + at, length - at);
        if (n < 0) FAIL_ERRNO(path);
        at += (size_t)n;
    }
    if (dates && futimens(f, dates)) FAIL_ERRNO(path);
    close(f);
}
static void store(const char *path, const void *bytes, size_t length, int how) { store_dated(path, bytes, length, how, NULL); }
/// A file of zeros as large as s says.
static void store_zeros(const char *path, off_t size) {
    store(path, "", 0, O_TRUNC);
    if (truncate(path, size)) FAIL_ERRNO(path);
}
static void set_dates(const char *path, struct timespec used, struct timespec changed) {
    if (utimensat(AT_FDCWD, path, (struct timespec[]){used, changed}, 0)) FAIL_ERRNO(path);
}
static char *control(const char *name) {
    buffer b;
    return load(join(home, name), &b) ? b.bytes : text("%s", "");
}
/// `strange` and `room` as the copy began: a folder's asks them for each of its files.
static const char *strange_things, *room;

static void make_folders(const char *path) {
    char *above = folder_of(path);
    if (*above && strcmp(above, path) && !exists(above)) make_folders(above);
    if (mkdir(path, 0777)) {
        int why = errno;
        if (is_folder(path)) return;
        errno = why;
        FAIL_ERRNO(path);
    }
}

/// The names in a folder, as it has them: folders, and the rest. A link to a folder is one that isn't walked.
static void names_in(const char *folder, list *folders, list *links, list *files) {
    DIR *d = opendir(folder);
    if (!d) return;
    for (struct dirent *e; (e = readdir(d));) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char *name = text("%s", e->d_name);
        if (e->d_type == DT_DIR) append(folders, name);
        else if (e->d_type == DT_LNK && is_folder(join(folder, name))) append(links, name);
        else append(files, name);
    }
    closedir(d);
}
/// Every file under `folder` as a path from there, a folder's own before those of the folders in it.
static void walk(const char *folder, const char *under, bool deep, bool sorted, list *found) {
    list folders = {0}, links = {0}, files = {0};
    names_in(folder, &folders, &links, &files);
    if (sorted) sort(&folders), sort(&files);
    for (size_t i = 0; i < files.count; i++) append(found, join(under, files.names[i]));
    for (size_t i = 0; deep && i < folders.count; i++)
        walk(join(folder, folders.names[i]), join(under, folders.names[i]), deep, sorted, found);
}
static void remove_contents(const char *folder) {
    list folders = {0}, links = {0}, files = {0};
    names_in(folder, &folders, &links, &files);
    for (size_t i = 0; i < folders.count; i++) remove_contents(join(folder, folders.names[i]));
    for (size_t i = 0; i < files.count; i++) if (unlink(join(folder, files.names[i]))) FAIL_ERRNO(files.names[i]);
    for (size_t i = 0; i < links.count; i++) if (unlink(join(folder, links.names[i]))) FAIL_ERRNO(links.names[i]);
    for (size_t i = 0; i < folders.count; i++) if (rmdir(join(folder, folders.names[i]))) FAIL_ERRNO(folders.names[i]);
}

// ---- the call

static struct { const char *name, *value; } options[64];
static int noptions;
static const char *option(const char *name) {
    for (int i = noptions; i-- > 0;) if (!strcmp(options[i].name, name)) return options[i].value;
    return NULL;
}
static const char *option_or_none(const char *name) { return option(name) ?: ""; }
static bool temporary(void) { return !strcmp(option_or_none("--domain-type"), "temporary"); }

/// Whether `kill` is for now; the call it names is this one.
static bool killing(const char *when) {
    char *at = control("kill"), *count = cut(at), *call = cut(count);
    if (strcmp(at, when) || strcmp(call, line)) return false;
    int n = 0;
    for (char *calls = control("calls.log"), *each; (each = strsep(&calls, "\n"));) n += !strcmp(each, line);
    return n == atoi(count);
}
__attribute__((noreturn)) static void kill_companion(void) {
    unlink(join(home, "kill"));
    kill(getppid(), SIGKILL);
    _exit(1);
}

static double now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

__attribute__((noreturn)) static void finish(int status, const char *error) {
    if (killing("after")) kill_companion();
    fputs(error, stderr);
    fflush(stderr);
    fflush(stdout);
    double left = atof(control("latency")) - (now() - start);
    if (left > 0) usleep((useconds_t)(left * 1e6));
    int f = open(join(home, "ended.log"), O_WRONLY | O_CREAT | O_APPEND, 0666);
    if (f >= 0) write(f, "\n", 1), close(f);
    _exit(status);
}

/// "<first> <last> <what>" in the file `name`: what, when this is one of those calls.
static char *for_call(const char *name, int n) {
    char *first = control(name), *last = cut(first), *what = strchr(last, ' ');
    if (!what) return NULL;
    *what++ = 0;
    return atoi(first) <= n && n <= atoi(last) ? what : NULL;
}

static bool strange(const char *to, const char *what) {
    if (!*strange_things || !starts(to, join(data, "Documents/Data/"))) return false;
    for (char *all = text("%s", strange_things), *next; all; all = next) {
        if ((next = strstr(all, ", "))) *next = 0, next += 2;
        if (!strcmp(all, what)) return true;
    }
    return false;
}

/// As devicectl: a destination of the same size and date is left as it is.
static bool same(const char *source, const char *to) {
    if (!exists(to)) return false;
    struct stat s = look(source), t = look(to);
    if (s.st_size == 0 && strange(to, "keeps a file an empty one is sent to")) return true;
    if (s.st_size == t.st_size && strange(to, "skips the same size")) return true;
    return t.st_size == s.st_size && (long long)date_of(&t) == (long long)date_of(&s);
}

/// The file and its dates.
static void copy(const char *source, const char *to) {
    struct stat s = look(source);
    const char *loses = "loses the delete list";
    const char *lost = strstr(strange_things, loses);
    if (lost && ends(to, "/spdelete.txt") && (!lost[strlen(loses)] || s.st_size)) return;
    buffer b;
    if (!load(source, &b)) FAIL_ERRNO(source);
    if (*room && starts(to, data)) {
        long long used = 0, whole = atoll(room);
        char *documents = join(data, "Documents");
        list files = {0};
        walk(documents, "", true, false, &files);
        for (size_t i = 0; i < files.count; i++) {
            char *path = join(documents, files.names[i]);
            if (strcmp(path, to)) used += look(path).st_size;
        }
        if (used + (long long)b.length > whole) {
            long long fits = whole - used;
            store(to, b.bytes, fits < 0 ? 0 : (size_t)fits, O_TRUNC);
            FAIL("No space left on device");
        }
    }
    store_dated(to, b.bytes, b.length, O_TRUNC, (struct timespec[]){s.st_atimespec, s.st_mtimespec});
    if (strange(to, "stops halfway") && truncate(to, s.st_size / 2)) FAIL_ERRNO(to);
    if (strange(to, "gives its own date")) set_dates(to, (struct timespec){0, UTIME_NOW}, (struct timespec){0, UTIME_NOW});
    if (strange(to, "gives an old date")) set_dates(to, (struct timespec){1000000000, 0}, (struct timespec){1000000000, 0});
}

/// Copies a folder tree's files into `to`, keeping existing files beside them.
static void copy_folder(const char *source, const char *to) {
    char *kind = control("folder"), *what = cut(kind);
    if (!strcmp(kind, "nested")) to = join(to, strrchr(source, '/') + 1);
    make_folders(to);
    if (!strcmp(kind, "clear")) {
        remove_contents(to);
        if (*what) FAIL("%s", what);
    }
    bool stops_corrupt = !strcmp(kind, "stop-corrupt"), stops = stops_corrupt || !strcmp(kind, "stop");
    char *error = stops ? cut(what) : "";
    list files = {0};
    walk(source, "", true, true, &files);
    char *made = "";
    for (size_t i = 0; i < files.count; i++) {
        char *rel = files.names[i], *a = join(source, rel), *b = join(to, rel), *parent = folder_of(b);
        if (strcmp(parent, made)) make_folders(made = parent);
        if (is_folder(b)) FAIL("Is a directory");
        if (i == 4 && killing("during")) {
            store_zeros(b, look(a).st_size);
            kill_companion();
        }
        bool stopped = stops && (long)i == atol(what), named = !stops && starts(rel, what);
        if ((stopped && stops_corrupt) || (named && !strcmp(kind, "corrupt"))) {
            struct stat s = look(a);
            store_zeros(b, s.st_size);
            set_dates(b, s.st_atimespec, s.st_mtimespec);
        } else if (stopped || (named && !strcmp(kind, "cut"))) {
            buffer whole;
            if (!load(a, &whole)) FAIL_ERRNO(a);
            store(b, whole.bytes, whole.length ? whole.length - 1 : 0, O_TRUNC);
        } else if (!(named && !strcmp(kind, "lose")) && !same(a, b)) {
            copy(a, b);
        }
        if (stopped) {
            unlink(join(home, "folder"));
            FAIL("%s", error);
        }
    }
}

static void container(void) {
    if (!exists(app)) FAIL("The specified file could not be transferred. (ContainerLookupErrorDomain error -1.)");
}
static char *domain_root(void) {
    if (!temporary()) {
        container();
        return data;
    }
    char *error = strip(control("temp_error"));
    if (*error) FAIL("%s", error);
    const char *name = option_or_none("--domain-identifier");
    if (!*name || strchr(name, '/') || strstr(name, "..")) FAIL("Invalid temporary domain identifier");
    char *root = join(join(device, "temp"), name);
    make_folders(root);
    return root;
}

/// Where the app is, as a file URL.
static char *bundle(void) {
    buffer b;
    if (!load(app, &b)) FAIL_ERRNO(app);
    return text("file:///private/var/containers/Bundle/Application/%s/Slashplayed.app/", strip(b.bytes));
}

static char *spelled(char *name, const char *form) {
    CFMutableStringRef s = CFStringCreateMutable(NULL, 0);
    CFStringAppendCString(s, name, kCFStringEncodingUTF8);
    CFStringNormalize(s, !strcmp(form, "NFD") ? kCFStringNormalizationFormD : kCFStringNormalizationFormC);
    CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
    char *out = malloc((size_t)size);
    if (!out || !CFStringGetCString(s, out, size, kCFStringEncodingUTF8)) FAIL("a name that can't be spelled in %s", form);
    return out;
}

static void list_files(int n) {
    const char *base = domain_root(), *sub = option_or_none("--subdirectory");
    const char *root = *sub ? join(base, sub) : base;
    // The text a dropped connection gives a listing too.
    if ((strchr(sub, '/') || (temporary() && *sub)) && !is_folder(root)) FAIL("The system failed to get a list of files on the remote device");
    char *missing = for_call("short", n), *form = strip(control("unicode_form"));
    bool all = !strstr(strange_things, "doesn't list empty files");
    list files = {0};
    walk(root, "", option("--recurse"), false, &files);
    if (missing && !strcmp(missing, "none")) {
        fputs("{\"result\":{}}", stdout);
        return;
    }
    buffer out = {0};
    adds(&out, "{\"result\":{\"files\":[");
    bool first = true;
    for (size_t i = 0; i < files.count; i++) {
        struct stat s = look(join(root, files.names[i]));
        char *name = *form ? spelled(files.names[i], form) : files.names[i];
        if ((!s.st_size && !all) || (missing && (!strcmp(missing, "empty") || starts(name, missing)))) continue;
        double date = date_of(&s);
        time_t seconds = (time_t)date;
        struct tm tm;
        char day[32];
        strftime(day, sizeof day, "%Y-%m-%dT%H:%M:%S", gmtime_r(&seconds, &tm));
        adds(&out, first ? "{\"relativePath\":" : ",{\"relativePath\":");
        quote(&out, name);
        adds(&out, text(",\"resources\":{\"isDirectory\":false},\"metadata\":{\"size\":%lld,\"lastModDate\":\"%s.%03dZ\"}}", (long long)s.st_size, day,
                        (int)(fmod(date, 1) * 1000)));
        first = false;
    }
    adds(&out, "]}}");
    fwrite(out.bytes, 1, out.length, stdout);
}

static void copy_to(void) {
    const char *source = option_or_none("--source"), *to = join(domain_root(), option_or_none("--destination"));
    make_folders(folder_of(to));
    if (is_folder(source)) copy_folder(source, to);
    else if (is_folder(to)) FAIL("Is a directory");
    else if (!same(source, to)) copy(source, to);
}

/// What the launcher does with the companion's files at its start (apps/client/launcher.m).
static void launch(void) {
    char *library = join(data, "Library"), *listed = join(library, "spdelete.txt"), *marker = join(library, "spcopying.txt");
    buffer b;
    if (load(listed, &b)) {
        for (char *rest = b.bytes, *each; (each = strsep(&rest, "\n"));) {
            char *path = join(data, each);
            if (starts(each, "Documents/Data/") && exists(path) && unlink(path)) FAIL_ERRNO(path);
        }
        unlink(listed);
    }
    const char *space = "900000000000\n890000000000\n";
    store(join(library, "spfree.txt"), space, strlen(space), O_TRUNC);
    if (load(marker, &b)) {
        if (!strcmp(b.bytes, "copying\n")) {
            puts("[sp:launch] can't prepare the client: the last copy of game files stopped");
            finish(1, "");
        }
        unlink(marker);
    }
    puts("[sp:launch] jit: helper attached\n[sp:launch] guest: detached");
    fflush(stdout);
    // What the client's console says before it quits by itself (PlayHarness.says).
    char *said = control("says");
    if (*said) puts(said);
    printf("The app terminated with the exit code %d.\n", *said ? 255 : 0);
}

int main(int argc, char **argv) {
    start = now();
    // Where it was started from, which is a link to it in the test's own folder.
    char path[PATH_MAX], real[PATH_MAX];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) || !realpath(folder_of(path), real)) return 71;
    home = real;

    const char *words[3] = {"", "", ""};
    int nwords = 0;
    for (int i = 2; i < argc && strcmp(argv[i], "--"); i++) {  // after "devicectl"
        static const char *const alone[] = {"--recurse", "--console", "--terminate-existing", "--include-all-apps"};
        bool flag = false;
        for (int k = 0; k < 4; k++) if (!strcmp(argv[i], alone[k])) flag = true;
        if (!starts(argv[i], "--")) {
            if (nwords < 3) words[nwords++] = argv[i];
            continue;
        }
        if (noptions == 64 || (!flag && i + 1 >= argc)) return 64;
        options[noptions].name = argv[i];
        options[noptions++].value = flag ? "" : argv[++i];
    }
    verb = strip(text("%s %s %s", words[0], words[1], words[2]));
#define IS(what) (!strcmp(verb, what))
    const char *domain = temporary() ? "temp:" : "";
    char *what = IS("device info files") ? text("%s%s%s", domain, option_or_none("--subdirectory"), option("--recurse") ? " -r" : "")
        : IS("device copy to") ? text("%s%s", domain, option_or_none("--destination"))
        : IS("device copy from") ? text("%s%s", domain, option_or_none("--source")) : "";
    line = strip(text("%s %s", starts(verb, "device ") ? verb + 7 : verb, what));

    char *calls = join(home, "calls.log"), *said = text("%s\n", line);
    store(calls, said, strlen(said), O_APPEND);
    int n = 0;
    for (char *c = control("calls.log"); *c; c++) n += *c == '\n';
    if (killing("before")) kill_companion();
    if (exists(join(home, text("hook-%d", n))) && system(text("cd '%s' && /bin/sh hook-%d", home, n))) finish(70, "ERROR: hook failed");
    char *fault = for_call("fault", n);
    if (fault) FAIL("%s", fault);

    device = join(home, option_or_none("--device"));
    data = join(device, "data"), app = join(device, "app"), pid = join(device, "pid");
    strange_things = strip(control("strange")), room = control("room");
    if (starts(verb, "device ") && !exists(join(device, "device.json"))) FAIL("The device isn't connected.");

    if (IS("list devices")) {
        list folders = {0}, links = {0}, files = {0};
        names_in(home, &folders, &links, &files);
        sort(&folders);
        fputs("{\"result\":{\"devices\":[", stdout);
        for (size_t i = 0, shown = 0; i < folders.count; i++) {
            char *entry = join(folders.names[i], "device.json");
            if (exists(join(home, entry))) printf("%s%s", shown++ ? "," : "", control(entry));
        }
        fputs("]}}", stdout);
    } else if (IS("device info apps")) {
        fputs("{\"result\":{\"apps\":[{\"bundleIdentifier\":\"com.apple.Preferences\",\"defaultApp\":true,\"removable\":false}", stdout);
        if (exists(app)) printf(",{\"bundleIdentifier\":\"%s\",\"url\":\"%s\"}", control("bundle-id"), bundle());
        fputs("]}}", stdout);
    } else if (IS("device info processes")) {
        fputs("{\"result\":{\"runningProcesses\":[{\"executable\":\"file:///sbin/launchd\",\"processIdentifier\":1}", stdout);
        if (exists(pid)) printf(",{\"executable\":\"%sslashplayed\",\"processIdentifier\":4321}", bundle());
        fputs("]}}", stdout);
    } else if (IS("device info lockState")) {
        fputs("{\"result\":{\"passcodeRequired\":false}}", stdout);
    } else if (IS("device info files")) {
        list_files(n);
    } else if (IS("device copy to")) {
        copy_to();
    } else if (IS("device copy from")) {
        container();
        char *from = join(data, option_or_none("--source"));
        if (!exists(from)) FAIL("The specified file could not be transferred. (com.apple.dt.CoreDeviceError error 7000.)");
        copy(from, option_or_none("--destination"));
    } else if (IS("device install app")) {
        buffer b = {.bytes = ""};
        load(app, &b);
        char *number = text("%d", atoi(b.bytes) + 1);
        make_folders(join(data, "Library"));
        make_folders(join(data, "Documents"));
        store(app, number, strlen(number), O_TRUNC);
    } else if (IS("device process signal")) {
        unlink(pid);
    } else if (IS("device process launch")) {
        launch();
    } else {
        finish(64, text("ERROR: fake-devicectl has no %s", verb));
    }
    finish(0, "");
}
