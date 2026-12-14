// SPDX-License-Identifier: 0BSD
#import "ios_system.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <signal.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int (*stage)(const char *, char *const [], char *const [], const int *, int);
static pid_t root;
static pthread_t caller;
static int output[2], directory, calls, disconnected[2];
static volatile sig_atomic_t brokenPipe;
static void handlePipe(int sig) { brokenPipe = sig; }
static char *const args[] = {"alias", "", "two words; $HOME", NULL};
static char *const env[] = {"REPLACEMENT=after", NULL};

int exec_target(int argc, char **argv) {
    calls++;
    if (ios_currentPid() != root || !pthread_equal(caller, pthread_self()) || !ios_is_registered_worker_root()) return 41;
    if (argc != 3 || argv[argc]) return 42;
    for (int i = 0; i < argc; ++i) if (strcmp(argv[i], args[i])) return 43;
    if (!ios_getenv("REPLACEMENT") || strcmp(ios_getenv("REPLACEMENT"), "after") || ios_getenv("OLD_IMAGE")) return 44;
    if (access("witness", F_OK)) return 45;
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
    caller = pthread_self();
    int streams[] = {STDIN_FILENO, output[1], disconnected[1]};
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
    int error = stage("exec-target", args, env, streams, directory);
    if (error) { fprintf(stderr, "stage: %d\n", error); return 35; }
    if (calls || stage("exec-target", args, env, streams, directory) != EBUSY) return 36;
    // The engine unwinds to the registered root before the new image enters.
    return 99;
}

int main(void) {
    @autoreleasepool {
        stage = dlsym(RTLD_DEFAULT, "ios_stage_registered_worker_exec");
        if (!stage) { fputs("worker exec API unavailable\n", stderr); return 66; }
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
        root = ios_fork();
        if (root < 0 || ios_start_registered_worker_root("exec-source", args)) return 71;
        int status = -1;
        if (ios_full_waitpid(root, &status, 0) != root || !WIFEXITED(status) || WEXITSTATUS(status) != 17 || calls != 1) {
            fprintf(stderr, "root status=%d calls=%d\n", status, calls);
            return 72;
        }
        if (fcntl(output[1], F_GETNOSIGPIPE) != 0 || fcntl(disconnected[1], F_GETNOSIGPIPE) != 0) return 79;
        if (close(output[1]) || fcntl(output[0], F_SETFL, O_NONBLOCK)) return 73;
        char data[10] = {0};
        if (read(output[0], data, sizeof(data)) != 8 || strcmp(data, "replaced") || read(output[0], data, 1) != 0) return 74;
        close(output[0]);
        close(disconnected[1]);
        if (brokenPipe) { fputs("SIGPIPE during cleanup\n", stderr); return 77; }
        unlinkat(directory, "witness", 0);
        close(directory);
        rmdir(dir.fileSystemRepresentation);
        puts("registered worker exec: PASS");
    }
    return 0;
}
