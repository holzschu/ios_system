// Standalone broker fixture. Export the symbols with -Wl,-export_dynamic.
#import "ios_system.h"
#include <errno.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
extern int ios_execv(const char *path, char *const argv[]);

static atomic_int interactive;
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
    if (!strstr(command, "wasmkit")) return ENOEXEC;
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
int ashell_worker_poll(void *job, int *status) { return -EPIPE; }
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
        if (![@{@"wasm": entry, @"wasmkit": entry, @"pane-tool": entry} writeToFile:catalog atomically:YES]) return 2;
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
        rewind(errors);
        char text[4096] = {0};
        fread(text, 1, sizeof(text) - 1, errors);
        ios_setStreams(stdin, stdout, stderr);
        fclose(errors);
        dprintf(2, "%s", text);
        if (!strstr(text, "pane-tool: worker connection failed:")) return 7;
        if (!strstr(text, strerror(EBUSY))) return 10;
        return 0;
    }
}
