// A worker without a connected host must reject the launch before dlopen.
#import "ios_system.h"
#include <unistd.h>
#include <sys/wait.h>
extern int ios_execv(const char *path, char *const argv[]);

int main(void) {
    @autoreleasepool {
        alarm(5);
        initializeEnvironment();
        ios_switchSession("host-admission");
        FILE *errors = tmpfile();
        if (!errors) return 2;
        ios_setStreams(stdin, stdout, errors);
        ios_setenv("ASHELL_WORKER_PID", "1", 1);
        ios_setenv("ASHELL_HOST_COMMANDS", "wasm wasm3 wasmkit python", 1);
        NSString *catalog = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSArray *entry = @[@"unavailable.framework/unavailable", @"wasmkit", @"", @"no"];
        if (![@{@"wasm": entry, @"wasmkit": entry, @"python": entry, @"pane-tool": entry} writeToFile:catalog atomically:YES]) return 2;
        NSError *failure = addCommandList(catalog);
        [NSFileManager.defaultManager removeItemAtPath:catalog error:NULL];
        if (failure) return 2;
        for (const char **name = (const char *[]){"wasm", "wasmkit", "python", NULL}; *name; name++) {
            pid_t pid = ios_fork();
            ios_system(*name);
            int status;
            if (ios_full_waitpid(pid, &status, 0) != pid || WEXITSTATUS(status) != 125) return 1;
        }
        // An explicitly isolated pane command must never fall back to local execution.
        ios_setenv("TMUX_PANE", "%0", 1);
        ios_setenv("ASHELL_WORKER_COMMANDS", "pane-tool", 1);
        char *args[] = {"pane-tool", NULL};
        pid_t child = ios_fork();
        ios_execv(args[0], args);
        int result;
        if (ios_full_waitpid(child, &result, 0) != child || WEXITSTATUS(result) != 125) return 1;
        rewind(errors);
        char text[4096] = {0};
        fread(text, 1, sizeof(text) - 1, errors);
        ios_setStreams(stdin, stdout, stderr);
        fclose(errors);
        dprintf(2, "%s", text);
        return strstr(text, "host execution required for wasm:") &&
            strstr(text, "host execution required for wasmkit:") &&
            strstr(text, "host execution required for python:") &&
            strstr(text, "worker execution required for pane-tool:") && !strstr(text, "Failed loading") ? 0 : 1;
    }
}
