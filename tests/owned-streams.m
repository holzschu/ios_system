// Caller-owned command streams must survive command cleanup.
#import <Foundation/Foundation.h>
#import "ios_system.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>

// A registered shell command uses the same cleanup path as the built-in sh.
// Its streams belong to the embedding caller, rather than a pipeline.
int stream_shell_main(int argc, char **argv) {
    return fputs("command output\n", thread_stdout) == EOF ? 1 : 0;
}

static void timedOut(int signal) { _Exit(124); }

int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGALRM, timedOut);
        alarm(10);
        initializeEnvironment();
        static char session[] = "owned-streams-probe";
        ios_switchSession(session);
        FILE *input = tmpfile(), *output = tmpfile(), *error = tmpfile();
        if (!input || !output || !error) return 2;
        int descriptors[] = {fileno(input), fileno(output), fileno(error)};
        // Resolve the additive API at runtime so the same executable can expose
        // the old cleanup behavior when run against an unmodified framework.
        int (*registerStreams)(FILE *, FILE *, FILE *, void **) = dlsym(RTLD_DEFAULT, "ashell_register_owned_streams");
        void (*waitStreams)(void *) = dlsym(RTLD_DEFAULT, "ashell_wait_owned_streams");
        void (*unregisterStreams)(void **) = dlsym(RTLD_DEFAULT, "ashell_unregister_owned_streams");
        void *registration = NULL;
        bool overlap = argc == 2 && !strcmp(argv[1], "overlap");
        FILE *olderInput = NULL, *olderError = NULL;
        void *olderRegistration = NULL;
        if (overlap) {
            olderInput = tmpfile();
            olderError = tmpfile();
            if (!olderInput || !olderError || !registerStreams || !waitStreams || !unregisterStreams ||
                registerStreams(olderInput, output, olderError, &olderRegistration)) return 2;
        }
        if (registerStreams && (!waitStreams || !unregisterStreams || registerStreams(input, output, error, &registration))) return 2;
        ios_setStreams(input, output, error);
        replaceCommand(@"sh", @"stream_shell_main", false);
        if (overlap || (argc == 2 && !strcmp(argv[1], "async"))) {
            void (*watch)(FILE *, dispatch_semaphore_t, dispatch_semaphore_t) = dlsym(RTLD_DEFAULT, "watch_flush");
            if (!watch || !waitStreams) return 2;
            joinMainThread = false;
            dispatch_group_t group = dispatch_group_create();
            dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
            dispatch_semaphore_t flushing = dispatch_semaphore_create(0);
            dispatch_semaphore_t resume = dispatch_semaphore_create(0);
            dispatch_semaphore_t waiting = dispatch_semaphore_create(0);
            dispatch_semaphore_t idle = dispatch_semaphore_create(0);
            __block pid_t pid;
            dispatch_group_async(group, queue, ^{
                ios_switchSession(session);
                watch(output, flushing, resume);
                pid = ios_fork();
                ios_system("sh -c stream-fixture");
            });
            dispatch_semaphore_wait(flushing, DISPATCH_TIME_FOREVER);
            ios_waitpid(pid);
            dispatch_group_async(group, queue, ^{
                dispatch_semaphore_signal(waiting);
                waitStreams(overlap ? olderRegistration : registration);
                dispatch_semaphore_signal(idle);
            });
            dispatch_semaphore_wait(waiting, DISPATCH_TIME_FOREVER);
            bool early = !dispatch_semaphore_wait(idle, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC));
            dispatch_semaphore_signal(resume);
            dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
            fprintf(stderr, "%sstreams idle during dispatch flush=%d\n", overlap ? "older " : "", early);
            if (overlap) {
                unregisterStreams(&olderRegistration);
                int inputClosed = fclose(olderInput);
                int errorClosed = fclose(olderError);
                if (inputClosed || errorClosed) return 1;
            }
            if (early) return 1;
        } else {
            joinMainThread = true;
            ios_system("sh -c stream-fixture");
        }
        if (waitStreams) waitStreams(registration);
        int openStreams = 0;
        for (int i = 0; i < 3; i++) openStreams += fcntl(descriptors[i], F_GETFD) >= 0;
        dprintf(STDERR_FILENO, "caller streams still open: %d/3 %s\n", openStreams, openStreams == 3 ? "PASS" : "FAIL");
        // Do not dereference a FILE that the old framework has already freed.
        if (openStreams != 3) return 1;
        if (fputs("caller output\n", output) == EOF || fflush(output)) return 1;
        rewind(output);
        char actual[64] = {0};
        size_t length = fread(actual, 1, sizeof(actual) - 1, output);
        BOOL passed = length == strlen("command output\ncaller output\n") && !strcmp(actual, "command output\ncaller output\n");
        if (unregisterStreams) unregisterStreams(&registration);
        ios_setStreams(stdin, stdout, stderr);
        if (fclose(input) || fclose(output) || fclose(error)) return 1;
        alarm(0);
        dprintf(STDERR_FILENO, "caller stream read/write/close: %s\n", passed ? "PASS" : "FAIL");
        return passed ? 0 : 1;
    }
}
