#import <Foundation/Foundation.h>
#include "ios_system.h"
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <unistd.h>

extern int ios_execv_async(const char *, char *const []);
static dispatch_semaphore_t ready, inspect, checked, finish;
static char **(*command_environment)(void);
static bool isolated;
static pid_t (*command_pid)(void);
static pid_t readerPid, writerPid;

int environment_reader(int argc, char **argv) {
    (void)argc;
    (void)argv;
    // A reader may hold the shared stream lock until its producer starts.
    flockfile(thread_stdin);
    dispatch_semaphore_signal(ready);
    dispatch_semaphore_wait(inspect, DISPATCH_TIME_FOREVER);
    funlockfile(thread_stdin);
    readerPid = command_pid ? command_pid() : ios_currentPid();
    char **env = command_environment ? command_environment() : environmentVariables(ios_currentPid());
    for (; env && *env; env++)
        if (!strcmp(*env, "PIPELINE_MARKER=reader")) isolated = true;
    dispatch_semaphore_signal(checked);
    dispatch_semaphore_wait(finish, DISPATCH_TIME_FOREVER);
    return 0;
}

int environment_writer(int argc, char **argv) {
    (void)argc;
    (void)argv;
    writerPid = command_pid ? command_pid() : ios_currentPid();
    dispatch_semaphore_wait(checked, DISPATCH_TIME_FOREVER);
    return 0;
}

int main(void) {
    @autoreleasepool {
        alarm(15);
        initializeEnvironment();
        ios_switchSession("pipeline-environment");
        ios_setStreams(stdin, stdout, stderr);
        joinMainThread = false;
        command_environment = dlsym(RTLD_DEFAULT, "ios_commandEnvironment");
        command_pid = dlsym(RTLD_DEFAULT, "ios_commandPid");
        if (command_pid && command_pid() != -1) return 4;
        ready = dispatch_semaphore_create(0);
        inspect = dispatch_semaphore_create(0);
        checked = dispatch_semaphore_create(0);
        finish = dispatch_semaphore_create(0);
        char *reader[] = {"env-reader", NULL}, *writer[] = {"env-writer", NULL};
        pid_t first = ios_fork();
        if (first < 0 || ios_setenv("PIPELINE_MARKER", "reader", 1) ||
            ios_execv_async(reader[0], reader)) return 2;
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        pid_t second = ios_fork();
        if (second < 0 || ios_setenv("PIPELINE_MARKER", "writer", 1) ||
            ios_execv_async(writer[0], writer)) return 3;
        dispatch_semaphore_signal(inspect);
        ios_waitpid(second);
        dispatch_semaphore_signal(finish);
        ios_waitpid(first);
        dprintf(2, "%s: pipeline reader retained its own environment\n", isolated ? "PASS" : "FAIL");
        bool distinct = readerPid == first && writerPid == second && first != second;
        dprintf(2, "%s: pipeline commands retained their own PIDs\n", distinct ? "PASS" : "FAIL");
        return isolated && distinct ? 0 : 1;
    }
}
