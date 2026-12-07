#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include "ios_error.h"

extern int ios_system(const char *command);
extern pid_t ios_fork(void);
extern void ios_waitpid(pid_t pid);
extern int ios_getCommandStatus(void);

static void *fault(void *argument) {
    (void)argument;
    *(volatile int *)NULL = 1;
    return NULL;
}

// crash-handler fault: dereference NULL on the command thread.
// crash-handler thread: dereference NULL on a helper thread the command started.
// crash-handler stdio: fault inside fprintf to the shared stdout, holding its lock.
// crash-handler nullout: fault after setting thread_stdout to NULL.
// crash-handler badstream: fault with an invalid thread_stdin, so ending the command faults again.
// crash-handler pipe: get SIGPIPE twice, then dereference NULL on the command thread.
// crash-handler shell VARIANT: run "crash-handler VARIANT" as a nested command like a shell,
// then print its status and "alive".
int crash_handler_main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "fault") == 0) fault(NULL);
    if (argc == 2 && strcmp(argv[1], "stdio") == 0) fprintf(thread_stdout, "%s\n", (const char *)8);
    if (argc == 2 && strcmp(argv[1], "nullout") == 0) { thread_stdout = NULL; fault(NULL); }
    if (argc == 2 && strcmp(argv[1], "badstream") == 0) { thread_stdin = (FILE *)8; fault(NULL); }
    if (argc == 2 && strcmp(argv[1], "pipe") == 0) { raise(SIGPIPE); raise(SIGPIPE); fault(NULL); }
    if (argc == 2 && strcmp(argv[1], "thread") == 0) {
        pthread_t thread;
        if (pthread_create(&thread, NULL, fault, NULL)) return 2;
        pthread_join(thread, NULL);
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "shell") == 0) {
        char command[64];
        snprintf(command, sizeof(command), "crash-handler %s", argv[2]);
        pid_t pid = ios_fork();
        ios_system(command);
        ios_waitpid(pid);
        fprintf(thread_stdout, "status=%d\nalive\n", ios_getCommandStatus());
        fflush(thread_stdout);
        return 0;
    }
    return 2;
}
