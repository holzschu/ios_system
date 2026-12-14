#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>
#include "ios_system.h"

extern int ios_execv_async(const char *, char *const []);

static const char session[] = "resize-foreground";
static dispatch_semaphore_t running, finish;
static int notice[2];
static _Thread_local volatile sig_atomic_t is_child;
static int (*publish)(int);

static void on_winch(int number) {
    if (number == SIGWINCH && is_child) (void)write(notice[1], "W", 1);
}
int resize_child_main(int argc, char **argv) {
    (void)argc; (void)argv;
    is_child = 1;
    if (signal(SIGWINCH, on_winch) == SIG_ERR) _Exit(6);
    sigset_t winch;
    sigemptyset(&winch);
    sigaddset(&winch, SIGWINCH);
    if (pthread_sigmask(SIG_UNBLOCK, &winch, NULL)) _Exit(6);
    int last = publish(ios_currentPid());
    dispatch_semaphore_signal(running);
    dispatch_semaphore_wait(finish, DISPATCH_TIME_FOREVER);
    publish(last);
    return 0;
}
int resize_outer_main(int argc, char **argv) {
    (void)argc; (void)argv;
    is_child = 0;
    char *const args[] = {"resize-child", NULL};
    pid_t child = ios_fork();
    if (ios_execv_async(args[0], args)) _Exit(5);
    ios_waitpid(child);
    return 0;
}
static void *run_outer(void *unused) {
    (void)unused;
    @autoreleasepool {
        ios_switchSession(session);
        pid_t outer = ios_fork();
        if (ios_system("resize-outer")) _Exit(4);
        ios_waitpid(outer);
    }
    return NULL;
}
int main(void) {
    @autoreleasepool {
        alarm(12);
        publish = dlsym(RTLD_DEFAULT, "ashell_pane_exchange_foreground_pid");
        if (!publish || pipe(notice)) return 2;
        running = dispatch_semaphore_create(0);
        finish = dispatch_semaphore_create(0);
        initializeEnvironment();
        ios_switchSession(session);
        ios_setContext(session);
        FILE *in = tmpfile(), *out = tmpfile(), *err = tmpfile();
        if (!in || !out || !err) return 2;
        ios_setStreams(in, out, err);
        is_child = 0;
        joinMainThread = true;
        pthread_t runner;
        if (pthread_create(&runner, NULL, run_outer, NULL)) return 4;
        if (dispatch_semaphore_wait(running, dispatch_time(DISPATCH_TIME_NOW, 4000000000))) return 4;
        ios_setWindowSize(91, 29, session);
        struct pollfd event = {.fd = notice[0], .events = POLLIN};
        char marker;
        bool delivered = poll(&event, 1, 800) == 1 && read(notice[0], &marker, 1) == 1 && marker == 'W';
        dispatch_semaphore_signal(finish);
        pthread_join(runner, NULL);
        if (!delivered) { puts("foreground nested command did not receive SIGWINCH"); return 3; }
        puts("PASS: foreground nested command received SIGWINCH");
        return 0;
    }
}
