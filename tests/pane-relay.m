// Standalone broker fixture. Export the symbols with -Wl,-export_dynamic.
#import "ios_system.h"
#include "ios_spawn.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <termios.h>
#include <sys/wait.h>
#include <unistd.h>
extern int ios_execv(const char *path, char *const argv[]);

static atomic_int interactive;
static NSString *launcher;
static atomic_int forwarded;
int ashell_pane_interactive(const void *context, int mode) {
    if (mode >= 0) atomic_store(&interactive, mode);
    return atomic_load(&interactive);
}

static int disconnect(int *fd, void **job) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return errno;
    close(pair[1]);
    *fd = pair[0];
    *job = &interactive;
    return 0;
}

static FILE *merged;
struct pane_options {
    size_t size;
    int tty, separate_stderr, stderr_fd;
};

int ashell_worker_host_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows,
                                const char *const *env, struct pane_options *options, int *fd, void **job) {
    if (strstr(command, "interrupt-input.md")) {
        int error = ios_interruptpid(ios_commandPid());
        return error ? error : disconnect(fd, job);
    }
    if (strstr(command, "merged-input.md")) {
        if (options->separate_stderr) return EINVAL;
        int result = disconnect(fd, job);
        if (!result) *job = &merged;
        return result;
    }
    if (strstr(command, "host-launcher")) {
        int n = atomic_fetch_add(&forwarded, 1);
        if (!strstr(command, "argument")) return EINVAL;
        if (n == 0 && !strstr(command, "python3.13")) return disconnect(fd, job);
        if (n == 1 && strstr(command, "python3.13") && strstr(command, launcher.fileSystemRepresentation))
            return disconnect(fd, job);
        return EINVAL;
    }
    if (!strstr(command, "wasmkit") && !strstr(command, "wasm3")) return ENOEXEC;
    if (strstr(command, "nested.wasm")) {
        atomic_fetch_add(&forwarded, 1);
        if (!atomic_load(&interactive)) return EINVAL;
        if (access("nested.wasm", R_OK) || !strstr(command, "input.md")) return EINVAL;
        if (strstr(command, "busy-input.md")) return EBUSY;
    }
    if (strstr(command, "nnn.wasm")) {
        if (!atomic_load(&interactive)) return EINVAL;
        if (strstr(command, "reject/")) return EBUSY;
    }
    return disconnect(fd, job);
}
int ashell_worker_host_poll(void *job, int *status) {
    pthread_testcancel();
    if (job == &merged) return -EPIPE;
    *status = 17;
    return 1;
}
int ashell_worker_host_close_stdin(void *job) { return 0; }
int ashell_worker_host_cancel(void *job) { return 0; }
void ashell_worker_host_release(void *job) {}

int ashell_worker_spawn(const char *command, const char *cwd, unsigned cols, unsigned rows,
                        const char *const *env, int *fd, void **job) {
    return strstr(command, "pane-tool") ? disconnect(fd, job) : ENOEXEC;
}
static dispatch_semaphore_t reused;
int ashell_worker_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows,
                           const char *const *env, void *options, int *fd, void **job) {
    if (!strstr(command, "spawned-editor"))
        return ashell_worker_spawn(command, cwd, cols, rows, env, fd, job);
    int error = disconnect(fd, job);
    if (!error) *job = &reused;
    return error;
}
int ashell_worker_poll(void *job, int *status) {
    if (job == &reused) dispatch_semaphore_wait(reused, DISPATCH_TIME_FOREVER);
    return -EPIPE;
}
int ashell_worker_close_stdin(void *job) { return 0; }
int ashell_worker_cancel(void *job) { return 0; }
void ashell_worker_release(void *job) {}

static int run(char *name, char *argument) {
    char *args[] = {name, argument, NULL};
    pid_t pid = ios_fork();
    if (pid < 0) return -1;
    ios_execv(name, args);
    int status;
    if (ios_full_waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) return -1;
    return WEXITSTATUS(status);
}

int small_module(int argc, char **argv) { return 31; }

static int moduleDirectory;
static char *moduleName = "nested.wasm";

// The app's terminal broker still recognizes the duplicated keyboard.
int ashell_worker_native_terminal_control(int fd, int operation, int value, struct termios *attrs) {
    if (operation != IOS_WORKER_TTY_GETATTR || !thread_stdin || fd != fileno(thread_stdin)) return -ENOTTY;
    *attrs = (struct termios){0};
    return 0;
}

// Zsh execs a shell wrapper before that shell starts wasmkit. Its fresh
// environment can keep the routing list while dropping the worker PID.
int wrapper_step(int argc, char **argv) {
    // Losing the guest marker must not opt other interpreters into forwarding.
    if (run("wasm3", "wrapped.wasm") != 31) return 41;
    return run("wasmkit", "wrapped.wasm");
}

int shell_wrapper(int argc, char **argv) {
    // A native interpreter can issue its command on another command thread.
    return run("wrapper-step", NULL);
}

