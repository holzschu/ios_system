#import <Foundation/Foundation.h>
#import "ios_system.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include "ios_error.h"
#include "ios_spawn.h"

int shell_dispatch_legacy_fixture(int argc, char **argv) {
    if (argc != 2 || strcmp(argv[1], "legacy-argument")) return 25;
    fputs("legacy-argument", thread_stdout);
    return 0;
}

int shell_dispatch_worker_fixture(int argc, char **argv) {
    if (argc != 1) return 25;
    int directory = open("worker-cwd", O_RDONLY | O_DIRECTORY);
    if (directory < 0) return 26;
    int streams[] = {fileno(thread_stdin), fileno(thread_stdout), fileno(thread_stderr)};
    char *args[] = {"/bin/sh", "-ec",
        "test -f cwd-witness; test \"$PATH\" = /shell-dispatch-path; "
        "dash -c 'printf nested'; "
        "printf '<%s|%s>\\n' \"$0\" \"$1\"; exit 23",
        "stock-probe", "two words; $HOME | *", NULL};
    char *env[] = {"PATH=/shell-dispatch-path", NULL};
    // The stock spawn broker resolves /bin/sh to its registered sh image.
    int error = ios_stage_registered_worker_exec("sh", args, env, streams, directory);
    close(directory);
    if (error) fprintf(thread_stderr, "stage stock sh: %s\n", strerror(error));
    return error == EBUSY ? 27 : (error ? 26 : 0);
}

static int checkCommand(const char *label, const char *path, char *const argv[],
                        const char *line, int expectedStatus, const char *expected) {
    FILE *output = tmpfile();
    if (!output) return 1;
    ios_setStreams(stdin, output, stderr);
    thread_stdout = output;
    pid_t pid = ios_fork();
    if (pid < 0) {
        ios_setStreams(stdin, stdout, stderr);
        thread_stdout = stdout;
        fclose(output);
        return 1;
    }
    int returned = line ? ios_system(line) : ios_execv(path, argv);
    int status = 0;
    pid_t waited = ios_full_waitpid(pid, &status, 0);
    fflush(output);
    rewind(output);
    char bytes[128] = {0};
    size_t count = fread(bytes, 1, sizeof(bytes) - 1, output);
    ios_setStreams(stdin, stdout, stderr);
    thread_stdout = stdout;
    fclose(output);
    int code = waited == pid && WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    bool passed = returned == expectedStatus && code == expectedStatus && count == strlen(expected) &&
        memcmp(bytes, expected, count) == 0;
    fprintf(stderr, "%s: %s (returned %d, waited %d, %zu bytes)\n",
            label, passed ? "PASS" : "FAIL", returned, code, count);
    if (!passed) fprintf(stderr, "expected %s, got %s\n", expected, bytes);
    return !passed;
}

static bool streamContainsExactly(FILE *stream, const char *expected) {
    char bytes[128];
    if (fflush(stream) || fseek(stream, 0, SEEK_SET)) return false;
    size_t count = fread(bytes, 1, sizeof(bytes), stream);
    return !ferror(stream) && count == strlen(expected) && memcmp(bytes, expected, count) == 0;
}

