// Reject a coordinated write at the Foundation boundary, before a Dash thread starts.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "ios_system.h"
#include <signal.h>
#include <unistd.h>

static dispatch_semaphore_t launched;
static int refused;
static bool preserved;
static int result;

static void resize(int number) {}

static void denyWrite(id coordinator, SEL selector, NSURL *url,
                      NSFileCoordinatorWritingOptions options, NSError **error,
                      void (^accessor)(NSURL *)) {
    refused++;
    *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EACCES userInfo:nil];
}

int parent_main(int argc, char **argv) {
    dispatch_semaphore_wait(launched, DISPATCH_TIME_FOREVER);
    signal(SIGWINCH, resize);
    Method method = class_getInstanceMethod(NSFileCoordinator.class,
        @selector(coordinateWritingItemAtURL:options:error:byAccessor:));
    IMP original = method_setImplementation(method, (IMP)denyWrite);
    pid_t pid = ios_fork();
    result = ios_system("dash -c true > /dev/null");
    ios_waitpid(pid);
    method_setImplementation(method, original);
    struct sigaction action;
    preserved = sigaction(SIGWINCH, NULL, &action) == 0 && action.sa_handler == resize;
    return 0;
}

int main(void) {
    @autoreleasepool {
        alarm(5);
        initializeEnvironment();
        char tag[] = "refused-coordination";
        ios_switchSession(tag);
        ios_setStreams(stdin, stdout, stderr);
        extern int numDashCommands;
        numDashCommands = 1;
        launched = dispatch_semaphore_create(0);
        replaceCommand(@"refusal-parent", @"parent_main", false);
        joinMainThread = false;
        pid_t parent = ios_fork();
        ios_system("refusal-parent");
        dispatch_semaphore_signal(launched);
        ios_waitpid(parent);
        joinMainThread = true;
        pid_t next = ios_fork();
        int reused = ios_system("dash -c 'exit 23'");
        ios_waitpid(next);
        alarm(0);
        fprintf(stderr, "refused=%d status=%d SIGWINCH=%s next=%d\n",
                refused, result, preserved ? "preserved" : "lost", reused);
        return !(refused == 1 && result == 126 && preserved && reused == 23);
    }
}
