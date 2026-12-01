#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>
#include "ios_system.h"
#include "../ios_spawn.h"

static bool attached;
static unsigned signalRequests;
static int mirrored;
static char firstSession[] = "first";
static char secondSession[] = "second";

// These are the interfaces the embedding app exports to ios_system.
void ashell_worker_spawn(void) {}
int ashell_worker_native_process_control(int operation, pid_t target, int value) {
    if (!attached) return -ENOTCONN;
    if (operation == IOS_WORKER_GETPID && target == 0 && value == 0) return 731;
    if (operation == IOS_WORKER_GETPGID && target == 12345 && value == 0) return -EPERM;
    if (operation == IOS_WORKER_SIGNAL) ++signalRequests;
    return -ESRCH;
}

int herdr_pane_exchange_foreground_pid(int pid) {
    int old = mirrored;
    mirrored = pid;
    return old;
}

int main(void) {
    @autoreleasepool {
        void *image = dlopen("@rpath/ios_system.framework/ios_system", RTLD_NOW | RTLD_NOLOAD);
        if (!image) { fprintf(stderr, "ios_system not loaded\n"); return 2; }
        pid_t (*runtimePID)(void) = dlsym(image, "getpid");
        pid_t (*runtimeGroup)(pid_t) = dlsym(image, "getpgid");
        int (*publish)(int) = dlsym(image, "ashell_pane_exchange_foreground_pid");
        int (*runtimeSignalGroup)(pid_t, int) = dlsym(image, "killpg");
        if (!runtimePID || !runtimeGroup || !publish || !runtimeSignalGroup) {
            fprintf(stderr, "missing native process or foreground entry point\n");
            return 3;
        }
        if (runtimePID() != NSProcessInfo.processInfo.processIdentifier || runtimeGroup(0) != getpgrp()) return 4;
        attached = true;
        if (runtimePID() != 731) return 5;
        errno = 0;
        if (runtimeGroup(12345) != -1 || errno != EPERM) return 6;
        errno = 0;
        if (runtimeSignalGroup(1, 0) != -1 || errno != ESRCH || signalRequests) return 10;
        attached = false;

        ios_switchSession(firstSession);
        if (publish(71) != 0 || mirrored != 71 || publish(72) != 71 || mirrored != 72) return 7;
        ios_switchSession(secondSession);
        if (publish(81) != 0 || mirrored != 81) return 8;
        ios_switchSession(firstSession);
        if (publish(0) != 72 || mirrored != 0) return 9;
        puts("PASS: native process dispatch, Darwin fallback and session foreground publication");
        return 0;
    }
}