static int checkShellExecWithChildStreams(void) {
    FILE *input = tmpfile(), *output = tmpfile(), *error = tmpfile();
    if (!input || !output || !error) _Exit(2);
    if (fputs("  a 'quote' | $HOME\036\\\n", input) == EOF ||
        fflush(input) || fseek(input, 0, SEEK_SET)) _Exit(2);
    int inputFd = dup(fileno(input)), errorFd = dup(fileno(error));
    if (inputFd < 0 || errorFd < 0) _Exit(2);

    ios_setStreams(stdin, output, stderr);
    thread_stdout = output;
    pid_t pid = ios_fork();
    if (pid < 0 ||
        ios_setenv("ASHELL_WORKER_COMMANDS", "/bin/sh sh dash", 1) ||
        ios_setenv("ASHELL_WORKER_PID", "1", 1) ||
        ios_setenv("TMUX_PANE", "%1", 1) ||
        ios_dup2(inputFd, STDIN_FILENO) != STDIN_FILENO ||
        ios_dup2(errorFd, STDERR_FILENO) != STDERR_FILENO) _Exit(2);
    char *args[] = {"probe", "-c",
        "IFS= read -r line || exit 24; "
        "printf '%s|%s' \"$0\" \"$line\"; printf '[%s]\\n' \"$line\" >&2; exit 23", NULL};
    int returned = ios_execv("/bin/sh", args);
    int status = 0;
    pid_t waited = ios_full_waitpid(pid, &status, 0);
    int code = waited == pid && WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    bool stdoutExact = streamContainsExactly(output, "probe|  a 'quote' | $HOME\036\\");
    bool stderrExact = streamContainsExactly(error, "[  a 'quote' | $HOME\036\\]\n");
    ios_setStreams(stdin, stdout, stderr);
    thread_stdout = stdout;
    fclose(input);
    fclose(output);
    fclose(error);
    bool passed = returned == 23 && code == 23 && stdoutExact && stderrExact;
    fprintf(stderr, "shell exec with worker opt-in and child streams: %s "
            "(returned %d, waited %d, stdout %s, stderr %s)\n",
            passed ? "PASS" : "FAIL", returned, code,
            stdoutExact ? "exact" : "differs", stderrExact ? "exact" : "differs");
    return !passed;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2 || chdir(argv[1])) return 2;
        alarm(20);
        initializeEnvironment();
        ios_switchSession("shell-dispatch");
        joinMainThread = true;

        replaceCommand(@"shell-dispatch-legacy", @"shell_dispatch_legacy_fixture", false);
        int failed = checkCommand("ordinary sh -c forwards the command argument", NULL, NULL,
                                  "sh -c 'shell-dispatch-legacy' legacy-argument", 0, "legacy-argument");

        failed |= checkCommand("ordinary sh -ec forwards the command argument", NULL, NULL,
                               "sh -ec 'shell-dispatch-legacy' legacy-argument", 0, "legacy-argument");
        failed |= checkCommand("sh -co consumes the option name", NULL, NULL,
                               "sh -co errexit 'false; echo survived'", 1, "");
        failed |= checkCommand("sh rejects an unknown short option before -c", NULL, NULL,
                               "sh -Zc 'shell-dispatch-legacy' legacy-argument", 2, "");
        failed |= checkCommand("sh -c -o consumes the option name", NULL, NULL,
                               "sh -c -o errexit 'false; echo survived'", 1, "");

        NSString *dashNamedScript = @"printf '%s\\n' 'script named -c'\nexit 23\n";
        if (![dashNamedScript writeToFile:@"-c" atomically:YES encoding:NSUTF8StringEncoding error:NULL])
            return 2;
        failed |= checkCommand("sh -- -c runs the script", NULL, NULL, "sh -- -c", 23, "script named -c\n");
        failed |= checkCommand("sh - -c runs the script", NULL, NULL, "sh - -c", 23, "script named -c\n");
        failed |= checkCommand("sh rejects an unknown long option", NULL, NULL, "sh --command", 2, "");

        NSString *scriptBody = @"#!/bin/sh\n"
                                "[ \"$#\" -eq 3 ] && [ \"$1\" = script ] && [ -z \"$2\" ] || exit 25\n"
                                "printf '<%s>\\n' \"$3\"\n"
                                "exit 23\n";
        if (![scriptBody writeToFile:@"shell script" atomically:YES encoding:NSUTF8StringEncoding error:NULL])
            return 2;
        char *script[] = {"sh", "./shell script", "script", "", "two words; $HOME | *", NULL};
        failed |= checkCommand("sh script on the command line", NULL, NULL,
                               "sh './shell script' script '' 'two words; $HOME | *'",
                               23, "<two words; $HOME | *>\n");
        failed |= checkCommand("sh script", "sh", script, NULL, 23, "<two words; $HOME | *>\n");
        failed |= checkCommand("/bin/sh script selected by path", "/bin/sh", script, NULL,
                               23, "<two words; $HOME | *>\n");

        char *command[] = {"sh", "-ec",
            "test \"$0\" = probe; test \"$#\" -eq 2; test -z \"$1\"; "
            "value=$(printf '%s' \"$2\"); printf '<%s>\\n' \"$value\"; exit 23",
            "probe", "", "two words; $HOME | *", NULL};
        failed |= checkCommand("sh -ec with positional arguments", "sh", command, NULL,
                               23, "<two words; $HOME | *>\n");
        failed |= checkCommand("/bin/sh -ec selected by path", "/bin/sh", command, NULL,
                               23, "<two words; $HOME | *>\n");
        // Autoconf discovers the packaged placeholder and calls its absolute
        // path with a multiline command containing shell operators.
        NSString *bundled = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"bin/sh"];
        char *probe[] = {(char *)bundled.fileSystemRepresentation, "-c",
            "test \"$1\" = 'one two' &&\nprintf '%s' \"$1\"; exit 23", "check", "one two", NULL};
        failed |= checkCommand("bundled sh path", probe[0], probe, NULL, 23, "one two");

        char *literal[] = {"/bin/sh", "-c", "printf '%s' \"$1\"; exit 23",
                           "probe", "'\"\036\\", NULL};
        failed |= checkCommand("literal shell argv", "/bin/sh", literal, NULL, 23, "'\"\036\\");

        char *name[] = {"probe", "-c", "printf '%s' \"$0\"; exit 23", NULL};
        failed |= checkCommand("shell argv[0] supplies $0", "/bin/sh", name, NULL, 23, "probe");
        failed |= checkShellExecWithChildStreams();
        failed |= checkCommand("registry-selected /bin/sh in a worker", NULL, NULL,
                               "'\\/bin/sh' '-c' 'printf \"%s\" \"$0\"; exit 23'", 23, "/bin/sh");

        // The worker-facing command string is the form emitted for Samurai's spawn argv.
        failed |= checkCommand("Samurai /bin/sh -c", NULL, NULL,
                               "'/bin/sh' '-c' 'printf '\\''<%s>\\n'\\'' \"two words; \\$HOME | *\"; exit 23'",
                               23, "<two words; $HOME | *>\n");
        const char *redirected = "recipe output";
        if (unlink(redirected) && errno != ENOENT) return 2;
        char *recipe[] = {"/bin/sh", "-c",
                         "printf '%s\\n' \"two words\" > 'recipe output'; exit 23", NULL};
        failed |= checkCommand("/bin/sh recipe with redirect", "/bin/sh", recipe, NULL, 23, "");
        NSData *bytes = [NSData dataWithContentsOfFile:@(redirected)];
        NSData *expected = [@"two words\n" dataUsingEncoding:NSUTF8StringEncoding];
        if (![bytes isEqualToData:expected]) {
            fprintf(stderr, "recipe output bytes differ\n");
            failed = 1;
        }

        // A bare executable name still uses PATH. The canonical absolute shell does not.
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *wrapper = @"#!/bin/sh\n"
                             "[ \"$#\" -eq 1 ] && [ \"$1\" = 'two words' ] || exit 25\n"
                             "printf '<%s>\\n' \"$1\"\n"
                             "exit 23\n";
        if (![files createDirectoryAtPath:@"path-shadow" withIntermediateDirectories:YES attributes:nil error:NULL] ||
            ![wrapper writeToFile:@"path-shadow/sh" atomically:YES encoding:NSUTF8StringEncoding error:NULL] ||
            chmod("path-shadow/sh", 0700)) return 2;
        NSString *path = [NSString stringWithFormat:@"%@/path-shadow:%s", files.currentDirectoryPath, ios_getenv("PATH")];
        if (ios_setenv("PATH", path.UTF8String, 1)) return 2;
        char *shadow[] = {"sh", "two words", NULL};
        failed |= checkCommand("sh resolves through PATH", "sh", shadow, NULL, 23, "<two words>\n");

        NSString *home = [files.currentDirectoryPath stringByAppendingPathComponent:@"isolated-home"];
        NSString *documents = [home stringByAppendingPathComponent:@"Documents"];
        NSString *marker = [home stringByAppendingPathComponent:@"startup-marker"];
        NSString *profile = @"printf '%s\\n' login > \"$HOME/startup-marker\"\n";
        if (![files createDirectoryAtPath:documents withIntermediateDirectories:YES attributes:nil error:NULL] ||
            ![profile writeToFile:[home stringByAppendingPathComponent:@".profile"]
                       atomically:YES encoding:NSUTF8StringEncoding error:NULL] ||
            ![profile writeToFile:[documents stringByAppendingPathComponent:@".profile"]
                       atomically:YES encoding:NSUTF8StringEncoding error:NULL] ||
            (unlink(marker.fileSystemRepresentation) && errno != ENOENT) ||
            ios_setenv("HOME", home.UTF8String, 1)) return 2;
        char *loginName[] = {"-sh", "two words", NULL};
        failed |= checkCommand("PATH script with login-style argv[0]", "sh", loginName, NULL, 23, "<two words>\n");
        if ([files fileExistsAtPath:marker]) {
            fprintf(stderr, "PATH script unexpectedly read a login profile\n");
            failed = 1;
        }

        failed |= checkCommand("/bin/sh bypasses PATH", "/bin/sh", script, NULL, 23, "<two words; $HOME | *>\n");
        // Run this last because a successful image replacement takes over cwd.
        if (![files createDirectoryAtPath:@"worker-cwd" withIntermediateDirectories:YES attributes:nil error:NULL] ||
            ![@"cwd" writeToFile:@"worker-cwd/cwd-witness" atomically:YES
                        encoding:NSUTF8StringEncoding error:NULL]) return 2;
        replaceCommand(@"shell-dispatch-worker", @"shell_dispatch_worker_fixture", false);
        int originalDirectory = open(".", O_RDONLY | O_DIRECTORY);
        if (originalDirectory < 0) return 2;
        // Exhaust the outer and inner shell in turn, then leave exactly enough room for both shells.
        // A single leaked reservation would prevent the next nested call.
        extern int numDashCommands;
        int capacity = numDashCommands;
        for (int attempt = 0; attempt <= 9; attempt++) {
            numDashCommands = attempt < 2 ? attempt : 2;
            FILE *workerOutput = tmpfile();
            if (!workerOutput) return 2;
            ios_setStreams(stdin, workerOutput, stderr);
            thread_stdout = workerOutput;
            joinMainThread = false;
            pid_t workerPid = ios_fork();
            char *workerArgs[] = {"shell-dispatch-worker", NULL};
            int admission = workerPid < 0 ? errno :
                ios_start_registered_worker_root("shell-dispatch-worker", workerArgs);
            int status = 0;
            int code = !admission && ios_full_waitpid(workerPid, &status, 0) == workerPid && WIFEXITED(status)
                ? WEXITSTATUS(status) : -1;
            bool passed = attempt >= 2
                ? code == 23 && streamContainsExactly(workerOutput, "nested<stock-probe|two words; $HOME | *>\n")
                : code == (attempt ? ENOENT : 27) && streamContainsExactly(workerOutput, "");
            fprintf(stderr, "registered stock sh spawn: %s (admission %d, waited %d)\n",
                    passed ? "PASS" : "FAIL", admission, code);
            ios_setStreams(stdin, stdout, stderr);
            thread_stdout = stdout;
            fclose(workerOutput);
            failed |= !passed;
            if (ios_fchdir(originalDirectory)) return 2;
            if (!passed) break;
        }
        numDashCommands = capacity;
        close(originalDirectory);
        alarm(0);
        return failed;
    }
}
