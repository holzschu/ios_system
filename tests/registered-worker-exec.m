// SPDX-License-Identifier: 0BSD
#import "ios_system.h"
#include "ios_pid_slots.h"
#include <dlfcn.h>
#include <errno.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <signal.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int (*stage)(const char *, char *const [], char *const [], const int *, int);
extern int ios_execv_async(const char *, char *const []);
static bool ordinary, useImage, shared, sibling, overlap, dashNative;
static struct sigaction sourceAction;
static bool contention, late;
static void (*arm)(int, dispatch_semaphore_t, dispatch_semaphore_t);
extern int ios_fchdir(int);
static const char *target = "exec-target";
static dispatch_semaphore_t staged, resumeSource, holding, finish;

int exec_check_parent(int argc, char **argv) {
    (void)argc;
    (void)argv;
    const char *value = ios_getenv("EXEC_PARENT");
    return value && !strcmp(value, "original") ? 0 : 95;
}

int exec_hold(int argc, char **argv) {
    (void)argc;
    (void)argv;
    if (ios_setenv("EXEC_PARENT", "holder", 1)) return 96;
    dispatch_semaphore_signal(holding);
    dispatch_semaphore_wait(finish, DISPATCH_TIME_FOREVER);
    return 0;
}

static int launchHold(bool dash) {
    char *args[] = {dash ? "dash" : "image-hold", dash ? "hold" : NULL, NULL};
    pid_t pid = ios_fork();
    if (pid < 0 || ios_execv_async(args[0], args)) return -1;
    dispatch_semaphore_wait(holding, DISPATCH_TIME_FOREVER);
    return pid;
}

static pid_t root;
static pthread_t caller;
static int output[2], directory, calls, disconnected[2];
static volatile sig_atomic_t brokenPipe;
static void handlePipe(int sig) { brokenPipe = sig; }
static char *const args[] = {"alias", "", "two words; $HOME", NULL};
static char *const env[] = {"REPLACEMENT=after", NULL};

int exec_target(int argc, char **argv) {
    calls++;
    if (useImage) {
        struct sigaction action;
        if (sigaction(SIGUSR1, NULL, &action) ||
            action.sa_handler != (shared ? sourceAction.sa_handler : SIG_IGN)) return 88;
    }
    if (overlap) {
        dispatch_semaphore_signal(staged);
        dispatch_semaphore_wait(resumeSource, DISPATCH_TIME_FOREVER);
        if (ios_currentPid() == root) return 92;
    }
    if (ios_commandPid() != root || !pthread_equal(caller, pthread_self()) || ios_is_registered_worker_root() == ordinary) return 41;
    if (argc != 3 || argv[argc]) return 42;
    for (int i = 0; i < argc; ++i) if (strcmp(argv[i], args[i])) return 43;
    if (!ios_getenv("REPLACEMENT") || strcmp(ios_getenv("REPLACEMENT"), "after") || ios_getenv("OLD_IMAGE")) return 44;
    if (access("witness", F_OK)) return 45;
    if (dashNative) {
        char *child[] = {"dash", "nested", NULL};
        pid_t pid = ios_fork();
        int launch = pid < 0 ? -1 : ios_execv_async(child[0], child);
        int status = -1;
        if (launch || ios_full_waitpid(pid, &status, 0) != pid ||
            !WIFEXITED(status) || WEXITSTATUS(status) != 23) {
            fprintf(stderr, "nested Dash: launch=%d wait status=%d\n", launch, status);
            return 111;
        }
    }
    argv[0] = argv[1];
    fputs("replaced", thread_stdout);
    if (signal(SIGPIPE, handlePipe) == SIG_ERR) return 76;
    if (setvbuf(thread_stderr, NULL, _IOFBF, 4096)) return 46;
    fputs("buffered until cleanup", thread_stderr);
    return 17;
}