int shell_exec(int argc, char **argv) {
    if (!strcmp(argv[1], "wrapper")) {
        char *args[] = {"shell-wrapper", NULL};
        char *env[] = {"ASHELL_HOST_COMMANDS=wasmkit wasm3", NULL};
        int streams[] = {STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO};
        return ios_stage_registered_worker_exec(args[0], args, env, streams, moduleDirectory);
    }
    char *args[] = {"sftp", moduleName, argv[1], NULL};
    char *env[] = {"ASHELL_WORKER_COMMANDS=sftp", NULL};
    int streams[] = {STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO};
    if (merged) streams[1] = streams[2] = fileno(merged);
    return ios_stage_registered_worker_exec("wasmkit", args, env, streams, moduleDirectory);
}

static int runReplacement(char *input) {
    char *args[] = {"shell-exec", input, NULL};
    pid_t pid = ios_fork();
    if (pid < 0 || ios_start_registered_worker_root(args[0], args)) return -1;
    int status;
    if (ios_full_waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) return -1;
    return WEXITSTATUS(status);
}

int main(void) {
    @autoreleasepool {
        alarm(10);
        initializeEnvironment();
        ios_switchSession("pane-relay");
        FILE *errors = tmpfile();
        if (!errors) return 2;
        ios_setStreams(stdin, stdout, errors);
        ios_setenv("ASHELL_WORKER_PID", "1", 1);
        ios_setenv("TMUX_PANE", "%0", 1);
        ios_setenv("ASHELL_HOST_COMMANDS", "wasm wasmkit", 1);
        ios_setenv("ASHELL_WORKER_COMMANDS", "pane-tool", 1);
        NSString *catalog = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSArray *entry = @[@"unavailable.framework/unavailable", @"wasmkit", @"", @"no"];
        NSArray *local = @[@"MAIN", @"small_module", @"", @"no"];
        if (![@{@"wasm": entry, @"wasmkit": entry, @"pane-tool": entry, @"wasm3": local} writeToFile:catalog atomically:YES]) return 2;
        NSError *failure = addCommandList(catalog);
        [NSFileManager.defaultManager removeItemAtPath:catalog error:NULL];
        if (failure) return 2;
        if (run("wasm", "example.wasm") != 17) return 3;
        if (run("pane-tool", NULL) != 125) return 4;
        if (run("wasmkit", "example.wasm") != 17) return 5;
        if (run("wasm", "nnn.wasm") != 17 || ios_storeInteractive()) return 6;
        if (run("wasm", "reject/nnn.wasm") != 125 || ios_storeInteractive()) return 8;
        ios_startInteractive();
        if (run("wasm", "nnn.wasm") != 17 || !ios_storeInteractive()) return 9;
        if (run("wasm", "reject/nnn.wasm") != 125 || !ios_storeInteractive()) return 11;
        ios_stopInteractive();
        // A configured launcher may live in the host's Library/bin, which a
        // Documents-only pane cannot inspect. Dash asks ios_executable after PATH.
        ios_setenv("ASHELL_HOST_COMMANDS", "wasm wasmkit wasm3 host-launcher", 1);
        if (!ios_executable("host-launcher") || ios_executable("other-launcher") ||
            ios_executable("./host-launcher")) return 12;
        if (run("host-launcher", "argument") != 17) return 13;
        // A visible script still needs host routing after shebang expansion.
        NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *bin = [directory stringByAppendingPathComponent:@"Library/bin"];
        NSFileManager *files = NSFileManager.defaultManager;
        if (![files createDirectoryAtPath:bin withIntermediateDirectories:YES attributes:nil error:NULL]) return 14;
        // A symlink's own length says nothing about the module it points to.
        NSString *module = [directory stringByAppendingPathComponent:@"target"];
        NSString *link = [directory stringByAppendingPathComponent:@"link"];
        if (![files createSymbolicLinkAtPath:link withDestinationPath:module error:NULL]) return 17;
        if (run("wasm3", (char *)link.fileSystemRepresentation) != 17 ||
            run("wasm3", (char *)bin.fileSystemRepresentation) != 17) return 18;
        if (![files createFileAtPath:module contents:nil attributes:nil]) return 19;
        off_t cutoff = 10 * 1024 * 1024;
        if (truncate(module.fileSystemRepresentation, cutoff - 1) ||
            run("wasm3", (char *)link.fileSystemRepresentation) != 31) return 20;
        if (truncate(module.fileSystemRepresentation, cutoff) ||
            run("wasm3", (char *)link.fileSystemRepresentation) != 17) return 21;
        ios_setenv("HOME", directory.fileSystemRepresentation, 1);
        launcher = [bin stringByAppendingPathComponent:@"host-launcher"];
        NSString *other = [directory stringByAppendingPathComponent:@"host-launcher"];
        if (![@"#!/usr/bin/env python3.13\n" writeToFile:launcher atomically:YES
                   encoding:NSUTF8StringEncoding error:NULL] || chmod(launcher.fileSystemRepresentation, 0700) ||
            ![files copyItemAtPath:launcher toPath:other error:NULL]) return 14;
        int result = run((char *)launcher.fileSystemRepresentation, "argument");
        // An unrelated script with the same name must not reach the host broker.
        run((char *)other.fileSystemRepresentation, "argument");
        [files removeItemAtPath:directory error:NULL];
        if (result != 17) return 15;
        if (atomic_load(&forwarded) != 2) return 16;
        // The proxy continues running after the caller can reuse argv.
        reused = dispatch_semaphore_create(0);
        char name[] = "spawned-editor";
        char *args[] = {name, NULL}, *env[] = {NULL};
        thread_stdin = stdin;
        thread_stdout = stdout;
        thread_stderr = errors;
        pid_t child;
        if (ios_posix_spawn(&child, name, NULL, NULL, args, env)) return 23;
        name[0] = 0;
        dispatch_semaphore_signal(reused);
        int status;
        if (ios_wait4(child, &status, 0, NULL, NULL) != child ||
            !WIFEXITED(status) || WEXITSTATUS(status) != 125) return 24;
        thread_stderr = stderr;
        rewind(errors);
        char text[4096] = {0};
        fread(text, 1, sizeof(text) - 1, errors);
        ios_setStreams(stdin, stdout, stderr);
        fclose(errors);
        dprintf(2, "%s", text);
        if (!strstr(text, "spawned-editor: worker connection failed:")) return 25;
        if (!strstr(text, "pane-tool: worker connection failed:")) return 7;
        if (!strstr(text, strerror(EBUSY))) return 10;

        // Bash can exec wasmkit with a different cwd, argv[0] and environment.
        // The size rule still applies and a busy host must not fall back locally.
        ios_unsetenv("ASHELL_WORKER_PID");
        replaceCommand(@"shell-exec", @"shell_exec", false);
        replaceCommand(@"wasmkit", @"small_module", false);
        NSString *work = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        if (![files createDirectoryAtPath:work withIntermediateDirectories:NO attributes:nil error:NULL]) return 26;
        moduleDirectory = open(work.fileSystemRepresentation, O_DIRECTORY | O_RDONLY);
        int fd = openat(moduleDirectory, "nested.wasm", O_WRONLY | O_CREAT, 0600);
        if (fd < 0 || ftruncate(fd, cutoff - 1) || runReplacement("input.md") != 31) return 27;
        // argv[0] must not select sftp's terminal handling for wasmkit.
        ios_startInteractive();
        if (ftruncate(fd, cutoff) || runReplacement("input.md") != 17) return 28;
        if (runReplacement("busy-input.md") != 125) return 29;
        int before = atomic_load(&forwarded);
        if (runReplacement("invalid-\xff") != 125 || atomic_load(&forwarded) != before) return 30;
        merged = tmpfile();
        if (!merged || runReplacement("merged-input.md") != 125) return 31;
        rewind(merged);
        if (!fgets(text, sizeof(text), merged) || !strstr(text, "wasmkit: host connection failed:")) return 32;
        fclose(merged);
        merged = NULL;
        ios_stopInteractive();
        ios_useNativeTTY(true);
        moduleName = "nnn.wasm";
        if (runReplacement("input.md") != 17 || ios_storeInteractive()) return 33;
        moduleName = "reject/nnn.wasm";
        if (runReplacement("input.md") != 125 || ios_storeInteractive()) return 34;
        // An interrupt before the host returns a job belongs to the registered root.
        moduleName = "nnn.wasm";
        int interrupted = runReplacement("interrupt-input.md");
        if (interrupted != 130 || ios_storeInteractive()) {
            fprintf(stderr, "interrupt during admission returned %d\n", interrupted);
            return 35;
        }
        if (runReplacement("input.md") != 17 || ios_storeInteractive()) return 36;
        replaceCommand(@"shell-wrapper", @"shell_wrapper", false);
        replaceCommand(@"wrapper-step", @"wrapper_step", false);
        setenv("ASHELL_WORKER_PID", "1", 1);
        if (renameat(moduleDirectory, "nested.wasm", moduleDirectory, "wrapped.wasm")) return 37;
        int wrapped = runReplacement("wrapper");
        if (wrapped != 17) {
            fprintf(stderr, "wasmkit inside shell wrapper returned %d\n", wrapped);
            return 38;
        }
        if (ftruncate(fd, cutoff - 1) || runReplacement("wrapper") != 31) return 39;
        unsetenv("ASHELL_WORKER_PID");
        // The app also has a routing list. It must not forward to itself.
        if (ftruncate(fd, cutoff) || run("wasmkit", "wrapped.wasm") != 31) return 40;
        close(fd);
        close(moduleDirectory);
        [files removeItemAtPath:work error:NULL];
        return 0;
    }
}
