// SPDX-License-Identifier: 0BSD
#import <Foundation/Foundation.h>
#import "ios_system.h"
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>

static int entered;
static pid_t child;
static dispatch_semaphore_t child_ready, child_release;
static int (*start)(const char *, char *const []);
static char *const arguments[] = {"ssh", "", "two words; $HOME", "both'\"quotes\\\n", NULL};

int registered_worker_child(int argc, char **argv) {
    (void)argc;
    (void)argv;
    dispatch_semaphore_signal(child_ready);
    return dispatch_semaphore_wait(child_release, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) ? 101 : 8;
}

int registered_worker_fixture(int argc, char **argv) {
    entered++;
    if (argc != 4 || argv[argc]) return 98;
    for (int i = 0; i < argc; i++) if (strcmp(argv[i], arguments[i])) return 99;
    pid_t nested = ios_fork();
    if (start("registry-fixture", arguments) != EINVAL) return 100;
    ios_waitpid(nested);
    child = ios_fork();
    ios_system("registry-child");
    return dispatch_semaphore_wait(child_ready, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) ? 102 : 7;
}

static void *start_without_reservation(void *context) {
    *(int *)context = start("registry-fixture", arguments);
    return NULL;
}

int main(void) {
    @autoreleasepool {
        int (*check)(const char *) = dlsym(RTLD_DEFAULT, "ios_check_registered_worker_image");
        start = dlsym(RTLD_DEFAULT, "ios_start_registered_worker_root");
        if (!check || !start) {
            fputs("registered worker image lookup unavailable\n", stderr);
            return 66;
        }
        replaceCommand(@"registry-fixture", @"registered_worker_fixture", false);
        replaceCommand(@"registry-child", @"registered_worker_child", false);
        child_ready = dispatch_semaphore_create(0);
        child_release = dispatch_semaphore_create(0);
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSDictionary *catalog = @{
            @"registry-wrong-owner": @[@"SELF", @"registered_worker_fixture", @"", @"no"],
            @"registry-unloaded": @[@"Unloaded.framework/Unloaded", @"registered_worker_fixture", @"", @"no"],
            @"registry-missing-symbol": @[@"MAIN", @"registered_worker_missing", @"", @"no"],
        };
        if (![catalog writeToFile:path atomically:YES] || addCommandList(path)) return 67;
        if (![NSFileManager.defaultManager removeItemAtPath:path error:NULL]) return 68;
        const struct { const char *name; int expected; } cases[] = {
            {"registry-fixture", 0}, {"registry-not-registered", ENOENT},
            {"./registry-fixture", ENOENT}, {"registry-missing-symbol", ENOENT},
            {"registry-wrong-owner", ENOENT}, {"registry-unloaded", ENOTSUP},
            {NULL, EINVAL}, {"", EINVAL}, {"\xff", EILSEQ},
        };
        for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
            int error = check(cases[i].name);
            if (error != cases[i].expected || entered) {
                fprintf(stderr, "registered worker image lookup: case %zu returned %d, wanted %d; entered=%d\n",
                        i, error, cases[i].expected, entered);
                return 69;
            }
        }
        initializeEnvironment();
        ios_switchSession("registered-worker-image");
        if (start("registry-fixture", arguments) != EINVAL) return 70;
        pid_t pid = ios_fork();
        if (start("registry-fixture", arguments) != EINVAL) return 75;
        ios_waitpid(pid);
        ios_setStreams(stdin, stdout, stderr);
        joinMainThread = false;
        thread_stdin = stdin;
        thread_stdout = stdout;
        thread_stderr = stderr;
        // "ssh" is just argv[0], even when legacy policy would require a worker for it.
        if (setenv("ASHELL_WORKER_COMMANDS", "ssh registry-fixture", 1)) return 76;
        pid = ios_fork();
        pthread_t other;
        int rejected = 0;
        if (pthread_create(&other, NULL, start_without_reservation, &rejected) ||
            pthread_join(other, NULL) || rejected != EINVAL || entered) return 77;
        if (start("registry-not-registered", arguments) != ENOENT) return 71;
        ios_waitpid(pid);
        if (entered) return 72;
        pid = ios_fork();
        if (start("registry-fixture", arguments)) return 73;
        int status = -1;
        if (ios_full_waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 7 || entered != 1)
            return 74;
        pid = ios_fork();
        int busy = start("registry-fixture", arguments);
        dispatch_semaphore_signal(child_release);
        ios_waitpid(pid);
        if (busy != EINVAL) {
            fprintf(stderr, "registered root while its descendant is live: %d\n", busy);
            return 78;
        }
        if (ios_full_waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 8)
            return 79;
        puts("registered worker image lookup and launch: PASS");
        return 0;
    }
}
