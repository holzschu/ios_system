#import <Foundation/Foundation.h>
#import "ios_system.h"
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Usage: crash-handler [--worker] VARIANT — runs "crash-handler shell VARIANT" and prints its output.
// --worker marks this process as an a-Shell shell worker, as its environment does.
// Exit 124 means the shell never got control back.
static void timeout_handler(int number) { (void)number; _Exit(124); }

int main(int argc, char **argv) {
    bool worker = argc == 3 && strcmp(argv[1], "--worker") == 0;
    if (argc != 2 + worker) return 2;
    if (worker) setenv("ASHELL_WORKER_PID", "1", 1);
    else unsetenv("ASHELL_WORKER_PID");
    signal(SIGALRM, timeout_handler);
    alarm(10);
    initializeEnvironment();
    ios_switchSession("crash-handler");
    FILE *input = tmpfile(), *output = tmpfile(), *error = tmpfile();
    if (!input || !output || !error) return 2;
    ios_setStreams(input, output, error);
    joinMainThread = true;
    char command[64];
    snprintf(command, sizeof(command), "crash-handler shell %s", argv[1 + worker]);
    pid_t pid = ios_fork();
    ios_system(command);
    ios_waitpid(pid);
    char text[512];
    FILE *streams[] = {output, error};
    const char *names[] = {"stdout", "stderr"};
    for (int i = 0; i < 2; i++) {
        fflush(streams[i]);
        rewind(streams[i]);
        size_t length = fread(text, 1, sizeof(text) - 1, streams[i]);
        text[length] = 0;
        char line[700];
        int size = snprintf(line, sizeof(line), "%s: %s%s", names[i], text, length && text[length - 1] != '\n' ? "\n" : "");
        write(STDOUT_FILENO, line, size);
    }
    alarm(0);
    return 0;
}
