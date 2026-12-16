// Standalone broker fixture. Export the symbols with -Wl,-export_dynamic.
#import "ios_system.h"
#include "ios_spawn.h"
#include <errno.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/stat.h>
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

int ashell_worker_host_spawn(const char *command, const char *cwd, unsigned cols, unsigned rows,
                             const char *const *env, int *fd, void **job) {
    if (strstr(command, "host-launcher")) {
        int n = atomic_fetch_add(&forwarded, 1);
        if (!strstr(command, "argument")) return EINVAL;
        if (n == 0 && !strstr(command, "python3.13")) return disconnect(fd, job);
        if (n == 1 && strstr(command, "python3.13") && strstr(command, launcher.fileSystemRepresentation))
            return disconnect(fd, job);
        return EINVAL;
    }
    if (!strstr(command, "wasmkit") && !strstr(command, "wasm3")) return ENOEXEC;
    if (strstr(command, "nnn.wasm")) {
        if (!atomic_load(&interactive)) return EINVAL;
        if (strstr(command, "reject/")) return EBUSY;
    }
    return disconnect(fd, job);
}
int ashell_worker_host_poll(void *job, int *status) { *status = 17; return 1; }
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
        return 0;
    }
}