int exec_source(int argc, char **argv) {
    (void)argc;
    (void)argv;
    if (useImage && (sigaction(SIGUSR1, NULL, &sourceAction) ||
                     sourceAction.sa_handler == SIG_IGN || sourceAction.sa_handler == SIG_DFL)) return 84;
    caller = pthread_self();
    int streams[] = {STDIN_FILENO, output[1], dashNative ? STDERR_FILENO : disconnected[1]};
    if (ordinary && ios_stage_registered_worker_exec("exec-target", args, env, streams, directory) != ESRCH) return 81;
    if (stage("./exec-target", args, env, streams, directory) != ENOENT) return 31;
    if (stage("exec-missing", args, env, streams, directory) != ENOENT) return 32;
    int bad[] = {STDIN_FILENO, output[1], -1};
    if (stage("exec-target", args, env, bad, directory) != EBADF) return 33;
    // The read end passes F_GETFD. Opening it for stderr fails after stdout
    // has been duplicated, so this also exercises cleanup on refusal.
    bad[2] = output[0];
    if (!stage("exec-target", args, env, bad, directory)) return 80;
    if (fcntl(output[1], F_GETNOSIGPIPE) != 0) return 78;
    if (calls || !ios_getenv("OLD_IMAGE")) return 34;
    int error = stage(target, args, env, streams, directory);
    if (error) { fprintf(stderr, "stage: %d\n", error); return 35; }
    if (calls || stage("exec-target", args, env, streams, directory) != EBUSY) return 36;
    if (late) {
        arm(3, staged, resumeSource);
    } else if (sibling || contention) {
        if (contention) arm(2, holding, resumeSource);
        dispatch_semaphore_signal(staged);
        dispatch_semaphore_wait(resumeSource, DISPATCH_TIME_FOREVER);
    }
    // The engine unwinds to the registered root before the new image enters.
    return 99;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(15);
        const char *mode = argc > 1 ? argv[1] : "";
        ordinary = argc == 2;
        shared = !strcmp(mode, "shared");
        contention = !strcmp(mode, "dash-busy");
        late = !strcmp(mode, "dash-late");
        arm = dlsym(RTLD_DEFAULT, "arm_exec_contention");
        if ((contention || late) && !arm) return 106;
        bool queued = late || !strcmp(mode, "dash-staged");
        sibling = queued || !strcmp(mode, "sibling");
        overlap = !strcmp(mode, "overlap");
        bool handoff = !strcmp(mode, "dash-handoff");
        dashNative = !strcmp(mode, "dash-native");
        bool dash = contention || queued || handoff || dashNative || !strcmp(mode, "dash");
        if (dash) {
            // Exercise handoff and release with a single interpreter.
            extern int numDashCommands;
            numDashCommands = 1;
            target = "dash";
        }
        useImage = dash || shared || !strcmp(mode, "framework") || !strcmp(mode, "main");
        if (shared || dashNative || !strcmp(mode, "framework")) target = "image-target";
        if (signal(SIGUSR1, SIG_IGN) == SIG_ERR) return 82;
        staged = dispatch_semaphore_create(0);
        resumeSource = dispatch_semaphore_create(0);
        holding = dispatch_semaphore_create(0);
        finish = dispatch_semaphore_create(0);
        stage = dlsym(RTLD_DEFAULT, ordinary ? "ios_stage_command_exec" : "ios_stage_registered_worker_exec");
        if (!stage) { fputs("exec API unavailable\n", stderr); return 66; }
        replaceCommand(@"exec-source", @"exec_source", false);
        replaceCommand(@"exec-target", @"exec_target", false);
        initializeEnvironment();
        ios_switchSession("registered-worker-exec");
        ios_setStreams(stdin, stdout, stderr);
        thread_stdin = stdin;
        thread_stdout = stdout;
        thread_stderr = stderr;
        joinMainThread = false;
        if (setenv("OLD_IMAGE", "before", 1) || pipe(output)) return 67;
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        if (![[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:nil]) return 68;
        directory = open(dir.fileSystemRepresentation, O_DIRECTORY | O_RDONLY);
        int fd = openat(directory, "witness", O_CREAT | O_WRONLY, 0600);
        if (fd < 0) return 69;
        close(fd);
        int streams[] = {STDIN_FILENO, output[1], STDERR_FILENO};
        if (stage("exec-target", args, env, streams, directory) != ESRCH) return 70;
        if (pipe(disconnected) || close(disconnected[0])) return 75;
        pid_t original = ios_currentPid();
        if (ios_setenv("EXEC_PARENT", "original", 1)) return 97;
        replaceCommand(@"check-parent", @"exec_check_parent", false);
        pid_t holder = shared || handoff ? launchHold(handoff) : -1;
        if ((shared || handoff) && holder < 0) return 83;
        root = ios_fork();
        // The retiring shell must release the only slot while the next
        // launcher still owns its pending PID reservation.
        if (handoff) dispatch_semaphore_signal(finish);
        char *source[] = {dash ? "dash" : (useImage ? "image-source" : "exec-source"), NULL};
        if (root < 0 || (ordinary ? ios_execv_async(source[0], source)
                                   : ios_start_registered_worker_root("exec-source", args))) return 71;
        int status = -1;
        if (contention) {
            if (dispatch_semaphore_wait(staged, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) {
                int observed = -1;
                pid_t waited = ios_full_waitpid(root, &observed, WNOHANG);
                fprintf(stderr, "stage timeout: waited=%d status=%d\n", waited, WEXITSTATUS(observed));
                return 109;
            }
            // The replacement must return to the staged directory and find
            // witness, even if an intervening cwd change moved elsewhere.
            if (mkdirat(directory, "other", 0700)) return 107;
            int other = openat(directory, "other", O_RDONLY | O_DIRECTORY);
            if (other < 0) return 107;
            arm(1, holding, resumeSource);
            if (ios_fchdir(other)) return 108;
            close(other);
        }
        if (sibling || overlap) {
            // Claim the current PID just before dispatch or while the replacement is live.
            if (dispatch_semaphore_wait(staged, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) {
                int observed = -1;
                pid_t waited = ios_full_waitpid(root, &observed, WNOHANG);
                fprintf(stderr, "stage timeout: waited=%d status=%d\n", waited, WEXITSTATUS(observed));
                return 109;
            }
            if (queued) {
                // Supersede the staged exec before releasing its parser.
                // The next launch holds the PID lock and needs the same slot.
                holder = ios_fork();
                dispatch_semaphore_signal(resumeSource);
                char *next[] = {"dash", "hold", NULL};
                if (holder < 0 || ios_execv_async(next[0], next)) return 103;
                if (dispatch_semaphore_wait(holding, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)))
                    return 104;
            } else {
                holder = launchHold(false);
                if (holder < 0) return 90;
                dispatch_semaphore_signal(resumeSource);
            }
        }
        if (sibling) {
            if (ios_full_waitpid(root, &status, 0) != root || !WIFEXITED(status) ||
                WEXITSTATUS(status) != 126 || calls || !access("witness", F_OK)) return 91;
            dispatch_semaphore_signal(finish);
            ios_waitpid(holder);
            if (ios_currentPid() != original) return 105;
            unlinkat(directory, "witness", 0);
            close(directory);
            rmdir(dir.fileSystemRepresentation);
            puts("exec refused after PID change: PASS");
            return 0;
        }
        if (ios_full_waitpid(root, &status, 0) != root || !WIFEXITED(status) || WEXITSTATUS(status) != 17 || calls != 1) {
            fprintf(stderr, "root status=%d calls=%d\n", status, calls);
            return 72;
        }
        if (overlap) {
            // The replacement exited before its successor. Reuse its slot
            // while that successor is still alive, then let the successor exit.
            pid_t recycled = -1;
            for (int i = 0; i < IOS_FIRST_WORKER_PID && recycled != root; i++) {
                recycled = ios_fork();
                if (recycled < 0 || ios_system("")) return 100;
                ios_waitpid(recycled);
                if (ios_currentPid() != holder) return 101;
            }
            if (recycled != root) return 102;
        }
        if (shared || overlap) dispatch_semaphore_signal(finish);
        if (handoff || shared || overlap) {
            ios_waitpid(holder);
            pid_t restored = ios_currentPid();
            pid_t next = ios_fork();
            char *check[] = {"check-parent", NULL};
            if (next < 0 || ios_execv_async(check[0], check) ||
                ios_full_waitpid(next, &status, 0) != next || !WIFEXITED(status)) return 98;
            fprintf(stderr, "%s parent=%d restored=%d inherited=%d\n",
                    mode, original, restored, WEXITSTATUS(status));
            if (restored != original || WEXITSTATUS(status) || ios_currentPid() != original) return 99;
        }
        if (useImage) {
            struct sigaction action;
            if (sigaction(SIGUSR1, NULL, &action) || action.sa_handler != SIG_IGN) return 89;
        }
        if (fcntl(output[1], F_GETNOSIGPIPE) != 0 || fcntl(disconnected[1], F_GETNOSIGPIPE) != 0) return 79;
        if (close(output[1]) || fcntl(output[0], F_SETFL, O_NONBLOCK)) return 73;
        char data[10] = {0};
        if (read(output[0], data, sizeof(data)) != 8 || strcmp(data, "replaced") || read(output[0], data, 1) != 0) return 74;
        close(output[0]);
        close(disconnected[1]);
        if (brokenPipe) { fputs("SIGPIPE during cleanup\n", stderr); return 77; }
        if (contention && unlinkat(directory, "other", AT_REMOVEDIR)) return 110;
        unlinkat(directory, "witness", 0);
        close(directory);
        rmdir(dir.fileSystemRepresentation);
        puts(ordinary ? "command exec: PASS" : "registered worker exec: PASS");
    }
    return 0;
}
