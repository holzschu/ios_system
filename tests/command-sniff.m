// Recognizing a WebAssembly command without a .wasm suffix must not read the whole file. In a-Shell, commands
// run in shell worker extensions limited to about 35 MB; reading a 46 MB WebAssembly command there killed the worker.
#import <Foundation/Foundation.h>
#import "ios_system.h"
#include <mach/mach.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

static char received[PATH_MAX];

int wasm_probe_main(int argc, char **argv) {
    snprintf(received, sizeof(received), "%s", argc > 1 ? argv[1] : "");
    return 0;
}

static int64_t footprintPeak(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
    return info.ledger_phys_footprint_peak;
}

static BOOL writeWebAssembly(const char *path, size_t size) {
    FILE *file = fopen(path, "w");
    if (file == NULL) return NO;
    static const unsigned char header[] = {0, 'a', 's', 'm', 1, 0, 0, 0};
    // Bytes that are not valid UTF-8, like a real module body.
    unsigned char block[65536];
    memset(block, 0xff, sizeof(block));
    BOOL written = fwrite(header, 1, sizeof(header), file) == sizeof(header);
    for (size_t done = sizeof(header); written && done < size; done += sizeof(block))
        written = fwrite(block, 1, sizeof(block), file) == sizeof(block);
    return fclose(file) == 0 && written;
}

static void timedOut(int signal) { _Exit(124); }

static BOOL writeFile(const char *directory, const char *name, const char *bytes, size_t length) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/%s", directory, name);
    FILE *file = fopen(path, "w");
    if (file == NULL) return NO;
    BOOL written = fwrite(bytes, 1, length, file) == length;
    return fclose(file) == 0 && written;
}

// Files under 4 bytes are not commands. Longer files whose first line is shorter than the 4-byte "\0asm"
// signature, or whose 4 bytes decode to fewer than 4 UTF-16 characters, must not be taken for WebAssembly
// or end the process. A 4-byte signature file is WebAssembly.
static int shortFiles(const char *bin) {
    // The scripts run first, so each of the two detection sites fails on its own when it lacks the check.
    static const struct { const char *name; const char *bytes; size_t length; BOOL wasm; } cases[] = {
        {"script", "#! nulcut\n", 10, NO},
        {"utf8script", "#! nulutf8\n", 11, NO},
        {"empty", "", 0, NO},
        {"nul1", "\0", 1, NO},
        {"nul2", "\0a", 2, NO},
        {"nul3", "\0as", 3, NO},
        {"nulcut", "\0a\nsm", 5, NO},
        {"short", "#!", 2, NO},
        {"sig4", "\0asm", 4, YES},
        {"nulnl", "\0\nasm", 5, NO},
        {"nulutf8", "\0\xc3\xa9" "a", 4, NO},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++)
        if (!writeFile(bin, cases[i].name, cases[i].bytes, cases[i].length)) return 2;
    int failures = 0;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        char expected[PATH_MAX];
        snprintf(expected, sizeof(expected), "%s/%s", bin, cases[i].name);
        received[0] = '\0';
        ios_system(cases[i].name);
        BOOL routed = cases[i].wasm ? strcmp(received, expected) == 0 : received[0] == '\0';
        dprintf(STDERR_FILENO, "short %s: wasm argument=%s %s\n", cases[i].name, received, routed ? "PASS" : "FAIL");
        failures += !routed;
    }
    return failures ? 1 : 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        // Usage: command-sniff direct|shebang|short NEW_DIRECTORY
        if (argc != 3 || (strcmp(argv[1], "direct") && strcmp(argv[1], "shebang") && strcmp(argv[1], "short"))) return 2;
        signal(SIGALRM, timedOut);
        alarm(30);
        char bin[PATH_MAX], module[PATH_MAX], script[PATH_MAX];
        snprintf(bin, sizeof(bin), "%s/bin", argv[2]);
        snprintf(module, sizeof(module), "%s/bigtool", bin);
        snprintf(script, sizeof(script), "%s/runbig", bin);
        if (mkdir(argv[2], 0700) || mkdir(bin, 0700)) return 2;
        if (!strcmp(argv[1], "short")) {
            initializeEnvironment();
            replaceCommand(@"wasm", @"wasm_probe_main", false);
            ios_setenv("PATH", bin, 1);
            joinMainThread = true;
            int status = shortFiles(bin);
            alarm(0);
            return status;
        }
        const size_t size = 64 << 20;
        if (!writeWebAssembly(module, size)) return 2;
        FILE *file = fopen(script, "w");
        if (file == NULL || fputs("#! bigtool\n", file) == EOF || fclose(file)) return 2;
        initializeEnvironment();
        replaceCommand(@"wasm", @"wasm_probe_main", false);
        ios_setenv("PATH", bin, 1);
        joinMainThread = true;
        int64_t before = footprintPeak();
        ios_system(strcmp(argv[1], "direct") ? "runbig" : "bigtool");
        int64_t growth = footprintPeak() - before;
        alarm(0);
        // A full read alone adds the 64 MB file to the peak; the limit leaves room for ordinary command setup.
        BOOL routed = strcmp(received, module) == 0;
        BOOL bounded = before >= 0 && growth < (16 << 20);
        dprintf(STDERR_FILENO, "%s: wasm argument=%s peak growth=%lld KB %s\n", argv[1], received,
                (long long)(growth / 1024), routed && bounded ? "PASS" : "FAIL");
        return routed && bounded ? 0 : 1;
    }
}
