// A synchronous command must not return while its auxiliary restores cwd.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "ios_system.h"
#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

static dispatch_semaphore_t restoring, primaryDone, release, returned;
static BOOL (*changeDirectory)(id, SEL, NSString *);
static _Thread_local bool auxiliary;
static pid_t child;
static bool cancelJoin;
static pid_t premature;
static void (*watchDetach)(dispatch_semaphore_t, dispatch_semaphore_t);
static char tag[] = "auxiliary-wait";
static void (*watchResize)(dispatch_semaphore_t);

static BOOL pauseRestore(id manager, SEL selector, NSString *path) {
    if (auxiliary) {
        auxiliary = false;
        dispatch_semaphore_signal(restoring);
        dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
    }
    return changeDirectory(manager, selector, path);
}

int wait_child_main(int argc, char **argv) {
    if (watchResize) watchResize(release);
    if (watchDetach) watchDetach(restoring, release);
    else auxiliary = true;
    return 0;
}

int wait_primary_main(int argc, char **argv) {
    child = ios_fork();
    ios_system("wait-child");
    dispatch_semaphore_wait(restoring, DISPATCH_TIME_FOREVER);
    if (watchDetach) {
        premature = ios_full_waitpid(child, NULL, WNOHANG);
        dispatch_semaphore_signal(release);
        return 0;
    }
    dispatch_semaphore_signal(primaryDone);
    if (watchResize && !cancelJoin) dispatch_semaphore_wait(returned, DISPATCH_TIME_FOREVER);
    return 0;
}

static void *runPrimary(void *context) {
    @autoreleasepool {
        ios_switchSession(tag);
        ios_system("wait-primary");
    }
    return NULL;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(5);
        int (*resizeResult)(void) = NULL;
        cancelJoin = argc == 2 && !strcmp(argv[1], "cancel");
        if (cancelJoin || (argc == 2 && !strcmp(argv[1], "resize"))) {
            watchResize = dlsym(RTLD_DEFAULT, "watch_resize");
            resizeResult = dlsym(RTLD_DEFAULT, "resize_result");
            if (!watchResize || !resizeResult) return 2;
        }
        if (argc == 2 && !strcmp(argv[1], "completion")) {
            watchDetach = dlsym(RTLD_DEFAULT, "watch_detach");
            if (!watchDetach) return 2;
        }
        initializeEnvironment();
        ios_switchSession(tag);
        ios_setStreams(stdin, stdout, stderr);
        replaceCommand(@"wait-primary", @"wait_primary_main", false);
        replaceCommand(@"wait-child", @"wait_child_main", false);
        joinMainThread = true;
        restoring = dispatch_semaphore_create(0);
        primaryDone = dispatch_semaphore_create(0);
        release = dispatch_semaphore_create(0);
        returned = dispatch_semaphore_create(0);
        if (watchDetach) {
            ios_system("wait-primary");
            ios_waitpid(child);
            ios_closeSession(tag);
            fprintf(stderr, "waitpid before auxiliary detach=%d\n", premature);
            return premature != 0;
        }
        Method method = class_getInstanceMethod(NSFileManager.class, @selector(changeCurrentDirectoryPath:));
        changeDirectory = (void *)method_setImplementation(method, (IMP)pauseRestore);
        if (cancelJoin) {
            void (*arm)(dispatch_semaphore_t) = dlsym(RTLD_DEFAULT, "cancel_during_resize");
            int (*releases)(void) = dlsym(RTLD_DEFAULT, "command_thread_releases");
            if (!arm || !releases) return 2;
            dispatch_semaphore_t joining = dispatch_semaphore_create(0);
            arm(joining);
            pthread_t caller;
            if (pthread_create(&caller, NULL, runPrimary, NULL)) return 3;
            dispatch_semaphore_wait(joining, DISPATCH_TIME_FOREVER);
            ios_setWindowSize(88, 30, tag);
            void *result;
            if (pthread_join(caller, &result) || result != PTHREAD_CANCELED) return 4;
            ios_waitpid(child);
            fprintf(stderr, "cancel during resize=%d releases=%d\n", resizeResult(), releases());
            return resizeResult() != 1 || releases() != 1;
        }
        dispatch_group_t observer = dispatch_group_create();
        __block bool early = false;
        dispatch_group_async(observer, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            dispatch_semaphore_wait(primaryDone, DISPATCH_TIME_FOREVER);
            if (watchResize) {
                ios_setWindowSize(88, 30, tag);
                dispatch_semaphore_signal(returned);
                return;
            }
            early = dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC)) == 0;
            dispatch_semaphore_signal(release);
        });
        pid_t before = ios_currentPid();
        ios_system("wait-primary");
        pid_t after = ios_currentPid();
        if (!watchResize) dispatch_semaphore_signal(returned);
        dispatch_group_wait(observer, DISPATCH_TIME_FOREVER);
        ios_waitpid(child);
        method_setImplementation(method, (IMP)changeDirectory);
        alarm(0);
        if (resizeResult) {
            fprintf(stderr, "auxiliary alive during resize=%d\n", resizeResult());
            return resizeResult() != 1 || before != after;
        }
        fprintf(stderr, "returned early=%d pid before=%d after=%d\n", early, before, after);
        return early || before != after;
    }
}
