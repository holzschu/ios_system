// Reject a coordinated write at the Foundation boundary, before a Dash thread starts.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "ios_system.h"
#import "ios_spawn.h"
#include <fcntl.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

static dispatch_semaphore_t launched, diagnostic, checked;
static pid_t refusedPid;

static int pauseDiagnostic(void *unused, const char *bytes, int length) {
    static bool paused;
    if (paused) return length;
    paused = true;
    dispatch_semaphore_signal(diagnostic);
    dispatch_semaphore_wait(checked, DISPATCH_TIME_FOREVER);
    return length;
}
static int refused;
static bool preserved;
static int result, staged = -1;
static bool replaced;

int replacement_main(int argc, char **argv) {
    replaced = true;
    return 17;
}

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
    FILE *saved = thread_stderr;
    FILE *capture = funopen(NULL, NULL, pauseDiagnostic, NULL, NULL);
    if (!capture || setvbuf(capture, NULL, _IONBF, 0)) return 3;
    thread_stderr = capture;
    refusedPid = ios_fork();
    result = ios_system("dash -c true > /dev/null");
    ios_waitpid(refusedPid);
    thread_stderr = saved;
    fclose(capture);
    method_setImplementation(method, original);
    struct sigaction action;
    preserved = sigaction(SIGWINCH, NULL, &action) == 0 && action.sa_handler == resize;
    int directory = open(".", O_RDONLY | O_DIRECTORY);
    char *args[] = {"refusal-replacement", NULL};
    char *env[] = {"PATH=/bin", NULL};
    int streams[] = {fileno(thread_stdin), fileno(thread_stdout), fileno(thread_stderr)};
    staged = ios_stage_command_exec(args[0], args, env, streams, directory);
    close(directory);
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
        diagnostic = dispatch_semaphore_create(0);
        checked = dispatch_semaphore_create(0);
        replaceCommand(@"refusal-parent", @"parent_main", false);
        replaceCommand(@"refusal-replacement", @"replacement_main", false);
        joinMainThread = false;
        pid_t parent = ios_fork();
        ios_system("refusal-parent");
        dispatch_semaphore_signal(launched);
        dispatch_semaphore_wait(diagnostic, DISPATCH_TIME_FOREVER);
        pid_t early = ios_full_waitpid(refusedPid, NULL, WNOHANG);
        dispatch_semaphore_signal(checked);
        fprintf(stderr, "waitpid during refusal diagnostic=%d\n", early);
        int status = -1;
        if (ios_full_waitpid(parent, &status, 0) != parent) return 2;
        int code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
        joinMainThread = true;
        pid_t next = ios_fork();
        int reused = ios_system("dash -c 'exit 23'");
        ios_waitpid(next);
        alarm(0);
        fprintf(stderr, "refused=%d status=%d SIGWINCH=%s next=%d\n",
                refused, result, preserved ? "preserved" : "lost", reused);
        fprintf(stderr, "stage=%d replaced=%d status=%d\n", staged, replaced, code);
        return !(early == 0 && staged == 0 && replaced && code == 17 && refused == 1 && result == 126 && preserved && reused == 23);
    }
}
