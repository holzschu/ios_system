// SPDX-License-Identifier: 0BSD
// Use separate images for replacement and a single image for Dash reentry.
#include <dlfcn.h>
#include <signal.h>
#include <string.h>

static void handler(int number) { (void)number; }

int image_entry(int argc, char **argv) {
    if (!argc) return 85;
    const char *entry = "exec_target";
    if (!strcmp(argv[0], "dash") && argc == 2 && !strcmp(argv[1], "nested")) return 23;
    if (!strcmp(argv[0], "dash") && argc == 2 && !strcmp(argv[1], "hold")) {
        entry = "exec_hold";
    } else if (!strcmp(argv[0], "dash") || !strcmp(argv[0], "image-source") || !strcmp(argv[0], "image-hold")) {
        if (signal(SIGUSR1, handler) == SIG_ERR) return 86;
        entry = !strcmp(argv[0], "image-hold") ? "exec_hold" : "exec_source";
    }
    int (*run)(int, char **) = dlsym(RTLD_MAIN_ONLY, entry);
    return run ? run(argc, argv) : 87;
}
