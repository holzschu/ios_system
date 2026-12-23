//
//  ios_system.m
//
//  Created by Nicolas Holzschuch on 17/11/2017.
//  Copyright © 2017 N. Holzschuch. All rights reserved.
//

#include <poll.h>
#include <sys/ioctl.h>
#include "ios_spawn.h"
#include "ios_pid_slots.h"
#include <stdatomic.h>
#import <UIKit/UIKit.h>

#include "ios_system.h"
#include <os/log.h>

// Log messages go to the unified log, category ios_system. The subsystem is the Info.plist value of
// iOS_system_log_subsystem, else the app's bundle identifier (an app extension uses its containing
// app's, which prefixes its own), else ios_system.
// NSLog keeps its format, so a device shows every %s and %@ argument as <private>:
// paths, names and errors are marked %{public}. A command line can carry a password
// or a token (curl -u user:password, VAR=value), so only its first word is public, and only
// when it names a command (a mistyped password does not):
// "%{public}.*s%s" with COMMAND_LOG_ARGS(command) logs that word, then the private rest.
static os_log_t ios_systemLog(void) {
    static os_log_t systemLog;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle* bundle = [NSBundle mainBundle];
        NSString* subsystem = [bundle objectForInfoDictionaryKey:@"iOS_system_log_subsystem"];
        if (![subsystem isKindOfClass:[NSString class]] || (subsystem.length == 0)) {
            subsystem = bundle.bundleIdentifier;
            if ((subsystem != nil) && [bundle.bundlePath hasSuffix:@".appex"]) {
                NSRange lastDot = [subsystem rangeOfString:@"." options:NSBackwardsSearch];
                if (lastDot.location != NSNotFound) subsystem = [subsystem substringToIndex:lastDot.location];
            }
        }
        if (subsystem.length == 0) subsystem = @"ios_system";
        systemLog = os_log_create(subsystem.UTF8String, "ios_system");
    });
    return systemLog;
}
#define ios_log(format, ...) os_log(ios_systemLog(), format, ##__VA_ARGS__)

static int commandLogLength(const char* command);
#define COMMAND_LOG_ARGS(command) commandLogLength(command), ((command) ? (command) : ""), ((command) ? (command) + commandLogLength(command) : "")

// ios_system(cmd): Executes the command in "cmd". The goal is to be a drop-in replacement for system(), as much as possible.
// We assume cmd is the command. If vim has prepared '/bin/sh -c "(command -arguments) < inputfile > outputfile",
// it is easier to remove the "/bin/sh -c" part before calling ios_system than inside ios_system.
// See example in (iVim) os_unix.c
//
// ios_executable(cmd): returns true if the command is one of the commands defined in ios_system, and can be executed.
// This is because mch_can_exe (called by executable()) checks for the existence of binaries with the same name in the
// path. Our commands don't exist in the path.
//
// ios_popen(cmd, type): returns a FILE*, executes cmd, and thread_output into input of cmd (if type=="w") or
// the reverse (if type == "r").

#include <pthread.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <termios.h>
#include <libgen.h> // for basename()
#include <dlfcn.h>  // for dlopen()/dlsym()/dlclose()
#include <mach-o/dyld.h>
#include <glob.h>   // for wildcard expansion
// Sideloading: when you compile yourself, as opposed to uploading on the app store
// If true, all commands are enabled + debug messages if dylib not found.
// If false, you get a smaller set, but compliance with AppStore rules.
// *Must* be false in the main branch releases.
// Commands that can be enabled only if sideLoading: chgrp, chown, df, id, w.
bool sideLoading = false;
// Should the main thread be joined (which means it takes priority over other tasks)?
// Default value is true, which makes sense for shell-like applications.
// Should be set to false if significant user interaction is carried by the app and
// the app takes responsibility for waiting for the command to terminate.
bool joinMainThread = true;
bool enableLLVMInterpreter = false;
static NSString* ios_bookmarkDictionaryName = @"bookmarkNames";
// Include file for getrlimit/setrlimit:
#include <sys/resource.h>
static struct rlimit limitFilesOpen;
extern void display_alert(NSString* title, NSString* message);


extern __thread int    __db_getopt_reset;
__thread FILE* thread_stdin;
__thread FILE* thread_stdout;
__thread FILE* thread_stderr;
__thread void* thread_context;

FILE* ios_stdin(void) {
    return thread_stdin;
}

FILE* ios_stdout(void) {
    return thread_stdout;
}

FILE* ios_stderr(void) {
    return thread_stderr;
}

void* ios_context(void) {
    return thread_context;
}

// Parameters for each session. We can have multiple sessions running in parallel.
typedef struct _sessionParameters {
    bool isMainThread;   // are we on the first command?
    char currentDir[MAXPATHLEN];
    char previousDirectory[MAXPATHLEN];
    char localMiniRoot[MAXPATHLEN];
    pthread_t current_command_root_thread; // thread ID of first command
    _Atomic int foregroundPid; // The foreground command published by Dash.
    _Atomic(pthread_t) lastThreadId; // thread ID of last command.
    bool lastThreadClaimed; // protected by auxiliaryMutex
    _Atomic(pthread_t) mainThreadId; // thread ID of parent command, if any (e.g. vim, which starts "sh -c cd dir && flake8 file")
    FILE* stdin;
    FILE* stdout;
    FILE* stderr;
    FILE* tty;
    FILE* commandTTY;
    FILE* splitCommandTTYInput;
    FILE* secretInput; // Borrowed from the nested worker; never protocol stdin.
    bool nativeTTY; // Native jobs use the actual descriptor terminal state.
    const void* context;
    _Atomic int global_errno; // written by command threads, read by the caller of ios_system
    int numCommandsAllocated;
    int numCommand;
    char** commandName;
    char columns[5];
    char lines[5];
    bool activePager;
} sessionParameters;

static void initSessionParameters(sessionParameters* sp) {
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    sp->isMainThread = TRUE;
    sp->current_command_root_thread = 0;
    atomic_init(&sp->foregroundPid, 0);
    sp->lastThreadId = 0;
    sp->lastThreadClaimed = false;
    sp->mainThreadId = 0;
    NSString* currentDirectory = [NSFileManager.defaultManager currentDirectoryPath];
    strcpy(sp->currentDir, [currentDirectory UTF8String]);
    strcpy(sp->previousDirectory, [currentDirectory UTF8String]);
    sp->localMiniRoot[0] = 0;
    sp->global_errno = 0;
    sp->stdin = stdin;
    sp->stdout = stdout;
    sp->stderr = stderr;
    sp->tty = stdin;
    sp->commandTTY = NULL;
    sp->splitCommandTTYInput = NULL;
    sp->secretInput = NULL;
    sp->nativeTTY = false;
    sp->context = nil;
    sp->numCommandsAllocated = 10; // 10 slots available to store commands, will realloc if more needed.
    sp->commandName = malloc(sizeof(char*) * sp->numCommandsAllocated);
    for (int i = 0; i < sp->numCommandsAllocated; i++) {
        sp->commandName[i] = malloc(sizeof(char) * NAME_MAX);
    }
    sp->commandName[0][0] = 0;
    sp->numCommand = 0;
    strcpy(sp->columns, "80");
    strcpy(sp->lines, "80");
    sp->activePager = FALSE;
}

void ios_setBookmarkDictionaryName(NSString* name) {
    ios_bookmarkDictionaryName = name;
}

const char* ios_getBookmarkedVersion(const char* p) {
    // p is a directory. Get the bookmarked version to make it shorter:
    NSString* pathString = [NSString stringWithUTF8String:p];
    NSString* privatePrefix = @"/private";
    if ([pathString hasPrefix:privatePrefix]) {
        pathString = [pathString substringFromIndex:[privatePrefix length]];
    }
    NSString *homePath;
    homePath = [[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject] stringByDeletingLastPathComponent];
    if ([homePath hasPrefix:privatePrefix]) {
        homePath = [homePath substringFromIndex:[privatePrefix length]];
    }
    // NSLog(@"ios_getBookmarkedVersion: %s %s", homePath.UTF8String, pathString.UTF8String);
    if ([pathString hasPrefix:homePath]) {
        pathString = [pathString stringByReplacingOccurrencesOfString:homePath withString:@"~"];
        return pathString.UTF8String;
    }
    if (ios_bookmarkDictionaryName == nil) {
        return p;
    }
    NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
    if (tildeExpansionDictionary == nil) {
        return p;
    }
    NSString* foundString = @"";
    for (NSString* bookmark in tildeExpansionDictionary) {
        NSString* bookmarkPath = tildeExpansionDictionary[bookmark];
        if ([bookmarkPath hasPrefix:privatePrefix]) {
            bookmarkPath = [bookmarkPath substringFromIndex:[privatePrefix length]];
        }
        if ([pathString hasPrefix:bookmarkPath]) {
            NSString* testString = [pathString stringByReplacingOccurrencesOfString:bookmarkPath withString:[@"~" stringByAppendingString: bookmark]];
            if ((foundString.length == 0) || (testString.length < foundString.length))
                foundString = testString;
        }
    }
    if (foundString.length > 0)
        return foundString.UTF8String;
    return p;
}

static NSMutableDictionary* sessionList;
static NSMutableDictionary* aliasDictionary;

// pointer to sessionParameters. thread-local variable so the entire system is thread-safe.
// The sessionParameters pointer is shared by all threads in the same session.
static __thread sessionParameters* currentSession = NULL;
// Python3 multiple interpreters:
// limit to 6 = 1 kernel, 4 notebooks, one extra.
static const int MaxPythonInterpreters = 6; // const so we can allocate an array
int numPythonInterpreters = MaxPythonInterpreters; // Apps can overwrite this
static bool PythonIsRunning[MaxPythonInterpreters];
static int currentPythonInterpreter = 0;
static bool showPythonInterpreterAlert = true;
// Same with perl:
static const int MaxPerlInterpreters = 4; // const so we can allocate an array
// cpan starts perl Makefile.PL, which starts perl -e print Version, so at least 3.
int numPerlInterpreters = MaxPerlInterpreters; // Apps can overwrite this
static bool PerlIsRunning[MaxPerlInterpreters];
static int currentPerlInterpreter = 0;
// same with TeX, with a twist:
static const int MaxTeXInterpreters = 2; // const so we can allocate an array
// (La)TeX can start another (La)TeX command for TikZ
int numTeXInterpreters = MaxTeXInterpreters; // Apps can overwrite this
static bool TeXIsRunning[MaxTeXInterpreters];
static int currentTeXInterpreter = 0;
NSArray *TeXcommands = nil; // initialized later
// Multiple dash:
// limit to 6 (for now)
static const int MaxDashCommands = 6; // const so we can allocate an array
int numDashCommands = MaxDashCommands; // Apps can overwrite this
static bool dashIsRunning[MaxDashCommands];
static int currentDashCommand = 0;
static pthread_mutex_t dashMutex = PTHREAD_MUTEX_INITIALIZER;

// Each Dash framework owns one parser stack. A shell entered by exec must
// reserve its copy too, before a nested script can start another interpreter.
static dispatch_group_t dashAvailable;

static int reserveDashInterpreter(bool wait) {
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC);
    pthread_mutex_lock(&dashMutex);
    int limit = MIN(numDashCommands, MaxDashCommands);
    while (limit > 0) {
        for (int i = 0; i < limit; i++) {
            int slot = (currentDashCommand + i) % limit;
            if (dashIsRunning[slot]) continue;
            dashIsRunning[slot] = true;
            currentDashCommand = (slot + 1) % limit;
            pthread_mutex_unlock(&dashMutex);
            return slot;
        }
        if (!wait) break;
        // A pending ios_fork still owns the PID lock. Wait for a release
        // without adding a pthread cancellation point before thread startup.
        if (!dashAvailable) {
            dashAvailable = dispatch_group_create();
            dispatch_group_enter(dashAvailable);
        }
        dispatch_group_t available = dashAvailable;
        pthread_mutex_unlock(&dashMutex);
        if (dispatch_group_wait(available, deadline)) return -1;
        pthread_mutex_lock(&dashMutex);
    }
    pthread_mutex_unlock(&dashMutex);
    return -1;
}

static void releaseDashInterpreter(int slot) {
    pthread_mutex_lock(&dashMutex);
    dashIsRunning[slot] = false;
    if (dashAvailable) {
        dispatch_group_leave(dashAvailable);
        dashAvailable = nil;
    }
    pthread_mutex_unlock(&dashMutex);
}

// multiple ssh (limit to 2):
static const int MaxSshCommands = 2; // const so we can allocate an array
int numSshCommands = MaxSshCommands; // Apps can overwrite this
static bool sshIsRunning[MaxSshCommands];
static int currentSshCommand = 0;
// we need the ability to run 2 rsync commands for local rsync:
static const int MaxRsyncCommands = 2; // const so we can allocate an array
int numRsyncCommands = MaxRsyncCommands; // Apps can overwrite this
static bool rsyncIsRunning[MaxRsyncCommands];
static int currentRsyncCommand = 0;
// prevent the user from running multiple curl commands too:
static bool curlIsRunning = false;
// prevent the user from running multiple scp commands as well (one is fine):
static bool scpIsRunning = false;


// pointers for sh sessions:
char* sh_session = "sh_session";

static void recordPidStatus(int status);

// replace system-provided exit() by our own:
extern void ios_storeCommandStatus(int status);
extern void ios_storePidStatus(pid_t pid, int status);
extern int ios_pidStatus(pid_t pid);
void ios_exit(int n) {
    ios_storeCommandStatus(n);
    if (currentSession != NULL) {
        currentSession->global_errno = n;
    }
    recordPidStatus(n);
    pthread_exit(NULL);
}

void set_session_errno(int n) {
    if (currentSession != NULL) {
        currentSession->global_errno = n;
    }
}

// Replace standard abort and exit functions with ours:
// We also do this using #define, but this is for the unmodified code.
void abort(void) {
    ios_exit(1);
}
void exit(int n) {
    ios_exit(n);
}
void _exit(int n) {
    ios_exit(n);
}
//

int canSetSignal() {
    if ((currentSession == NULL) || (currentSession->context == NULL)) {
        return 1;
    }
    char* sessionId = (char*)currentSession->context;
    if (strcmp(sessionId, "inExtension") == 0) {
        return 0;
    }
    return 1;
}

#undef signal
sig_t ios_signal(int value, sig_t function) {
    // intercept calls to signal, prevent signal from doing anything when running in-extension.
    // So that an in-extension command cannot break the signal handling from an in-app command.
    if (canSetSignal()) {
        return signal(value, function);
    } else {
        return NULL;
    }
}

NSString *ios_getLogicalPWD(const void* sessionId) {
    id sessionKey = @((NSUInteger)sessionId);
    if (sessionList == nil) {
        return nil;
    }
    sessionParameters *session = (sessionParameters*)[[sessionList objectForKey: sessionKey] pointerValue];
    if (session == nil) {
        return nil;
    }
    return @(session->currentDir);
}

#undef getenv
static bool signalForegroundWindowChange(sessionParameters *session);

// An auxiliary can finish before pthread_create returns. Serialize publication
// with its cleanup and signal delivery, never with the join.
static pthread_mutex_t auxiliaryMutex = PTHREAD_MUTEX_INITIALIZER;

void ios_setWindowSize(int width, int height, const void* sessionId) {
    // You can set the window size for a session that is not currently running (e.g. because "sh_session" is running).
    // So we set it without calling ios_switchSession:
    sessionParameters* resizedSession;

    id sessionKey = @((NSUInteger)sessionId);
    if (sessionList == nil) {
        return;
    }
    resizedSession = (sessionParameters*)[[sessionList objectForKey: sessionKey] pointerValue];
    if (resizedSession == nil) {
        return;
    }

    sprintf(resizedSession->columns, "%d", MIN(width, 9999));
    sprintf(resizedSession->lines, "%d", MIN(height, 9999));
    // Dash can publish a nested command while the legacy slots refer to the shell.
    if (signalForegroundWindowChange(resizedSession)) return;
    if (resizedSession->current_command_root_thread != NULL) {
        pthread_kill(resizedSession->current_command_root_thread, SIGWINCH);
    }
    // A snapshot alone cannot keep the auxiliary alive until pthread_kill.
    pthread_mutex_lock(&auxiliaryMutex);
    pthread_t lastThread = resizedSession->lastThreadId;
    if (lastThread != NULL) {
        pthread_kill(lastThread, SIGWINCH);
    }
    pthread_mutex_unlock(&auxiliaryMutex);
    pthread_t mainThread = resizedSession->mainThreadId; // one load: cleanup_function can clear it in between
    if (mainThread != NULL) {
        pthread_kill(mainThread, SIGWINCH);
    }
}

int ios_getWindowSize(int *columns, int *rows, const void* sessionId) {
    if ((columns == NULL) || (rows == NULL) || (sessionId == NULL)) return EINVAL;
    id sessionKey = @((NSUInteger)sessionId);
    sessionParameters* session = (sessionParameters*)[[sessionList objectForKey: sessionKey] pointerValue];
    if (session == NULL) return ENOENT;
    *columns = atoi(session->columns);
    *rows = atoi(session->lines);
    return 0;
}

extern char* libc_getenv(const char* variableName);
static char randomValue[6];
char * ios_getenv(const char *name) {
    // intercept calls to getenv("COLUMNS") / getenv("LINES")
    if (strcmp(name, "COLUMNS") == 0) {
        return currentSession->columns;
    }
    if (strcmp(name, "LINES") == 0) {
        return currentSession->lines;
    }
    if (strcmp(name, "ROWS") == 0) {
        return currentSession->lines;
    }
    if (strcmp(name, "PWD") == 0) {
        return currentSession->currentDir;
    }
    if (strcmp(name, "RANDOM") == 0) {
        sprintf(randomValue, "%d", random()&0x7FFF);
        return randomValue;
    }
    return libc_getenv(name);
}

void ios_IsMainThread(bool value) {
    currentSession->isMainThread = value;
}

int ios_getCommandStatus(void) {
    if (currentSession != NULL) return currentSession->global_errno;
    else return 0;
}

extern const char* ios_progname(void) {
    if (currentSession != NULL) {
        if (currentSession->numCommand <= 0)
            return currentSession->commandName[0];
        else
            return currentSession->commandName[currentSession->numCommand - 1];
    }
    else return getprogname();
}

const char* ios_expandtilde(const char *login) {
    // expand "~something" with the content of userPreference dictionary (to be set by each app)
    // About the same behaviour as:
    // struct passwd *pw = getpwnam(name);
    // return pw ? pw->pw_dir : 0;
    NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
    if (tildeExpansionDictionary != nil) {
        NSString* name = [NSString stringWithUTF8String:login];
        NSString* expandedPath = tildeExpansionDictionary[name];
        if (expandedPath != nil) {
            return [expandedPath UTF8String];
        }
    }
    return NULL;
}

typedef struct _functionParameters {
    int argc;
    char** argv;
    char** argv_ref;
    int (*function)(int ac, char** av);
    FILE *stdin, *stdout, *stderr;
    void* context;
    void* dlHandle;
    bool isPipeIn;
    bool isPipeOut;
    bool isPipeErr;
    bool backgroundCommand;
    int  numInterpreter;
    int webAssemblyOrder;
    bool storeRootThread;
    bool dashInterpreter;
    sessionParameters* session;
    struct sigaction savedSignalActions[NSIG];
    bool savedSignalActionsValid[NSIG];
    void *savedSignalImageBases[NSIG];
    char *savedSignalImagePaths[NSIG];
    struct _functionParameters *nextSignalCommand;
    void *ownedStreams;
    void *inputOwner;
    struct _functionParameters *ownedNext;
    pthread_t ownedThread;
    bool ownedRunning, commandStarted, storeMainThread;
    pid_t pid;
    bool workerEligible, asyncSpawn, requiresPaneWorker, restorePaneInput;
    struct workerExec *replacement;
    char *registeredRootImage; // A typed root's identity is separate from argv[0].
    const char *hostCommand; // Borrowed from argv or a literal until cleanup.
    bool returnedNormally;
    int cancellationSignal;
    pthread_t signalThread;
} functionParameters;

// Set by ios_execv/ios_execv_async for the duration of the ios_system call that creates the child.
static __thread bool spawnedChild = false;
static __thread bool spawnAsync = false;

// Exit status of each virtual pid, so concurrent commands do not share the session's global_errno.
#define IOS_PID_STATUS_SLOTS IOS_PID_SLOTS
// The worker proxy thread for each virtual pid; other threads sharing that pid receive signals normally.
static _Atomic(pthread_t) pidWorkerThread[IOS_PID_STATUS_SLOTS];
static _Atomic int pidWorkerSignal[IOS_PID_STATUS_SLOTS];
static pthread_mutex_t pidUsageMutex = PTHREAD_MUTEX_INITIALIZER;
static struct rusage pidUsage[IOS_PID_STATUS_SLOTS];
static bool pidUsageAvailable[IOS_PID_STATUS_SLOTS];
static bool pidWasSpawned[IOS_PID_STATUS_SLOTS];
static bool pidWorkerReaping[IOS_PID_STATUS_SLOTS];
// Protected by pidUsageMutex. Request -1 means the proxy has started cleanup.
static int pidWorkerKillRequest[IOS_PID_STATUS_SLOTS];
static int pidWorkerWaitSignal[IOS_PID_STATUS_SLOTS];
extern pid_t ios_reserveWorkerPid(void);
extern void ios_storeWorkerThread(pid_t pid, pthread_t thread);
extern void ios_dropWorkerPid(pid_t pid);
extern void ios_waitForThreadCompletion(pid_t pid);

// pid of the command running on this thread, so exit() can record its status too.
static __thread pid_t commandPid = -1;
static __thread functionParameters *runningCommand;
static int freeWorkerExec(struct workerExec *);
static int runWorkerExec(functionParameters *);

bool ios_is_registered_worker_root(void) {
    return runningCommand && runningCommand->registeredRootImage;
}

// Allocation owns adapter state, including slots claimed without ios_system.
void ios_resetPidWorkerState(pid_t pid) {
    if (pid < 0 || pid >= IOS_PID_STATUS_SLOTS) return;
    atomic_store(&pidWorkerThread[pid], NULL);
    atomic_store(&pidWorkerSignal[pid], 0);
    pthread_mutex_lock(&pidUsageMutex);
    pidWasSpawned[pid] = false;
    pidUsageAvailable[pid] = false;
    pidWorkerKillRequest[pid] = 0;
    pidWorkerWaitSignal[pid] = 0;
    pthread_mutex_unlock(&pidUsageMutex);
}

static void recordPidStatus(int status) {
    ios_storePidStatus(commandPid, status);
}

static void abandonWorkerReap(void *argument) {
    pid_t pid = *(pid_t *)argument;
    pthread_mutex_lock(&pidUsageMutex);
    pidWorkerReaping[pid] = false;
    pthread_mutex_unlock(&pidUsageMutex);
}

pid_t ios_peek_worker(pid_t pid) {
    if (pid <= 0 || pid >= IOS_PID_STATUS_SLOTS) { errno = ECHILD; return -1; }
    pthread_mutex_lock(&pidUsageMutex);
    if (!pidWasSpawned[pid] || pidWorkerReaping[pid]) {
        pthread_mutex_unlock(&pidUsageMutex);
        errno = ECHILD;
        return -1;
    }
    // A proxy publishes its wait result before clearing the thread ID. Use
    // the same readiness check as WNOHANG but leave the reap claim untouched.
    pid_t result = ios_getThreadId(pid) == 0 ? pid : 0;
    pthread_mutex_unlock(&pidUsageMutex);
    return result;
}

pid_t ios_wait4(pid_t pid, int *status, int options, struct rusage *usage, int *available) {
    if (available) *available = 0;
    if (usage) memset(usage, 0, sizeof(*usage));
    if ((options != 0 && options != WNOHANG) || (usage && !available)) { errno = EINVAL; return -1; }
    if (pid <= 0 || pid >= IOS_PID_STATUS_SLOTS) { errno = ECHILD; return -1; }
    pthread_mutex_lock(&pidUsageMutex);
    if (!pidWasSpawned[pid] || pidWorkerReaping[pid]) {
        pthread_mutex_unlock(&pidUsageMutex);
        errno = ECHILD;
        return -1;
    }
    if (options == WNOHANG && ios_getThreadId(pid) != 0) {
        pthread_mutex_unlock(&pidUsageMutex);
        return 0;
    }
    pidWorkerReaping[pid] = true;
    pthread_mutex_unlock(&pidUsageMutex);

    pthread_cleanup_push(abandonWorkerReap, &pid);
    if (options == 0) ios_waitForThreadCompletion(pid);
    // The proxy has published its status and the slot remains reserved until reap.
    int exitCode = status ? ios_pidStatus(pid) : 0;
    pthread_mutex_lock(&pidUsageMutex);
    if (status) *status = W_EXITCODE(pidWorkerWaitSignal[pid] ? 0 : exitCode, pidWorkerWaitSignal[pid]);
    if (usage && pidUsageAvailable[pid]) *usage = pidUsage[pid];
    if (available) *available = pidUsageAvailable[pid];
    pidWasSpawned[pid] = false;
    pidWorkerReaping[pid] = false;
    pthread_mutex_unlock(&pidUsageMutex);
    pthread_cleanup_pop(0);
    // Allow the allocator to overwrite status only after the reap has copied it.
    ios_dropWorkerPid(pid);
    return pid;
}

int ios_kill_worker(pid_t pid, int sig) {
    if (sig < 0 || sig >= NSIG) return EINVAL;
    if (pid <= 0) return ENOTSUP; // No worker process groups.
    if (pid >= IOS_PID_STATUS_SLOTS) return ESRCH;
    pthread_mutex_lock(&pidUsageMutex);
    int result = 0;
    if (!pidWasSpawned[pid]) result = ESRCH;
    else if (sig != 0 && sig != SIGHUP && sig != SIGINT && sig != SIGQUIT && sig != SIGKILL && sig != SIGTERM)
        result = ENOTSUP;
    // Signal zero and an already-completing child need no proxy signal.
    else if (sig != 0 && pidWorkerKillRequest[pid] == 0) {
        pthread_t thread = atomic_load(&pidWorkerThread[pid]);
        if (thread == NULL || ios_getThreadId(pid) != thread) result = ESRCH;
        else {
            pidWorkerKillRequest[pid] = sig;
            result = pthread_cancel(thread);
            if (result) pidWorkerKillRequest[pid] = 0;
        }
    }
    pthread_mutex_unlock(&pidUsageMutex);
    return result;
}

static pthread_mutex_t commandSignalMutex = PTHREAD_MUTEX_INITIALIZER;
static functionParameters *runningSignalCommands = NULL;

static bool signalForegroundWindowChange(sessionParameters *session) {
    bool signaled = false;
    pthread_mutex_lock(&commandSignalMutex);
    int pid = atomic_load(&session->foregroundPid);
    if (pid > 0) {
        for (functionParameters *command = runningSignalCommands; command; command = command->nextSignalCommand) {
            if (command->session != session || command->pid != pid) continue;
            signaled = pthread_kill(command->signalThread, SIGWINCH) == 0;
            break;
        }
    }
    pthread_mutex_unlock(&commandSignalMutex);
    return signaled;
}

extern pthread_mutex_t pid_mtx;
extern bool ios_lockExecPid(pid_t pid);
extern void ios_unlockPid(void);
extern void ios_cleanupBegin(void);
extern void ios_cleanupEnd(void);
extern void ios_cleanupWait(void);

// Commands that end in the middle of a pipeline wait here until the first command of the pipeline has ended.
static pthread_mutex_t rootThreadMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t rootThreadCleared = PTHREAD_COND_INITIALIZER;

static void clearRootThread(sessionParameters *session) {
    pthread_mutex_lock(&rootThreadMutex);
    session->current_command_root_thread = 0;
    pthread_cond_broadcast(&rootThreadCleared);
    pthread_mutex_unlock(&rootThreadMutex);
}
extern pid_t ios_restoreCommandThread(pthread_t thread, bool background);
extern void ios_completeCommandThread(pid_t pid, pthread_t thread);
extern pid_t ios_releaseFailedReservation(void);
extern void ios_releaseBackgroundThreadId(pid_t pid);
extern void ios_storeThreadIdForPid(pid_t pid, pthread_t thread);
extern pid_t ios_callerReservedPid(void);
extern int startedPreparingWebAssemblyCommand(void);
extern __thread int currentWebAssemblyCommandOrder;

// Embedders may lend FILEs whose lifetime exceeds an individual command.
typedef struct ownedStreams {
    FILE *streams[3];
    unsigned active;
    bool cancelled;
    functionParameters *commands;
    pthread_cond_t idle;
    struct ownedStreams *next;
} ownedStreams;
static pthread_mutex_t ownedStreamsMutex = PTHREAD_MUTEX_INITIALIZER;
static ownedStreams *registeredStreams;
static __thread ownedStreams *currentOwnedStreams;

int ashell_register_owned_streams(FILE *input, FILE *output, FILE *error, void **registration) {
    if (!input || !output || !error || !registration || *registration) return EINVAL;
    ownedStreams *entry = malloc(sizeof(*entry));
    if (!entry) return ENOMEM;
    int result = pthread_cond_init(&entry->idle, NULL);
    if (result) { free(entry); return result; }
    entry->streams[0] = input;
    entry->streams[1] = output;
    entry->streams[2] = error;
    entry->active = 0;
    entry->cancelled = false;
    entry->commands = NULL;
    pthread_mutex_lock(&ownedStreamsMutex);
    entry->next = registeredStreams;
    registeredStreams = entry;
    pthread_mutex_unlock(&ownedStreamsMutex);
    *registration = entry;
    return 0;
}

static bool callerOwnsStream(FILE *stream) {
    if (!stream) return false;
    bool found = false;
    pthread_mutex_lock(&ownedStreamsMutex);
    for (ownedStreams *entry = registeredStreams; entry && !found; entry = entry->next)
        for (int i = 0; i < 3; i++)
            if (stream == entry->streams[i]) found = true;
    pthread_mutex_unlock(&ownedStreamsMutex);
    return found;
}

// Keep a command input pipe alive without replacing its tree cancellation owner.
int ashell_register_command_input(FILE *input, void **registration) {
    return ashell_register_owned_streams(input, input, input, registration);
}

// Retain pending descendants before pthread_create, even with all streams redirected.
static void prepareOwnedCommand(functionParameters *parameters) {
    pthread_mutex_lock(&ownedStreamsMutex);
    ownedStreams *found = currentOwnedStreams;
    // Prefer the tree's output registration over a newer stdin-only lease.
    for (ownedStreams *entry = registeredStreams; entry && !found; entry = entry->next)
        for (int i = 1; i < 3; i++)
            if (entry->streams[i] == parameters->stdout || entry->streams[i] == parameters->stderr)
                found = entry;
    for (ownedStreams *entry = registeredStreams; entry && !found; entry = entry->next)
        if (entry->streams[0] == parameters->stdin) found = entry;
    parameters->inputOwner = NULL;
    // A redirected command can still read the session tty through ios_opentty.
    for (ownedStreams *entry = registeredStreams; entry; entry = entry->next) {
        if (entry != found && (entry->streams[0] == parameters->stdin ||
            (parameters->session && entry->streams[0] == parameters->session->tty))) {
            parameters->inputOwner = entry;
            entry->active++;
            break;
        }
    }
    parameters->ownedStreams = found;
    parameters->ownedRunning = false;
    parameters->commandStarted = false;
    parameters->ownedThread = NULL;
    parameters->ownedNext = NULL;
    if (found) {
        parameters->ownedNext = found->commands;
        found->commands = parameters;
        found->active++;
    }
    pthread_mutex_unlock(&ownedStreamsMutex);
}

static void leaveOwnedCommand(functionParameters *parameters) {
    ownedStreams *entry = parameters->ownedStreams;
    ownedStreams *inputOwner = parameters->inputOwner;
    if (!entry && !inputOwner) return;
    pthread_mutex_lock(&ownedStreamsMutex);
    if (inputOwner && --inputOwner->active == 0)
        pthread_cond_broadcast(&inputOwner->idle);
    parameters->inputOwner = NULL;
    if (!entry) {
        pthread_mutex_unlock(&ownedStreamsMutex);
        return;
    }
    functionParameters **command = &entry->commands;
    while (*command && *command != parameters) command = &(*command)->ownedNext;
    if (*command) {
        *command = parameters->ownedNext;
        if (--entry->active == 0) pthread_cond_broadcast(&entry->idle);
    }
    pthread_mutex_unlock(&ownedStreamsMutex);
}

int ashell_cancel_owned_streams(void *registration) {
    ownedStreams *entry = registration;
    if (!entry) return EINVAL;
    int error = 0;
    pthread_mutex_lock(&ownedStreamsMutex);
    entry->cancelled = true;
    for (functionParameters *command = entry->commands; command; command = command->ownedNext) {
        if (!command->ownedRunning) continue;
        int result = pthread_cancel(command->ownedThread);
        if (result && result != ESRCH && !error) error = result;
    }
    pthread_mutex_unlock(&ownedStreamsMutex);
    return error;
}

static bool ownedCommandCancelled(functionParameters *parameters) {
    pthread_mutex_lock(&ownedStreamsMutex);
    ownedStreams *entry = parameters->ownedStreams;
    bool cancelled = entry && entry->cancelled;
    pthread_mutex_unlock(&ownedStreamsMutex);
    return cancelled;
}

static void *run_function(void *parameters);
static void cleanup_function(void *parameters);

// The caller publishes completion once it has finished using the streams.
static pid_t failOwnedCommand(functionParameters *parameters, int error) {
    pid_t pid = ios_releaseFailedReservation();
    sessionParameters *session = parameters->session;
    fprintf(parameters->stderr, "Cannot start native command: %s\n", strerror(error));
    parameters->argv_ref = parameters->argv;
    cleanup_function(parameters);
    session->global_errno = 126;
    return pid;
}

static int createOwnedCommand(volatile pthread_t *thread, functionParameters *parameters, bool auxiliary) {
    prepareOwnedCommand(parameters);
    // Experimental: increase the thread stack size for wasm3
    pthread_attr_t thread_attr;
    pthread_attr_init(&thread_attr);
    size_t tmp_size=0;
    if (strcmp(parameters->argv[0], "wasm3") == 0) {
        pthread_attr_setstacksize(&thread_attr , 1024 * 1024);
    }
    if (auxiliary) pthread_mutex_lock(&auxiliaryMutex);
    int error = pthread_create((pthread_t *)thread, &thread_attr, run_function, parameters);
    if (auxiliary) {
        if (!error) {
            if (!currentSession->lastThreadId) {
                currentSession->lastThreadId = *thread;
                currentSession->lastThreadClaimed = false;
            } else {
                pthread_detach(*thread);
            }
        }
        pthread_mutex_unlock(&auxiliaryMutex);
    }
    return error;
}

static void unlockOwnedStreams(void *mutex) {
    pthread_mutex_unlock(mutex);
}

void ashell_wait_owned_streams(void *registration) {
    ownedStreams *entry = registration;
    if (!entry) return;
    pthread_mutex_lock(&ownedStreamsMutex);
    // pthread_cond_wait reacquires this mutex before cancellation cleanup.
    pthread_cleanup_push(unlockOwnedStreams, &ownedStreamsMutex);
    while (entry->active) pthread_cond_wait(&entry->idle, &ownedStreamsMutex);
    pthread_cleanup_pop(1);
}

void ashell_unregister_owned_streams(void **registration) {
    if (!registration || !*registration) return;
    ownedStreams *registrationEntry = *registration;
    pthread_mutex_lock(&ownedStreamsMutex);
    pthread_cleanup_push(unlockOwnedStreams, &ownedStreamsMutex);
    while (registrationEntry->active) pthread_cond_wait(&registrationEntry->idle, &ownedStreamsMutex);
    ownedStreams **entry = &registeredStreams;
    while (*entry && *entry != *registration) entry = &(*entry)->next;
    if (*entry) {
        ownedStreams *removed = *entry;
        *entry = removed->next;
        pthread_cond_destroy(&removed->idle);
        free(removed);
    }
    pthread_cleanup_pop(1);
    *registration = NULL;
}

// Both transitions run under commandSignalMutex. An exec changes images
// without ending the thread or resetting the session's window signal.
static void attachCommandImage(functionParameters *p) {
    functionParameters *signalOwner = runningSignalCommands;
    while (signalOwner != NULL && signalOwner->dlHandle != p->dlHandle)
        signalOwner = signalOwner->nextSignalCommand;
    for (int number = 1; number < NSIG; number++) {
        // Commands sharing an image also share the disposition from before its first command.
        if (signalOwner != NULL) {
            p->savedSignalActionsValid[number] = signalOwner->savedSignalActionsValid[number];
            if (p->savedSignalActionsValid[number])
                p->savedSignalActions[number] = signalOwner->savedSignalActions[number];
        } else {
            p->savedSignalActionsValid[number] = sigaction(number, NULL, &p->savedSignalActions[number]) == 0;
        }
        p->savedSignalImagePaths[number] = NULL;
        if (p->savedSignalActionsValid[number]) {
            Dl_info image;
            bool hasImage = signalOwner != NULL ? signalOwner->savedSignalImagePaths[number] != NULL :
                dladdr(p->savedSignalActions[number].sa_handler, &image) != 0;
            if (hasImage) {
                p->savedSignalImageBases[number] = signalOwner != NULL ? signalOwner->savedSignalImageBases[number] : image.dli_fbase;
                p->savedSignalImagePaths[number] = strdup(signalOwner != NULL ? signalOwner->savedSignalImagePaths[number] : image.dli_fname);
                if (p->savedSignalImagePaths[number] == NULL) {
                    memset(&p->savedSignalActions[number], 0, sizeof(struct sigaction));
                    sigemptyset(&p->savedSignalActions[number].sa_mask);
                    p->savedSignalActions[number].sa_handler = SIG_DFL;
                }
            }
        }
    }
    p->signalThread = pthread_self();
    p->nextSignalCommand = runningSignalCommands;
    runningSignalCommands = p;
}

static bool detachCommandImage(functionParameters *p, bool *shared) {
    bool restoredWindowSignal = false;
    bool sharedImageIsRunning = false;
    functionParameters **command = &runningSignalCommands;
    while (*command != NULL) {
        if (*command == p) *command = p->nextSignalCommand;
        else {
            if ((*command)->dlHandle == p->dlHandle) sharedImageIsRunning = true;
            command = &(*command)->nextSignalCommand;
        }
    }
    if ((p->dlHandle != RTLD_SELF) && (p->dlHandle != RTLD_MAIN_ONLY)
        && (p->dlHandle != RTLD_DEFAULT) && (p->dlHandle != RTLD_NEXT)) {
        Dl_info commandImage;
        if (!sharedImageIsRunning && dladdr(p->function, &commandImage)) {
            for (int number = 1; number < NSIG; number++) {
                struct sigaction action;
                Dl_info handlerImage;
                if (p->savedSignalActionsValid[number] &&
                    sigaction(number, NULL, &action) == 0 &&
                    dladdr(action.sa_handler, &handlerImage) &&
                    handlerImage.dli_fbase == commandImage.dli_fbase) {
                    // Do not leave a callback pointing into the image we are unloading.
                    struct sigaction saved = p->savedSignalActions[number];
                    if (p->savedSignalImagePaths[number] != NULL) {
                        Dl_info savedImage;
                        if (!dladdr(saved.sa_handler, &savedImage) ||
                            savedImage.dli_fbase != p->savedSignalImageBases[number] ||
                            strcmp(savedImage.dli_fname, p->savedSignalImagePaths[number]) != 0) {
                            // Another command may already have unloaded the previous handler.
                            memset(&saved, 0, sizeof(saved));
                            sigemptyset(&saved.sa_mask);
                            saved.sa_handler = SIG_DFL;
                        }
                    }
                    if (sigaction(number, &saved, NULL) == 0 && number == SIGWINCH)
                        restoredWindowSignal = true;
                }
            }
        }
    }
    for (int number = 1; number < NSIG; number++) free(p->savedSignalImagePaths[number]);
    if (shared) *shared = sharedImageIsRunning;
    return restoredWindowSignal;
}

static void closeCommandImage(void *handle) {
    if (handle && handle != RTLD_SELF && handle != RTLD_MAIN_ONLY &&
        handle != RTLD_DEFAULT && handle != RTLD_NEXT) dlclose(handle);
}

static void finishCommandImage(functionParameters *p, pthread_t current_thread) {
    pthread_mutex_lock(&commandSignalMutex);
    bool sharedImageIsRunning = false;
    bool restoredWindowSignal = detachCommandImage(p, &sharedImageIsRunning);
    // Reset SIGWINCH when the root/main thread ends, unless a shared command or restored host handler still owns it.
    // Do this before another command can join this image and install its handler.
    // A refused launch runs cleanup on the caller, which still owns its handler.
    if (p->commandStarted && !restoredWindowSignal && !sharedImageIsRunning &&
        (currentSession->current_command_root_thread == current_thread || currentSession->mainThreadId == current_thread)) {
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = SIG_DFL;
        sigaction(SIGWINCH, &sa, NULL);
    }
    pthread_mutex_unlock(&commandSignalMutex);
    closeCommandImage(p->dlHandle);
}

static void cleanup_function(void* parameters) {
    // This function is called when pthread_exit() or ios_kill() is called
    pthread_t current_thread = pthread_self();
    functionParameters *p = (functionParameters *) parameters;
    // Cleanup must finish even when another owned descendant is cancelled.
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL);
    pthread_mutex_lock(&commandSignalMutex);
    bool proxy = p->pid >= 0 && p->pid < IOS_PID_STATUS_SLOTS &&
        atomic_load(&pidWorkerThread[p->pid]) == current_thread;
    int cancelledBySignal = p->returnedNormally || proxy ? 0 : p->cancellationSignal;
    pthread_mutex_unlock(&commandSignalMutex);
    if (cancelledBySignal) {
        int status = 128 + cancelledBySignal;
        ios_storeCommandStatus(status);
        ios_storePidStatus(p->pid, status);
        if (currentSession != nil) currentSession->global_errno = status;
    }
    pthread_mutex_lock(&ownedStreamsMutex);
    p->ownedRunning = false;
    pthread_mutex_unlock(&ownedStreamsMutex);
    bool backgroundCommand = p->backgroundCommand;
    char* commandName = p->dashInterpreter ? "dash" : (p->registeredRootImage ?: p->argv[0]);
    char* currentSessionCommandName = NULL;
    bool toNonInteractive = false;
    
    if (currentSession->numCommand <= 0)
        currentSessionCommandName = currentSession->commandName[0];
    else
        currentSessionCommandName = currentSession->commandName[currentSession->numCommand - 1];
    ios_log("cleanup_function: %{public}.*s%s thread_id %p pid: %d stdin %d stdout %d stderr %d isPipeOut %d", COMMAND_LOG_ARGS(commandName), current_thread, ios_currentPid(), fileno(p->stdin), fileno(p->stdout), fileno(p->stderr), p->isPipeOut);
    ios_log("currentSession->commandName: %{public}.*s%s root_thread: %p", COMMAND_LOG_ARGS(currentSessionCommandName), currentSession->current_command_root_thread);
    ios_log("Num commands stored: %d", currentSession->numCommand);
    if (p->commandStarted && ((strcmp(commandName, "less") == 0) || (strcmp(commandName, "more") == 0))) {
        if ((strlen(currentSessionCommandName) > 0)
            && (strcmp(currentSessionCommandName, "less") != 0)
            && (strcmp(currentSessionCommandName, "more") != 0)) {
            // Command was "root_command | sthg | less". We need to kill root command.
            // If less itself started another command, then currentSession->commandName is "".
            // Unless less / more was started as a pager, in which case don't kill root command (e.g. for man and ipython help).
            pthread_kill(currentSession->current_command_root_thread, SIGINT);
            while (fgetc(thread_stdin) != EOF) { } // flush input, otherwise previous command gets blocked.
        } else {
            // but for python or ipython help(), flush the content of stdin:
            if ((currentSession->numCommand > 1) &&
                ((strncmp(currentSession->commandName[currentSession->numCommand - 2], "ipython", 7) == 0) ||
                 (strncmp(currentSession->commandName[currentSession->numCommand - 2], "isympy", 6) == 0) ||
                 (strncmp(currentSession->commandName[currentSession->numCommand - 2], "python", 6) == 0))) {
                while (fgetc(thread_stdin) != EOF) { } // flush input to help() command
                if (strncmp(currentSession->commandName[currentSession->numCommand - 2], "python", 6) == 0) {
                    toNonInteractive = true;
                }
            }
        }
        currentSession->activePager = FALSE;
    }
    // A refused child is cleaned up on its parent's still-active command thread.
    if (runningCommand == p) runningCommand = NULL;
    int replacementSlot = -1;
    if (p->replacement) {
        thread_stdin = p->stdin;
        thread_stdout = p->stdout;
        thread_stderr = p->stderr;
        replacementSlot = freeWorkerExec(p->replacement);
    }
    if (p->commandStarted) {
        fcntl(fileno(thread_stdin), F_SETNOSIGPIPE);
        fcntl(fileno(thread_stdout), F_SETNOSIGPIPE);
        fcntl(fileno(thread_stderr), F_SETNOSIGPIPE);
        fflush(thread_stdin);
        fflush(thread_stdout);
        fflush(thread_stderr);
    }
    // release parameters:
    ios_log("Terminating command: %{public}.*s%s thread_id %p stdin %d stdout %d stderr %d isPipeOut %d", COMMAND_LOG_ARGS(commandName), current_thread, fileno(p->stdin), fileno(p->stdout), fileno(p->stderr), p->isPipeOut);
    // Can we close stdin too?
    bool mustCloseStdin = p->registeredRootImage == NULL && fileno(p->stdin) != fileno(stdin);
    if (strncmp(commandName, "python", 6) == 0) mustCloseStdin = false;
    bool isSh = strcmp(commandName, "sh") == 0;
    bool mustCloseStderr = (fileno(p->stderr) != fileno(stderr)) && (fileno(p->stderr) != fileno(p->stdout))  && (fileno(p->stdout) != fileno(p->stdin));
    if (!isSh) {
        mustCloseStderr &= p->isPipeErr;
        if (currentSession != nil) {
            mustCloseStderr &= fileno(p->stderr) != fileno(currentSession->stderr);
            mustCloseStderr &= fileno(p->stderr) != fileno(currentSession->stdout);
        }
    }
    // Some programs stop waiting as soon as stdout/stderr close (which makes sense)
    // This fclose does close the fileno, but I find it re-opened later.
    ios_cleanupBegin();
    // A launcher waiting for the last Dash slot can own pid_mtx.
    // Retire the parser and its handlers before crossing that barrier.
    bool ownsDash = p->dashInterpreter || replacementSlot >= 0;
    if (ownsDash) {
        finishCommandImage(p, current_thread);
        if (p->dashInterpreter) releaseDashInterpreter(p->numInterpreter);
        if (replacementSlot >= 0) releaseDashInterpreter(replacementSlot);
    }
    pthread_mutex_lock(&pid_mtx); // Someone else may have the lock, so we wait.
    ios_unlockPid();
    if (!p->registeredRootImage && mustCloseStderr && !callerOwnsStream(p->stderr)) {
        ios_log("Closing stderr (mustCloseStderr): %d \n", fileno(p->stderr));
        int res = fclose(p->stderr);
    }
    // In some cases, we find that stdout is equal to stdin after executing the command. We should not close stdin!
    bool mustCloseStdout = (fileno(p->stdout) != fileno(stdout)) && (fileno(p->stdout) != fileno(p->stdin));
    if (!isSh) {
        mustCloseStdout &= p->isPipeOut;
        if (currentSession != nil) {
            mustCloseStdout &= fileno(p->stdout) != fileno(currentSession->stdout);
        }
    }
    if (!p->registeredRootImage && mustCloseStdout && !callerOwnsStream(p->stdout)) {
        int fd = fileno(p->stdout);
        ios_log("Closing stdout (mustCloseStdout): %d \n", fileno(p->stdout));
        int res = fclose(p->stdout);
        // Add close(fd) as well?
        ios_log("Result of closing stdout (mustCloseStdout): %d flag: %d\n", res, fcntl(fd, F_GETFD, 0));
    }
    if (!isSh) {
        mustCloseStdin &= p->isPipeIn;
        if (currentSession != nil) {
            mustCloseStdin &= fileno(p->stdin) != fileno(currentSession->stdin);
        }
        // commands started by Python: Python will close stdin (Lua and Perl? not broken, AFAIK)
        // The current command is still counted until after the root-thread wait.
        if ((currentSession->numCommand > 1) && (strncmp(currentSession->commandName[currentSession->numCommand - 2], "python", 6) == 0)) {
            // NSLog(@"Command started by Python, not closing stdin: %d \n", fileno(p->stdin));
            mustCloseStdin &= false;
        }
    }
    if (mustCloseStdin && !callerOwnsStream(p->stdin)) {
        ios_log("Closing stdin (mustCloseStdin): %d \n", fileno(p->stdin));
        int res = fclose(p->stdin);
    }
    // Upstream commands may still need ios_fork/chdir while we wait.
    ios_cleanupEnd();
    // Close our streams before waiting: an early reader must unblock upstream writers.
    // If the command was started as a pipe, we wait for the first command to finish sending data
    // There is an exception for ssh, which can be started by scp or sftp. They will wait for it.
    // Another exception for "dash -c": one command is reading its output
    if (p->commandStarted && (!joinMainThread) && p->isPipeOut
        && (strcmp(commandName, "ssh") != 0) // not ssh
        && (! ((strcmp(commandName, "dash") == 0) && (p->argc >= 2) && (strcmp(p->argv_ref[1], "-c") == 0)))) { // not "dash -c something"
        if (currentSession->current_command_root_thread != 0) {
            if (currentSession->current_command_root_thread != current_thread) {
                ios_log("Thread %p is waiting for root_thread of currentSession: %p \n", current_thread, currentSession->current_command_root_thread);
                while ((currentSession->current_command_root_thread != 0) && (currentSession->current_command_root_thread != current_thread)) {
                    if (ownedCommandCancelled(p)) break;
                    fflush(currentSession->stdout);
                    fflush(currentSession->stderr);
                    // Sleep until the root thread ends; the timeout is for cancellation, which has no condition to signal.
                    struct timespec deadline;
                    clock_gettime(CLOCK_REALTIME, &deadline);
                    deadline.tv_nsec += 50 * 1000 * 1000;
                    if (deadline.tv_nsec >= 1000000000) { deadline.tv_sec++; deadline.tv_nsec -= 1000000000; }
                    pthread_mutex_lock(&rootThreadMutex);
                    if (currentSession->current_command_root_thread != 0) pthread_cond_timedwait(&rootThreadCleared, &rootThreadMutex, &deadline);
                    pthread_mutex_unlock(&rootThreadMutex);
                }
                ios_log("Thread %p is done waiting for root_thread of currentSession: %p \n", current_thread, currentSession->current_command_root_thread);
            } else {
                ios_log("Terminating root_thread of currentSession %p \n", current_thread);
                clearRootThread(currentSession);
            }
        }
    }
    ios_cleanupBegin();
    // Specific to run multiple python3 interpreters:
    NSString* commandNameString = [NSString stringWithCString: commandName encoding:NSUTF8StringEncoding];
    if (p->registeredRootImage || p->hostCommand || p->requiresPaneWorker) {
        // A relayed command or exact MAIN/SELF entry does not reserve a legacy interpreter slot.
    } else if (strncmp(commandName, "python", 6) == 0) {
        // It could be one of the multiple python3 interpreters
        PythonIsRunning[p->numInterpreter] = false;
    }
    // Same with multiple perl or TeX interpreters:
    else if (strncmp(commandName, "perl", 4) == 0) {
        ios_log("Ending a Perl interpreter: %d", p->numInterpreter);
        PerlIsRunning[p->numInterpreter] = false;
    } else if ([TeXcommands containsObject: commandNameString]) {
        ios_log("Ending a TeX command: %d", p->numInterpreter);
        TeXIsRunning[p->numInterpreter] = false;
    } else if ((strcmp(commandName, "ssh") == 0)) {
        ios_log("Ending a ssh command: %d", p->numInterpreter);
        sshIsRunning[p->numInterpreter] = false;
    } else if (strcmp(commandName, "curl") == 0) {
        ios_log("Ending a curl command.");
        curlIsRunning = false;
    } else if ((strcmp(commandName, "scp") == 0) || (strcmp(commandName, "sftp") == 0)) {
        ios_log("Ending a scp/sftp command.");
        scpIsRunning = false;
    } else if ((strcmp(commandName, "rsync") == 0) || (strcmp(commandName, "openrsync") == 0)) {
        ios_log("Ending a rsync command.");
        rsyncIsRunning[p->numInterpreter] = false;
    }
    if (currentSession->numCommand > 0)
        currentSession->numCommand -= 1;
    else
        currentSession->commandName[0][0] = 0;
    // if (strcmp(currentSession->commandName, commandName) == 0) {
    //     currentSession->commandName[0] = 0;
    // }
    for (int i = 0; i < p->argc; i++) free(p->argv_ref[i]);
    if (p->argv_ref != p->argv) free(p->argv_ref);
    free(p->argv);
    if (!ownsDash) finishCommandImage(p, current_thread);
    // Keep parameters alive while the cancellation list still references them.
    if (p->restorePaneInput) ios_stopInteractive();
    pid_t retiring = -1;
    if (p->commandStarted) {
        if (!backgroundCommand && toNonInteractive) ios_stopInteractive();
        retiring = ios_restoreCommandThread(current_thread, backgroundCommand);
    }
    if (p->commandStarted && currentSession->current_command_root_thread == current_thread) {
        clearRootThread(currentSession);
    }
    if (p->commandStarted) {
        pthread_t expectedMain = current_thread;
        atomic_compare_exchange_strong(&currentSession->mainThreadId, &expectedMain, (pthread_t)0);
    }
    // A caller can skip the join and release its context once the handle is gone.
    // The public lifecycle has no synchronization point inside this diagnostic.
    ios_log("returning from cleanup_function, session: %{public}s\n", (char*)currentSession->context);
    // Keep the thread available to a synchronous join until cwd and PID
    // restoration are complete, even if the primary command exits first.
    if (p->commandStarted && !p->storeMainThread && !p->asyncSpawn) {
        pthread_mutex_lock(&auxiliaryMutex);
        if (currentSession->lastThreadId == current_thread) {
            // If no synchronous caller took ownership, no join will follow.
            if (!currentSession->lastThreadClaimed) pthread_detach(current_thread);
            currentSession->lastThreadId = NULL;
        }
        pthread_mutex_unlock(&auxiliaryMutex);
    }
    // A caller can close the session as soon as waitpid reports completion.
    ios_completeCommandThread(retiring, current_thread);
    ios_cleanupEnd();
    leaveOwnedCommand(p);
    free(p->registeredRootImage);
    free(parameters);
}

// Avoir calling crash_handler several times:
static __thread bool crash_handler_called = false;
// Set on threads started by run_function; threads a command creates itself stay false.
static __thread bool crash_command_thread = false;
// a-Shell shell workers run one shell per extension process (ASHELL_WORKER_PID). Every command
// thread stores the same value, so it is atomic.
static atomic_bool crash_in_worker = false;
// A worker reports a broken pipe once per thread; it does not count as the command's first fault.
static __thread bool crash_pipe_reported = false;
// The handler runs with its signal blocked. A fault while it is blocked is never delivered and
// the thread hangs, so unblock it before anything that can fault again.
static void crash_unblock(int sig) {
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, sig);
    pthread_sigmask(SIG_UNBLOCK, &mask, NULL);
}
void crash_handler(int sig) {
    bool worker = crash_in_worker;
    if (worker && sig == SIGPIPE) {
        if (thread_stderr == NULL) thread_stderr = stderr;
        if (!crash_pipe_reported) fputs("pipe error\n", thread_stderr);
        crash_pipe_reported = true;
        return;
    }
    if (worker && (!crash_command_thread || crash_handler_called)) {
        // Only a command thread can end on its own. Ending any other thread, or faulting again
        // while ending, leaves the shell waiting forever. A worker can die without the app:
        // crash it, so the host sees the loss. The raised signal stays pending until this
        // handler returns, so the crash report shows the faulting frame, not this handler.
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (!crash_handler_called) {
        crash_handler_called = true;
        if (worker) {
            // From here on a second fault crashes the worker (see above).
            crash_unblock(sig);
            // Ending the command flushes its streams; one it left NULL would fault again there.
            if (thread_stdin == NULL) thread_stdin = stdin;
            if (thread_stdout == NULL) thread_stdout = stdout;
            // A fault inside stdio leaves the stream locked by this thread, and the shell writing
            // to the same stream would block forever. Release them before writing the message.
            // FILE locks are recursive: unlocks by a thread that does not own the lock, or beyond
            // its depth, are ignored.
            FILE *streams[] = {thread_stdin, thread_stdout, thread_stderr};
            for (int i = 0; i < 3; i++)
                for (int depth = 0; depth < 16; depth++) funlockfile(streams[i]);
        }
        if (sig == SIGSEGV) {
            fputs("segmentation fault\n", thread_stderr);
        } else if (sig == SIGBUS) {
            fputs("bus error\n", thread_stderr);
        } else if (sig == SIGPIPE) {
            fputs("pipe error\n", thread_stderr);
            return;
        }
        // In a worker the shell reports a fatal signal like a killed process.
        ios_exit(worker ? 128 + sig : 1);
    }
}

extern char** environmentVariables(pid_t pid);
// Run a spawned command in a free extension worker (a-Shell's ashell_pane_* ABI, found with dlsym).
// Optional commands fall back to a thread when worker admission fails.
// Opted-in SSH commands fail with status 127; selected host commands fail with status 125.
static bool workerWanted(const char *name) {
    const char *list = ios_getenv("ASHELL_WORKER_COMMANDS");
    if (list == NULL || name == NULL) return false;
    size_t length = strlen(name);
    for (const char *entry = list; *entry; ) {
        while (*entry == ' ') entry++;
        const char *end = entry;
        while (*end && *end != ' ') end++;
        if ((size_t)(end - entry) == length && strncmp(entry, name, length) == 0) return true;
        entry = end;
    }
    return false;
}

static bool workerRequired(const char *name) {
    return workerWanted(name) && name && (!strcmp(name, "ssh") || !strcmp(name, "scp") ||
        !strcmp(name, "sftp") || !strcmp(name, "ssh-keygen"));
}

// Heavy commands selected by the app must leave the extension before execution.
// This policy never changes strict POSIX spawn admission or runs recursively in the host.
static bool hostWantedAt(const char *name, const char *argument, int directory) {
    if (name == NULL || workerRequired(name)) return false;
    const char *list = ios_getenv("ASHELL_HOST_COMMANDS");
    if (list == NULL) return false;
    size_t length = strlen(name);
    for (const char *entry = list; *entry; ) {
        while (*entry == ' ') entry++;
        const char *end = entry;
        while (*end && *end != ' ') end++;
        if ((size_t)(end - entry) == length && strncmp(entry, name, length) == 0) {
            if ((strcmp(name, "wasm") == 0) || (strcmp(name, "wasm3") == 0) || (strcmp(name, "wasmkit") == 0)) {
                // small WebAssembly files run in worker, large WebAssembly files run in host.
                // rg: 20.1 MB, runs but crash after a while
                // ffmpeg: 18 MB, will use a lot of memory
                // Let's put the threshold at 10 MB to be sure
                // Keep the host fallback for unknown sizes and follow symlinks to the module.
                struct stat sb;
                if (argument && fstatat(directory, argument, &sb, 0) == 0 && S_ISREG(sb.st_mode) && sb.st_size < 10 * 1024 * 1024) {
                    return false;
                }
            }
            return true;
        }
        entry = end;
    }
    return false;
}

static bool hostWanted(const char *name, const char *argument) {
    // A shell wrapper may drop the guest PID before starting wasmkit on
    // another thread. Only this launcher needs the extension's libc marker.
    bool worker = ios_getenv("ASHELL_WORKER_PID") != NULL;
    if (!worker && name && !strcmp(name, "wasmkit"))
        worker = getenv("ASHELL_WORKER_PID") != NULL;
    return worker && hostWantedAt(name, argument, AT_FDCWD);
}

// Mirrors ashell_pane_options of a-Shell's NativePane.h (read through dlsym, no link-time dependency).
typedef struct {
    size_t size;
    int tty, separate_stderr, stderr_fd;
    const int *secret_input_fd;
} workerPaneOptions;

typedef struct workerRun {
    int fd;
    int errFd;
    void *job;
    int state, status;
    pid_t pid;
    bool host, strict;
    pthread_t sftpThread;
    sessionParameters *sftpSession;
    struct workerRun *nextSftp;
} workerRun;

// A running SFTP terminal command can ask its worker about one local escape.
static pthread_mutex_t sftpRunMutex = PTHREAD_MUTEX_INITIALIZER;
static workerRun *sftpRuns;

bool ios_forward_sftp_escape_control(const void *sessionId, void (^reply)(bool)) {
    if (!sessionId) return false;
    void (*control)(void *, bool, void (^)(bool)) = dlsym(RTLD_DEFAULT, "ashell_pane_sftp_escape_control");
    if (reply && !control) return false;
    sessionParameters *session = NULL;
    pthread_t root = NULL;
    @synchronized(sessionList) {
        session = (sessionParameters *)[[sessionList objectForKey:@((NSUInteger)sessionId)] pointerValue];
        if (session) root = session->current_command_root_thread;
    }
    if (!root) return false;
    bool matched = false;
    CFTypeRef pane = NULL;
    pthread_mutex_lock(&sftpRunMutex);
    for (workerRun *run = sftpRuns; run; run = run->nextSftp) {
        if (run->sftpSession == session && pthread_equal(run->sftpThread, root)) {
            matched = true;
            // The app's remote worker API owns a retained RemotePane handle.
            if (reply) pane = CFRetain(run->job);
            break;
        }
    }
    pthread_mutex_unlock(&sftpRunMutex);
    // A nil reply only probes for the in-band Ctrl-D path. Ctrl-C must
    // target this exact pane without holding the lock or blocking the UI.
    if (pane) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        control((void *)pane, true, reply);
        CFRelease(pane);
    });
    return matched;
}

// This lease lives in the dedicated SFTP extension, never in the app process.
static pthread_mutex_t sftpEscapeMutex = PTHREAD_MUTEX_INITIALIZER;
static atomic_uint *sftpEscape;
enum { sftpEscapeInterrupt = 1 };

static void clearSFTPEscape(atomic_uint *control) {
    if (!control) return;
    pthread_mutex_lock(&sftpEscapeMutex);
    if (sftpEscape == control) sftpEscape = NULL;
    pthread_mutex_unlock(&sftpEscapeMutex);
}

bool ios_accept_sftp_escape_control(bool interrupt) {
    pthread_mutex_lock(&sftpEscapeMutex);
    bool handled = interrupt && sftpEscape != NULL;
    if (handled) atomic_fetch_or(sftpEscape, sftpEscapeInterrupt);
    pthread_mutex_unlock(&sftpEscapeMutex);
    return handled;
}

static void *workerAPI(const char *suffix) {
    static dispatch_once_t once;
    static const char *prefix;
    dispatch_once(&once, ^{
        prefix = dlsym(RTLD_DEFAULT, "ashell_worker_spawn_ex") || dlsym(RTLD_DEFAULT, "ashell_worker_spawn")
            ? "ashell_worker_" : "ashell_pane_";
    });
    char symbol[96];
    snprintf(symbol, sizeof(symbol), "%s%s", prefix, suffix);
    return dlsym(RTLD_DEFAULT, symbol);
}

static int nativeProcessControl(int operation, pid_t target, int value) {
    int (*control)(int, pid_t, int) = workerAPI("native_process_control");
    return control ? control(operation, target, value) : -ENOTCONN;
}

// Only an unattached caller falls back to Darwin. A broker error must not
// reinterpret a logical PID or process group as a kernel target.
static int publicProcessResult(int result) {
    if (result >= 0) return result;
    errno = -result;
    return -1;
}

pid_t getpid(void) {
    int result = nativeProcessControl(IOS_WORKER_GETPID, 0, 0);
    if (result == -ENOTCONN) return (pid_t)NSProcessInfo.processInfo.processIdentifier;
    return publicProcessResult(result);
}
pid_t getppid(void) {
    int result = nativeProcessControl(IOS_WORKER_GETPPID, 0, 0);
    if (result != -ENOTCONN) return publicProcessResult(result);
    pid_t (*call)(void) = dlsym(RTLD_NEXT, "getppid");
    return call ? call() : publicProcessResult(-ENOSYS);
}
pid_t getpgid(pid_t pid) {
    int result = nativeProcessControl(IOS_WORKER_GETPGID, pid, 0);
    if (result != -ENOTCONN) return publicProcessResult(result);
    pid_t (*call)(pid_t) = dlsym(RTLD_NEXT, "getpgid");
    return call ? call(pid) : publicProcessResult(-ENOSYS);
}
pid_t getpgrp(void) { return getpgid(0); }
int setpgid(pid_t pid, pid_t group) {
    int result = nativeProcessControl(IOS_WORKER_SETPGID, pid, group);
    if (result != -ENOTCONN) return publicProcessResult(result);
    int (*call)(pid_t, pid_t) = dlsym(RTLD_NEXT, "setpgid");
    return call ? call(pid, group) : publicProcessResult(-ENOSYS);
}
pid_t getsid(pid_t pid) {
    int result = nativeProcessControl(IOS_WORKER_GETSID, pid, 0);
    if (result != -ENOTCONN) return publicProcessResult(result);
    pid_t (*call)(pid_t) = dlsym(RTLD_NEXT, "getsid");
    return call ? call(pid) : publicProcessResult(-ENOSYS);
}
pid_t setsid(void) {
    int result = nativeProcessControl(IOS_WORKER_SETSID, 0, 0);
    if (result != -ENOTCONN) return publicProcessResult(result);
    pid_t (*call)(void) = dlsym(RTLD_NEXT, "setsid");
    return call ? call() : publicProcessResult(-ENOSYS);
}
static int nativeTerminalControl(int fd, int operation, int value, struct termios *attrs) {
    int (*control)(int, int, int, struct termios *) = workerAPI("native_terminal_control");
    return control ? control(fd, operation, value, attrs) : -ENOTTY;
}
int isatty(int fd) {
    struct termios ignored;
    int result = nativeTerminalControl(fd, IOS_WORKER_TTY_GETATTR, 0, &ignored);
    if (result == 0) return 1;
    if (result != -ENOTTY) { errno = -result; return 0; }
    int (*call)(int) = dlsym(RTLD_NEXT, "isatty");
    if (call) return call(fd);
    errno = ENOSYS;
    return 0;
}
int tcgetattr(int fd, struct termios *attrs) {
    int result = nativeTerminalControl(fd, IOS_WORKER_TTY_GETATTR, 0, attrs);
    if (result != -ENOTTY) return publicProcessResult(result);
    int (*call)(int, struct termios *) = dlsym(RTLD_NEXT, "tcgetattr");
    return call ? call(fd, attrs) : publicProcessResult(-ENOSYS);
}
int tcsetattr(int fd, int action, const struct termios *attrs) {
    int result = nativeTerminalControl(fd, IOS_WORKER_TTY_SETATTR, action, (struct termios *)attrs);
    if (result != -ENOTTY) return publicProcessResult(result);
    int (*call)(int, int, const struct termios *) = dlsym(RTLD_NEXT, "tcsetattr");
    return call ? call(fd, action, attrs) : publicProcessResult(-ENOSYS);
}
pid_t tcgetpgrp(int fd) {
    int result = nativeTerminalControl(fd, IOS_WORKER_TTY_GETPGRP, 0, NULL);
    if (result != -ENOTTY) return publicProcessResult(result);
    pid_t (*call)(int) = dlsym(RTLD_NEXT, "tcgetpgrp");
    return call ? call(fd) : publicProcessResult(-ENOSYS);
}
int tcsetpgrp(int fd, pid_t group) {
    int result = nativeTerminalControl(fd, IOS_WORKER_TTY_SETPGRP, group, NULL);
    if (result != -ENOTTY) return publicProcessResult(result);
    int (*call)(int, pid_t) = dlsym(RTLD_NEXT, "tcsetpgrp");
    return call ? call(fd, group) : publicProcessResult(-ENOSYS);
}
int open(const char *path, int flags, ...) {
    // The pane owns the tty stream; return a new descriptor, never the FILE's fd.
    if (path && strcmp(path, "/dev/tty") == 0 && !(flags & ~(O_ACCMODE | O_CLOEXEC | O_NOCTTY | O_NONBLOCK)) &&
        currentSession && currentSession->tty) {
        int fd = fileno(currentSession->tty);
        struct termios attrs;
        int result = nativeTerminalControl(fd, IOS_WORKER_TTY_GETATTR, 0, &attrs);
        if (result == 0) {
            // Duplicated descriptors share status flags. Do not change the pane's reader.
            if (flags & O_NONBLOCK) return publicProcessResult(-ENOTSUP);
            int streamFlags = fcntl(fd, F_GETFL);
            if (streamFlags < 0) return -1;
            int requested = flags & O_ACCMODE, actual = streamFlags & O_ACCMODE;
            if (requested != O_RDONLY && requested != O_WRONLY && requested != O_RDWR)
                return publicProcessResult(-EINVAL);
            if (actual != O_RDWR && requested != actual) return publicProcessResult(-EACCES);
            return fcntl(fd, flags & O_CLOEXEC ? F_DUPFD_CLOEXEC : F_DUPFD, 0);
        }
        if (result != -ENOTTY) return publicProcessResult(result);
    }
    int (*call)(const char *, int, ...) = dlsym(RTLD_NEXT, "open");
    if (!call) return publicProcessResult(-ENOSYS);
    if (!(flags & O_CREAT)) return call(path, flags);
    va_list args;
    va_start(args, flags);
    mode_t mode = (mode_t)va_arg(args, int);
    va_end(args);
    return call(path, flags, mode);
}
int ioctl(int fd, unsigned long request, ...) {
    int (*call)(int, unsigned long, ...) = dlsym(RTLD_NEXT, "ioctl");
    if (IOCPARM_LEN(request) == 0) return call ? call(fd, request) : publicProcessResult(-ENOSYS);
    va_list args;
    va_start(args, request);
    void *data = va_arg(args, void *);
    va_end(args);
    switch (request) {
        case TIOCGETA: return data ? tcgetattr(fd, data) : publicProcessResult(-EFAULT);
        case TIOCSETA: return data ? tcsetattr(fd, TCSANOW, data) : publicProcessResult(-EFAULT);
        case TIOCSETAW: return data ? tcsetattr(fd, TCSADRAIN, data) : publicProcessResult(-EFAULT);
        case TIOCSETAF: return data ? tcsetattr(fd, TCSAFLUSH, data) : publicProcessResult(-EFAULT);
        case TIOCGPGRP: {
            if (!data) return publicProcessResult(-EFAULT);
            pid_t group = tcgetpgrp(fd);
            if (group < 0) return -1;
            *(pid_t *)data = group;
            return 0;
        }
        case TIOCSPGRP:
            if (!data) return publicProcessResult(-EFAULT);
            return tcsetpgrp(fd, *(const pid_t *)data);
        default: break;
    }
    if (request == TIOCGWINSZ) {
        struct termios attrs;
        int result = nativeTerminalControl(fd, IOS_WORKER_TTY_GETATTR, 0, &attrs);
        if (!result) {
            if (!data) return publicProcessResult(-EFAULT);
            int columns, rows;
            // A nested sh_session resolves to the outer pane's registered context.
            if (ios_getWindowSize(&columns, &rows, ios_getContext())) return publicProcessResult(-ENOTTY);
            *(struct winsize *)data = (struct winsize){.ws_col = (unsigned short)columns, .ws_row = (unsigned short)rows};
            return 0;
        }
        if (result != -ENOTTY) return publicProcessResult(result);
    }
    return call ? call(fd, request, data) : publicProcessResult(-ENOSYS);
}
static int kernelSignal(pid_t pid, int signal) {
    int (*call)(pid_t, int) = dlsym(RTLD_NEXT, "kill");
    return call ? call(pid, signal) : publicProcessResult(-ENOSYS);
}

// Reserved for the worker service after authenticating the executing lease.
int ios_signal_executor(int signal) {
    return kernelSignal((pid_t)NSProcessInfo.processInfo.processIdentifier, signal);
}
int kill(pid_t pid, int signal) {
    int result = nativeProcessControl(IOS_WORKER_SIGNAL, pid, signal);
    if (result == -ENOTCONN) return kernelSignal(pid, signal);
    if (result == -ESRCH && pid > 0 && pid < IOS_PID_STATUS_SLOTS)
        return publicProcessResult(-ios_kill_worker(pid, signal));
    return publicProcessResult(result);
}
int killpg(pid_t group, int signal) {
    if (group < 0) return publicProcessResult(-EINVAL);
    // A logical group ID of 1 must not become the broker's broadcast target.
    int result = group == 1 ? nativeProcessControl(IOS_WORKER_GETPID, 0, 0)
                            : nativeProcessControl(IOS_WORKER_SIGNAL, -group, signal);
    if (result != -ENOTCONN) return publicProcessResult(group == 1 ? -ESRCH : result);
    int (*call)(pid_t, int) = dlsym(RTLD_NEXT, "killpg");
    return call ? call(group, signal) : publicProcessResult(-ENOSYS);
}

static void *executionAPI(const char *suffix, bool host) {
    if (!host) return workerAPI(suffix);
    char symbol[96];
    snprintf(symbol, sizeof(symbol), "ashell_worker_host_%s", suffix);
    return dlsym(RTLD_DEFAULT, symbol);
}

static void collectWorkerUsage(workerRun *run, int *status) {
    if (run->pid < 0 || run->pid >= IOS_PID_STATUS_SLOTS) return;
    int (*poll_usage)(void *, int *, struct rusage *, int *) = executionAPI("poll_usage", run->host);
    struct rusage usage;
    int available = 0;
    if (poll_usage && poll_usage(run->job, status, &usage, &available) == 1 && available) {
        pthread_mutex_lock(&pidUsageMutex);
        pidUsage[run->pid] = usage;
        pidUsageAvailable[run->pid] = true;
        pthread_mutex_unlock(&pidUsageMutex);
    }
}

static void workerRunCleanup(void *argument) {
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL);
    workerRun *run = argument;
    if (run->sftpThread) {
        pthread_mutex_lock(&sftpRunMutex);
        workerRun **entry = &sftpRuns;
        while (*entry != NULL && *entry != run) entry = &(*entry)->nextSftp;
        if (*entry == run) *entry = run->nextSftp;
        pthread_mutex_unlock(&sftpRunMutex);
    }
    int (*cancel)(void *) = executionAPI("cancel", run->host);
    void (*release)(void *) = executionAPI("release", run->host);
    int requested = 0;
    if (run->strict) {
        pthread_mutex_lock(&pidUsageMutex);
        requested = pidWorkerKillRequest[run->pid];
        // Prevent a new cancellation from racing proxy exit or relabeling this reap.
        pidWorkerKillRequest[run->pid] = -1;
        pthread_mutex_unlock(&pidUsageMutex);
    }
    if (run->strict && run->state != 0) {
        // Poll already observed a terminal state. Finalize it with proxy
        // cancellation disabled, including the broker usage query.
        if (run->state == 1) collectWorkerUsage(run, &run->status);
        recordPidStatus(run->state == 1 ? run->status : 125);
    } else if (run->state == 0 && cancel) {
        int signal = run->pid >= 0 && run->pid < IOS_PID_STATUS_SLOTS
            ? atomic_load(&pidWorkerSignal[run->pid]) : 0;
        int status = 128 + (signal ? signal : SIGKILL);
        if (requested > 0) {
            // Preserve completion if the broker has already reported it.
            // The legacy cancel ABI cannot distinguish a concurrent exit.
            int (*poll_job)(void *, int *) = executionAPI("poll", run->host);
            int state = poll_job(run->job, &status);
            if (state == 1) {
                collectWorkerUsage(run, &status);
                run->state = 1;
            } else if (state == 0 && cancel(run->job) == 0) {
                pthread_mutex_lock(&pidUsageMutex);
                pidWorkerWaitSignal[run->pid] = requested;
                pthread_mutex_unlock(&pidUsageMutex);
                status = 128 + requested;
                run->state = 1;
            } else if (poll_job(run->job, &status) == 1) {
                collectWorkerUsage(run, &status);
                run->state = 1;
            } else {
                status = 125;
            }
            // Cleanup can also be called after the pump times out normally.
            // Do not let that return path overwrite a result observed here.
            run->status = status;
        } else if (cancel(run->job) && run->host) {
            // Host cancellation can be unsupported. Keep its admission and drain
            // abandoned output until the actual command completes; a rejected
            // cancellation must not publish a synthetic signal status.
            int (*poll_job)(void *, int *) = executionAPI("poll", true);
            int (*close_stdin)(void *) = executionAPI("close_stdin", true);
            int (*interrupt)(void *) = executionAPI("interrupt", true);
            int interrupted = interrupt ? interrupt(run->job) : ENOTSUP;
            if (close_stdin) close_stdin(run->job);
            struct pollfd streams[2] = {{run->fd, POLLIN, 0}, {run->errFd, POLLIN, 0}};
            char discarded[8192];
            for (int i = 0; i < 2; i++) if (streams[i].fd >= 0)
                fcntl(streams[i].fd, F_SETFL, fcntl(streams[i].fd, F_GETFL) | O_NONBLOCK);
            int state;
            while ((state = poll_job(run->job, &status)) == 0) {
                // Retry until an interrupt is accepted or the host command completes.
                if (interrupt && interrupted != 0) interrupted = interrupt(run->job);
                poll(streams, 2, 50);
                for (int i = 0; i < 2; i++) if (streams[i].fd >= 0 && streams[i].revents) {
                    ssize_t n = read(streams[i].fd, discarded, sizeof(discarded));
                    if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR))
                        streams[i].fd = -1;
                }
            }
            if (state < 0) status = 125;
        }
        recordPidStatus(status);
        if (currentSession != NULL) currentSession->global_errno = status;
    }
    // Keep worker ownership until the thread slot is released; late signals must not reach pthread_kill.
    close(run->fd);
    if (run->errFd >= 0) close(run->errFd);
    if (release) release(run->job);
}

typedef struct {
    int fd, errFd;
    void *job;
    void *ready;
    const char *name;
    atomic_uint *escapeControl;
} admittedWorker;

// Do not read through the in-band EOF byte: typeahead after it belongs to SFTP.
static ssize_t readSftpEscapeInput(int fd, char *buffer, size_t capacity, bool *eof) {
    int available = 0;
    size_t limit = 1;
    if (ioctl(fd, FIONREAD, &available) == 0 && available > 0)
        limit = MIN((size_t)available, capacity);
    size_t length = 0;
    while (length < limit) {
        unsigned char byte;
        ssize_t n = read(fd, &byte, 1);
        if (n == 0 || (n == 1 && byte == 4)) {
            *eof = true;
            break;
        }
        if (n < 0) return length ? (ssize_t)length : n;
        buffer[length++] = (char)byte;
    }
    return (ssize_t)length;
}

static bool runInWorker(functionParameters *p, int *status, admittedWorker *admitted, functionParameters *owner) {
    bool host = admitted == NULL && p->hostCommand != NULL;
    int (*spawn)(const char *, const char *, unsigned, unsigned, const char *const *, int *, void **) = executionAPI("spawn", host);
    int (*spawn_ex)(const char *, const char *, unsigned, unsigned, const char *const *, workerPaneOptions *, int *, void **) = executionAPI("spawn_ex", host);
    int (*poll_job)(void *, int *) = executionAPI("poll", host);
    int (*close_stdin)(void *) = executionAPI("close_stdin", host);
    if ((!spawn && !spawn_ex) || !poll_job || !close_stdin || !executionAPI("cancel", host) || !executionAPI("release", host)) { errno = ENOTSUP; return false; }
    int fd = admitted ? admitted->fd : -1;
    int errFd = admitted ? admitted->errFd : -1;
    void *job = admitted ? admitted->job : NULL;
    int cancellationState;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellationState);
    if (admitted == NULL) {
        NSMutableString *line = [NSMutableString new];
        for (int i = 0; i < p->argc; i++) {
            // Resolution already selected a registry command. Keep that selection in the worker
            // with the stock registry bypass, rather than searching the child's PATH again.
            NSString *argument = [NSString stringWithUTF8String:(i == 0 && host ? p->hostCommand : p->argv[i])];
            if (host && !argument) {
                pthread_setcancelstate(cancellationState, NULL);
                errno = EILSEQ;
                return false;
            }
            if (i == 0 && !host) argument = [@"\\" stringByAppendingString:argument];
            [line appendFormat:@"%s'%@'", i ? " " : "", [argument stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
        }
        if (host) {
            // Dash owns the host foreground PID and its socket-input lease.
            line = [NSMutableString stringWithFormat:@"dash -c '%@'",
                    [line stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
        }
        char cwd[MAXPATHLEN];
        if (getcwd(cwd, sizeof(cwd)) == NULL) {
            pthread_setcancelstate(cancellationState, NULL);
            return false;
        }
        // The worker reports a terminal and merges stderr unless told otherwise: pass what this command really has.
        workerPaneOptions options = { sizeof(options), ios_isatty(STDOUT_FILENO) != 0,
            p->stdout != NULL && p->stderr != NULL && fileno(p->stderr) != fileno(p->stdout), -1 };
        // Stock clients prompt from terminal input even with redirected output.
        if (!host && workerRequired(p->argv[0])) {
            options.tty = p->stdin && !p->asyncSpawn && ios_isatty(STDIN_FILENO);
            if (!strcmp(p->argv[0], "sftp")) {
                ios_stopInteractive();
            }
        }
        char **environment = environmentVariables(p->pid >= 0 ? p->pid : ios_currentPid());
        // options.tty covers all three streams. When only the output of a host command is redirected
        // ("glow file.md | less -r"), stdin is still the terminal: say so. With a non-terminal stdin, that
        // pipeline did not return after q. Never pass on an inherited value.
        bool stdinTerminal = host && !options.tty && p->stdin && !p->asyncSpawn && ios_isatty(STDIN_FILENO);
        bool inheritedStdinTerminal = false;
        size_t count = 0;
        while (environment && environment[count])
            if (!strncmp(environment[count++], "ASHELL_IOS_STDIN_TTY=", sizeof("ASHELL_IOS_STDIN_TTY=") - 1))
                inheritedStdinTerminal = true;
        char **spawnEnvironment = NULL;
        if (host || inheritedStdinTerminal) {
            size_t copied = 0;
            spawnEnvironment = calloc(count + 3, sizeof(char *));
            if (!spawnEnvironment) {
                pthread_setcancelstate(cancellationState, NULL);
                errno = ENOMEM;
                return false;
            }
            for (size_t i = 0; i < count; i++)
                if ((!host || strncmp(environment[i], "ASHELL_IOS_SOCKET_INPUT=", sizeof("ASHELL_IOS_SOCKET_INPUT=") - 1)) &&
                    strncmp(environment[i], "ASHELL_IOS_STDIN_TTY=", sizeof("ASHELL_IOS_STDIN_TTY=") - 1))
                    spawnEnvironment[copied++] = environment[i];
            if (host) spawnEnvironment[copied++] = "ASHELL_IOS_SOCKET_INPUT=1";
            if (stdinTerminal) spawnEnvironment[copied++] = "ASHELL_IOS_STDIN_TTY=1";
            environment = spawnEnvironment;
        }
        int spawned = spawn_ex ? spawn_ex(line.UTF8String, cwd, 80, 24, (const char *const *)environment, &options, &fd, &job)
                               : spawn(line.UTF8String, cwd, 80, 24, (const char *const *)environment, &fd, &job);
        free(spawnEnvironment);
        if (spawned != 0) {
            errno = spawned;
            pthread_setcancelstate(cancellationState, NULL);
            return false;
        }
        errFd = spawn_ex ? options.stderr_fd : -1;
    }
    workerRun run = {
        .fd = fd, .errFd = errFd, .job = job, .status = 137,
        // Strict admission never routes to the host fallback. Only a valid
        // reserved slot may carry a worker cancellation request.
        .pid = p->pid, .host = host,
        .strict = admitted != NULL && p->pid > 0 && p->pid < IOS_PID_STATUS_SLOTS
    };
    pthread_mutex_lock(&commandSignalMutex);
    if (p->pid >= 0 && p->pid < IOS_PID_STATUS_SLOTS) {
        // An interrupt can arrive while spawn has cancellation disabled.
        // The registered root owns signals even when exec supplied new arguments and streams.
        if (owner->cancellationSignal) atomic_store(&pidWorkerSignal[p->pid], owner->cancellationSignal);
        atomic_store(&pidWorkerThread[p->pid], pthread_self());
    }
    pthread_mutex_unlock(&commandSignalMutex);
    // Honor explicit background input redirects without consuming inherited terminal input.
    int stdinFd = (p->stdin == NULL || (p->asyncSpawn && !p->isPipeIn)) ? -1 : fileno(p->stdin);
    if (stdinFd < 0) close_stdin(job);
    int state = 0;
    size_t inputBytes = 0, outputBytes = 0;
    pthread_cleanup_push(workerRunCleanup, &run);
    if (!admitted && !host && !strcmp(p->argv[0], "sftp")) {
        run.sftpThread = pthread_self();
        run.sftpSession = p->session;
        pthread_mutex_lock(&sftpRunMutex);
        run.nextSftp = sftpRuns;
        sftpRuns = &run;
        pthread_mutex_unlock(&sftpRunMutex);
    }
    atomic_uint *escapeControl = admitted ? admitted->escapeControl : NULL;
    // Publish the PID only after cancellation owns the admitted worker.
    if (admitted && admitted->ready) {
        dispatch_semaphore_t ready = CFBridgingRelease(admitted->ready);
        admitted->ready = NULL;
        dispatch_semaphore_signal(ready);
    }
    // Admission transfers ownership before a pending cancellation can run.
    pthread_setcancelstate(cancellationState, NULL);
    char buffer[8192], pending[8192];
    size_t pendingLength = 0, pendingOffset = 0;
    bool stdinDone = false;
    // A blocking write to the worker would stop this loop from draining the worker's output, and a command that
    // answers while it is still reading (gzip < file | wc) would wait for us while we wait for it.
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    for (;;) {
        bool wantInput = stdinFd >= 0 && pendingLength == 0;
        struct pollfd fds[3] = { { fd, (short)(POLLIN | (pendingLength > 0 ? POLLOUT : 0)), 0 }, { wantInput ? stdinFd : -1, POLLIN, 0 }, { run.errFd, POLLIN, 0 } };
        poll(fds, 3, 50); // a cancellation point: ios_killpid / Ctrl-C end up in workerRunCleanup
        if (escapeControl) {
            unsigned requested = atomic_exchange(escapeControl, 0);
            if (requested & sftpEscapeInterrupt) {
                if (p->pid >= 0 && p->pid < IOS_PID_STATUS_SLOTS)
                    atomic_store(&pidWorkerSignal[p->pid], SIGINT);
                pthread_exit(NULL);
            }
        }
        // Darwin poll rejects /dev/null with POLLNVAL; select reports its readable EOF.
        if (wantInput && (fds[1].revents & POLLNVAL) && stdinFd < FD_SETSIZE) {
            fd_set readable;
            FD_ZERO(&readable);
            FD_SET(stdinFd, &readable);
            struct timeval immediate = { 0, 0 };
            if (select(stdinFd + 1, &readable, NULL, NULL, &immediate) > 0)
                fds[1].revents = POLLIN;
        }
        if (wantInput && (fds[1].revents & (POLLIN | POLLHUP))) {
            bool eof = false;
            ssize_t n = escapeControl ? readSftpEscapeInput(stdinFd, pending, sizeof(pending), &eof)
                                      : read(stdinFd, pending, sizeof(pending));
            if (n > 0) { pendingLength = n; pendingOffset = 0; }
            if (eof || (n <= 0 && (!escapeControl || (errno != EINTR && errno != EAGAIN)))) {
                stdinDone = true;
                stdinFd = -1;
            }
        }
        if (pendingLength > 0) {
            ssize_t n = write(fd, pending + pendingOffset, pendingLength - pendingOffset);
            if (n > 0) {
                inputBytes += n;
                pendingOffset += n;
                if (pendingOffset == pendingLength) pendingLength = pendingOffset = 0;
            } else if (n < 0 && errno != EAGAIN && errno != EINTR) {
                pendingLength = pendingOffset = 0;
                stdinFd = -1;
                stdinDone = true;
            }
        }
        if (stdinDone && pendingLength == 0) { close_stdin(job); stdinDone = false; }
        if (fds[0].revents & (POLLIN | POLLHUP)) {
            ssize_t n = read(fd, buffer, sizeof(buffer));
            if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) break;
            if (n > 0) {
                outputBytes += n;
                fwrite(buffer, 1, n, p->stdout);
                fflush(p->stdout);
            }
        }
        if (run.errFd >= 0 && (fds[2].revents & (POLLIN | POLLHUP))) {
            ssize_t n = read(run.errFd, buffer, sizeof(buffer));
            if (n <= 0) { close(run.errFd); run.errFd = -1; }
            else { fwrite(buffer, 1, n, p->stderr); fflush(p->stderr); }
        }
    }
    clearSFTPEscape(escapeControl);
    // The worker closes stdout and stderr together; take what is left on stderr.
    while (run.errFd >= 0) {
        ssize_t n = read(run.errFd, buffer, sizeof(buffer));
        if (n <= 0) { close(run.errFd); run.errFd = -1; break; }
        fwrite(buffer, 1, n, p->stderr);
        fflush(p->stderr);
    }
    for (int tries = 0; tries < 200; tries++) {
        state = poll_job(job, &run.status);
        if (state != 0) break;
        usleep(10000);
    }
    run.state = state;
    if (!run.strict && state == 1) collectWorkerUsage(&run, &run.status);
    pthread_cleanup_pop(1);
    if (run.state == 1) *status = run.status;
    else {
        int error = run.state < 0 ? -run.state : ETIMEDOUT;
        const char *name = admitted ? admitted->name : (host ? p->hostCommand : p->argv[0]);
        fprintf(p->stderr, "%s: %s connection failed: %s\n", name, host ? "host" : "worker", strerror(error));
        fflush(p->stderr);
        *status = 125;
    }
    ios_log("Worker pump completed: pid=%d input=%zu output=%zu status=%d", p->pid, inputBytes, outputBytes, *status);
    return true;
}

/* Worker-only spawn: admission completes before a PID is returned; no app-thread fallback. */
int ios_posix_spawn_file_actions_init(ios_posix_spawn_file_actions_t *actions) {
    memset(actions, 0, sizeof(*actions));
    return 0;
}
int ios_posix_spawn_file_actions_destroy(ios_posix_spawn_file_actions_t *actions) {
    free(actions->actions);
    free(actions->cwd);
    memset(actions, 0, sizeof(*actions));
    return 0;
}
static int appendSpawnAction(ios_posix_spawn_file_actions_t *actions, int source, int target) {
    ios_spawn_action *next = realloc(actions->actions, (actions->count + 1) * sizeof(*next));
    if (next == NULL) return ENOMEM;
    actions->actions = next;
    actions->actions[actions->count++] = (ios_spawn_action){ source, target };
    return 0;
}
int ios_posix_spawn_file_actions_adddup2(ios_posix_spawn_file_actions_t *actions, int source, int target) {
    if (source < 0 || target < 0) return EBADF;
    if (target > 2) return ENOTSUP;
    return appendSpawnAction(actions, source, target);
}
int ios_posix_spawn_file_actions_addclose(ios_posix_spawn_file_actions_t *actions, int fd) {
    if (fd < 0) return EBADF;
    if (fd < 3) return ENOTSUP;
    /* Extension workers do not inherit the app's descriptor table. */
    return 0;
}
int ios_posix_spawn_file_actions_addchdir_np(ios_posix_spawn_file_actions_t *actions, const char *cwd) {
    char *copy = strdup(cwd);
    if (copy == NULL) return ENOMEM;
    free(actions->cwd);
    actions->cwd = copy;
    return 0;
}

typedef struct {
    functionParameters command;
    admittedWorker worker;
    atomic_uint escapeControl;
    void *start;
    bool admitted;
    char name[];
} spawnedWorker;

static void spawnedWorkerCleanup(void *argument) {
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL);
    spawnedWorker *spawned = argument;
    clearSFTPEscape(spawned->worker.escapeControl);
    fflush(spawned->command.stdout);
    fflush(spawned->command.stderr);
    fclose(spawned->command.stdin);
    fclose(spawned->command.stdout);
    fclose(spawned->command.stderr);
    ios_storeWorkerThread(spawned->command.pid, NULL);
    free(spawned);
}
static void *spawnedWorkerMain(void *argument) {
    spawnedWorker *spawned = argument;
    dispatch_semaphore_t start = CFBridgingRelease(spawned->start);
    dispatch_semaphore_wait(start, DISPATCH_TIME_FOREVER);
    if (!spawned->admitted) {
        CFBridgingRelease(spawned->worker.ready);
        spawnedWorkerCleanup(spawned);
        return NULL;
    }
    functionParameters *p = &spawned->command;
    commandPid = p->pid;
    currentSession = NULL;
    thread_stdin = p->stdin;
    thread_stdout = p->stdout;
    thread_stderr = p->stderr;
    ios_storeWorkerThread(p->pid, pthread_self());
    pthread_cleanup_push(spawnedWorkerCleanup, spawned);
    if (spawned->worker.escapeControl) {
        pthread_mutex_lock(&sftpEscapeMutex);
        sftpEscape = spawned->worker.escapeControl;
        pthread_mutex_unlock(&sftpEscapeMutex);
    }
    int status = 127;
    runInWorker(p, &status, &spawned->worker, p);
    recordPidStatus(status);
    pthread_cleanup_pop(1);
    return NULL;
}

static int spawnWorker(pid_t *pid, const char *path,
                       const ios_posix_spawn_file_actions_t *actions,
                       const void *attributes, char *const argv[], char *const envp[],
                       bool sftpEscape, bool borrowSecretInput, bool registeredImage) {
    if (pid == NULL || path == NULL || argv == NULL || argv[0] == NULL) return EINVAL;
    if (attributes != NULL) return ENOTSUP;
    if (registeredImage && (!*path || !thread_stdin || !thread_stdout || !thread_stderr)) return EINVAL;
    int (*spawn)(const char *, const char *, unsigned, unsigned, const char *const *, workerPaneOptions *, int *, void **) =
        registeredImage ? NULL : workerAPI("spawn_ex");
    int (*spawnRegistered)(const char *, const char *const *, const char *, const char *const *, workerPaneOptions *, int *, void **) =
        registeredImage ? workerAPI("spawn_registered") : NULL;
    if ((!spawn && !spawnRegistered) || !workerAPI("cancel") || !workerAPI("release") || !workerAPI("poll") ||
        !workerAPI("close_stdin")) return ENOTSUP;
    int descriptors[3] = { fileno(thread_stdin), fileno(thread_stdout), fileno(thread_stderr) };
    if (actions) {
        for (size_t i = 0; i < actions->count; i++) {
            ios_spawn_action action = actions->actions[i];
            int source = action.source < 3 ? descriptors[action.source] : action.source;
            if (fcntl(source, F_GETFD) < 0) return EBADF;
            descriptors[action.target] = source;
        }
    }
    // The proxy has no argv and may outlive the caller's argument storage.
    size_t nameSize = strlen(argv[0]) + 1;
    spawnedWorker *child = calloc(1, sizeof(*child) + nameSize);
    if (child == NULL) return ENOMEM;
    child->worker.name = memcpy(child->name, argv[0], nameSize);
    if (sftpEscape) {
        atomic_init(&child->escapeControl, 0);
        child->worker.escapeControl = &child->escapeControl;
    }
    FILE **streams[] = { &child->command.stdin, &child->command.stdout, &child->command.stderr };
    for (int i = 0; i < 3; i++) {
        int fd = dup(descriptors[i]);
        if (fd >= 0) *streams[i] = fdopen(fd, i ? "wb" : "rb");
        if (*streams[i] == NULL) {
            int error = errno;
            if (fd >= 0) close(fd);
            for (int j = 0; j < i; j++) fclose(*streams[j]);
            free(child);
            return error;
        }
    }
    NSMutableString *line = registeredImage ? nil : [NSMutableString new];
    for (int i = 0; line && argv[i]; i++)
        [line appendFormat:@"%s'%@'", i ? " " : "", [[NSString stringWithUTF8String:argv[i]] stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
    char cwd[MAXPATHLEN];
    const char *directory = actions && actions->cwd ? actions->cwd : getcwd(cwd, sizeof(cwd));
    workerPaneOptions options = { sizeof(options), 0, 1, -1 };
    int secretFd;
    if (borrowSecretInput) {
        // A built-in jump worker can already have terminal input separate from its protocol stdin.
        FILE *input = ios_getSecretInput();
        if (input == NULL && thread_stdin && ios_isatty(STDIN_FILENO)) input = thread_stdin;
        struct stat terminal;
        if (input && (secretFd = fileno(input)) >= 0 && fstat(secretFd, &terminal) == 0 &&
            (S_ISSOCK(terminal.st_mode) || S_ISFIFO(terminal.st_mode)))
            options.secret_input_fd = &secretFd;
    }
    child->worker.fd = -1;
    int cancellationState;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellationState);
    pid_t childPid = directory ? ios_reserveWorkerPid() : -1;
    if (childPid < 0) {
        int error = errno;
        for (int i = 0; i < 3; i++) fclose(*streams[i]);
        free(child);
        pthread_setcancelstate(cancellationState, NULL);
        return error;
    }
    child->command.pid = childPid;
    child->command.isPipeIn = true;
    dispatch_semaphore_t start = dispatch_semaphore_create(0);
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    child->start = (__bridge_retained void *)start;
    child->worker.ready = (__bridge_retained void *)ready;
    pthread_t thread;
    int error = pthread_create(&thread, NULL, spawnedWorkerMain, child);
    if (error) {
        CFBridgingRelease(child->start);
        CFBridgingRelease(child->worker.ready);
        spawnedWorkerCleanup(child);
        ios_dropWorkerPid(childPid);
        pthread_setcancelstate(cancellationState, NULL);
        return error;
    }
    // Do not let the broker start a command until both PID and proxy are available.
    if (spawnRegistered) {
        error = spawnRegistered(path, (const char *const *)argv, directory, (const char *const *)envp,
            &options, &child->worker.fd, &child->worker.job);
    } else {
        error = spawn(line.UTF8String, directory, 80, 24,
            (const char *const *)envp, &options, &child->worker.fd, &child->worker.job);
    }
    child->worker.errFd = options.stderr_fd;
    child->admitted = error == 0;
    dispatch_semaphore_signal(start);
    if (error) {
        pthread_join(thread, NULL);
        ios_dropWorkerPid(childPid);
        pthread_setcancelstate(cancellationState, NULL);
        return error;
    }
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    pthread_mutex_lock(&pidUsageMutex);
    pidWasSpawned[childPid] = true;
    pthread_mutex_unlock(&pidUsageMutex);
    *pid = childPid;
    pthread_detach(thread);
    pthread_setcancelstate(cancellationState, NULL);
    return 0;
}

int ios_posix_spawn(pid_t *pid, const char *path, const ios_posix_spawn_file_actions_t *actions,
                    const void *attributes, char *const argv[], char *const envp[]) {
    return spawnWorker(pid, path, actions, attributes, argv, envp, false, false, false);
}

int ios_posix_spawn_registered(pid_t *pid, const char *image, const ios_posix_spawn_file_actions_t *actions,
                               char *const argv[], char *const envp[]) {
    return spawnWorker(pid, image, actions, NULL, argv, envp, false, false, true);
}

int ios_spawn_sftp_escape(pid_t *pid, const char *path, const ios_posix_spawn_file_actions_t *actions,
                    const void *attributes, char *const argv[], char *const envp[]) {
    return spawnWorker(pid, path, actions, attributes, argv, envp, true, false, false);
}

int ios_posix_spawn_with_secret_input(pid_t *pid, const char *path,
                                     const ios_posix_spawn_file_actions_t *actions,
                                     char *const argv[], char *const envp[]) {
    return spawnWorker(pid, path, actions, NULL, argv, envp, false, true, false);
}

extern void ios_getoptReset(void); // restarts getopt for a new command (getopt.c)
// A terminal guest needs single keys on both sides of the pane relay.
// Restore the mode in cleanup even when admission fails or the command is cancelled.
static void preparePaneInput(functionParameters *owner, const char *path) {
    if (!path || !ios_isatty(STDIN_FILENO)) return;
    NSString *module = [NSString stringWithUTF8String:path].lastPathComponent;
    if (([module isEqualToString:@"nnn"] || [module isEqualToString:@"nnn.wasm"] ||
         [module isEqualToString:@"nnn.wasm3"]) && !ios_storeInteractive()) {
        owner->restorePaneInput = true;
        ios_startInteractive();
    }
}

static void* run_function(void* parameters) {
    functionParameters *p = (functionParameters *) parameters;
    currentWebAssemblyCommandOrder = p->webAssemblyOrder;
    p->commandStarted = true;
    commandPid = p->pid;
    currentOwnedStreams = p->ownedStreams;
    // fileno() locks the stream. A reader can hold it until this producer starts.
    ios_log("Storing thread_id: %p pid: %d isPipeIn: %x isPipeOut: %x isPipeErr: %x command= %{public}.*s%s\n",
            pthread_self(), ios_currentPid(), p->isPipeIn, p->isPipeOut, p->isPipeErr, COMMAND_LOG_ARGS(p->argv[0]));
    // Read the pane flags before releasing the PID reservation. A sibling can
    // start replacing the global environment as soon as its fork returns.
    bool paneInput = !p->registeredRootImage && p->argc > 1 &&
        (!strcmp(p->argv[0], "wasm") || !strcmp(p->argv[0], "wasmkit") || !strcmp(p->argv[0], "wasm3")) &&
        (p->hostCommand || ios_getenv("ASHELL_IOS_SOCKET_INPUT")) && ios_getenv("TMUX_PANE");

    if (!p->registeredRootImage) ios_storeThreadId(pthread_self());
    if (p->storeRootThread && (p->session != NULL)) {
        ios_log("Storing thread_id: %p as root_thread\n", pthread_self());
        p->session->current_command_root_thread = pthread_self();
    }
    if (p->storeMainThread && (p->session != NULL)) {
        // On the command thread, so that a command that ends first is never recorded after it ended.
        pthread_t noMainThread = NULL;
        atomic_compare_exchange_strong(&p->session->mainThreadId, &noMainThread, pthread_self());
    }
    // Publish the typed root before releasing its reservation to another caller.
    if (p->registeredRootImage) ios_storeThreadIdForPid(p->pid, pthread_self());
    // NSLog(@"Starting command: %s thread_id %x", p->argv[0], pthread_self());
    // re-initialize for getopt:
    ios_getoptReset();
    __db_getopt_reset = 1;
    thread_stdin  = p->stdin;
    thread_stdout = p->stdout;
    thread_stderr = p->stderr;
    thread_context = p->context;
    currentSession = p->session;
    const char *commandName = p->dashInterpreter ? "dash" : (p->registeredRootImage ?: p->argv[0]);
    if ((strcmp(commandName, "less") == 0) || (strcmp(commandName, "more") == 0)) {
        if (currentSession != nil) currentSession->activePager = TRUE;
    }

    crash_command_thread = true;
    crash_in_worker = getenv("ASHELL_WORKER_PID") != NULL;
    signal(SIGSEGV, crash_handler);
    signal(SIGBUS, crash_handler);
    signal(SIGPIPE, crash_handler);

    // Because some commands change argv, keep a local copy for release.
    p->argv_ref = (char **)malloc(sizeof(char*) * (p->argc + 1));
    for (int i = 0; i < p->argc; i++) p->argv_ref[i] = p->argv[i];
    pthread_mutex_lock(&commandSignalMutex);
    attachCommandImage(p);
    pthread_mutex_unlock(&commandSignalMutex);
    pthread_cleanup_push(cleanup_function, parameters);
    @try
    {
        pthread_mutex_lock(&ownedStreamsMutex);
        bool cancelled = currentOwnedStreams && currentOwnedStreams->cancelled;
        p->ownedThread = pthread_self();
        p->ownedRunning = !cancelled;
        pthread_mutex_unlock(&ownedStreamsMutex);
        int retval = 130;
        bool host = p->hostCommand != NULL;
        if (!cancelled && paneInput) preparePaneInput(p, p->argv[1]);
        if (!cancelled && !((host || p->requiresPaneWorker || p->workerEligible) && runInWorker(p, &retval, NULL, p))) {
            if (host) {
                fprintf(p->stderr, "host execution required for %s: %s\n", p->argv[0], strerror(errno));
                retval = 125;
            } else if (p->requiresPaneWorker) {
                fprintf(p->stderr, "worker execution required for %s: %s\n", p->argv[0], strerror(errno));
                retval = 125;
            } else if (p->workerEligible && workerRequired(p->argv[0])) {
                fprintf(p->stderr, "worker spawn required for %s: %s\n", p->argv[0], strerror(errno));
                retval = 127;
            } else {
                runningCommand = p;
                retval = p->function(p->argc, p->argv);
                if (p->replacement) retval = runWorkerExec(p);
                runningCommand = NULL;
            }
        }
        p->returnedNormally = true;
        ios_storeCommandStatus(retval);
        recordPidStatus(retval);
        if (currentSession != nil) currentSession->global_errno = retval;
    }
    @catch (NSException *exception)
    {
      // Print exception information.
      ios_log("NSException caught" );
      ios_log("Name: %{public}@", exception.name);
      ios_log("Reason: %@", exception.reason );
        fprintf(thread_stderr, "Command %s was interrupted because it triggered a system exception: %s: %s\n", p->argv[0], exception.name.UTF8String, exception.reason.UTF8String);
        fflush(thread_stderr);
      return NULL;
    }
    @finally
    {
      // Cleanup, in both success and fail cases
        pthread_cleanup_pop(1);
        return NULL;
    }
}

static NSString* miniRoot = nil; // limit operations to below a certain directory (~, usually).
static NSArray<NSString*> *allowedPaths = nil;
static NSDictionary *commandList = nil;

// do recompute directoriesInPath only if $PATH has changed
static NSString* fullCommandPath = @"";
static NSArray *directoriesInPath;

// For COMMAND_LOG_ARGS: length of the command's first word with the blanks before it,
// or 0 unless that word, without a leading backslash, is a known command or names a file
// in a $PATH directory, as wasm commands in ~/Documents/bin do.
static int commandLogLength(const char* command) {
    int start = 0;
    if (command == NULL) return 0;
    while ((command[start] == ' ') || (command[start] == '\t')) start++;
    int length = start + (int)strcspn(command + start, " \t\r\n;|&<>()`'\"");
    const char* name = command + start;
    if (name[0] == '\\') name++;
    NSString* commandName = [[NSString alloc] initWithBytes:name length:command + length - name encoding:NSUTF8StringEncoding];
    if ((commandName.length == 0) || [commandName containsString:@"/"]) return 0;
    if (commandList[commandName] != nil) return length;
    for (NSString* path in directoriesInPath) {
        NSString* file = [path stringByAppendingPathComponent:commandName];
        for (NSString* suffix in @[@"", @".wasm", @".wasm3"]) {
            BOOL isDir = NO;
            if ([NSFileManager.defaultManager fileExistsAtPath:[file stringByAppendingString:suffix] isDirectory:&isDir] && !isDir) return length;
        }
    }
    return 0;
}

NSArray *backgroundCommandList = nil;

void initializeEnvironment(void) {
    // setup a few useful environment variables
    // Initialize paths for application files, including history.txt and keys
    NSString *docsPath;
    if (miniRoot == nil) docsPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject];
    else docsPath = miniRoot;
    
    // Where the executables are stored: $PATH + ~/Library/bin + ~/Documents/bin
    // Add content of old PATH to this. PATH *is* defined in iOS, surprising as it may be.
    // I'm not going to erase it, so we just add ourselves.
    // Sometimes, we go through main several times, so make sure we only append to PATH once
    NSString* checkingPath = [NSString stringWithCString:getenv("PATH") encoding:NSUTF8StringEncoding];
    if (! [fullCommandPath isEqualToString:checkingPath]) {
        fullCommandPath = checkingPath;
    }
    if (!sideLoading) {
        // If we're not sideloading, executebles will also be in the Application directory
        // These go first, so home-dir path (~/Documents/bin and ~/Library/bin) are ahead of them.
        NSString *mainBundlePath = [[NSBundle mainBundle] resourcePath];
        NSString *mainBundleLibPath = [mainBundlePath stringByAppendingPathComponent:@"Library"];
        // if we're not sideloading, all "executable" files are in the AppDir:
        // $APPDIR/Library/bin
        NSString *binPath = [mainBundleLibPath stringByAppendingPathComponent:@"bin"];
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
        // $APPDIR/bin
        binPath = [mainBundlePath stringByAppendingPathComponent:@"bin"];
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
    }
    NSString *libPath = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) lastObject];
    NSString *binPath = [libPath stringByAppendingPathComponent:@"bin"];
    if (![fullCommandPath containsString:binPath]) {
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
    }
    binPath = [docsPath stringByAppendingPathComponent:@"bin"];
    if (![fullCommandPath containsString:binPath]) {
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
        setenv("PATH", fullCommandPath.UTF8String, 1); // 1 = override existing value
    }
    directoriesInPath = [fullCommandPath componentsSeparatedByString:@":"];
    setenv("PATH", fullCommandPath.UTF8String, 1); // 1 = override existing value
    setenv("APPDIR", [[NSBundle mainBundle] resourcePath].UTF8String, 1);
    setenv("PATH_LOCALE", docsPath.UTF8String, 0); // CURL config in ~/Documents/ or [Cloud Drive]/

    setenv("TERM", "xterm", 1); // 1 = override existing value
    setenv("TMPDIR", NSTemporaryDirectory().UTF8String, 0); // tmp directory
    setenv("CLICOLOR", "1", 1);
    setenv("LSCOLORS", "ExFxBxDxCxegedabagacad", 0); // colors for ls on black background
    
    // We can't write in $HOME so we need to set the position of config files:
    setenv("SSH_HOME", docsPath.UTF8String, 0);  // SSH keys in ~/Documents/.ssh/ or [Cloud Drive]/.ssh
    setenv("DIG_HOME", docsPath.UTF8String, 0);  // .digrc is in ~/Documents/.digrc or [Cloud Drive]/.digrc
    setenv("CURL_HOME", docsPath.UTF8String, 0); // CURL config in ~/Documents/ or [Cloud Drive]/
    setenv("CURLOPT_SSH_KNOWNHOSTS", [docsPath stringByAppendingPathComponent:@".ssh/known_hosts"].UTF8String, 0);
    setenv("SSL_CERT_FILE", [docsPath stringByAppendingPathComponent:@"cacert.pem"].UTF8String, 0); // SLL cacert.pem in ~/Documents/cacert.pem or [Cloud Drive]/cacert.pem
    // iOS already defines "HOME" as the home dir of the application
    for (int i = 0; i < MaxPythonInterpreters; i++) PythonIsRunning[i] = false;
    for (int i = 0; i < MaxPerlInterpreters; i++) PerlIsRunning[i] = false;
    // environment variables for Python:
    setenv("PYTHONHOME", libPath.UTF8String, 0);  // Python files are in ~/Library/lib/python[23].x/
    // XDG setup directories (~/Library/Caches, ~/Library/Preferences):
    setenv("XDG_CACHE_HOME", [libPath stringByAppendingPathComponent:@"Caches"].UTF8String, 0);
    setenv("XDG_CONFIG_HOME", [libPath stringByAppendingPathComponent:@"Preferences"].UTF8String, 0);
    setenv("XDG_STATE_HOME", libPath.UTF8String, 0);
    setenv("XDG_DATA_HOME", libPath.UTF8String, 0);
    // if we use Python, we define a few more environment variables:
    setenv("PYTHONEXECUTABLE", "python3", 0);  // Python executable name for python3
    // setenv("PYZMQ_BACKEND", "cffi", 0);
    // Configuration files are in $HOME (and hidden)
    setenv("JUPYTER_CONFIG_DIR", [docsPath stringByAppendingPathComponent:@".jupyter"].UTF8String, 0);
    setenv("IPYTHONDIR", [docsPath stringByAppendingPathComponent:@".ipython"].UTF8String, 0);
    setenv("MPLCONFIGDIR", [docsPath stringByAppendingPathComponent:@".config/matplotlib"].UTF8String, 0);
    // hg config file in ~/Documents/.hgrc
    setenv("HGRCPATH", [docsPath stringByAppendingPathComponent:@".hgrc"].UTF8String, 0);
    directoriesInPath = [fullCommandPath componentsSeparatedByString:@":"];
    setenv("PATH", fullCommandPath.UTF8String, 1); // 1 = override existing value
    // Store the maximum number of file descriptors allowed:
    getrlimit(RLIMIT_NOFILE, &limitFilesOpen);
    // Initialize the array with the name of TeX commands (this might be too many commands):
    TeXcommands = @[@"amstex", @"cslatex", @"csplain", @"eplain", @"etex", @"jadetex", @"latex", @"mex", @"mllatex", @"mltex", @"pdfsclatex", @"pdfcsplain", @"pdfetex", @"pdfjadetex", @"pdflatex", @"pdfmex", @"pdftex", @"pdfxmltex", @"tex", @"texsis", @"utf8mex", @"xmltex", @"texlua", @"texluac", @"dvilualatex", @"dviluatex", @"lualatex", @"luatex", @"luahbtex", @"mptopdf", @"optex",
                    @"xetex", @"xelatex", @"dvipdfmx", @"xdvipdfmx",
        @"amstexA", @"cslatexA", @"csplainA", @"eplainA", @"etexA", @"jadetexA", @"latexA", @"mexA", @"mllatexA", @"mltexA", @"pdfsclatexA", @"pdfcsplainA", @"pdfetexA", @"pdfjadetexA", @"pdflatexA", @"pdfmexA", @"pdftexA", @"pdfxmltexA", @"texA", @"texsisA", @"utf8mexA", @"xmltexA", @"texluaA", @"texluacA", @"dvilualatexA", @"dviluatexA", @"lualatexA", @"luatexA", @"luahbtexA", @"mptopdfA", @"optexA",
                    @"xetexA", @"xelatexA",  @"dvipdfmxA", @"xdvipdfmxA"];
}

NSString * pathJoin(NSString * segmentA, NSString * segmentB);
static char* unquoteArgument(char* argument);

static char* parseArgument(char* argument, char* command) {
    // expand all environment variables, convert "~" to $HOME (only if localFile)
    // we also pass the shell command for some specific behaviour (don't do this for that command)
    NSString* argumentString = [NSString stringWithCString:argument encoding:NSUTF8StringEncoding];
    // NSLog(@"parsing argument, argumentString= %s", argumentString.UTF8String);
    // If command == "export", first extract the value string here.
    NSString* variableName;
    if (strcmp(command, "export") == 0) {
        char* equalSign=strchr(argument,'=');
        if (equalSign && (strlen(equalSign) > 0)) {
            char* argumentCString=equalSign+1;
            argumentCString = unquoteArgument(argumentCString);
            variableName = [argumentString substringToIndex:(equalSign - argument)];
            argumentString = [NSString stringWithCString:argumentCString encoding:NSUTF8StringEncoding];
            // NSLog(@"parsing argument, variable name= %s argument= %s", variableName.UTF8String, argumentString.UTF8String);
        } else {
            // No equal sign, or nothing after. export_main will take care of this.
            return argument;
        }
    }
    // 1) expand environment variables, + "~" (not wildcards ? and *)
    bool cannotExpand = false;
    while ([argumentString containsString:@"$"] && !cannotExpand) {
        // It has environment variables inside. Work on them one by one.
        // position of first "$" sign:
        NSRange r1 = [argumentString rangeOfString:@"$"];
        // position of first "/" after this $ sign:
        NSRange r2 = [argumentString rangeOfString:@"/" options:NULL range:NSMakeRange(r1.location + r1.length, [argumentString length] - r1.location - r1.length)];
        // position of first ":" after this $ sign:
        NSRange r3 = [argumentString rangeOfString:@":" options:NULL range:NSMakeRange(r1.location + r1.length, [argumentString length] - r1.location - r1.length)];
        if ((r2.location == NSNotFound) && (r3.location == NSNotFound)) r2.location = [argumentString length];
        else if ((r2.location == NSNotFound) || (r3.location < r2.location)) r2.location = r3.location;
        
        NSRange  rSub = NSMakeRange(r1.location + r1.length, r2.location - r1.location - r1.length);
        NSString *variable_string = [argumentString substringWithRange:rSub];
        const char* variable = ios_getenv([variable_string UTF8String]);
        if (variable) {
            // Okay, so this one exists.
            variable_string = [[NSString stringWithCString:"$" encoding:NSUTF8StringEncoding] stringByAppendingString:variable_string];
            NSString* replacement_string = [NSString stringWithCString:variable encoding:NSUTF8StringEncoding];
            argumentString = [argumentString stringByReplacingOccurrencesOfString:variable_string withString:replacement_string];
            if ([replacement_string containsString:variable_string]) // avoid an infinite loop here
                cannotExpand = true;
        } else cannotExpand = true; // found a variable we can't expand. stop trying for this argument
    }
    // 2) Tilde conversion: replace "~" with $HOME
    // If there are multiple users on iOS, this code will need to be changed.
    // We also expand ~bookmarkName to the path for that bookmark.
    // 2a) ~ expansion. (old behaviour, kept as is for compatibility)
    if([argumentString hasPrefix:@"~"]) {
        // So it begins with "~". We can't use stringByExpandingTildeInPath because apps redefine HOME
        NSString* replacement_string;
        if (miniRoot == nil)
            replacement_string = [NSString stringWithCString:(getenv("HOME")) encoding:NSUTF8StringEncoding];
        else replacement_string = miniRoot;
        if (([argumentString hasPrefix:@"~/"]) || ([argumentString hasPrefix:@"~:"]) || ([argumentString length] == 1)) {
            NSString* test_string = @"~";
            argumentString = [argumentString stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange(0, 1)];
        } else {
            // 2b) expand "~something" with the content of userPreference dictionary (to be set by each app)
            NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
            if (tildeExpansionDictionary != nil) {
                NSCharacterSet* separators = [NSCharacterSet characterSetWithCharactersInString:@":/"];
                NSArray<NSString*>* components = [argumentString componentsSeparatedByCharactersInSet:separators];
                NSString* name = [components[0] substringFromIndex:1]; // remove the "~"
                NSString* expandedPath = tildeExpansionDictionary[name];
                if (expandedPath != nil) {
                    argumentString = [argumentString stringByReplacingOccurrencesOfString:components[0] withString:expandedPath options:NULL range:NSMakeRange(0, [components[0] length])];
                }
            }
        }
    }
    // Also convert ":~something" in PATH style variables
    // We don't use these yet, but we could.
    // We do this expansion only for setenv and export
    if ((strcmp(command, "setenv") == 0) || (strcmp(command, "export") == 0)) {
        // This is something we need to avoid if the command is "scp" or "sftp"
        if ([argumentString containsString:@":~"]) {
            NSString* homeDir;
            if (miniRoot == nil) homeDir = [NSString stringWithCString:(getenv("HOME")) encoding:NSUTF8StringEncoding];
            else homeDir = miniRoot;
            // Only 1 possibility: ":~" (same as $HOME)
            if (homeDir.length > 0) {
                NSString* replacement_string = [@":" stringByAppendingString:homeDir];
                if ([argumentString containsString:@":~/"]) {
                    NSString* test_string = @":~/";
                    replacement_string = [replacement_string stringByAppendingString:[NSString stringWithCString:"/" encoding:NSUTF8StringEncoding]];
                    argumentString = [argumentString stringByReplacingOccurrencesOfString:test_string withString:replacement_string];
                } else if ([argumentString hasSuffix:@":~"]) {
                    NSString* test_string = @":~";
                    argumentString = [argumentString stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange([argumentString length] - 2, 2)];
                } else if ([argumentString hasSuffix:@":"]) {
                    NSString* test_string = @":";
                    argumentString = [argumentString stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange([argumentString length] - 2, 2)];
                }
            }
            NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
            if (tildeExpansionDictionary != nil) {
                // TODO: add :~bookmarkName/ :~bookmarkName
                NSArray<NSString*>* components = [argumentString componentsSeparatedByString:@":~"];
                NSString* result = components[0];
                for (int i = 1; i < components.count; i++) {
                    NSString* stringToAdd = components[i];
                    NSArray<NSString*>* names = [components[i] componentsSeparatedByString:@"/"];
                    NSString* test_string = names[0];
                    NSString* replacement_string = tildeExpansionDictionary[names[0]];
                    if (replacement_string != nil) {
                        // we found a name to expand
                        stringToAdd = [stringToAdd stringByReplacingOccurrencesOfString:test_string withString:replacement_string];
                        result = [[result stringByAppendingString:@":"] stringByAppendingString:stringToAdd];
                    } else {
                        result = [[result stringByAppendingString:@":~"] stringByAppendingString:stringToAdd];
                    }
                }
                argumentString = result;
            }
        }
    }
    if ([argumentString hasPrefix:@"../"] || [argumentString hasPrefix:@"./.."] || [argumentString isEqualToString:@".."]) {
        argumentString = pathJoin(@(currentSession->currentDir), argumentString);
    }
    if (strcmp(command, "export") == 0) {
        argumentString = [[variableName stringByAppendingString:@"="] stringByAppendingString:argumentString];
    }
    const char* newArgument = [argumentString UTF8String];
    // NSLog(@"After parsing: %s", newArgument);
    if (strcmp(argument, newArgument) == 0) return argument; // nothing changed
    // Make sure the argument is reallocated, so it can be free-ed
    char* returnValue = realloc(argument, strlen(newArgument) + 1);
    strcpy(returnValue, newArgument);
    return returnValue;
}

static const char* ios_expandFilename(const char *filename) {
    // expand a filename for opening if it begins with "~" or contains an environment variable
    if (strlen(filename) == 0) return filename;
    NSString* nameString = [NSString stringWithUTF8String:filename];
    if([nameString hasPrefix:@"~"]) {
        // So it begins with "~". We can't use stringByExpandingTildeInPath because apps redefine HOME
        NSString* replacement_string;
        if (miniRoot == nil)
            replacement_string = [NSString stringWithCString:(getenv("HOME")) encoding:NSUTF8StringEncoding];
        else replacement_string = miniRoot;
        if (([nameString hasPrefix:@"~/"]) || ([nameString length] == 1)) {
            NSString* test_string = @"~";
            nameString = [nameString stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange(0, 1)];
        } else {
            // 2b) expand "~something" with the content of userPreference dictionary (to be set by each app)
            NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
            if (tildeExpansionDictionary != nil) {
                NSCharacterSet* separators = [NSCharacterSet characterSetWithCharactersInString:@":/"];
                NSArray<NSString*>* components = [nameString componentsSeparatedByCharactersInSet:separators];
                NSString* name = [components[0] substringFromIndex:1]; // remove the "~"
                NSString* expandedPath = tildeExpansionDictionary[name];
                if (expandedPath != nil) {
                    nameString = [nameString stringByReplacingOccurrencesOfString:components[0] withString:expandedPath options:NULL range:NSMakeRange(0, [components[0] length])];
                }
            }
        }
    }
    bool cannotExpand = false;
    while ([nameString containsString:@"$"] && !cannotExpand) {
        // It has environment variables inside. Work on them one by one.
        // position of first "$" sign:
        NSRange r1 = [nameString rangeOfString:@"$"];
        // position of first "/" after this $ sign:
        NSRange r2 = [nameString rangeOfString:@"/" options:NULL range:NSMakeRange(r1.location + r1.length, [nameString length] - r1.location - r1.length)];
        if (r2.location == NSNotFound)  r2.location = [nameString length];
        
        NSRange  rSub = NSMakeRange(r1.location + r1.length, r2.location - r1.location - r1.length);
        NSString *variable_string = [nameString substringWithRange:rSub];
        const char* variable = ios_getenv([variable_string UTF8String]);
        if (variable) {
            // Okay, so this one exists.
            NSString* replacement_string = [NSString stringWithCString:variable encoding:NSUTF8StringEncoding];
            variable_string = [[NSString stringWithCString:"$" encoding:NSUTF8StringEncoding] stringByAppendingString:variable_string];
            nameString = [nameString stringByReplacingOccurrencesOfString:variable_string withString:replacement_string];
        } else cannotExpand = true; // found a variable we can't expand. stop trying for this fileName
    }
    return [nameString UTF8String];
}



static void initializeCommandList(void)
{
    // Loads command names and where to find them (digital library, function name) from plist dictionaries:
    //
    // Syntax for the dictionaris:
    // key = command name, followed by an array of 4 components:
    // 1st component: name of digital library (will be passed to dlopen(), can be SELF for RTLD_SELF or MAIN for RTLD_MAIN_ONLY)
    // 2nd component: name of function to be called
    // 3rd component: chain sent to getopt (for arguments in autocomplete)
    // 4th component: takes a file/directory as argument
    //
    // Example:
    //    <key>rlogin</key>
    // <array>
    // <string>libnetwork_ios.dylib</string>
    // <string>rlogin_main</string>
    // <string>468EKLNS:X:acde:fFk:l:n:rs:uxy</string>
    // <string>no</string>
    // </array>

    if (commandList != nil) return;
    NSError *error;
    NSString* applicationDirectory = [[NSBundle mainBundle] resourcePath];
    NSString* commandDictionary = [applicationDirectory stringByAppendingPathComponent:@"commandDictionary.plist"];
    NSURL *locationURL = [NSURL fileURLWithPath:commandDictionary isDirectory:NO];
    if ([locationURL checkResourceIsReachableAndReturnError:&error] == NO) { ios_log("%{public}@", [error localizedDescription]); return; }
    NSData* loadedFromFile = [NSData dataWithContentsOfFile:commandDictionary  options:0 error:&error];
    if (!loadedFromFile) { ios_log("%{public}@", [error localizedDescription]); return; }
    commandList = [NSPropertyListSerialization propertyListWithData:loadedFromFile options:NSPropertyListImmutable format:NULL error:&error];
    if (!commandList) { ios_log("%{public}@", [error localizedDescription]); return; }
    // replaces the following command, marked as deprecated in the doc:
    // commandList = [NSDictionary dictionaryWithContentsOfFile:commandDictionary];
    if (sideLoading) {
        // more commands, for sideloaders (commands that won't pass AppStore rules, or with licensing issues):
        NSString* extraCommandsDictionary = [applicationDirectory stringByAppendingPathComponent:@"extraCommandsDictionary.plist"];
        locationURL = [NSURL fileURLWithPath:extraCommandsDictionary isDirectory:NO];
        if ([locationURL checkResourceIsReachableAndReturnError:&error] == NO) { ios_log("%{public}@", [error localizedDescription]); return; }
        NSData* extraLoadedFromFile = [NSData dataWithContentsOfFile:extraCommandsDictionary  options:0 error:&error];
        if (!extraLoadedFromFile) { ios_log("%{public}@", [error localizedDescription]); return; }
        NSDictionary* extraCommandList = [NSPropertyListSerialization propertyListWithData:extraLoadedFromFile options:NSPropertyListImmutable format:NULL error:&error];
        if (!extraCommandList) { ios_log("%{public}@", [error localizedDescription]); return; }
        // merge the two dictionaries:
        NSMutableDictionary *mutableDict = [commandList mutableCopy];
        [mutableDict addEntriesFromDictionary:extraCommandList];
        commandList = [mutableDict copy];
    }
}

int ios_setMiniRoot(NSString* mRoot) {
    BOOL isDir;
    // NSFileManager *fileManager = [[NSFileManager alloc] init];

    if (![NSFileManager.defaultManager fileExistsAtPath:mRoot isDirectory:&isDir]) {
      return 0;
    }

    if (!isDir) {
      return 0;
    }

    // fileManager has different ways of expressing the same directory.
    // We need to actually change to the directory to get its "real name".
    NSString* currentDir = [NSFileManager.defaultManager currentDirectoryPath];

    if (![NSFileManager.defaultManager changeCurrentDirectoryPath:mRoot]) {
      return 0;
    }
    // also don't set the miniRoot if we can't go in there
    // get the real name for miniRoot:
    miniRoot = [NSFileManager.defaultManager currentDirectoryPath];
    // Back to where we we before:
    [NSFileManager.defaultManager changeCurrentDirectoryPath:currentDir];
    if (currentSession != nil) {
        strcpy(currentSession->currentDir, [miniRoot UTF8String]);
        strcpy(currentSession->previousDirectory, [miniRoot UTF8String]);
    }
    return 1; // mission accomplished
}

// Called when
int ios_setMiniRootURL(NSURL* mRoot) {
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    if (currentSession == NULL) {
        currentSession = malloc(sizeof(sessionParameters));
        initSessionParameters(currentSession);
    }
    strcpy(currentSession->localMiniRoot, [mRoot.path UTF8String]);
    strcpy(currentSession->previousDirectory, currentSession->currentDir);
    strcpy(currentSession->currentDir, [[mRoot path] UTF8String]);
    [NSFileManager.defaultManager changeCurrentDirectoryPath:[mRoot path]];
    return 1; // mission accomplished
}

int ios_setAllowedPaths(NSArray<NSString *> *paths) {
  allowedPaths = paths;
  return 1;
}

BOOL __allowed_cd_to_path(NSString *path) {
    // NSLog(@"__allowed_cd_to_path: %@ miniRoot: %@\n", path, miniRoot);
    if (miniRoot == nil) {
        return YES;
    }
    if ([path hasPrefix:miniRoot]) {
        return YES;
    }
    if (strlen(currentSession->localMiniRoot) != 0) {
        NSString *localMiniRootPath = [NSString stringWithCString:currentSession->localMiniRoot encoding:NSUTF8StringEncoding];
        // NSLog(@"__allowed_cd_to_path: localMiniRoot: %s\n", localMiniRootPath);
        if (localMiniRootPath && [path hasPrefix:localMiniRootPath]) {
            return YES;
        }
    }
    
    for (NSString *dir in allowedPaths) {
        if ([path hasPrefix:dir]) {
            return YES;
        }
    }
    // NSLog(@"__allowed_cd_to_path: failure, returning NO\n");
    
    return NO;
}

void __cd_to_dir(NSString *newDir, NSFileManager *fileManager) {
  BOOL isDir;
  // Check for permission and existence:
  if (![fileManager fileExistsAtPath:newDir isDirectory:&isDir]) {
    fprintf(thread_stderr, "cd: %s: no such file or directory\n", [newDir UTF8String]);
    fflush(thread_stderr);
    return;
  }
  if (!isDir) {
    fprintf(thread_stderr, "cd: %s: not a directory\n", [newDir UTF8String]);
    fflush(thread_stderr);
    return;
  }

  if (![fileManager isReadableFileAtPath:newDir] ||
      ![fileManager changeCurrentDirectoryPath:newDir]) {
    fprintf(thread_stderr, "cd: %s: permission denied\n", [newDir UTF8String]);
    fflush(thread_stderr);
    return;
  }

  // We managed to change the directory.
  // Was that allowed?
  // Allowed "cd" = below miniRoot *or* below localMiniRoot
  NSString* resultDir = [fileManager currentDirectoryPath];

  if (__allowed_cd_to_path(resultDir)) {
    strcpy(currentSession->previousDirectory, currentSession->currentDir);
    strcpy(currentSession->currentDir, [newDir UTF8String]);
    return;
  }
  
  fprintf(thread_stderr, "cd: %s: permission denied\n", [newDir UTF8String]);
  fflush(thread_stderr);
  // If the user tried to go above the miniRoot, set it to miniRoot
  if ([miniRoot hasPrefix:resultDir]) {
    [fileManager changeCurrentDirectoryPath:miniRoot];
    strcpy(currentSession->currentDir, [miniRoot UTF8String]);
    strcpy(currentSession->previousDirectory, currentSession->currentDir);
  } else {
    // go back to where we were before:
    [fileManager changeCurrentDirectoryPath:[NSString stringWithCString:currentSession->currentDir encoding:NSUTF8StringEncoding]];
  }
}

// For some Unix commands that call fchdir (including vim):
#undef fchdir
static int changeDirectoryByDescriptor(const int fd) {
    int result = fchdir(fd);
    if (result < 0) {
        return result;
    }
    // We managed to change the directory. Update currentSession as well:
    // Was that allowed?
    // Allowed "cd" = below miniRoot *or* below localMiniRoot
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    NSString* resultDir = [NSFileManager.defaultManager currentDirectoryPath];
    // NSLog(@"fchdir_nolock, success: %s\n", resultDir.UTF8String);

    if (__allowed_cd_to_path(resultDir)) {
        strcpy(currentSession->previousDirectory, currentSession->currentDir);
        strcpy(currentSession->currentDir, [resultDir UTF8String]);
        errno = 0;
        return 0;
    }
    
    errno = EACCES; // Permission denied
    // If the user tried to go above the miniRoot, set it to miniRoot
    if ([miniRoot hasPrefix:resultDir]) {
        [NSFileManager.defaultManager changeCurrentDirectoryPath:miniRoot];
        strcpy(currentSession->currentDir, [miniRoot UTF8String]);
        strcpy(currentSession->previousDirectory, currentSession->currentDir);
    } else {
        // go back to where we were before:
        [NSFileManager.defaultManager changeCurrentDirectoryPath:[NSString stringWithCString:currentSession->currentDir encoding:NSUTF8StringEncoding]];
    }
    // NSLog(@"fchdir_nolock, failure\n");
    return -1;
}

int ios_fchdir(const int fd) {
    ios_cleanupWait(); // Don't chdir while a command is ending.
    pthread_mutex_lock(&pid_mtx);
    int result = changeDirectoryByDescriptor(fd);
    ios_unlockPid();
    return result;
}

int ios_fchdir_nolock(const int fd) {
    // Used when resetting the directory after fork.
    ios_cleanupWait();
    return changeDirectoryByDescriptor(fd);
}

int chdir_nolock(const char* path) {
    // NSLog(@"chdir_nolock: %s thread %x\n", path, pthread_self());
    // Same function as chdir, except it does not lock. To be called from ios_releaseThread*()
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    NSString* newDir = @(path);
    BOOL isDir;
    // Check for permission and existence:
    if (![NSFileManager.defaultManager fileExistsAtPath:newDir isDirectory:&isDir]) {
        errno = ENOENT; // No such file or directory
        return -1;
    }
    if (!isDir) {
        errno = ENOTDIR; // Not a directory
        return -1;
    }
    if (![NSFileManager.defaultManager isReadableFileAtPath:newDir] ||
        ![NSFileManager.defaultManager changeCurrentDirectoryPath:newDir]) {
        errno = EACCES; // Permission denied
        return -1;
    }
    
    // We managed to change the directory.
    // Was that allowed?
    // Allowed "cd" = below miniRoot *or* below localMiniRoot
    NSString* resultDir = [NSFileManager.defaultManager currentDirectoryPath];
    if (resultDir == nil) {
        resultDir = newDir;
    }

    if (__allowed_cd_to_path(resultDir)) {
        if (currentSession != NULL) {
            strcpy(currentSession->currentDir, [resultDir UTF8String]);
        }
        ios_log("allowed directory change, returning\n");
        errno = 0;
        return 0;
    }
    
    errno = EACCES; // Permission denied
    // If the user tried to go above the miniRoot, set it to miniRoot
    if ([miniRoot hasPrefix:resultDir]) {
        [NSFileManager.defaultManager changeCurrentDirectoryPath:miniRoot];
        strcpy(currentSession->currentDir, [miniRoot UTF8String]);
        strcpy(currentSession->previousDirectory, currentSession->currentDir);
    } else {
        // go back to where we were before:
        [NSFileManager.defaultManager changeCurrentDirectoryPath:[NSString stringWithCString:currentSession->currentDir encoding:NSUTF8StringEncoding]];
    }
    return -1;
}

// For some Unix commands that call chdir:
// Is also called at the end of the execution of each command
int chdir(const char* path) {
    ios_cleanupWait(); // Don't chdir while a command is ending.
    // NSLog(@"Locking for thread %x in chdir, cd %s\n", pthread_self(), path);
    // We cannot have someone change the current directory while a command is starting or terminating.
    // hence the mutex_lock here.
    pthread_mutex_lock(&pid_mtx);
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    NSString* newDir = @(path);
    BOOL isDir;
    // Check for permission and existence:
    if (![NSFileManager.defaultManager fileExistsAtPath:newDir isDirectory:&isDir]) {
        errno = ENOENT; // No such file or directory
        // NSLog(@"Unlocking for thread %x in chdir (no such directory)\n", pthread_self());
        ios_unlockPid();
        return -1;
    }
    if (!isDir) {
        errno = ENOTDIR; // Not a directory
        // NSLog(@"Unlocking for thread %x in chdir (not a directory)\n", pthread_self());
        ios_unlockPid();
        return -1;
    }
    if (![NSFileManager.defaultManager isReadableFileAtPath:newDir] ||
        ![NSFileManager.defaultManager changeCurrentDirectoryPath:newDir]) {
        errno = EACCES; // Permission denied
        // NSLog(@"Unlocking for thread %x in chdir (not readable)\n", pthread_self());
        ios_unlockPid();
        return -1;
    }
    
    // We managed to change the directory.
    // Was that allowed?
    // Allowed "cd" = below miniRoot *or* below localMiniRoot
    NSString* resultDir = [NSFileManager.defaultManager currentDirectoryPath];
    // NSLog(@"After changing directory, result= %s\n", resultDir.UTF8String);

    if (__allowed_cd_to_path(resultDir)) {
        if (currentSession != NULL) {
            strcpy(currentSession->currentDir, [resultDir UTF8String]);
        }
        // NSLog(@"Unlocking for thread %x in chdir (allowed)\n", pthread_self());
        ios_unlockPid();
        errno = 0;
        return 0;
    }
    
    errno = EACCES; // Permission denied
    if (currentSession == NULL) {
        return -1   ;
    }
    // If the user tried to go above the miniRoot, set it to miniRoot
    if ([miniRoot hasPrefix:resultDir]) {
        [NSFileManager.defaultManager changeCurrentDirectoryPath:miniRoot];
        strcpy(currentSession->currentDir, [miniRoot UTF8String]);
        strcpy(currentSession->previousDirectory, currentSession->currentDir);
    } else {
        // go back to where we were before:
        [NSFileManager.defaultManager changeCurrentDirectoryPath:[NSString stringWithCString:currentSession->currentDir encoding:NSUTF8StringEncoding]];
    }
    // NSLog(@"Unlocking for thread %lx in chdir (not allowed)\n", (unsigned long)pthread_self());
    ios_unlockPid();
    return -1;
}

int too_many_scripts(int argc, char** argv) {
    // Call an actual command in order to go through run_function / cleanup_function
    // But not something as hardcore as causing a "Command not found" error:
    if (currentSession->global_errno == 0) {
        return 0; // show the warning only once for PythonNum commands stored:
    }
    fprintf(thread_stderr, "Too many instances of this command are already running. Please quit some of them or wait for them to end.\n");
    ios_log("%{public}.*s%s: command not found\n", COMMAND_LOG_ARGS(argv[0]));
    fflush(thread_stderr);
    return currentSession->global_errno;
}

int command_not_found(int argc, char** argv) {
    // Call an actual command in order to go through run_function / cleanup_function
    fprintf(thread_stderr, "%s: command not found\n", argv[0]);
    fflush(thread_stderr);
    ios_log("%{public}.*s%s: command not found\n", COMMAND_LOG_ARGS(argv[0]));
    currentSession->global_errno = 127;
    return 127;
    // TODO: this should also raise an exception, for python scripts
}

int xcode_select(int argc, char** argv) {
    // Replacement for xcode-select so config.guess scripts work
    currentSession->global_errno = 1;
    errno = 1;
    return 1;
}

int sw_vers(int argc, char** argv) {
    // Small command to make tlmgr happy
    // tlmgr calls "sw_vers -productVersion". We return the latest OSX version, for simplicity
    fprintf(thread_stdout, "11.5.2");
    fflush(thread_stdout);
    return 0;
}

extern void newPreviousDirectory(void);

int cd_main(int argc, char** argv) {
    if (currentSession == NULL) {
      return 1;
    }
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
  
    if (argc > 1) {
        NSString* newDir = @(argv[1]);
        if (strcmp(argv[1], "-") == 0) {
            // "cd -" option to pop back to previous directory
            newDir = @(currentSession->previousDirectory);
        }
        newDir = pathJoin(@(currentSession->currentDir), newDir);
        // Store directory usage for autocomplete:
        // It should not be a dictionary. NSArray? NSMutableArray?
        // Need to store directoryname + number of times = sounds a lot like a Swift dictionary.
        // But not Objective-C? Weird.
        // Do it in Swift (new dictionary each time), then store it, then move to Objective-C?
        void (*function)(NSString*) = NULL;
        function = dlsym(RTLD_MAIN_ONLY, "storeDirectoryUsed");
        if (function == NULL) {
            // more extensive search, but more expensive too.
            function = dlsym(RTLD_DEFAULT, "storeDirectoryUsed");
        }
        if (function != NULL) {
            NSString *key = @(ios_getBookmarkedVersion(newDir.UTF8String));
            function(key);
        }
        __cd_to_dir(newDir, NSFileManager.defaultManager);
    } else { // [cd] Help, I'm lost, bring me back home
        if (miniRoot != nil) {
            [NSFileManager.defaultManager changeCurrentDirectoryPath:miniRoot];
        } else {
            [NSFileManager.defaultManager changeCurrentDirectoryPath:[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject]];
        }
        strcpy(currentSession->previousDirectory, currentSession->currentDir);
        strcpy(currentSession->currentDir, NSFileManager.defaultManager.currentDirectoryPath.UTF8String);
    }

    newPreviousDirectory(); // If a command is running, this changes the directory it goes back to.
    return 0;
}

NSString* getoptString(NSString* commandName) {
    if (commandList == nil) initializeCommandList();
    NSArray* commandStructure = [commandList objectForKey: commandName];
    if (commandStructure != nil) return commandStructure[2];
    else return @"";
}

NSString* operatesOn(NSString* commandName) {
    if (commandList == nil) initializeCommandList();
    NSArray* commandStructure = [commandList objectForKey: commandName];
    if (commandStructure != nil) return commandStructure[3];
    else return @"";
}


int ios_executable(const char* inputCmd) {
    // returns 1 if this is one of the commands we define in ios_system, 0 otherwise
    if (commandList == nil) initializeCommandList();
    // Take basename in case someone put a path before:
    NSArray* valuesFromDict = [commandList objectForKey: [NSString stringWithCString:basename(inputCmd) encoding:NSUTF8StringEncoding]];
    // we could dlopen() here, but that would defeat the purpose
    // Dash also asks about host-only launchers after exhausting the worker PATH.
    if (valuesFromDict == nil) return !strchr(inputCmd, '/') && hostWanted(inputCmd, NULL);
    else return 1;
}

// Where to direct input/output of the next thread:
static __thread FILE* child_stdin = NULL;
static __thread FILE* child_stdout = NULL;
static __thread FILE* child_stderr = NULL;

FILE* ios_popen(const char* inputCmd, const char* type) {
    ios_log("ios_popen: %{public}.*s%s mode %{public}s", COMMAND_LOG_ARGS(inputCmd), type);
    // Save existing streams:
    int fd[2] = {0};
    const char* command = inputCmd;
    // skip past all spaces
    while ((command[0] == ' ') && strlen(command) > 0) command++;
    if (pipe(fd) < 0) { return NULL; } // Nothing we can do if pipe fails
    // F_SETNOSIGPIPE: don't cause a signal 13 if the pipe is already closed
    fcntl(fd[0], F_SETNOSIGPIPE);
    fcntl(fd[1], F_SETNOSIGPIPE);
    // NOTES: fd[0] is set up for reading, fd[1] is set up for writing
    // fpout = fdopen(fd[1], "w");
    // fpin = fdopen(fd[0], "r");
    if (type[0] == 'w') {
        // open pipe for reading
        child_stdin = fdopen(fd[0], "r");
        // launch command: if the command fails, return NULL.
        int returnValue = ios_system(command);
        if (returnValue == 0)
            return fdopen(fd[1], "w");
    } else if (type[0] == 'r') {
        // open pipe for writing
        // set up streams for thread
        child_stdout = fdopen(fd[1], "w");
        // launch command: if the command fails, return NULL.
        int returnValue = ios_system(command);
        if (returnValue == 0)
            return fdopen(fd[0], "r");
    }
    // pipe creation failed, command starting failed:
    return NULL;
}

// small function, behaves like strstr but skips quotes (Yury Korolev)
char *strstrquoted(char* str1, char* str2) {
    
    if (str1 == NULL || str2 == NULL) {
        return NULL;
    }
    size_t len1 = strlen(str1);
    size_t len2 = strlen(str2);
    
    if (len1 < len2) {
        return NULL;
    }
    
    if (strcmp(str1, str2) == 0) {
        return str1;
    }
    
    char quotechar = 0;
    int esclen = 0;
    int matchlen = 0;
    
    for (int i = 0; i < len1; i++) {
        char ch = str1[i];
        if (quotechar) {
            if (ch == '\\') {
                esclen++;
                continue;
            }
            
            if (ch == quotechar) {
                if (esclen % 2 == 1) {
                    esclen = 0;
                    continue;
                }
                quotechar = 0;
                esclen = 0;
                continue;
            }
            
            esclen = 0;
            continue;
        }
        
        if (ch == '"' || ch == '\'') {
            if (esclen % 2 == 0) {
                quotechar = ch;
            }
            matchlen = 0;
            esclen = 0;
            continue;
        }
        
        if (ch == '\\') {
            esclen++;
        }
        
        if (str2[matchlen] == ch) {
            matchlen++;
            if (matchlen == len2) {
                return str1 + i - matchlen + 1;
            }
            continue;
        }
        
        matchlen = 0;
    }
    return NULL;
}

static char* concatenateArgv(char* const argv[]) {
    int argc = 0;
    int cmdLength = 0;
    // concatenate all arguments into a big command.
    // We need this because some programs call execv() with a single string: "ssh hg@bitbucket.org 'hg -R ... --stdio'"
    // So we rely on ios_system to break them into chunks.
    while(argv[argc] != NULL) { cmdLength += strlen(argv[argc]) + 1; argc++;}
    if (argc == 0) return NULL; // safeguard check
    char* cmd = malloc((cmdLength  + 3 * argc + 1) * sizeof(char)); // space for quotes
    strcpy(cmd, argv[0]);
    argc = 1;
    char recordSeparator = 0x1e;
    while (argv[argc] != NULL) {
        // Always enclose the arguments into something (either "...", '...' or recordSeparator...recordSeparator
        // if (strstrquoted(argv[argc], " ") || strstrquoted(argv[argc], "\\"))
        {
            // argument contains spaces or escaped characters. Enclose it into quotes:
            if (strstr(argv[argc], "\"") == NULL) { // We're looking for quotes, so strstr, not strstrquoted
                // argument does not contain ". Enclose with "
                strcat(cmd, " \"");
                strcat(cmd, argv[argc]);
                strcat(cmd, "\"");
                argc++;
                continue;
            } else if (strstr(argv[argc], "'") == NULL) { // We're looking for quotes, so strstr, not strstrquoted
                // argument does not contain '. Enclose with '
                strcat(cmd, " '");
                strcat(cmd, argv[argc]);
                strcat(cmd, "'");
                argc++;
                continue;
            } else if (strchr(argv[argc], recordSeparator) == NULL) {
                // Argument contains spaces and double and single quotes. We use recordSeparator to mark begin and end:
                strcat(cmd, " ");
                strncat(cmd, &recordSeparator, 1);
                strcat(cmd, argv[argc]);
                strncat(cmd, &recordSeparator, 1);
                argc++;
                continue;
            }
            if (strstrquoted(argv[argc], " "))
                ios_log("Argument contains spaces, double quotes, single quotes and recordSeparator");
        }
        strcat(cmd, " ");
        strcat(cmd, argv[argc]);
        argc++;
    }
    return cmd;
}

int pbpaste(int argc, char** argv) {
    if (argc == 1) {
        // We can paste strings and URLs.
        if ([UIPasteboard generalPasteboard].hasStrings) {
            fprintf(thread_stdout, "%s", [[UIPasteboard generalPasteboard].string UTF8String]);
            if (![[UIPasteboard generalPasteboard].string hasSuffix:@"\n"]) fprintf(thread_stdout, "\n");
            return 0;
        }
        if ([UIPasteboard generalPasteboard].hasURLs) {
            fprintf(thread_stdout, "%s\n", [[[UIPasteboard generalPasteboard].URL absoluteString] UTF8String]);
            return 0;
        }
    } else {
        fprintf(thread_stderr, "Usage: pbpaste\nPastes the content of the copy buffer (strings or urls).");
        fflush(thread_stderr);
    }
    return 1;
}


int pbcopy(int argc, char** argv) {
    if (argc == 1) {
        // no arguments, listen to stdin
        const int bufsize = 1024;
        char buffer[bufsize];
        NSMutableData* data = [[NSMutableData alloc] init];
        
        ssize_t count = 0;
        while ((count = read(fileno(thread_stdin), buffer, bufsize-1))) {
            [data appendBytes:buffer length:count];
        }
        
        NSString* result = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        
        if (!result) {
            return 1;
        }
        
        [UIPasteboard generalPasteboard].string = result;
    } else {
        if ((argv[1][0] == '-') && ((strcmp(argv[1], "-h") == 0) || (strcmp(argv[1], "--help") == 0))) {
            fprintf(thread_stderr, "Usage: pbcopy arguments\ncommand > pbcopy\nCopies either its arguments or input to the copy buffer.");
            fflush(thread_stderr);
            return 0;
        }
        // threre are arguments, concatenate and paste:
        char* cmd = concatenateArgv(argv + 1);
        [UIPasteboard generalPasteboard].string = @(cmd);
        free(cmd);
    }
    return 0;
}

int true_main(int argc, char** argv) {
    return 0;
}
int type_main(int argc, char** argv) {
    // Minimalist implementation of type to keep make happy
    if (argc < 2) { return 1; }
    fprintf(thread_stdout, "%s is %s\n", argv[1], argv[1]);
    return 0;
}

int alias_main(int argc, char** argv) {
    // Syntax: alias command="new command" or alias command "new command" (both must work)
    // alias -h or alias --help: print help
    // alias (no arguments): print list of aliases
    // alias (single argument): print corresponding alias
    NSString* usage = @"usage: alias command new command\n\talias command=new command\n\t!^ = first argument\n\t!* = all arguments";
    if (aliasDictionary == nil) {
        aliasDictionary = [NSMutableDictionary new];
    }
    if (argc <= 1) {
        // no arguments: print list of aliases
        for (NSString* command in aliasDictionary) {
            NSArray<NSString*>* aliasArray = aliasDictionary[command];
            fprintf(thread_stdout, "%s\t", command.UTF8String);
            fprintf(thread_stdout, "%s", aliasArray[0].UTF8String);
            if ([aliasArray[2] isEqualToString: @"afterFirst"]) {
                fprintf(thread_stdout, " !^ %s", aliasArray[1].UTF8String);
            } else if ([aliasArray[2] isEqualToString: @"afterLast"]) {
                fprintf(thread_stdout, " !* %s", aliasArray[1].UTF8String);
            }
            fprintf(thread_stdout, "\n");
        }
        return 0;
    }
    if (argv[1][0] == '-') {
        if ((strncmp(argv[1], "-h", 2) != 0) && (strncmp(argv[1], "--help", 6) != 0)) {
            fprintf(thread_stderr, "alias: unrecognized option %s\n", argv[1]);
        }
        fprintf(thread_stderr, "%s\n", usage.UTF8String);
        fflush(thread_stderr);
        return 0;
    }
    char* equalSign = strchr(argv[1], '=');
    NSString* command = nil;
    if ((equalSign == NULL) && (argc == 2)) {
        // single command, show alias:
        command =  [NSString stringWithCString:argv[1] encoding:NSUTF8StringEncoding];
        ios_log("Extracting alias for command %s = %@.", argv[1], command);
        NSArray<NSString*>* aliasArray = aliasDictionary[command];
        if (aliasArray == nil) { return 0; }
        fprintf(thread_stdout, "%s", aliasArray[0].UTF8String);
        if ([aliasArray[2] isEqualToString: @"afterFirst"]) {
            fprintf(thread_stdout, " !^ %s", aliasArray[1].UTF8String);
        } else if ([aliasArray[2] isEqualToString: @"afterLast"]) {
            fprintf(thread_stdout, " !* %s  ", aliasArray[1].UTF8String);
        }
        fprintf(thread_stdout, "\n");
        return 0;
    }
    NSMutableArray<NSString *> *commandArray = [[NSMutableArray alloc] init];
    if (equalSign != NULL) {
        // There is an equal sign in the second argument. Split into alias / command:
        equalSign[0] = 0;
        char* alias = equalSign + 1;
        command =  [NSString stringWithCString:argv[1] encoding:NSUTF8StringEncoding];
        commandArray[0] = [NSString stringWithCString:alias encoding:NSUTF8StringEncoding];;
    } else {
        command =  [NSString stringWithCString:argv[1] encoding:NSUTF8StringEncoding];
    }
    if (argc >= 3) {
        // We keep the benefit of the parsing that was already done:
        for (int i = 0; i < argc - 2; i++) {
            [commandArray addObject: [NSString stringWithCString:argv[i + 2] encoding:NSUTF8StringEncoding]];
        }
    }
    if ((command == nil) || (commandArray == nil) || (commandArray.count == 0)) {
        // Something went wrong
        return 1;
    }
    if ((equalSign != NULL) || (commandArray.count == 1)) {
        // If there was an equal sign, so there might be some extra quotes:
        // Observed decomposition with equal sign: "ll=\"ls" + "-l\""
        // If there is a single command, we separate it as well: alias ls "ls -l"
        if ([commandArray[0] hasPrefix:@"\""] && [[commandArray lastObject] hasSuffix:@"\""]) {
            commandArray[0] = [commandArray[0] substringFromIndex:1];
            commandArray[commandArray.count - 1] = [[commandArray lastObject] substringToIndex:[[commandArray lastObject] length] -1];
        } else if ([commandArray[0] hasPrefix:@"'"] && [[commandArray lastObject] hasSuffix:@"'"]) {
            commandArray[0] = [commandArray[0] substringFromIndex:1];
            commandArray[commandArray.count - 1] = [[commandArray lastObject] substringToIndex:[[commandArray lastObject] length] -1];
        }
    }
    if (commandArray.count == 1) {
        char* aliasCommandCString = strdup(commandArray[0].UTF8String);
        char* pointerToFree = aliasCommandCString;
        char* nextSpace = strstrquoted(aliasCommandCString, " ");
        int i = 0;
        while (nextSpace != NULL) {
            *nextSpace = 0;
            commandArray[i] = [NSString stringWithCString:aliasCommandCString encoding:NSUTF8StringEncoding];
            // NSLog(@"Adding %s to array.", aliasCommandCString);
            aliasCommandCString = nextSpace + 1;
            if (*aliasCommandCString == 0) {
                break;
            }
            nextSpace = strstrquoted(aliasCommandCString, " ");
            i += 1;
        }
        if (*aliasCommandCString != 0) {
            // NSLog(@"Adding %s to array.", aliasCommandCString);
            commandArray[i] = [NSString stringWithCString:aliasCommandCString encoding:NSUTF8StringEncoding];
        }
        free(pointerToFree);
    }
    NSString* before = @"";
    NSString* after = @"";
    NSString* position = @"";
    if (([commandArray containsObject:@"!^"]) && ([commandArray containsObject:@"!*"])) {
        fprintf(thread_stderr, "alias: can't pecify both !^ and !*, sorry.\n", argv[1]);
        fflush(thread_stderr);
        return 1;
    } else if ([commandArray containsObject:@"!^"]) {
        position = @"afterFirst";
        bool foundMarker = false;
        for (NSString* component in commandArray) {
            if ([component isEqualToString: @"!^"]) { foundMarker = true; continue; }
            if (!foundMarker) {
                before = [before stringByAppendingString: component];
                before = [before stringByAppendingString: @" "];
            } else {
                after = [after stringByAppendingString: component];
                after = [after stringByAppendingString: @" "];
            }
        }
    } else if ([commandArray containsObject:@"!*"]) {
        position = @"afterLast";
        bool foundMarker = false;
        for (NSString* component in commandArray) {
            if ([component isEqualToString:@"!*"]) {
                foundMarker = true;
                continue;
            }
            if (!foundMarker) {
                before = [before stringByAppendingString: component];
                before = [before stringByAppendingString: @" "];
            } else {
                after = [after stringByAppendingString: component];
                after = [after stringByAppendingString: @" "];
            }
        }
    } else {
        for (NSString* component in commandArray) {
            before = [before stringByAppendingString: component];
            before = [before stringByAppendingString: @" "];
        }
    }
    before = [before stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]];
    after = [after stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]];
    NSArray<NSString *> *result = @[before, after, position];
    aliasDictionary[command] = result;
    return 0;
}

NSString* aliasedCommand(NSString* command) {
    if ([command hasPrefix:@"\\"]) {
        // \command = cancel aliasing
        return [command substringFromIndex:1];
    }
    if (aliasDictionary == nil) {
        return command;
    }
    NSArray<NSString*>* aliasArray = aliasDictionary[command];
    if (aliasArray == nil) {
        return command;
    }
    NSString* result = aliasArray[0];
    if ([aliasArray[2] isEqualToString: @"afterFirst"]) {
        result = [[result stringByAppendingString:@" !^ "] stringByAppendingString: aliasArray[1]];
    } else if ([aliasArray[2] isEqualToString: @"afterLast"]) {
        result = [[result stringByAppendingString:@" !* "] stringByAppendingString: aliasArray[1]];
    }
    return result;
}

int unalias_main(int argc, char** argv) {
    NSString* usage = @"usage: unalias [command|-a]";
    if (aliasDictionary == nil) {
        aliasDictionary = [NSMutableDictionary new];
    }
    if ((argc == 1) || ((argv[1][0] == '-') && (strncmp(argv[1], "-a", 2) != 0))) {
        fprintf(thread_stderr, "%s\n", usage.UTF8String);
        fflush(thread_stderr);
        return 0;
    }
    if (strncmp(argv[1], "-a", 2) == 0) {
        [aliasDictionary removeAllObjects];
        return 0;
    }
    for (int i = 1; i < argc; i++) {
        NSString* command =  [NSString stringWithCString:argv[i] encoding:NSUTF8StringEncoding];
        [aliasDictionary removeObjectForKey: command];
    }
    return 0;
}

// Auxiliary function for sh_main. Given a string of characters (command1 && command2),
// split it into the sub commands and execute each of them in sequence:
static int splitCommandAndExecute(char* command) {
    // Remember to use fork / waitpid to wait for the commands to finish
    if (command == NULL) return 0;
    char* maxPointer = command + strlen(command);
    int returnValue = 0;
    while (command[0] != 0) {
        // NSLog(@"stdout %x \n", fileno(thread_stdout));
        // NSLog(@"stderr %x \n", fileno(thread_stderr));
        char* nextAnd = strstrquoted(command, "&&");
        char* nextOr = strstrquoted(command, "||");
        if ((nextAnd == NULL) && (nextOr == NULL)) {
            // Only one command left
            pid_t pid = ios_fork();
            if (pid < 0) {
                fprintf(thread_stderr, "sh: cannot allocate command PID: %s\n", strerror(errno));
                return 1;
            }
            returnValue = ios_system(command);
            ios_log("Started command, stored last_thread= %p pid: %d", currentSession->lastThreadId, pid);
            ios_waitpid(pid);
            break;
        }
        long nextCommandPosition = 0;
        bool andNextCommand = false;
        if (nextAnd != NULL) {
            nextCommandPosition = nextAnd - command;
            andNextCommand = true;
        }
        if (nextOr != NULL) {
            if (nextOr - command < nextCommandPosition) {
                nextCommandPosition = nextOr - command;
                andNextCommand = false;
            }
        }
        command[nextCommandPosition] = 0; // terminate string
        pid_t pid = ios_fork();
        if (pid < 0) {
            fprintf(thread_stderr, "sh: cannot allocate command PID: %s\n", strerror(errno));
            return 1;
        }
        returnValue = ios_system(command);
        ios_log("Started command (2), stored last_thread= %p", currentSession->lastThreadId);
        ios_waitpid(pid);
        if (andNextCommand && (returnValue != 0)) {
            // && + the command returned error, we return:
            break;
        } else if (!andNextCommand && (returnValue == 0)) {
            // || + the command worked, we return:
            break;
        }
        command += (nextCommandPosition + 2); // char after "&&" or "||"
        while ((command[0] == ' ') && (command < maxPointer)) command++; // skip spaces
        if (command > maxPointer) return 0; // happens if the command ends with && or ||
    }
    return returnValue;
}

sessionParameters* parentSession = NULL;

// TODO: we *do* have multiple sh sessions running. We will need some way to make this safe.
//
NSString* parentDir;
int sh_main(int argc, char** argv) {
    // NOT an actual shell.
    // for commands that call other commands as "sh -c command" or "sh -c command1 && command2"
    // NSLog(@"sh_main, stdout %d \n", fileno(thread_stdout));
    // NSLog(@"sh_main, stderr %d \n", fileno(thread_stderr));
    if ((argc < 2) || (strncmp(argv[1], "-h", 2) == 0)) {
        fprintf(thread_stderr, "Not an actual shell. sh is provided for compatibility with commands that call other commands.\n");
        fprintf(thread_stderr, "Usage: sh [-flags] [VAR=value] command: executes command (all flags are ignored, environment variable VAR is set to value).\n");
        fprintf(thread_stderr, "       sh [-flags] command1 && command2 [&& command3 && ...]: executes the commands, in order, until one returns error.\n");
        fprintf(thread_stderr, "       sh [-flags] command1 || command2 [|| command3 || ...]: executes the commands, in order, until one returns OK.\n");
        fflush(thread_stderr);
        argv[0][0] = 'h'; // prevent termination in cleanup_function
        return 0;
    }
    char** command = argv + 1; // skip past "sh"
    while ((command[0] != NULL) && (command[0][0] == '-')) { command++; } // skip past all flags
    // Anything after "sh" that contains an equal sign must be an environment variable. Pass it to ios_setenv.
    while (command[0] != NULL) {
        char* position = strstrquoted(command[0],"=");
        if (position == NULL) { break; }
        char* firstSpace = strstrquoted(command[0]," ");
        if ((firstSpace!=NULL) && (firstSpace < position)) { break; }
        firstSpace = strstrquoted(position," ");
        if (firstSpace != NULL) { *firstSpace = 0; }
        *position = 0;
        ios_setenv(command[0], position+1, 1);
        if (firstSpace != NULL) {
            command[0] = firstSpace + 1;
        }
        else { command++; }
    }
    if (command[0] == NULL) {
        argv[0][0] = 'h'; // prevent termination in cleanup_function
        return 0;
    }
    // Did we redirect output? (most of the time, yes)
    if ((fileno(currentSession->stdout) == fileno(thread_stdout)) ||
        (fileno(currentSession->stderr) == fileno(thread_stderr)) ||
        (fileno(currentSession->stdout) == fileno(thread_stderr))) {
        ios_log("prevent termination in cleanup_function");
        argv[0][0] = 'h'; // prevent termination in cleanup_function
    }
    // If there is a single command (no && or ||), no need to create a new session.
    int i = 0;
    while ((command[i] != NULL) && (strstrquoted(command[i], "&&") == NULL) && (strstrquoted(command[i], "||") == NULL)) i++;
    if (command[i] == NULL) {
        // Just one command:
        char* newCommand = concatenateArgv(command);
        // Only one command left
        argv[0][0] = 'h';  // prevent termination?
        pid_t pid = ios_fork();
        if (pid < 0) {
            fprintf(thread_stderr, "sh: cannot allocate command PID: %s\n", strerror(errno));
            free(newCommand);
            return 1;
        }
        int returnValue = ios_system(newCommand);
        ios_waitpid(pid);
        free(newCommand);
        return returnValue;
    }
    // If we reach this point, we have multiple commands to execute.
    // Store current sesssion, create a new session specific for this, execute commands
    id sessionKey = @((NSUInteger)sh_session);
    if (sessionList != nil) {
        sessionParameters* runningShellSession = (sessionParameters*)[[sessionList objectForKey: sessionKey] pointerValue];
        if (runningShellSession != NULL) {
            if ((runningShellSession->lastThreadId != 0) && (runningShellSession->lastThreadId != pthread_self())) {
                fprintf(thread_stderr, "Sorry, you cannot run sh while another sh command is running\n");
                fflush(thread_stderr);
                ios_log("There is another sh session running: last_thread= %p", runningShellSession->lastThreadId);
                argv[0][0] = 'h'; // prevent termination in cleanup_function
                return 1;
            } else {
                ios_log("There is another sh session running: last_thread= %p us= %p. Continuing.", runningShellSession->lastThreadId, pthread_self());
            }
        }
    }
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    ios_log("parentSession = %p currentSession = %p currentDir = %{public}s\n", parentSession, currentSession, [NSFileManager.defaultManager currentDirectoryPath].UTF8String);
    if (currentSession->context == sh_session) {
        ios_log("We cannot have a sh command starting a sh command");
        return 1; // We cannot have a sh command starting a sh command.
    }
    if (parentSession == NULL) {
        parentSession = currentSession;
        parentDir = [NSFileManager.defaultManager currentDirectoryPath];
    }
    ios_switchSession(sh_session); // create a new session
    // NSLog(@"after switchSession, currentDir = %s\n", [fileManager currentDirectoryPath].UTF8String);
    currentSession->isMainThread = false;
    currentSession->context = sh_session;
    currentSession->nativeTTY = parentSession->nativeTTY;
    currentSession->stdin = thread_stdin;
    currentSession->stdout = thread_stdout;
    currentSession->stderr = thread_stderr;
    currentSession->current_command_root_thread = NULL;
    currentSession->lastThreadId = NULL;
    currentSession->mainThreadId = parentSession->mainThreadId;
    // Need to loop twice: over each argument, and inside each argument.
    // &&: keep computing until one command is in error
    // ||: keep computing until one command is not in error
    // Remember to use fork / waitpid to wait for the commands to finish
    int returnValue = 0;
    while (command[0] != NULL) {
        int i = 0;
        while ((command[i] != NULL) && (strcmp(command[i], "&&") != 0) && (strcmp(command[i], "||") != 0)) i++;
        if (command[i] == NULL) {
            char* lastCommand = concatenateArgv(command);
            returnValue = splitCommandAndExecute(lastCommand);
            free(lastCommand);
            break;
        }
        bool andNextCommand = (strcmp(command[i], "&&") == 0); // should we continue?
        command[i] = NULL;
        char* newCommand = concatenateArgv(command);
        returnValue = splitCommandAndExecute(newCommand);
        free(newCommand);
        if (andNextCommand && (returnValue != 0)) {
            // && + the command returned error, we return:
            break;
        } else if (!andNextCommand && (returnValue == 0)) {
            // || + the command worked, we return:
            break;
        }
        command += (i+1);
    }
    // NSLog(@"Closing shell session; last_thread= %x root= %x", currentSession->lastThreadId, currentSession->current_command_root_thread);
    if (![parentDir isEqualToString:[NSFileManager.defaultManager currentDirectoryPath]]) {
        // NSLog(@"Reset current Dir to= %s instead of %s", parentDir.UTF8String, [fileManager currentDirectoryPath].UTF8String);
        [NSFileManager.defaultManager changeCurrentDirectoryPath:parentDir];
    }
    ios_closeSession(sh_session);
    currentSession = parentSession;
    parentSession = NULL;
    return returnValue;
}


static int dispatchCommand(const char *inputCmd, char *const shellArgv[]);

int ios_execv(const char *path, char* const argv[]) {
    // Autoconf invokes the bundled sh placeholder by its absolute path.
    // Reconstructing a command line would parse its multiline script twice.
    if (path && path[0] == '/' && !strcmp(strrchr(path, '/'), "/sh")) {
        NSString *bundled = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"bin/sh"];
        struct stat info;
        if (bundled && !strcmp(path, bundled.fileSystemRepresentation) &&
            !lstat(path, &info) && S_ISREG(info.st_mode) && info.st_size == 0)
            path = "/bin/sh";
    }
    // Shell options, the command string and script arguments are already split.
    // Other callers also use this API for a whole command line in argv[0].
    bool shell = path && (!strcmp(path, "sh") || !strcmp(path, "/bin/sh") || !strcmp(path, "dash"));
    char *command = shell ? NULL : concatenateArgv(argv);
    spawnedChild = true;
    int status = shell ? dispatchCommand(path, argv) : ios_system(command);
    spawnedChild = false;
    free(command);
    return status;
}

// Same as ios_execv, but returns as soon as the child is started; wait with ios_waitpid(pid)
// and read the status with ios_pidStatus(pid). The child has no standard input.
int ios_execv_async(const char *path, char* const argv[]) {
    spawnAsync = true;
    int returnValue = ios_execv(path, argv);
    spawnAsync = false;
    return returnValue;
}

int ios_execve(const char *path, char* const argv[], char* envp[]) {
    // save the environment (done) and current dir (TODO)
    storeEnvironment(envp);
    int returnValue = ios_execv(path, argv);
    // The environment will be restored to previous value when the thread Id is released.
    return returnValue;
}

extern char** environmentVariables(pid_t pid);
pid_t ios_commandPid(void) {
    return commandPid;
}

char **ios_commandEnvironment(void) {
    // A sibling in the same pipeline can already be preparing its exec environment.
    // Spawned worker tokens have no entry in the ordinary environment table.
    if (commandPid >= 0 && commandPid < IOS_FIRST_WORKER_PID) return environmentVariables(commandPid);
    return environmentVariables(ios_currentPid());
}

NSArray* environmentAsArray(void) {
    char** env_pid = environmentVariables(ios_currentPid());
    NSMutableArray<NSString*> *dictionary = [[NSMutableArray alloc]init];
    int i = 0;
    while (env_pid[i] != NULL) {
        NSString* variable =  [NSString stringWithCString:env_pid[i] encoding:NSUTF8StringEncoding];
        [dictionary addObject:variable];
        i++;
    }
    // Add our own variables: ROWS, PWD (COLUMNS and LINES are already set):
    NSString* rowVariable = @"ROWS=";
    rowVariable = [rowVariable stringByAppendingString: [NSString stringWithCString: currentSession->columns]];
    [dictionary addObject: rowVariable];
    NSString* pwdVariable = @"PWD=";
    pwdVariable = [pwdVariable stringByAppendingString: [NSString stringWithCString: currentSession->currentDir]];
    [dictionary addObject: pwdVariable];
    NSString* randomVariable = @"RANDOM=";
    sprintf(randomValue, "%d", random()&0x7FFF);
    randomVariable = [randomVariable stringByAppendingString: [NSString stringWithCString: randomValue]];
    return [dictionary copy];
}

pthread_t ios_getLastThreadId(void) {
    if (!currentSession) return nil;
    return (currentSession->lastThreadId);
}

/*
 * Public domain dup2() lookalike
 * by Curtis Jackson @ AT&T Technologies, Burlington, NC
 * electronic address:  burl!rcj
 * Edited for iOS by N. Holzschuch.
 * The idea is that dup2(fd, [012]) is usually called between fork and exec.
 *
 * dup2 performs the following functions:
 *
 * Check to make sure that fd1 is a valid open file descriptor.
 * Check to see if fd2 is already open; if so, close it.
 * Duplicate fd1 onto fd2; checking to make sure fd2 is a valid fd.
 * Return fd2 if all went well; return BADEXIT otherwise.
 */

int ios_dup2(int fd1, int fd2)
{
    ios_log("ios_dup2: %d %d", fd1, fd2);
    // iOS specifics: trying to access stdin/stdout/stderr?
    if (fd1 < 3) {
        // specific cases like dup2(STDOUT_FILENO, STDERR_FILENO)
        FILE* stream1 = NULL;
        switch (fd1) {
            case 0: stream1 = child_stdin; break;
            case 1: stream1 = child_stdout; break;
            case 2: stream1 = child_stderr; break;
        }
        switch (fd2) {
            case 0:
                if (stream1 != NULL) {
                    child_stdin = stream1; return fd2;
                } else break;
            case 1:
                if (stream1 != NULL) {
                    child_stdout = stream1; return fd2;
                } else break;
            case 2:
                if (stream1 != NULL) {
                    child_stderr = stream1; return fd2;
                } else break;
        }
    }
    // We can have fileno(thread_stdin) == 1. Most likely fd2 == 1 means stdout in that case.
    if (fd2 == 0) {
        child_stdin = fdopen(fd1, "rb");
    } else if (fd2 == 1) {
        child_stdout = fdopen(fd1, "wb");
    } else if (fd2 == 2) {
        if ((child_stdout != NULL) && (fileno(child_stdout) == fd1)) child_stderr = child_stdout;
        if ((thread_stdout != NULL) && (fileno(thread_stdout) == fd1)) child_stderr = child_stdout;
        else if (fd1 == 1) {
            child_stderr = thread_stdout;
        } else child_stderr = fdopen(fd1, "wb");
    } else if (thread_stdin != NULL && fd2 == fileno(thread_stdin)) {
        child_stdin = fdopen(fd1, "rb");
    } else if (thread_stdout != NULL && fd2 == fileno(thread_stdout)) {
        child_stdout = fdopen(fd1, "wb");
    } else if (thread_stderr != NULL && fd2 == fileno(thread_stderr)) {
        if ((child_stdout != NULL) && (fileno(child_stdout) == fd1)) child_stderr = child_stdout;
        else child_stderr = fdopen(fd1, "wb");
    }
    else if (fd1 != fd2) {
        if (fcntl(fd1, F_GETFL) < 0)
            return -1;
        if (fcntl(fd2, F_GETFL) >= 0)
            close(fd2);
        if (fcntl(fd1, F_DUPFD, fd2) < 0)
            return -1;
    }
    return fd2;
}

// A command substitution can run while Dash is still expanding a pipeline
// stage. Move its pending redirects aside without touching the active streams.
void ios_exchangeChildStreams(FILE *streams[3]) {
    FILE *pending[] = {child_stdin, child_stdout, child_stderr};
    child_stdin = streams[0];
    child_stdout = streams[1];
    child_stderr = streams[2];
    memcpy(streams, pending, sizeof(pending));
}

/* Normally, a command that wants to send output to different streams calls dup2, then fork and exec.
   ios_system() is ready for that. Sometimes, command (eg in dash) just call dup2 and expect the
   output to be redirected. This function sends the result of dup2 to stdin, stdout, stderr and stores
   the previous streams so they can be restored later.
 */

void ios_activateChildStreams(FILE** old_stdin, FILE** old_stdout,  FILE ** old_stderr) {
    if (child_stdin != NULL) {
        *old_stdin = thread_stdin;
        thread_stdin = child_stdin;
        child_stdin = NULL;
    }
    if (child_stdout != NULL) {
        *old_stdout = thread_stdout;
        thread_stdout = child_stdout;
        child_stdout = NULL;
    }
    if (child_stderr != NULL) {
        *old_stderr = thread_stderr;
        thread_stderr = child_stderr;
        child_stderr = NULL;
    }
}

__attribute__((visibility("default"))) int ashell_pane_exchange_foreground_pid(int pid) {
    int previous = currentSession ? atomic_exchange(&currentSession->foregroundPid, pid) : 0;
    int (*mirror)(int) = dlsym(RTLD_MAIN_ONLY, "herdr_pane_exchange_foreground_pid");
    if (mirror) mirror(pid);
    return previous;
}

int ios_kill(void)
{
    if (currentSession == NULL) return ESRCH;
    if (currentSession->current_command_root_thread > 0) {
        for (pid_t pid = 0; pid < IOS_PID_STATUS_SLOTS; pid++) {
            if (ios_getThreadId(pid) == currentSession->current_command_root_thread)
                atomic_store(&pidWorkerSignal[pid], SIGINT);
        }
        struct sigaction query_action;
        const char* commandName = ios_progname();
        if ((sigaction (SIGINT, NULL, &query_action) >= 0) &&
            (query_action.sa_handler != SIG_DFL) &&
            (query_action.sa_handler != SIG_IGN)) {
            /* A programmer-defined signal handler is in effect. */
            // This might be problematic with multiple commands running at the same time that all define SIGINT
            // ...such as ls.
            // !! this is called from the main thread. So make sure the signal handler does *not* call phtread_exit();
            // For the same reason, thread_stdout is not defined!
            FILE* main_stdin = thread_stdin;
            FILE* main_stdout = thread_stdout;
            FILE* main_stderr = thread_stderr;
            thread_stdin = currentSession->stdin;
            thread_stdout = currentSession->stdout;
            thread_stderr = currentSession->stderr;
            query_action.sa_handler(SIGINT);
            thread_stdin = main_stdin;
            thread_stdout = main_stdout;
            thread_stderr = main_stderr;
            // kill(getpid(), SIGINT); // infinite loop?
            if (strcmp(commandName, "ffmpeg") != 0) { // leave some time for ffmpeg to clean up
                // This kills the process after we ran the cleanup function (if it's still running):
                if (pthread_kill(currentSession->current_command_root_thread, 0) == 0) {
                    pthread_cancel(currentSession->current_command_root_thread);
                }
            }
        } else {
            // Send pthread_cancel with the given signal to the current main thread, if there is one.
            if (currentSession->current_command_root_thread != NULL) {
                // pthread_kill for lua, bc, dc:
                if ((strcmp(commandName, "lua") == 0) ||
                    (strcmp(commandName, "bc") == 0) ||
                    (strcmp(commandName, "dc") == 0)) {
                    // Send a SIGINT interrupt to the command:
                    // This works better than pthread_cancel with lua, bc and dc. #858
                    return pthread_kill(currentSession->current_command_root_thread, SIGINT);
                } else {
                    // For the other commands, we use pthread_cancel, otherwise they don't stop. #900
                    return pthread_cancel(currentSession->current_command_root_thread);
                }
            }
        }
    }
    // No process running
    return ESRCH;
}

extern pthread_t ios_getThreadId(pid_t pid);
int ios_killpid(pid_t pid, int sig) {
    pthread_t thread = ios_getThreadId(pid);
    if (thread != NULL && thread != (pthread_t)-1) {
        if (pid >= 0 && pid < IOS_PID_STATUS_SLOTS && atomic_load(&pidWorkerThread[pid]) == thread
            && (sig == SIGINT || sig == SIGTERM || sig == SIGKILL || sig == SIGHUP || sig == SIGQUIT))
        {
            atomic_store(&pidWorkerSignal[pid], sig);
            return pthread_cancel(thread); // ends the proxy, which cancels the worker
        }
        return pthread_kill(thread, sig);
    }
    return 0;
}

// Cancel only the named registered command, never a process-wide signal handler.
int ios_interruptpid(pid_t pid) {
    pthread_t thread = ios_getThreadId(pid);
    if (thread == NULL || thread == (pthread_t)-1) return ESRCH;
    pthread_mutex_lock(&commandSignalMutex);
    for (functionParameters *p = runningSignalCommands; p; p = p->nextSignalCommand) {
        if (p->pid != pid || !pthread_equal(p->signalThread, thread)) continue;
        if (pid >= 0 && pid < IOS_PID_STATUS_SLOTS && atomic_load(&pidWorkerThread[pid]) == thread) {
            // Proxy cleanup records the worker or host command's actual status.
            atomic_store(&pidWorkerSignal[pid], SIGINT);
        } else {
            p->cancellationSignal = SIGINT;
        }
        int error = pthread_cancel(thread);
        if (error) p->cancellationSignal = 0;
        pthread_mutex_unlock(&commandSignalMutex);
        return error;
    }
    pthread_mutex_unlock(&commandSignalMutex);
    return ESRCH;
}

void ios_switchSession(const void* sessionId) {
    char* sessionName = (char*) sessionId;
    // NSLog(@"Switching to session: %s\n", sessionName);
    if ((currentSession != nil) && (parentSession != nil)) {
        if ((currentSession->context == sh_session) && (parentSession->context == sessionName)) {
            // If we are running a sh_session inside the requested sessionId, there is no need to change:
            return;
        }
    }
    
    if ((currentSession != nil) && (currentSession->context != NULL) && (strcmp(currentSession->context, sessionName) == 0)) {
        // Already inside this session: do nothing
        return;
    }

    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    id sessionKey = @((NSUInteger)sessionId);
    if (sessionList == nil) {
        sessionList = [NSMutableDictionary new];
        if (currentSession != NULL) [sessionList setObject: [NSValue valueWithPointer:currentSession] forKey: sessionKey];
    }
    // The UI creates sessionList before concurrent command sessions.
    @synchronized(sessionList) {
        currentSession = (sessionParameters*)[[sessionList objectForKey: sessionKey] pointerValue];

        if (currentSession == NULL) {
            sessionParameters* newSession =  malloc(sizeof(sessionParameters));
            initSessionParameters(newSession);
            [sessionList setObject: [NSValue valueWithPointer:newSession] forKey: sessionKey];
            currentSession = newSession;
        } else {
            NSString* currentSessionDir = [NSString stringWithCString:currentSession->currentDir encoding:NSUTF8StringEncoding];
            if (![currentSessionDir isEqualToString:[NSFileManager.defaultManager currentDirectoryPath]]) {
                [NSFileManager.defaultManager changeCurrentDirectoryPath:currentSessionDir];
            }
            // Selecting a live session preserves its caller-installed streams.
            // New sessions receive process defaults in initSessionParameters.
        }
    }
}

void ios_setDirectoryURL(NSURL* workingDirectoryURL) {
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    [NSFileManager.defaultManager changeCurrentDirectoryPath:[workingDirectoryURL path]];
    if (currentSession != NULL) {
        NSString* currentSessionDir = [NSString stringWithCString:currentSession->currentDir encoding:NSUTF8StringEncoding];
        if ([currentSessionDir isEqualToString:[NSFileManager.defaultManager currentDirectoryPath]]) return;
        strcpy(currentSession->previousDirectory, currentSession->currentDir);
        strcpy(currentSession->currentDir, [[workingDirectoryURL path] UTF8String]);
    }
}

void ios_closeSession(const void* sessionId) {
    // delete information associated with current session:
    if (sessionList == nil) return;
    id sessionKey = @((NSUInteger)sessionId);
    @synchronized(sessionList) {
        [sessionList removeObjectForKey: sessionKey];
    }
    currentSession = NULL;
}

int ios_isatty(int fd) {
    // NSLog(@"Entering ios_isatty, fd= %d", fd);
    if (currentSession == NULL) return 0;
    if (currentSession->nativeTTY) {
        if (fd == STDIN_FILENO && thread_stdin) fd = fileno(thread_stdin);
        else if (fd == STDOUT_FILENO && thread_stdout) fd = fileno(thread_stdout);
        else if (fd == STDERR_FILENO && thread_stderr) fd = fileno(thread_stderr);
        return isatty(fd);
    }
    // Anything running inside "sh -c" is not a tty:
    if (currentSession->context == sh_session) return 0;
    // 2 possibilities: 0, 1, 2 (classical) or fileno(thread_stdout)
    if (thread_stdin != NULL) {
        if ((fd == STDIN_FILENO) || (fd == fileno(currentSession->stdin)) || (fd == fileno(thread_stdin)))
            return (fileno(thread_stdin) == fileno(currentSession->stdin));
    }
    if (thread_stdout != NULL) {
        if ((fd == STDOUT_FILENO) || (fd == fileno(currentSession->stdout)) || (fd == fileno(thread_stdout))) {
            return (fileno(thread_stdout) == fileno(currentSession->stdout));
        }
    }
    if (thread_stderr != NULL) {
        if ((fd == STDERR_FILENO) || (fd == fileno(currentSession->stderr)) || (fd == fileno(thread_stderr)))
            return (fileno(thread_stderr) == fileno(currentSession->stderr));
    }
    return 0;
}

void ios_setStreams(FILE* _stdin, FILE* _stdout, FILE* _stderr) {
    if (currentSession == NULL) return;
    currentSession->stdin = _stdin;
    currentSession->stdout = _stdout;
    currentSession->stderr = _stderr;
}

void ios_useNativeTTY(bool enabled) {
    if (currentSession != NULL) currentSession->nativeTTY = enabled;
}

void ios_settty(FILE* _tty) {
    if (currentSession == NULL) return;
    currentSession->tty = _tty;
}

void ios_setSecretInput(FILE *input) {
    if (currentSession != NULL) currentSession->secretInput = input;
}

FILE *ios_getSecretInput(void) {
    return currentSession == NULL ? NULL : currentSession->secretInput;
}

void ios_setCommandTTY(FILE* tty) {
    if (currentSession == NULL) return;
    currentSession->splitCommandTTYInput = NULL;
    currentSession->commandTTY = tty;
}

void ios_setSplitCommandTTY(FILE* input, FILE* output) {
    if (currentSession == NULL) return;
    currentSession->splitCommandTTYInput = output == NULL ? NULL : input;
    currentSession->commandTTY = input == NULL ? NULL : output;
}

int ios_getSplitCommandTTYInput(void) {
    if (currentSession == NULL || currentSession->splitCommandTTYInput == NULL) return -1;
    return fileno(currentSession->splitCommandTTYInput);
}

int ios_getCommandTTY(void) {
    if (currentSession == NULL || currentSession->commandTTY == NULL) return -1;
    return fileno(currentSession->commandTTY);
}

int ios_gettty(void) {
    if (currentSession == NULL) return -1;
    if (currentSession->tty == NULL) return -1;
    return fileno(currentSession->tty);
}

int ios_getstdin(void) {
    if (currentSession == NULL) return -1;
    if (currentSession->stdin == NULL) return -1;
    return fileno(currentSession->stdin);
}

// Allows commands that are not usually tty-based to get the tty (for password input in ssh/scp/sftp):
int ios_opentty(void) {
    if (currentSession == nil) { return -1; }
    if (currentSession->tty == NULL) return -1;
    currentSession->activePager = true;
    return fileno(currentSession->tty);
}

void ios_closetty(void) {
    if (currentSession == nil) { return; }
    currentSession->activePager = false;
}

int ios_activePager(void) {
    // All commands that read from tty instead of stdin:
    if (currentSession == nil) { return 0; }
    char* currentSessionCommandName;
    if (currentSession->numCommand <= 0)
        currentSessionCommandName = currentSession->commandName[0];
    else
        currentSessionCommandName = currentSession->commandName[currentSession->numCommand - 1];
    if ((strcmp(currentSessionCommandName, "less") == 0) ||
        (strcmp(currentSessionCommandName, "more") == 0)) {
        return 1;
    }
    if (currentSession->activePager) { return 1; }
    return 0;
}

static int paneInteractive(int mode) {
    static int (*function)(const void *, int);
    static dispatch_once_t once;
    // The provider must be loaded before first use; a missing hook is cached too.
    dispatch_once(&once, ^{ function = dlsym(RTLD_DEFAULT, "ashell_pane_interactive"); });
    return function ? function(ios_getContext(), mode) : -1;
}

void ios_stopInteractive(void) {
    if (paneInteractive(0) >= 0) return;
    // Some commands, like sftp, start as "interactive" (they handle all input), then become non-interactive (they let the shell handle input)
    // This could be merged with opentty / closetty above, but stopInteractive involves one more trip to WKWebView->evaluateJS, so it's better not to call it too often.
    void (*function)(void) = NULL;
    function = dlsym(RTLD_MAIN_ONLY, "stopInteractive");
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, "stopInteractive");
    }
    if (function != NULL) {
        function();
    } else {
        ios_log("Could not find function stopInteractive");
    }
}

int ios_storeInteractive(void) {
    int pane = paneInteractive(-1);
    if (pane >= 0) return pane;
    // Some commands, like dash, can be started from inside interactive or non-interactive commands. They need to restore the status afterwards.
    int (*function)(void) = NULL;
    function = dlsym(RTLD_MAIN_ONLY, "storeInteractive");
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, "storeInteractive");
    }
    if (function != NULL) {
        return function();
    } else {
        ios_log("Could not find function storeInteractive");
        return 0;
    }
}

void ios_startInteractive(void) {
    if (paneInteractive(1) >= 0) return;
    // With aliasing, we can have commands that are interactive and not detected by the command-line interpreter.
    void (*function)() = NULL;
    function = dlsym(RTLD_MAIN_ONLY, "startInteractive");
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, "startInteractive");
    }
    if (function != NULL) {
        function();
    } else {
        ios_log("Could not find function startInteractive.");
    }
}

static int isInteractive(const char* command) {
    // let interactiveRegexp = /^vim|^ipython|^less|^more|^ssh|^scp|^sftp|^jump|\|&? *less|\|&? *more|^man|^pico/;
    if (strncmp(command, "vim", 3) == 0) return true;
    if (strncmp(command, "codex", 5) == 0 && (command[5] == 0 || command[5] == ' ')) return true;
    if (strncmp(command, "pico", 4) == 0) return true;
    if (strncmp(command, "ipython", 7) == 0) return true;
    if (strncmp(command, "isympy", 6) == 0) return true;
    if (strncmp(command, "less", 4) == 0) return true;
    if (strncmp(command, "more", 4) == 0) return true;
    if (strncmp(command, "ssh", 3) == 0  && (command[3] == 0 || command[3] == ' ')) return true;
    if (strncmp(command, "scp", 3) == 0) return true;
    if (strncmp(command, "sftp", 4) == 0) return true;
    if (strncmp(command, "man", 3) == 0) return true;
    if (strncmp(command, "jump", 4) == 0) return true;
    return false;
}

void ios_setContext(const void *context) {
    if (currentSession == NULL) return;
    // NSLog(@"Setting session context to: %s\n", (char*)context);
    currentSession->context = context;
}

const void* ios_getContext(void) {
    if (currentSession == NULL) return NULL;
    // NSLog(@"getting session context, %x currentSession->context: %s\n", currentSession, (char*)currentSession->context);
    if (currentSession->context != sh_session)
        return currentSession->context;
    else
        return parentSession->context;
}

// For customization:
// replaces a function  (e.g. ls_main) with another one, provided by the user (ls_mine_main)
// if the function does not exist, add it to the list
// if "allOccurences" is true, search for all commands that share the same function, replace them too.
// ("compress" and "uncompress" both point to compress_main. You probably want to replace both, but maybe
// you just happen to have a very fast uncompress, different from compress).
// We work with function names, not function pointers.
void replaceCommand(NSString* commandName, NSString* functionName, bool allOccurences) {
    // Does that function exist / is reachable? We've had problems with stripping.
    int (*function)(int ac, char** av) = NULL;
    function = dlsym(RTLD_MAIN_ONLY, functionName.UTF8String);
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, functionName.UTF8String);
    }
    if (!function) {
        ios_log("replaceCommand: %{public}@ (%{public}s) does not exist", functionName, functionName.UTF8String);
        return; // if not, we don't replace.
    }
    if (commandList == nil) initializeCommandList();
    NSArray* oldValues = [commandList objectForKey: commandName];
    NSString* oldFunctionName = nil;
    if (oldValues != nil) oldFunctionName = oldValues[1];
    NSMutableDictionary *mutableDict = [commandList mutableCopy];
    mutableDict[commandName] = [NSArray arrayWithObjects: @"MAIN", functionName, @"", @"file", nil];
    
    if ((oldFunctionName != nil) && allOccurences) {
        // scan through all dictionary entries
        for (NSString* existingCommand in mutableDict.allKeys) {
            NSArray* currentPosition = [mutableDict objectForKey: existingCommand];
            if ([currentPosition[1] isEqualToString:oldFunctionName])
                [mutableDict setValue: [NSArray arrayWithObjects: @"MAIN", functionName, @"", @"file", nil] forKey: existingCommand];
        }
    }
    commandList = [mutableDict copy]; // back to non-mutable version
}

// For customization:
// Add an entire plist file defining multiple commands. Commands follow the same syntax as initializeCommandList:
//
// key = command name, followed by an array of 4 components:
// 1st component: name of digital library (can be "MAIN" if command is defined inside program)
// 2nd component: name of function to be called
// 3rd component: chain sent to getopt (for arguments in autocomplete)
// 4th component: takes a file/directory as argument
//
// Example:
//    <key>rlogin</key>
// <array>
// <string>libnetwork_ios.dylib</string>
// <string>rlogin_main</string>
// <string>468EKLNS:X:acde:fFk:l:n:rs:uxy</string>
// <string>no</string>
// </array>
NSError* addCommandList(NSString* fileLocation) {
    if (commandList == nil) initializeCommandList();
    NSError* error;
    
    NSURL *locationURL = [NSURL fileURLWithPath:fileLocation isDirectory:NO];
    if ([locationURL checkResourceIsReachableAndReturnError:&error] == NO) {
        fprintf(stderr, "Resource dictionary %s not found", fileLocation.UTF8String);
        return error;
    }

    NSData* dataLoadedFromFile = [NSData dataWithContentsOfFile:fileLocation  options:0 error:&error];
    if (!dataLoadedFromFile) return error;
    NSDictionary* newCommandList = [NSPropertyListSerialization propertyListWithData:dataLoadedFromFile options:NSPropertyListImmutable format:NULL error:&error];
    if (!newCommandList) return error;
    // merge the two dictionaries:
    NSMutableDictionary *mutableDict = [commandList mutableCopy];
    [mutableDict addEntriesFromDictionary:newCommandList];
    commandList = [mutableDict copy];
    return NULL;
}


NSString* commandsAsString(void) {
    
    if (commandList == nil) initializeCommandList();
    
    NSError * err;
    NSData * jsonData = [NSJSONSerialization  dataWithJSONObject:commandList.allKeys options:0 error:&err];
    NSString * myString = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    
    return myString;
}

NSArray* commandsAsArray(void) {
    if (commandList == nil) initializeCommandList();
    return commandList.allKeys;
}

NSArray* aliasesAsArray(void) {
    if (aliasDictionary == nil) {
        aliasDictionary = [NSMutableDictionary new];
    }
    return aliasDictionary.allKeys;
}

// for output file names, arguments: returns a pointer to
// immediately after the end of the argument, or NULL.
// Method:
//   - if argument begins with ", go to next unescaped "
//   - if argument begins with ', go to next unescaped '
//   - otherwise, move to next unescaped space
//
// Must be combined with another function to remove backslash.

// Aux function:
static void* nextUnescapedCharacter(const char* str, const char c) {
    char* nextOccurence = strchr(str, c);
    if ((str[0] == '\\') && (str[1] == c)) {
        // str *starts* with the escaped character, no need to search before that '\'
        nextOccurence = strchr(str + 2, c);
    }
    while (nextOccurence != NULL) {
        if ((nextOccurence > str + 1) && (*(nextOccurence - 1) == '\\')) {
            // There is a backlash before the character.
            int numBackslash = 0;
            char* countBack = nextOccurence - 1;
            while ((countBack > str) && (*countBack == '\\')) { numBackslash++; countBack--; }
            if (numBackslash % 2 == 0) return nextOccurence; // even number of backslash
        } else return nextOccurence;
        nextOccurence = strchr(nextOccurence + 1, c);
    }
    return nextOccurence;
}

static char* getLastCharacterOfArgument(const char* argument) {
    // Problem: perl -e 'install([ from_to => {@ARGV}, verbose => '\''0'\'', uninstall_shadows => '\''0'\'', dir_mode => '\''755'\'' ]);'
    // Should become: "perl", "-e", "install([ from_to => {@ARGV}, verbose => '0', uninstall_shadows => '0', dir_mode => '755' ]);"
    // If there is no space after the end quote, keep concatenating the argument.
    char recordSeparator = 0x1e;
    if (strlen(argument) == 0) return NULL; // be safe
    if (argument[0] == '"') {
        char* endquote = nextUnescapedCharacter(argument + 1, '"');
        if (endquote != NULL) {
            // Is there a space after the endquote?
            if (strlen(endquote) <= 1) { return endquote + 1; } // last character
            if (endquote[1] == ' ') { return endquote + 1; } // space after endquote, we're good
            if (strncmp(endquote, "\"\\\"\"", 3) == 0 ) {
                // Perl (for example) wrote here: "\"" and if the substitution works we get " inside the argument
                // We rewrite the argument here (it gets shorter):
                char* write = endquote;
                for (char* read = endquote + 3; *read != 0; read++, write++) {
                    *write = *read;
                }
                write[0] = 0;
                return getLastCharacterOfArgument(endquote + 1);
            }
            // After quote non space character, we should continue till space:
            // `ssh "user name"@localhost`
            return nextUnescapedCharacter(endquote + 1, ' ');
        }
        return NULL;
    } else if (argument[0] == '\'') {
        char* endquote = nextUnescapedCharacter(argument + 1, '\'');
        if (endquote != NULL) {
            // Is there a space after the endquote?
            if (strlen(endquote) <= 1) { return endquote + 1; } // last character
            if (endquote[1] == ' ') { return endquote + 1; } // space after endquote, we're good
            if (strncmp(endquote, "'\\''", 3) == 0 ) {
                // Perl (for example) wrote here: '\'' and if the substitution works we get ' inside the argument
                // We rewrite the argument here (it gets shorter):
                // /!\ There could be other cases, e.g. '"', but why would they do that?
                char* write = endquote;
                for (char* read = endquote + 3; *read != 0; read++, write++) {
                    *write = *read;
                }
                write[0] = 0;
                return getLastCharacterOfArgument(endquote);
            }
            // After quote non space character, we should continue till space
            // `ssh "user name"@localhost`
            return nextUnescapedCharacter(endquote + 1, ' ');
        }
        return NULL;
    } else if (argument[0] == recordSeparator) {
        char* endquote = strchr(argument + 1, recordSeparator);
        if (endquote == NULL) return NULL; // be safe (see #153)
        return endquote + 1;
    }
    // TODO: the last character of the argument could also be '<' or '>' (vim does that, with no space after file name)
    else return nextUnescapedCharacter(argument + 1, ' ');
}

// remove quotes at the beginning of argument if there's a balancing one at the end
static char* unquoteArgument(char* argument) {
    if (argument[0] == '"') {
        if (argument[strlen(argument) - 1] == '"') {
            argument[strlen(argument) - 1] = 0x0;
            return argument + 1;
        }
    }
    if (argument[0] == '\'') {
        if (argument[strlen(argument) - 1] == '\'') {
            argument[strlen(argument) - 1] = 0x0;
            return argument + 1;
        }
    }
    char recordSeparator = 0x1e;
    if (argument[0] == recordSeparator) {
        if (argument[strlen(argument) - 1] == recordSeparator) {
            argument[strlen(argument) - 1] = 0x0;
            return argument + 1;
        }
    }
    // no quotes at the beginning: replace all escaped characters:
    // '\x' -> x
    char* nextOccurence = strchr(argument, '\\');
    while ((nextOccurence != NULL) && (strlen(nextOccurence) > 0)) {
        memmove(nextOccurence, nextOccurence + 1, strlen(nextOccurence + 1) + 1);
        // strcpy(nextOccurence, nextOccurence + 1);
        nextOccurence = strchr(nextOccurence + 1, '\\');
    }
    return argument;
}


static int isRealCommand(const char* fileName) {
    // File exists, is executable, not a directory.
    // We check whether: a) its size is > 0 and b) it is not a Mach-O binary
    int returnValue = false;
    struct stat sb;
    if (stat(fileName, &sb) == 0) {
        // We can have an empty file with the same name in the path, to fool which():
        if (sb.st_size == 0) {
            return false;
        }
        // Not an empty file, so let's check its magic number:
        int fd = open(fileName, O_RDONLY);
        if (fd > 0) {
            char res[4];
            ssize_t retval = read(fd, &res, 4);
            if (retval == 4) {
                // MH_MAGIC_64 = 0xfeedfacf
                if ((res[0] != '\xcf') || (res[1] != '\xfa') || (res[2] != '\xed') || (res[3] != '\xfe')) {
                    // it's not a Mach-O binary:
                    returnValue = true;
                }
            }
            close (fd);
        }
    }
    return returnValue;
}

static bool isBackgroundCommand(char* command) {
    if (backgroundCommandList == nil) {
        return false;
    }
    if (command == NULL) {
        return false;
    }
    NSString *commandAsString = [NSString stringWithUTF8String: command];
    for (NSString* commandInList in backgroundCommandList) {
        if ([commandInList isEqualToString: commandAsString]) {
            // NSLog(@"%s is a backgroundCommand\n", command);
            return true;
        }
        if ([commandInList hasSuffix:@"*"]) {
            NSString* shortCommand = commandInList;
            shortCommand = [shortCommand substringToIndex:[shortCommand length] - 1];
            while ([shortCommand hasSuffix:@" "]) {
                shortCommand = [shortCommand substringToIndex:[shortCommand length] - 1];
            }
            if ([commandAsString hasPrefix: shortCommand]) {
                // NSLog(@"%s is a backgroundCommand\n", command);
                return true;
            }
        }
    }
    return false;
}

// Detection needs only the "#!" line or the "\0asm" WebAssembly signature. Reading whole files made a 46 MB
// WebAssembly command exceed the 35 MB memory limit of the a-Shell shell worker that resolved it.
static NSData* commandFileStart(NSString* path) {
    FILE* file = fopen(path.fileSystemRepresentation, "r");
    if (file == NULL) return nil;
    char buffer[4096];
    size_t length = fread(buffer, 1, sizeof(buffer), file);
    fclose(file);
    // Stop at the end of the first line so a cut multibyte character cannot fail the string conversion.
    char* newline = memchr(buffer, '\n', length);
    if (newline != NULL) length = newline - buffer;
    return [NSData dataWithBytes:buffer length:length];
}

NSString* beforeScriptCommandName(NSString* scriptName) {
    // scans the PATH for a binary that has the name script and non-null size,
    // checks whether it has wasm signature, if so insert "wasm" before script name.
    BOOL isDir = false;
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    directoriesInPath = [fullCommandPath componentsSeparatedByString:@":"];
    for (NSString* path in directoriesInPath) {
        // If we don't have access to the path component, there's no point in continuing:
        if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir]) continue;
        if (!isDir) continue; // same in the (unlikely) event the path component is not a directory
        // search for 3 possibilities: name, name.wasm3 and name.wasm
        NSString* locationName;
        NSString* locationNameBasis = [path stringByAppendingPathComponent:scriptName];
        bool fileFound = [NSFileManager.defaultManager fileExistsAtPath:locationNameBasis isDirectory:&isDir];
        fileFound = fileFound && !isDir;
        if (fileFound) locationName = locationNameBasis;
        if (!fileFound) {
            locationName = [locationNameBasis stringByAppendingString:@".wasm3"];
            fileFound = [NSFileManager.defaultManager fileExistsAtPath:locationName isDirectory:&isDir];
            fileFound = fileFound && !isDir;
        }
        if (!fileFound) {
            locationName = [locationNameBasis stringByAppendingString:@".wasm"];
            fileFound = [NSFileManager.defaultManager fileExistsAtPath:locationName isDirectory:&isDir];
            fileFound = fileFound && !isDir;
        }
        if (!fileFound) continue;
        // isExecutableFileAtPath replies "NO" even if file has x-bit set.
        // if (![fileManager  isExecutableFileAtPath:cmdname]) continue;
        struct stat sb;
        // Files inside the Application Bundle will always have "x" removed. Don't check.
        if (!([path containsString: [[NSBundle mainBundle] resourcePath]]) // Not inside the App Bundle
            && !((stat(locationName.UTF8String, &sb) == 0))) // file exists, is not a directory
            continue;
        // At this point the file exists, is a file.
        if (!isRealCommand(locationName.UTF8String)) // if it's one of our fake commands, search is over.
            return NULL;
        NSData *data = commandFileStart(locationName);
        NSString *fileContent = [[NSString alloc]initWithData:data encoding:NSUTF8StringEncoding];
        if ((fileContent == nil) && (data.length > 0)) {
            // Conversion to string failed with UTF8. Try with Ascii as a backup:
            fileContent =  [[NSString alloc]initWithData:data encoding:NSASCIIStringEncoding];
        }
        NSString* signature;
        // Detect WebAssembly file signature: '\0asm' (begins with 0, so not a string)
        // Compare bytes: four bytes can decode to fewer than four characters.
        if ((data.length >= 4) && (memcmp(data.bytes, "\0asm", 4) == 0)) {
            signature = @"asm";
        }
        if ([signature isEqualToString:@"asm"]) {
            return [@"wasm " stringByAppendingString:locationName];
        }
    }
    // We didn't find anything, no change to scriptName
    return NULL;
}


// Typed launch does not search PATH, follow aliases, or load libraries during admission.
static int resolveRegisteredWorkerImage(const char *image, int (**entrypoint)(int, char **), void **imageHandle) {
    if (image == NULL || *image == '\0') return EINVAL;
    NSString *key = [[NSString alloc] initWithUTF8String:image];
    if (key == nil) return EILSEQ;
    if (commandList == nil) initializeCommandList();
    NSArray<NSString *> *record = commandList[key];
    if (![record isKindOfClass:NSArray.class] || record.count < 2 ||
        ![record[0] isKindOfClass:NSString.class] || ![record[1] isKindOfClass:NSString.class] ||
        record[1].length == 0) return ENOENT;

    bool main = [record[0] isEqualToString:@"MAIN"];
    if (!main && ![record[0] isEqualToString:@"SELF"]) return ENOTSUP;
    void *handle = main ? RTLD_MAIN_ONLY : RTLD_SELF;
    void *symbol = dlsym(handle, record[1].UTF8String);
    Dl_info owner, runtime;
    if (!symbol || !dladdr(symbol, &owner)) return ENOENT;
    // RTLD_SELF can also find a symbol in a subsequent image. Do not admit it.
    if (main ? owner.dli_fbase != _dyld_get_image_header(0)
             : (!dladdr(&ios_check_registered_worker_image, &runtime) || owner.dli_fbase != runtime.dli_fbase))
        return ENOENT;
    *entrypoint = (int (*)(int, char **))symbol;
    *imageHandle = handle;
    return 0;
}

typedef struct workerExec {
    int (*entry)(int, char **);
    void *handle;
    int dashSlot;
    int argc, envc, directory;
    char *image, **argv, **original, **env;
    FILE *streams[3];
    void *registration;
    bool dispatched, reusesDashSlot, forwardToHost, mergedOutput, paneInput;
} workerExec;

// A dispatched replacement transfers its image to the root. The caller
// releases its parser slot only when the corresponding image has closed.
static int freeWorkerExec(workerExec *next) {
    ashell_unregister_owned_streams(&next->registration);
    for (int i = 0; i < 3; i++) {
        FILE *stream = next->streams[i];
        if (!stream) continue;
        // A pipe reader can leave with output still buffered. Darwin shares
        // F_SETNOSIGPIPE with aliases, so restore it immediately after flushing.
        int fd = fileno(stream);
        if (i && next->dispatched && fcntl(fd, F_GETNOSIGPIPE) == 0 &&
            fcntl(fd, F_SETNOSIGPIPE, 1) == 0) {
            if (fflush(stream)) fpurge(stream);
            fcntl(fd, F_SETNOSIGPIPE, 0);
        }
        fclose(stream);
    }
    if (next->directory >= 0) close(next->directory);
    if (next->handle) dlclose(next->handle);
    int slot = next->dashSlot;
    for (int i = 0; i < next->argc; i++) free(next->original[i]);
    for (int i = 0; i < next->envc; i++) free(next->env[i]);
    free(next->env);
    free(next->original);
    free(next->argv);
    free(next->image);
    free(next);
    return slot;
}

static int copyExecVector(char *const input[], char ***output, int *count) {
    int length = 0;
    while (input[length]) {
        if (length == INT_MAX - 1) return E2BIG;
        length++;
    }
    *output = calloc((size_t)length + 1, sizeof(char *));
    if (!*output) return ENOMEM;
    while (*count < length) {
        char *value = strdup(input[*count]);
        if (!value) return ENOMEM;
        (*output)[(*count)++] = value;
    }
    return 0;
}

// Only the packaged catalog may introduce a framework at exec. The mutable
// registry can disable or replace a command but cannot supply a loader path.
static int loadWorkerReplacement(const char *image, workerExec *next, int currentDashSlot) {
    NSString *key = @(image);
    NSURL *url = [NSBundle.mainBundle URLForResource:@"commandDictionary" withExtension:@"plist"];
    if (!url) return ENOTSUP;
    NSDictionary *catalog = [NSDictionary dictionaryWithContentsOfURL:url error:NULL];
    NSArray *record = catalog[key];
    if (![record isKindOfClass:NSArray.class] || record.count != 4 ||
        ![record isEqual:commandList[key]] || ![record[0] isKindOfClass:NSString.class] ||
        ![record[1] isKindOfClass:NSString.class]) return ENOTSUP;
    NSString *library = record[0], *symbol = record[1];
    NSString *name = library.lastPathComponent;
    if (!name.length || !symbol.length || [name isEqualToString:@"."] || [name isEqualToString:@".."]) return ENOTSUP;
    NSString *relative = [NSString stringWithFormat:@"%@.framework/%@", name, name];
    NSString *installName = [@"@rpath/" stringByAppendingString:relative];
    // The app catalog omits @rpath/. Never resolve a framework against the guest cwd.
    if (![library isEqualToString:installName] && ![library isEqualToString:relative]) return ENOTSUP;
    if ([name isEqualToString:@"dash"]) {
        // A Dash-to-Dash exec enters the replacement only after the current
        // parser returns, then keeps using the same reservation.
        int slot = currentDashSlot;
        next->reusesDashSlot = slot >= 0;
        if (slot < 0) {
            slot = reserveDashInterpreter(false);
            if (slot < 0) return EBUSY;
            next->dashSlot = slot;
        }
        if (slot > 0) {
            NSString *copy = [NSString stringWithFormat:@"dash%c", 'A' + slot - 1];
            installName = [NSString stringWithFormat:@"@rpath/%@.framework/%@", copy, copy];
        }
    }
    next->handle = dlopen(installName.UTF8String, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    if (!next->handle) return ENOEXEC;
    next->entry = dlsym(next->handle, symbol.UTF8String);
    return next->entry ? 0 : ENOEXEC;
}

static int stageCommandExec(const char *image, char *const argv[], char *const envp[],
                            const int streams[3], int directory) {
    functionParameters *root = runningCommand;
    if (!root || commandPid != root->pid) return ESRCH;
    if (root->replacement) return EBUSY;
    if (!argv || !argv[0] || !envp || !streams) return EINVAL;
    if (commandList == nil) initializeCommandList();
    // Stock spawn resolves /bin/sh through the sh placeholder. This typed
    // replacement needs the POSIX interpreter with the original argv.
    if (image && strcmp(image, "sh") == 0 && commandList[@"dash"]) image = "dash";
    int (*entry)(int, char **) = NULL;
    void *handle;
    int error = resolveRegisteredWorkerImage(image, &entry, &handle);
    if (error != 0 && error != ENOTSUP) return error;
    error = 0;
    if (strlen(image) >= NAME_MAX) return ENAMETOOLONG;
    struct stat info;
    if (fstat(directory, &info)) return errno;
    if (!S_ISDIR(info.st_mode)) return ENOTDIR;
    char path[MAXPATHLEN];
    if (fcntl(directory, F_GETPATH, path) < 0) return errno;
    if (!__allowed_cd_to_path(@(path))) return EACCES;
    // Validate all sources before a duplicate can reuse a missing number.
    for (int i = 0; i < 3; i++) if (fcntl(streams[i], F_GETFD) < 0) return errno;
    workerExec *next = calloc(1, sizeof(*next));
    if (!next) return ENOMEM;
    next->dashSlot = -1;
    next->entry = entry;
    // A shell can omit ASHELL_WORKER_PID from its environment. The registered
    // root identifies the worker here. Use its policy before replacing the
    // environment, and resolve the module in the incoming directory.
    next->mergedOutput = streams[1] == streams[2];
    next->forwardToHost = root->registeredRootImage && !strcmp(image, "wasmkit") &&
        hostWantedAt(image, argv[1], directory);
    next->paneInput = next->forwardToHost && ios_getenv("TMUX_PANE");
    next->directory = fcntl(directory, F_DUPFD_CLOEXEC, 0);
    if (next->directory < 0) error = errno;
    if (!error && !(next->image = strdup(image))) error = ENOMEM;
    if (!error) error = copyExecVector(argv, &next->original, &next->argc);
    if (!error) error = copyExecVector(envp, &next->env, &next->envc);
    if (!error) {
        size_t bytes = ((size_t)next->argc + 1) * sizeof(char *);
        next->argv = malloc(bytes);
        if (!next->argv) error = ENOMEM;
        else memcpy(next->argv, next->original, bytes);
    }
    for (int i = 0; !error && i < 3; i++) {
        int fd = fcntl(streams[i], F_DUPFD_CLOEXEC, 0);
        if (fd < 0) { error = errno; break; }
        next->streams[i] = fdopen(fd, i == 0 ? "r" : "w");
        if (!next->streams[i]) { error = errno; close(fd); }
    }
    // A nested command must borrow these streams just as it borrows the
    // original worker streams. Its cleanup must not close the replacement's FILEs.
    if (!error) error = ashell_register_owned_streams(next->streams[0], next->streams[1],
                                                      next->streams[2], &next->registration);
    if (!error) {
        // Framework initializers run synchronously inside dlopen. Reserve the
        // slot before they can attempt a second exec on this root.
        root->replacement = next;
        if (!entry) error = loadWorkerReplacement(image, next, root->dashInterpreter ? root->numInterpreter : -1);
        if (error) root->replacement = NULL;
    }
    if (error) {
        int slot = freeWorkerExec(next);
        if (slot >= 0) releaseDashInterpreter(slot);
    }
    return error;
}

int ios_stage_registered_worker_exec(const char *image, char *const argv[], char *const envp[],
                                     const int streams[3], int directory) {
    if (!ios_is_registered_worker_root()) return ESRCH;
    return stageCommandExec(image, argv, envp, streams, directory);
}

int ios_stage_command_exec(const char *image, char *const argv[], char *const envp[],
                           const int streams[3], int directory) {
    if (!runningCommand || ios_is_registered_worker_root()) return ESRCH;
    if (ios_currentPid() != commandPid) return EBUSY;
    return stageCommandExec(image, argv, envp, streams, directory);
}

extern void ios_adoptExecEnvironment(pid_t pid, char **variables, int count);
static int runWorkerExec(functionParameters *root) {
    workerExec *next = root->replacement;
    // Stop waiting if a successor reserves a PID and needs this Dash slot.
    if (!ios_lockExecPid(root->pid)) return 126;
    if (ios_currentPid() != root->pid || changeDirectoryByDescriptor(next->directory)) {
        ios_unlockPid();
        return 126;
    }
    ios_adoptExecEnvironment(root->pid, next->env, next->envc);
    next->env = NULL;
    next->envc = 0;
    ios_unlockPid();
    // The interpreter has returned. Restore its handlers before releasing
    // its framework, even when the new entry lives in MAIN or SELF.
    int cancellation;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    void *previous = root->dlHandle;
    pthread_mutex_lock(&commandSignalMutex);
    detachCommandImage(root, NULL);
    root->dlHandle = next->handle ?: RTLD_MAIN_ONLY;
    root->function = next->entry;
    next->handle = NULL;
    attachCommandImage(root);
    pthread_mutex_unlock(&commandSignalMutex);
    closeCommandImage(previous);
    // The new image can launch Dash. Retire the old slot before entering it.
    if (root->dashInterpreter && !next->reusesDashSlot) {
        root->dashInterpreter = false;
        releaseDashInterpreter(root->numInterpreter);
    }
    pthread_setcancelstate(cancellation, NULL);
    if (root->registeredRootImage) strlcpy(currentSession->commandName[0], next->image, NAME_MAX);
    thread_stdin = next->streams[0];
    thread_stdout = next->streams[1];
    thread_stderr = next->streams[2];
    ios_getoptReset();
    __db_getopt_reset = 1;
    next->dispatched = true;
    if (next->forwardToHost) {
        if (next->paneInput) preparePaneInput(root, next->argv[1]);
        functionParameters command = {
            .pid = root->pid, .argc = next->argc, .argv = next->argv,
            .stdin = thread_stdin, .stdout = thread_stdout,
            // Staging duplicated the streams separately, even for 2>&1.
            .stderr = next->mergedOutput ? thread_stdout : thread_stderr,
            .hostCommand = next->image
        };
        int status;
        if (runInWorker(&command, &status, NULL, root)) return status;
        fprintf(thread_stderr, "host execution required for %s: %s\n", next->image, strerror(errno));
        return 125;
    }
    return next->entry(next->argc, next->argv);
}

int ios_check_registered_worker_image(const char *image) {
    int (*entrypoint)(int, char **);
    void *handle;
    return resolveRegisteredWorkerImage(image, &entrypoint, &handle);
}

int ios_start_registered_worker_root(const char *image, char *const argv[]) {
    // Like ios_system, this consumes the caller's ordinary ios_fork reservation.
    pid_t pid = ios_callerReservedPid();
    if (pid < 0) return EINVAL;

    functionParameters *params = NULL;
    int (*function)(int, char **);
    void *handle;
    int error = resolveRegisteredWorkerImage(image, &function, &handle);
    if (error) goto reject;
    if (!argv || !argv[0] || !currentSession || commandPid != -1 || !thread_stdin ||
        !thread_stdout || !thread_stderr || currentSession->numCommand || currentSession->mainThreadId) {
        error = EINVAL;
        goto reject;
    }
    int argc = 0;
    while (argv[argc]) {
        if (argc == INT_MAX - 1) { error = E2BIG; goto reject; }
        argc++;
    }
    params = calloc(1, sizeof(*params));
    if (!params) { error = ENOMEM; goto reject; }
    params->registeredRootImage = strdup(image);
    params->argv = calloc((size_t)argc + 1, sizeof(*params->argv));
    if (!params->registeredRootImage || !params->argv) { error = ENOMEM; goto reject; }
    while (params->argc < argc) {
        char *argument = strdup(argv[params->argc]);
        if (!argument) { error = ENOMEM; goto reject; }
        params->argv[params->argc++] = argument;
    }
    params->stdin = thread_stdin;
    params->stdout = thread_stdout;
    params->stderr = thread_stderr;
    params->context = thread_context;
    params->session = currentSession;
    params->function = function;
    params->dlHandle = handle;
    params->pid = pid;
    params->storeRootThread = true;
    params->storeMainThread = true;
    strlcpy(currentSession->commandName[0], image, NAME_MAX);
    currentSession->numCommand = 1;
    volatile pthread_t thread = NULL;
    error = createOwnedCommand(&thread, params, false);
    if (!error) {
        pthread_detach(thread);
    } else {
        int cancellation;
        pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
        pid_t failed = failOwnedCommand(params, error);
        ios_completeCommandThread(failed, (pthread_t)-1);
        pthread_setcancelstate(cancellation, NULL);
    }
    return error;

reject:
    if (params) {
        for (int i = 0; i < params->argc; i++) free(params->argv[i]);
        free(params->argv);
        free(params->registeredRootImage);
        free(params);
    }
    ios_storePidStatus(pid, 126);
    ios_storeThreadIdForPid(pid, 0);
    return error;
}

int ios_system(const char *inputCmd) {
    return dispatchCommand(inputCmd, NULL);
}

// A cancelled pthread_join leaves the target joinable. The child still owns
// its command and streams, but no caller remains to reap it or reset the session.
struct commandJoin {
    pthread_t thread;
    char *shellName, *originalCommand;
};

static void abandonCommandJoin(void *context) {
    struct commandJoin *join = context;
    // The join may already have advanced to the published auxiliary. Keep
    // detach outside signal delivery, just as on normal command completion.
    pthread_mutex_lock(&auxiliaryMutex);
    if (currentSession->lastThreadId == join->thread)
        currentSession->lastThreadId = NULL;
    pthread_detach(join->thread);
    pthread_mutex_unlock(&auxiliaryMutex);
    currentSession->isMainThread = true;
    free(join->shellName);
    free(join->originalCommand);
}

static void joinCommand(pthread_t thread, int cancellation, char *shellName, char *originalCommand) {
    struct commandJoin join = {thread, shellName, originalCommand};
    pthread_cleanup_push(abandonCommandJoin, &join);
    if (cancellation != -1) pthread_setcancelstate(cancellation, NULL);
    pthread_join(thread, NULL);
    pthread_mutex_lock(&auxiliaryMutex);
    join.thread = currentSession->lastThreadClaimed ? NULL : currentSession->lastThreadId;
    if (join.thread) currentSession->lastThreadClaimed = true;
    pthread_mutex_unlock(&auxiliaryMutex);
    if (join.thread) pthread_join(join.thread, NULL);
    pthread_cleanup_pop(0);
    clearRootThread(currentSession);
}

// The command may finish before the dispatching thread flushes its own
// streams. Keep those registrations busy through the return or cancellation.
typedef struct {
    FILE *streams[3];
    ownedStreams *firstOwner;
} dispatchStreams;

static bool matchesDispatchStreams(const dispatchStreams *dispatch, const ownedStreams *entry) {
    for (int i = 0; i < 3; i++)
        if (dispatch->streams[i] == entry->streams[0] || dispatch->streams[i] == entry->streams[1] ||
            dispatch->streams[i] == entry->streams[2]) return true;
    return false;
}

static void finishDispatchStreams(void *context) {
    dispatchStreams *dispatch = context;
    pthread_mutex_lock(&ownedStreamsMutex);
    // New registrations are prepended, and retained entries cannot be removed.
    // Start at the first retained entry to revisit only registrations present at dispatch.
    for (ownedStreams *entry = dispatch->firstOwner; entry; entry = entry->next)
        if (matchesDispatchStreams(dispatch, entry) && --entry->active == 0)
            pthread_cond_broadcast(&entry->idle);
    pthread_mutex_unlock(&ownedStreamsMutex);
}

static int dispatchWithStreams(const char *inputCmd, char *const shellArgv[]);

static int dispatchCommand(const char *inputCmd, char *const shellArgv[]) {
    dispatchStreams dispatch = {
        .streams = {
            thread_stdin ?: (currentSession ? currentSession->stdin : NULL),
            thread_stdout ?: (currentSession ? currentSession->stdout : NULL),
            thread_stderr ?: (currentSession ? currentSession->stderr : NULL),
        },
    };
    pthread_mutex_lock(&ownedStreamsMutex);
    for (ownedStreams *entry = registeredStreams; entry; entry = entry->next) {
        if (matchesDispatchStreams(&dispatch, entry)) {
            if (!dispatch.firstOwner) dispatch.firstOwner = entry;
            entry->active++;
        }
    }
    pthread_mutex_unlock(&ownedStreamsMutex);
    if (!dispatch.firstOwner) return dispatchWithStreams(inputCmd, shellArgv);

    int result;
    pthread_cleanup_push(finishDispatchStreams, &dispatch);
    result = dispatchWithStreams(inputCmd, shellArgv);
    pthread_cleanup_pop(1);
    return result;
}

static int dispatchWithStreams(const char *inputCmd, char *const shellArgv[]) {
    ios_log("command = %{public}.*s%s pid= %d\n", COMMAND_LOG_ARGS(inputCmd), ios_currentPid());

    int dashCancellation = -1;
    pid_t failedPid = -1;
    char* command;
    // The names of the files for stdin, stdout, stderr
    char* inputFileName = 0;
    char* outputFileName = 0;
    char* errorFileName = 0;
    // Where the symbols "<", ">" or "2>" were.
    // to be replaced by 0x0 later.
    char* outputFileMarker = 0;
    char* inputFileMarker = 0;
    char* errorFileMarker = 0;
    char* scriptName = 0; // interpreted commands
    bool  sharedErrorOutput = false;
    // NSFileManager *fileManager = [[NSFileManager alloc] init];
    // if (fileManager == NULL) return 0; // for stability, early commands don't have it.
    // NSLog(@"ios_system, stdout %d \n", thread_stdout == NULL ? 0 : fileno(thread_stdout));
    // NSLog(@"ios_system, stderr %d \n", thread_stderr == NULL ? 0 : fileno(thread_stderr));
    if (currentSession == NULL) {
        currentSession = malloc(sizeof(sessionParameters));
        initSessionParameters(currentSession);
    }
    currentSession->global_errno = 0;
    ios_log("Starting command: %{public}.*s%s currentSession->isMainThread: %d", COMMAND_LOG_ARGS(inputCmd), currentSession->isMainThread);
    // Don't start if the command is NULL:
    if (inputCmd == NULL) {
        ios_storePidStatus(ios_currentPid(), currentSession->global_errno);
        ios_storeThreadId(0);
        return 0;
    }

    // initialize:
    if (thread_stdin == 0) thread_stdin = currentSession->stdin;
    if (thread_stdout == 0) thread_stdout = currentSession->stdout;
    if (thread_stderr == 0) thread_stderr = currentSession->stderr;
    if (thread_context == 0) thread_context = currentSession->context;

    // A shell argv has no outer aliases, expansions, pipelines or redirects.
    // It still consumes the pending child streams set by ios_dup2.
    char* cmd = strdup(shellArgv ? "" : inputCmd);
    char* maxPointer = cmd + strlen(cmd);
    char* originalCommand = cmd;
    // fprintf(thread_stderr, "Command sent: %s \n", cmd); fflush(stderr);
    if (cmd[0] == '"') {
        // Command was enclosed in quotes (almost always with Vim)
        // It can also be the executable enclose in quotes
        char* endCmd = strstr(cmd + 1, "\""); // find closing quote
        if (endCmd) {
            cmd = cmd + 1; // remove starting quote
            endCmd[0] = ' ';
            assert(endCmd < maxPointer);
        }
        // assert(cmd + strlen(cmd) < maxPointer);
    }
    if (cmd[0] == '(') {
        // Standard vim encoding: command between parentheses
        command = cmd + 1;
        char* endCmd = strstrquoted(command, ")"); // remove closing parenthesis
        if (endCmd) {
            endCmd[0] = ' ';
            assert(endCmd < maxPointer);
            // inputFileMarker = endCmd + 1;
        }
    } else command = cmd;
    // fprintf(thread_stderr, "Command sent: %s \n", command);
    // Environment variables before alias expansion:
    char* commandForParsing = strdup(command);
    char* commandForParsingFree = commandForParsing;
    char* firstSpace = strstrquoted(commandForParsing, " ");
    while (firstSpace != NULL) {
        *firstSpace = 0;
        char* equalSign = strchr(commandForParsing, '=');
        if (equalSign == NULL) break;
        *equalSign = 0;
        ios_setenv(commandForParsing, equalSign+1, 1);
        command += (firstSpace - commandForParsing) + 1;
        commandForParsing = firstSpace + 1;
        firstSpace = strstrquoted(commandForParsing, " ");
    }
    free(commandForParsingFree);
    // Is the command an environment variable?
    if (command[0] == '$') {
        const char* newName = ios_getenv(command + 1);
        if (newName != NULL) {
            free(originalCommand);
            originalCommand = strdup(newName);
            cmd = originalCommand;
            command = originalCommand;
        }
    }
    // alias expansion *before* input, output and error redirection.
    if ((command[0] != '\\') && (aliasDictionary != nil)) {
        // \command = cancel aliasing, get the original command
        char* commandForParsing = strdup(command);
        char* firstSpace = strstrquoted(commandForParsing, " ");
        if (firstSpace != NULL) { *firstSpace = 0; }
        NSString* commandAsString = [NSString stringWithCString:commandForParsing encoding:NSUTF8StringEncoding];
        NSArray<NSString*>* aliasedCommand = aliasDictionary[commandAsString];
        if (aliasedCommand != nil) {
            ios_log("%s %s %s", aliasedCommand[0].UTF8String, aliasedCommand[1].UTF8String, aliasedCommand[2].UTF8String);
            char* newCommand = NULL;
            if (aliasedCommand[2].length == 0) {
                // all the alias, then all the arguments:
                if (firstSpace == NULL) {
                    newCommand = strdup(aliasedCommand[0].UTF8String);
                } else {
                    unsigned long newCommandLength = aliasedCommand[0].length + 2 + strlen(firstSpace+1);
                    // + 2: 1 for space, 1 for NULL termination
                    newCommand = malloc(newCommandLength * sizeof(char));
                    sprintf(newCommand, "%s %s", aliasedCommand[0].UTF8String, firstSpace+1);
                }
            } else if ([aliasedCommand[2] isEqualToString: @"afterLast"]) {
                unsigned long newCommandLength = aliasedCommand[0].length + 2 + aliasedCommand[1].length;
                // + 2: 1 for space, 1 for NULL termination
                if (firstSpace == NULL) { // no arguments
                    newCommand = malloc(newCommandLength * sizeof(char));
                    sprintf(newCommand, "%s %s", aliasedCommand[0].UTF8String, aliasedCommand[1].UTF8String);
                } else {
                    newCommandLength += strlen(firstSpace+1) + 1; // 1 more space
                    newCommand = malloc(newCommandLength * sizeof(char));
                    sprintf(newCommand, "%s %s %s", aliasedCommand[0].UTF8String, firstSpace+1, aliasedCommand[1].UTF8String);
                }
            } else if ([aliasedCommand[2] isEqualToString: @"afterFirst"]) {
                unsigned long newCommandLength = aliasedCommand[0].length + 2 + aliasedCommand[1].length;
                // + 2: 1 for space, 1 for NULL termination
                if (firstSpace == NULL) { // no arguments
                    newCommand = malloc(newCommandLength * sizeof(char));
                    sprintf(newCommand, "%s %s", aliasedCommand[0].UTF8String, aliasedCommand[1].UTF8String);
                } else {
                    char* arguments = firstSpace + 1;
                    char* secondSpace = strstrquoted(arguments, " ");
                    if (secondSpace == NULL) {
                        // only 1 argument, nothing after that:
                        newCommandLength += strlen(arguments) + 1; // 1 more space
                        newCommand = malloc(newCommandLength * sizeof(char));
                        sprintf(newCommand, "%s %s %s", aliasedCommand[0].UTF8String, arguments, aliasedCommand[1].UTF8String);
                    } else {
                        *secondSpace = 0;
                        char* otherArguments = secondSpace + 1;
                        newCommandLength += strlen(arguments) + strlen(otherArguments) + 2; // 2 more spaces
                        newCommand = malloc(newCommandLength * sizeof(char));
                        sprintf(newCommand, "%s %s %s %s", aliasedCommand[0].UTF8String, arguments, aliasedCommand[1].UTF8String, otherArguments);
                    }
                }
            }
            if (newCommand != NULL) {
                free(originalCommand);
                // After alias expansion, the new command replaces the old one:
                originalCommand = newCommand;
                cmd = newCommand;
                command = newCommand;
            }
        }
        free(commandForParsing);
    }
    // Maybe we aliased to an interactive command (vim, ssh, less, more, man, scp, sftp)
    // We need to tell the command line editor:
    if (isInteractive(command)) {
        ios_startInteractive();
    }
    // NSLog(@"command after alias expansion= %s\n", command);
    maxPointer = command + strlen(command);
    // Search for input, output and error redirection
    // They can be in any order, although the usual are:
    // command < input > output 2> error, command < input > output 2>&1 or command < input >& output
    // The last two are equivalent. Vim prefers the second.
    // Search for input file "< " and output file " >"
    if (!inputFileMarker) inputFileMarker = command;
    outputFileMarker = inputFileMarker;
    functionParameters *params = (functionParameters*) calloc(1, sizeof(functionParameters));
    if (params == NULL) {
        ios_log("Unable to allocate params in ios_system");
        return -1;
    }
    // If child_streams have been defined (in dup2 or popen), the new thread takes them.
    params->stdin = child_stdin;
    params->stdout = child_stdout;
    params->stderr = child_stderr;
    params->session = currentSession;
    ios_log("After params creation, stdout %p stderr %p \n", params->stdout,  params->stderr);
    params->backgroundCommand = isBackgroundCommand(command);
    params->numInterpreter = 0;
    params->webAssemblyOrder = 0;
    params->storeMainThread = false;

    params->context = thread_context;
  
    child_stdin = child_stdout = child_stderr = NULL;
    params->argc = 0; params->argv = 0; params->argv_ref = 0;
    params->function = NULL; params->isPipeOut = false; params->isPipeErr = false;
    // Only scan for input / output if there is no argument marker
    char recordSeparator = 0x1e;
    char* recordSeparatorPosition = strchr(inputFileMarker, recordSeparator);
    if (recordSeparatorPosition == NULL) {
        // scan until first "<" (input file)
        inputFileMarker = strstrquoted(inputFileMarker, "<");
        // scan until first non-space character:
        if (inputFileMarker) {
            if ((strlen(inputFileMarker) > 1) && (inputFileMarker[1] == '=')) {
                // >= (used by pip install, e.g. "setuptools<=56"
                // This is very specific. pip needs it, other commands act differently.
                char* doubleDashMarker = strstrquoted(command, " -- ");
                // Is there a double dash before the ">="? If not keep going.
                if (!doubleDashMarker || (doubleDashMarker > inputFileMarker)) {
                    inputFileName = inputFileMarker + 1; // skip past '<'
                }
            } else {
                inputFileName = inputFileMarker + 1; // skip past '<'
            }
            if (inputFileName) {
                // skip past all spaces
                while ((inputFileName[0] == ' ') && strlen(inputFileName) > 0) inputFileName++;
            }
        }
        // is there a pipe ("|", "&|" or "|&")
        // We assume here a logical command order: < before pipe, pipe before >.
        // TODO: check what happens for unlogical commands. Refuse them, but gently.
        // TODO: implement tee, because that has been removed
        char* pipeMarker = strstrquoted(outputFileMarker,"&|");
        if (!pipeMarker) pipeMarker = strstrquoted(outputFileMarker,"|&"); // both seem to work
        if (pipeMarker) {
            bool pushMainThread = currentSession->isMainThread;
            currentSession->isMainThread = false;
            if (params->stdout != 0) thread_stdout = params->stdout;
            if (params->stderr != 0) thread_stderr = params->stderr;
            // if popen fails, don't start the command
            params->stdout = ios_popen(pipeMarker+2, "w");
            params->stderr = params->stdout;
            currentSession->isMainThread = pushMainThread;
            pipeMarker[0] = 0x0;
            sharedErrorOutput = true;
            if (params->stdout == NULL) { // pipe open failed, return before we start a command
                ios_log("Failed launching pipe for %{public}.*s%s\n", COMMAND_LOG_ARGS(pipeMarker+2));
                ios_storePidStatus(ios_currentPid(), currentSession->global_errno);
                ios_storeThreadId(0);
                free(params);
                free(originalCommand); // releases cmd, which was a strdup of inputCommand
                return currentSession->global_errno;
            }
        } else {
            pipeMarker = strstrquoted(outputFileMarker,"|");
            if (pipeMarker) {
                bool pushMainThread = currentSession->isMainThread;
                currentSession->isMainThread = false;
                if (params->stdout != 0) thread_stdout = params->stdout;
                if (params->stderr != 0) thread_stderr = params->stderr; // ?????
                // if popen fails, don't start the command
                params->stdout = ios_popen(pipeMarker+1, "w");
                currentSession->isMainThread = pushMainThread;
                pipeMarker[0] = 0x0;
                if (params->stdout == NULL) { // pipe open failed, return before we start a command
                    ios_log("Failed launching pipe for %{public}.*s%s\n", COMMAND_LOG_ARGS(pipeMarker+1));
                    ios_storePidStatus(ios_currentPid(), currentSession->global_errno);
                    ios_storeThreadId(0);
                    free(params);
                    free(originalCommand); // releases cmd, which was a strdup of inputCommand
                    return currentSession->global_errno;
                }
            }
        }
        // We have removed the pipe part. Still need to parse the rest of the command
        // Must scan in strstr by reverse order of inclusion. So "2>&1" before "2>" before ">"
        errorFileMarker = strstrquoted(outputFileMarker,"&>"); // both stderr/stdout sent to same file
        // output file name will be after "&>"
        if (errorFileMarker) { outputFileName = errorFileMarker + 2; outputFileMarker = errorFileMarker; }
        if (!errorFileMarker) {
            // TODO: 2>&1 before > means redirect stderr to (current) stdout, then redirects stdout
            // ...except with a pipe.
            // Currently, we don't check for that.
            errorFileMarker = strstrquoted(outputFileMarker,"2>&1"); // both stderr/stdout sent to same file
            if (errorFileMarker) {
                outputFileName = NULL;
                if (params->stdout) params->stderr = params->stdout;
                outputFileMarker = strstrquoted(outputFileMarker, ">");
                if (outputFileMarker - errorFileMarker == 1) // the first '>' was the one from '2>&1'
                    outputFileMarker = strstrquoted(outputFileMarker + 2, ">"); // is there one after that?
                if (outputFileMarker)
                    outputFileName = outputFileMarker + 1; // skip past '>'
            }
        }
        if (errorFileMarker) { sharedErrorOutput = true; }
        else {
            // specific name for error file?
            errorFileMarker = strstrquoted(outputFileMarker,"2>");
            if (errorFileMarker) {
                errorFileName = errorFileMarker + 2; // skip past "2>"
                // skip past all spaces:
                while ((errorFileName[0] == ' ') && strlen(errorFileName) > 0) errorFileName++;
            }
        }
        // scan until first ">"
        bool appendToFileName = false;
        if (!sharedErrorOutput) {
            // output and append.
            outputFileMarker = strstrquoted(outputFileMarker, ">");
            if (outputFileMarker) {
                if ((strlen(outputFileMarker) > 1) && (outputFileMarker[1] == '>')) { // >>
                    outputFileName = outputFileMarker + 2; // skip past ">>"
                    appendToFileName = true;
                } else if ((strlen(outputFileMarker) > 1) && (outputFileMarker[1] == '=')) {
                    // >= (used by pip install, e.g. "setuptools>=56,!=61.0.0"
                    // This is very specific. pip needs it, other commands act differently.
                    char* doubleDashMarker = strstrquoted(command, " -- ");
                    // Is there a double dash before the ">="? If not keep going.
                    if (!doubleDashMarker || (doubleDashMarker > outputFileMarker)) {
                        outputFileName = outputFileMarker + 1; // skip past '>'
                    } // Otherwise do nothing
                } else {
                    outputFileName = outputFileMarker + 1; // skip past '>'
                }
            }
        } else {
            if (outputFileName == NULL)
                outputFileMarker = NULL;
        }
        if (outputFileName) {
            while ((outputFileName[0] == ' ') && strlen(outputFileName) > 0) outputFileName++;
        }
        if (errorFileName && (outputFileName == errorFileName)) {
            // we got the same ">" twice, pick the next one ("2>" was before ">")
            outputFileMarker = errorFileName;
            outputFileMarker = strstrquoted(outputFileMarker, ">");
            if (outputFileMarker) {
                if ((strlen(outputFileMarker) > 1) && (outputFileMarker[1] == '>')) { // >>
                    outputFileName = outputFileMarker + 2; // skip past ">>"
                    appendToFileName = true;
                } else {
                    outputFileName = outputFileMarker + 1; // skip past '>'
                }
                while ((outputFileName[0] == ' ') && strlen(outputFileName) > 0) outputFileName++;
            } else outputFileName = NULL; // Only "2>", but no ">". It happens.
        }
        if (outputFileName) {
            char* endFile = getLastCharacterOfArgument(outputFileName);
            if (endFile) endFile[0] = 0x00; // end output file name at first space
            assert(endFile <= maxPointer);
        }
        if (inputFileName) {
            char* endFile = getLastCharacterOfArgument(inputFileName);
            if (endFile) endFile[0] = 0x00; // end input file name at first space
            assert(endFile <= maxPointer);
        }
        if (errorFileName) {
            char* endFile = getLastCharacterOfArgument(errorFileName);
            if (endFile) endFile[0] = 0x00; // end error file name at first space
            assert(endFile <= maxPointer);
        }
        // insert chain termination elements at the beginning of each filename.
        // Must be done after the parsing.
        if (inputFileMarker) inputFileMarker[0] = 0x0;
        // There was a test " && (params->stdout == NULL)" below. Why?
        if (outputFileMarker) outputFileMarker[0] = 0x0; // There
        if (errorFileMarker) errorFileMarker[0] = 0x0;
        // strip filenames of quotes, if any:
        if (outputFileName) outputFileName = unquoteArgument(outputFileName);
        if (inputFileName) inputFileName = unquoteArgument(inputFileName);
        if (errorFileName) errorFileName = unquoteArgument(errorFileName);
        //
        FILE* newStream;
        if (inputFileName) {
            newStream = fopen(ios_expandFilename(inputFileName), "r");
            if (newStream) params->stdin = newStream;
        }
        if (params->stdin == NULL) params->stdin = thread_stdin;
        if (outputFileName) {
            if (appendToFileName) {
                newStream = fopen(ios_expandFilename(outputFileName), "a"); // append
            } else {
                newStream = fopen(ios_expandFilename(outputFileName), "w");
            }
            ios_log("Opened %{public}s as output file: %p", outputFileName, newStream);
            if (newStream) {
                if (params->stdout != NULL) {
                    if (fileno(params->stdout) != fileno(currentSession->stdout)) fclose(params->stdout);
                }
                params->stdout = newStream;
            }
        }
        if (params->stdout == NULL) params->stdout = thread_stdout;
        if (sharedErrorOutput && (params->stderr != params->stdout)) {
            if (params->stderr != NULL) {
                if (fileno(params->stderr) != fileno(currentSession->stderr)) fclose(params->stderr);
            }
            params->stderr = params->stdout;
        }
        else if (errorFileName) {
            newStream = NULL;
            newStream = fopen(ios_expandFilename(errorFileName), "w");
            if (newStream) {
                if (params->stderr != NULL) {
                    if (fileno(params->stderr) != fileno(currentSession->stderr)) fclose(params->stderr);
                }
                params->stderr = newStream;
            }
        }
        if (params->stderr == NULL) params->stderr = thread_stderr;
    } // recordSeparator != NULL
    if (params->stdin == NULL) params->stdin = thread_stdin;
    if (params->stdout == NULL) params->stdout = thread_stdout;
    if (params->stderr == NULL) params->stderr = thread_stderr;
    ios_log("After files parsing, stdout %p stderr %p \n", params->stdout,  params->stderr);
    int argc = 0;
    size_t numSpaces = 0;
    // the number of arguments is *at most* the number of spaces plus one
    char* str = command;
    while(*str) if (*str++ == ' ') ++numSpaces;
    char** argv = (char **)malloc(sizeof(char*) * (numSpaces + 3));
    bool* dontExpand = malloc(sizeof(bool) * (numSpaces + 3));
    // n spaces = n+1 arguments, plus null at the end, plus an extra slot for "alias a=c d"
    str = command;
    while (*str) {
        argv[argc] = str;
        dontExpand[argc] = false;
        argc += 1;
        if ((argc == 2) && (strcmp(argv[0], "export") == 0)) break; // don't try to unquote the argument of export.
        if ((argc == 2) && (strcmp(argv[0], "alias") == 0)) {
            // avoid issues with the syntax alias thing="other ~stuff", where ~stuff gets expanded.
            // We do that by changing it into alias thing "other ~stuff"
            char* equalSignPosition = strchr(str, '=');
            char* spacePosition = strchr(str, ' ');
            if ((spacePosition != NULL) && (equalSignPosition != NULL)) {
                // There is both a space and an equal sign
                if (spacePosition > equalSignPosition) {
                    // the space happens after the equal sign
                    *equalSignPosition = ' ';
                }
            }
        }
        char* end = getLastCharacterOfArgument(str);
        bool mustBreak = (end == NULL) || (strlen(end) == 0);
        if (!mustBreak) end[0] = 0x0;
        if ((str[0] == '\'') || (str[0] == '"') || (str[0] == recordSeparator)) {
            dontExpand[argc-1] = true; // don't expand arguments in quotes
        }
        argv[argc-1] = unquoteArgument(argv[argc-1]);
        if (mustBreak) break;
        str = end + 1;
        assert(argc < numSpaces + 2);
        while (str && (str[0] == ' ')) str++; // skip multiple spaces
    }
    argv[argc] = NULL;
    if (argc != 0) {
        // So far, all arguments are pointers into originalCommand.
        // We need to change them (environment variables expansion, ~ expansion, etc)
        // Duplicate everything so we can realloc:
        char** argv_copy = (char **)malloc(sizeof(char*) * (argc + 1));
        for (int i = 0; i < argc; i++) argv_copy[i] = strdup(argv[i]);
        argv_copy[argc] = NULL;
        free(argv);
        argv = argv_copy;
        // We have the arguments. Parse them for environment variables, ~, etc.
        for (int i = 1; i < argc; i++) if (!dontExpand[i]) {  argv[i] = parseArgument(argv[i], argv[0]); }
        // wildcard expansion (*, ?, []...) Has to be after $ and ~ expansion, results in larger arguments
        for (int i = 1; i < argc; i++) if (!dontExpand[i]) {
            if (strstrquoted (argv[i],"*") || strstrquoted (argv[i],"?") || strstrquoted (argv[i],"[")) {
                glob_t gt;
                if (glob(argv[i], 0, NULL, &gt) == 0) {
                    argc += gt.gl_matchc - 1;
                    argv = (char **)realloc(argv, sizeof(char*) * (argc + 1));
                    dontExpand = (bool *)realloc(dontExpand, sizeof(bool) * (argc + 1));
                    // Move everything after i by gt.gl_matchc - 1 steps up:
                    for (int j = argc; j - gt.gl_matchc + 1 > i; j--) {
                        argv[j] = argv[j - gt.gl_matchc + 1];
                        dontExpand[j] = dontExpand[j - gt.gl_matchc + 1];
                    }
                    for (int j = 0; j < gt.gl_matchc; j++) {
                        argv[i + j] = strdup(gt.gl_pathv[j]);
                    }
                    i += gt.gl_matchc - 1;
                    globfree(&gt);
                } else {
                    // If there is no match, leave parameter as is, continue with command.
                    // Not exactly Unix behaviour, but more convenient on Phones.
                    // fprintf(params->stderr, "%s: %s: No match\n", argv[0], argv[i]);
                    // fflush(params->stderr);
                    globfree(&gt);
                }
            }
        }
    }
    free(dontExpand);
    char *shellName = NULL;
    if (shellArgv) {
        free(argv);
        argv = NULL;
        int error = copyExecVector(shellArgv, &argv, &argc);
        if (!error && argc == 0) error = EINVAL;
        if (!error) {
            char *path = strdup(inputCmd);
            if (path) {
                shellName = argv[0];
                argv[0] = path;
            } else {
                error = ENOMEM;
            }
        }
        if (error) {
            for (int i = 0; i < argc; i++) free(argv[i]);
            argc = 0;
            currentSession->global_errno = 126;
        }
    }
    if (argc != 0) {
        // Now call the actual command:
        // - is argv[0] a command that refers to a file? (either absolute path, or in $PATH)
        //   if so, does it exist, does it have +x bit set, does it have #! python or #! lua on the first line?
        //   if yes to all, call the relevant interpreter. Works for hg, for example.
        bool forwardScript = false;
        bool usesShebang = false;
        bool registryOnly = argv[0][0] == '\\';
        const char *program = registryOnly ? argv[0] + 1 : argv[0];
        bool systemShell = strcmp(program, "/bin/sh") == 0;
        if (registryOnly) {
            // Just remove the \ at the beginning
            // There can be several versions of a command (e.g. ls as precompiled and ls written in Python)
            // The executable file has precedence, unless the user has specified they want the original
            // version, by prefixing it with \. So "\ls" == always "our" ls. "ls" == maybe ~/Library/bin/ls
            // (if it exists).
            // It also cancels aliases.
            size_t len_with_terminator = strlen(argv[0] + 1) + 1;
            memmove(argv[0], argv[0] + 1, len_with_terminator);
        } else  {
            NSString* commandName = [NSString stringWithCString:argv[0]  encoding:NSUTF8StringEncoding];
            // strcpy(currentSession->commandName, argv[0]);
            // store into heap:
            if ((currentSession->numCommand <= 0) && (strlen(currentSession->commandName[0]) == 0)) {
                strcpy(currentSession->commandName[0], argv[0]);
                currentSession->numCommand = 1;
            } else {
                if (currentSession->numCommand >= currentSession->numCommandsAllocated) {
                    int oldCommandsAllocated = currentSession->numCommandsAllocated;
                    currentSession->numCommandsAllocated += 10;
                    currentSession->commandName = realloc(currentSession->commandName, sizeof(char*) * currentSession->numCommandsAllocated);
                    for (int i = oldCommandsAllocated; i < currentSession->numCommandsAllocated; i++) {
                        currentSession->commandName[i] = malloc(sizeof(char) * NAME_MAX);
                    }
                }
                strcpy(currentSession->commandName[currentSession->numCommand], argv[0]);
                currentSession->numCommand += 1;
            }
            BOOL isDir = false;
            bool cmdIsAFile = false;
            bool cmdIsReal = false;
            bool cmdIsAPath = false;
            if ([commandName hasPrefix:@"~/"]) {
                NSString* replacement_string = [NSString stringWithCString:(getenv("HOME")) encoding:NSUTF8StringEncoding];
                NSString* test_string = @"~";
                commandName = [commandName stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange(0, 1)];
            }
            // /bin/sh names the app's shell regardless of the host filesystem and PATH.
            if (!systemShell && [NSFileManager.defaultManager fileExistsAtPath:commandName isDirectory:&isDir] && !isDir) {
                // File exists, is a file.
                struct stat sb;
                if (stat(commandName.UTF8String, &sb) == 0) {
                    // File exists, is executable, not a directory.
                    cmdIsAFile = true;
                    // We can hexitexitave an empty file with the same name in the path, to fool which():
                    // We can also have a Mach-O binary with the same name in the path (in simulator, mostly)
                    cmdIsReal = isRealCommand(commandName.UTF8String);
                }
            }
            // if commandName contains "/", then it's a path, and we don't search for it in PATH.
            cmdIsAPath = ([commandName rangeOfString:@"/"].location != NSNotFound);
            if (!systemShell && (!cmdIsAPath || cmdIsAFile)) {
                // We go through the path, because that command may be a file in the path
                // Honor the command environment, including npm's local bin directories.
                NSString* checkingPath = [NSString stringWithCString:libc_getenv("PATH") ?: "" encoding:NSUTF8StringEncoding];
                if (! [fullCommandPath isEqualToString:checkingPath]) {
                    fullCommandPath = checkingPath;
                    directoriesInPath = [fullCommandPath componentsSeparatedByString:@":"];
                }
                for (NSString* path in directoriesInPath) {
                    // If we don't have access to the path component, there's no point in continuing:
                    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir]) continue;
                    if (!isDir) continue; // same in the (unlikely) event the path component is not a directory
                    NSString* locationName;
                    if (!cmdIsAFile) {
                        // search for 4 possibilities: name, name.bc, name.ll and name.wasm
                        NSString* locationNameBasis = [path stringByAppendingPathComponent:commandName];
                        bool fileFound = [NSFileManager.defaultManager fileExistsAtPath:locationNameBasis isDirectory:&isDir];
                        fileFound = fileFound && !isDir;
                        if (fileFound) locationName = locationNameBasis;
                        if (enableLLVMInterpreter) {
                            if (!fileFound) {
                                locationName = [locationNameBasis stringByAppendingString:@".bc"];
                                fileFound = [NSFileManager.defaultManager fileExistsAtPath:locationName isDirectory:&isDir];
                                fileFound = fileFound && !isDir;
                            }
                            if (!fileFound) {
                                locationName = [locationNameBasis stringByAppendingString:@".ll"];
                                fileFound = [NSFileManager.defaultManager fileExistsAtPath:locationName isDirectory:&isDir];
                                fileFound = fileFound && !isDir;
                            }
                        }
                        if (!fileFound) {
                            locationName = [locationNameBasis stringByAppendingString:@".wasm3"];
                            fileFound = [NSFileManager.defaultManager fileExistsAtPath:locationName isDirectory:&isDir];
                            fileFound = fileFound && !isDir;
                        }
                        if (!fileFound) {
                            locationName = [locationNameBasis stringByAppendingString:@".wasm"];
                            fileFound = [NSFileManager.defaultManager fileExistsAtPath:locationName isDirectory:&isDir];
                            fileFound = fileFound && !isDir;
                        }
                        if (!fileFound) continue;
                        // isExecutableFileAtPath replies "NO" even if file has x-bit set.
                        // if (![fileManager  isExecutableFileAtPath:cmdname]) continue;
                        struct stat sb;
                        // Files inside the Application Bundle will always have "x" removed. Don't check.
                        if (!([path containsString: [[NSBundle mainBundle] resourcePath]]) // Not inside the App Bundle
                            && !((stat(locationName.UTF8String, &sb) == 0))) // file exists, is not a directory
                            continue;
                    } else
                        // if (cmdIsAFile) we are now ready to execute this file:
                        locationName = commandName;
                    if (enableLLVMInterpreter && (([locationName hasSuffix:@".bc"]) || ([locationName hasSuffix:@".ll"]))) {
                        // CLANG bitcode. insert lli in front of argument list:
                        argc += 1;
                        argv = (char **)realloc(argv, sizeof(char*) * argc);
                        // Move everything one step up
                        for (int i = argc; i >= 1; i--) { argv[i] = argv[i-1]; }
                        argv[1] = realloc(argv[1], locationName.length + 1);
                        strcpy(argv[1], locationName.UTF8String);
                        argv[0] = strdup("lli"); // this argument is new
                        break;
                    } else if ([locationName hasSuffix:@".wasm"]) {
                        // insert wasm in front of argument list:
                        argc += 1;
                        argv = (char **)realloc(argv, sizeof(char*) * (argc + 1));
                        // Move everything one step up
                        for (int i = argc-1; i >= 1; i--) { argv[i] = argv[i-1]; }
                        argv[1] = realloc(argv[1], locationName.length + 1);
                        strcpy(argv[1], locationName.UTF8String);
                        argv[0] = strdup("wasm"); // this argument is new
                        break;
                    } else if ([locationName hasSuffix:@".wasm3"]) {
                        // insert wasm3 in front of argument list:
                        // wasm3 is a WebAssembly interpreter that is faster than wasm, but does not handle exceptions or setjmp.
                        argc += 1;
                        argv = (char **)realloc(argv, sizeof(char*) * (argc + 1));
                        // Move everything one step up
                        for (int i = argc-1; i >= 1; i--) { argv[i] = argv[i-1]; }
                        argv[1] = realloc(argv[1], locationName.length + 1);
                        strcpy(argv[1], locationName.UTF8String);
                        argv[0] = strdup("wasm3"); // this argument is new
                        break;
                    } else {
                        if (isRealCommand(locationName.UTF8String)) {
                            cmdIsReal = true;
                            NSData *data = commandFileStart(locationName);
                            NSString *fileContent = [[NSString alloc]initWithData:data encoding:NSUTF8StringEncoding];
                            if ((fileContent == nil) && (data.length > 0)) {
                                // Conversion to string failed with UTF8. Try with Ascii as a backup:
                                fileContent =  [[NSString alloc]initWithData:data encoding:NSASCIIStringEncoding];
                            }
                            NSString* firstLine;
                            if (fileContent != nil) {
                                NSRange firstLineRange = [fileContent rangeOfString:@"\n"];
                                if (firstLineRange.length > 0) {
                                    firstLineRange.length = firstLineRange.location;
                                } else {
                                    firstLineRange.length = fileContent.length;
                                }
                                firstLineRange.location = 0;
                                firstLine = [fileContent substringWithRange:firstLineRange];
                            }
                            if ([firstLine hasPrefix:@"#!"]) {
                                // 1) get script language name
                                // The last word of the line is the command. This covers all of the cases encountered:
                                // "#! /usr/bin/python", "#! /usr/local/bin/python" and "#! /usr/bin/myStrangePath/python" are all OK.
                                // We also accept "#! /usr/bin/env python" because it is used.
                                // Special case: scripts that begin with "#! /bin/sh" will be executed with dash
                                // And we want to accept "#! bc -l" too, so we can have multiple arguments.
                                // Take alphanumericCharacterSet and invert it.
                                firstLine = [firstLine substringFromIndex:2]; // remove "#!" at the beginning
                                firstLine = [firstLine stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]]; // remove any extra space
                                
                                NSArray<NSString*> *firstLineComponents = [firstLine componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                                NSMutableArray<NSString*> *components = [firstLineComponents mutableCopy];
                                if ([components.firstObject hasSuffix:@"env"]) {
                                    // /usr/bin/env <command>
                                    [components removeObjectAtIndex:0];
                                }
                                // Extract stript name by removing the path:
                                NSString* scriptNameString = components[0];
                                NSCharacterSet* separators = [NSCharacterSet characterSetWithCharactersInString:@"/"];
                                NSArray<NSString*> *scriptComponents = [scriptNameString componentsSeparatedByCharactersInSet:separators];
                                scriptNameString = scriptComponents.lastObject;
                                if ([scriptNameString isEqualToString:@"sh"])
                                    scriptNameString = @"dash";
                                if ([scriptNameString isEqualToString:@"node"])
                                    scriptNameString = @"jsc";
                                // If scriptNameString is a file that exists in PATH and has webAssembly signature, then insert "wasm script". Other cases?
                                components[0] = scriptNameString;
                                NSString* beforeCommand = beforeScriptCommandName(scriptNameString);
                                if (beforeCommand != NULL) {
                                    [components removeObjectAtIndex:0];
                                    NSArray<NSString*> *newComponents = [beforeCommand componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                                    [components insertObjects:newComponents atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, newComponents.count)]];
                                }
                                unsigned long numComponents = components.count;
                                if (numComponents > 0) {
                                    usesShebang = true;
                                    // Only preserve the host selection for installed launchers.
                                    // A workspace script can have the same basename.
                                    const char *home = ios_getenv("HOME");
                                    if (home && hostWanted(locationName.lastPathComponent.UTF8String, NULL)) {
                                        NSString *bin = [@(home) stringByAppendingPathComponent:@"Library/bin"];
                                        NSString *resolved = locationName.stringByResolvingSymlinksInPath;
                                        forwardScript = [resolved.stringByDeletingLastPathComponent isEqualToString:bin.stringByResolvingSymlinksInPath] &&
                                            [resolved.lastPathComponent isEqualToString:locationName.lastPathComponent];
                                    }
                                    // 2) insert all arguments at beginning of argument list:
                                    argc += numComponents;
                                    argv = (char **)realloc(argv, sizeof(char*) * (argc + 1));
                                    // Move everything numComponents step up
                                    for (int i = argc; i >= numComponents; i--) { argv[i] = argv[i-numComponents]; }
                                    // Change the location of the file (from "command" to "/actual/full/path/command"):
                                    // This pointer existed before
                                    argv[numComponents] = realloc(argv[numComponents], locationName.length + 1);
                                    strcpy(argv[numComponents], locationName.UTF8String);
                                    // Copy all arguments without change (except the first):
                                    for (int i = 0; i < numComponents; i++) {
                                        argv[i] = strdup(components[i].UTF8String); // creates new pointers
                                    }
                                    break;
                                }
                            } else {
                                // Detect WebAssembly file signature: '\0asm' (begins with 0, so not a string)
                                // Compare bytes: four bytes can decode to fewer than four characters.
                                if ((data.length >= 4) && (memcmp(data.bytes, "\0asm", 4) == 0)) {
                                    firstLine = @"asm";
                                }
                                if ([firstLine isEqualToString:@"asm"]) {
                                    // WebAssembly file, identified by signature:
                                    // Same code as above, but single command:
                                    argc += 1;
                                    argv = (char **)realloc(argv, sizeof(char*) * (argc + 1));
                                    // Move everything numComponents step up
                                    for (int i = argc; i >= 1; i--) { argv[i] = argv[i-1]; }
                                    // Change the location of the file (from "command" to "/actual/full/path/command"):
                                    // This pointer existed before
                                    argv[1] = realloc(argv[1], locationName.length + 1);
                                    strcpy(argv[1], locationName.UTF8String);
                                    // Copy all arguments without change (except the first):
                                    argv[0] = strdup("wasm"); // creates new pointer
                                    break;
                                }
                            }
                        } else {
                            cmdIsReal = false;
                        }
                    }
                    if (cmdIsAFile) break; // else keep going through the path elements.
                }
            }
            if (!systemShell && (!cmdIsReal || (cmdIsAPath && !cmdIsAFile))) {
                // argv[0] is a file that doesn't exist, or has size 0. Probably one of our commands.
                // Replace with its name:
                char* newName = basename(argv[0]);
                argv[0] = realloc(argv[0], strlen(newName) + 1);
                strcpy(argv[0], newName);
            }
        }
        ios_log("After command parsing, stdout %p stderr %p \n", params->stdout,  params->stderr);
        // This line causes an error, and the previous one is not executed. Recompile.
        // NSLog(@"After command parsing, stdout %d stderr %d \n", fileno(params->stdout),  fileno(params->stderr));
        // fprintf(thread_stderr, "Command after parsing: ");
        // for (int i = 0; i < argc; i++)
        //    fprintf(thread_stderr, "[%s] ", argv[i]);
        // We've reached this point: either the command is a file, from a script we support,
        // and we have inserted the name of the script at the beginning, or it is a builtin command
        int (*function)(int ac, char** av) = NULL;
        if (commandList == nil) initializeCommandList();
        NSString* commandName = systemShell ? @"sh" : @(argv[0]);
        if ([commandName isEqualToString:@"sh"] && commandList[@"dash"]) {
            // sh_main ignores unknown flags and treats option operands as commands.
            bool compatibilityCommand = !systemShell && !shellArgv && argc > 2 &&
                (!strcmp(argv[1], "-c") || !strcmp(argv[1], "-ec")) &&
                argv[2][0] != '-' && argv[2][0] != '+';
            if (!compatibilityCommand) commandName = @"dash";
        }
        NSArray* commandStructure = [commandList objectForKey: commandName];
        void* handle = NULL;
        bool isDash = [commandName isEqualToString:@"dash"];
        // The text relay uses the executable name as argv[0]. A typed shell
        // invocation needs the caller's original name for $0 and login mode.
        bool canRelay = !(shellName && isDash);
        // Decide once, after script and Wasm resolution but before loading a
        // framework into the worker. A worker's wasm alias uses WasmKit with
        // pane streams. The host's wasm entry uses the window's WebView.
        if (canRelay && (hostWanted(argv[0], argc > 1 ? argv[1] : NULL) ||
                         (forwardScript && !workerRequired(argv[0])))) {
            params->hostCommand = [commandName isEqualToString:@"wasm"] &&
                [commandStructure[1] isEqualToString:@"wasmkit"] ? "wasmkit" : argv[0];
            handle = RTLD_DEFAULT;
        } else if (canRelay && spawnedChild && commandStructure && ios_getenv("TMUX_PANE") &&
                   ios_getenv("ASHELL_WORKER_PID") && workerWanted(argv[0]) && !workerRequired(argv[0])) {
            // Only a pane shell's exec crosses this boundary. The receiving
            // worker starts its root via ios_system, so it cannot redispatch it.
            params->requiresPaneWorker = true;
            handle = RTLD_DEFAULT;
        } else if (commandStructure != nil) {
            NSString* libraryName = commandStructure[0];
            NSString* functionName = commandStructure[1];
            // Python, Perl and TeX can have multiple commands calling themselves:
            // hasPrefix covers python, python3, python3.9.
            if ([commandName hasPrefix: @"python"]) {
                // Ability to start multiple python3 scripts (required for Jupyter notebooks):
                // start by increasing the number of the interpreter, until we're out.
                int numInterpreter = 0;
                if ((currentPythonInterpreter < numPythonInterpreters) && (!PythonIsRunning[currentPythonInterpreter])) {
                    numInterpreter = currentPythonInterpreter;
                    currentPythonInterpreter++;
                } else {
                    NSDate *start = [NSDate date];
                    NSDate *now = [NSDate date];
                    NSTimeInterval timeInterval = [now timeIntervalSinceDate:start];
                    bool timeout = true;
                    while (timeInterval < 1) { // keep trying for 1 second
                        while  (numInterpreter < numPythonInterpreters) {
                            if (PythonIsRunning[numInterpreter] == false) {
                                timeout = false;
                                break;
                            }
                            numInterpreter++;
                        }
                        if (!timeout) break; // need to break twice!
                        numInterpreter = 0;
                        now = [NSDate date];
                        timeInterval = [now timeIntervalSinceDate:start];
                    }
                    if (timeout) {
                        if (showPythonInterpreterAlert) {
                            // Only show this alert once per session:
                            display_alert(@"Too many Python scripts", @"There are too many Python interpreters running at the same time. Try closing some of them.");
                            ios_log("%{public}@", @"Too many python scripts running simultaneously. Try closing some notebooks.\n");
                            showPythonInterpreterAlert = false;
                            currentSession->global_errno = ENOENT;
                        }
                        function = &too_many_scripts;
                        functionName = @"notAValidCommand";
                        argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                    } else {
                        currentPythonInterpreter = numInterpreter;
                    }
                }
                if ((numInterpreter == 0) && (strlen(argv[0]) > 7)) {
                    // python3.x creates issues, so we truncate to 'python3'
                    argv[0][7] = 0;
                }
                if ((numInterpreter >= 0) && (numInterpreter < numPythonInterpreters)) {
                    params->numInterpreter = numInterpreter;
                    PythonIsRunning[numInterpreter] = true;
                    if (numInterpreter > 0) {
                        if ([commandName isEqualToString: @"python"]) {
                            // Add space for an extra letter at the end of "python" (+1 for "A", +1 for '\0')
                            argv[0] = realloc(argv[0], strlen(argv[0]) + 2);
                        }
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        argv[0][6] = suffix[0];
                        argv[0][7] = 0;
                        commandName = [@"python" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                        ios_log("Python new commandName: %{public}s", commandName.UTF8String);
                        libraryName = [[commandName stringByAppendingString: @".framework/"] stringByAppendingString: commandName];
                        ios_log("Python new libraryName: %{public}s", libraryName.UTF8String);
                    }
                }
            } else if ([commandName hasPrefix: @"perl"]) {
                // Ability to start multiple perl scripts (required for cpan):
                // start by increasing the number of the interpreter, until we're out.
                int numInterpreter = 0;
                if (currentPerlInterpreter < numPerlInterpreters) {
                    numInterpreter = currentPerlInterpreter;
                    currentPerlInterpreter++;
                } else {
                    while  (numInterpreter < numPerlInterpreters) {
                        if (PerlIsRunning[numInterpreter] == false) break;
                        numInterpreter++;
                    }
                    if (numInterpreter >= numPerlInterpreters) {
                        display_alert(@"Too many Perl scripts", @"There are too many Perl interpreters running at the same time. Try closing some of them.");
                        ios_log("%{public}@", @"Too many perl scripts running simultaneously.\n");
                        function = &too_many_scripts;
                        functionName = @"notAValidCommand";
                        currentSession->global_errno = ENOENT;
                        argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                    }
                }
                if ((numInterpreter >= 0) && (numInterpreter < numPerlInterpreters)) {
                    params->numInterpreter = numInterpreter;
                    PerlIsRunning[numInterpreter] = true;
                    ios_log("Starting a Perl interpreter: %d", params->numInterpreter);
                    if (numInterpreter > 0) {
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        commandName = [@"perl" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                        libraryName = [libraryName stringByReplacingOccurrencesOfString:@"perl" withString:commandName];
                    }
                }
            } else if ([TeXcommands containsObject: commandName]) {
                // It's a TeX command. Ability to start multiple TeX commands (required for Tikz)
                // start by increasing the number of the interpreter, until we're out.
                int numInterpreter = 0;
                if (currentTeXInterpreter < numTeXInterpreters) {
                    numInterpreter = currentTeXInterpreter;
                    currentTeXInterpreter++;
                } else {
                    while  (numInterpreter < numTeXInterpreters) {
                        if (TeXIsRunning[numInterpreter] == false) break;
                        numInterpreter++;
                    }
                    if (numInterpreter >= numTeXInterpreters) {
                        display_alert(@"Too many TeX scripts", @"There are too many TeX interpreters running at the same time. Try closing some of them.");
                        ios_log("%{public}@", @"Too many TeX scripts running simultaneously.\n");
                        function = &too_many_scripts;
                        functionName = @"notAValidCommand";
                        currentSession->global_errno = ENOENT;
                        argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                    }
                }
                if ((numInterpreter >= 0) && (numInterpreter < numTeXInterpreters)) {
                    params->numInterpreter = numInterpreter;
                    TeXIsRunning[numInterpreter] = true;
                    if (numInterpreter > 0) {
                        // There are multiple TeX commands, and they can start each other.
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        // libraryName can be pdftex, luatex or luahbtex:
                        if ([libraryName hasPrefix: @"pdftex"]) {
                            NSString* newName = [@"pdftex" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"pdftex" withString:newName];
                        } else if ([libraryName hasPrefix: @"luatex"]) {
                            NSString* newName = [@"luatex" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"luatex" withString:newName];
                        } else if ([libraryName hasPrefix: @"luahbtex"]) {
                            NSString* newName = [@"luahbtex" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"luahbtex" withString:newName];
                        } else if ([libraryName hasPrefix: @"xetex"]) {
                            NSString* newName = [@"xetex" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"xetex" withString:newName];
                        } else if ([libraryName hasPrefix: @"xdvipdfmx"]) {
                            NSString* newName = [@"xdvipdfmx" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"xdvipdfmx" withString:newName];
                        }
                    }
                }
            } else if (isDash) {
                // Cancellation while waiting or scanning FDs would unwind
                // the parent while it still owns the child's PID lock.
                pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &dashCancellation);
                int numInterpreter = reserveDashInterpreter(true);
                if (numInterpreter < 0) {
                    display_alert(@"Too many dash scripts", @"There are too many dash scripts running at the same time. Try closing some of them.");
                    ios_log("%{public}@", @"Too many dash scripts running simultaneously.\n");
                    function = &too_many_scripts;
                    functionName = @"notAValidCommand";
                    currentSession->global_errno = ENOENT;
                } else {
                    params->numInterpreter = numInterpreter;
                    params->dashInterpreter = isDash;
                    ios_log("Starting a dash shell: %d", params->numInterpreter);
                    if (numInterpreter > 0) {
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        commandName = [@"dash" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                        libraryName = [libraryName stringByReplacingOccurrencesOfString:@"dash" withString:commandName];
                    }
                }
            } else if ([commandName isEqualToString: @"ssh"]) {
                // Ability to start multiple ssh commands:
                // start by increasing the number of the interpreter, until we're out.
                int numInterpreter = 0;
                if (currentSshCommand < numSshCommands) {
                    numInterpreter = currentSshCommand;
                    currentSshCommand++;
                } else {
                    NSDate *start = [NSDate date];
                    NSDate *now = [NSDate date];
                    NSTimeInterval timeInterval = [now timeIntervalSinceDate:start];
                    bool timeout = true;
                    while (timeInterval < 1) { // keep trying for 1 second
                        while  (numInterpreter < numSshCommands) {
                            if (sshIsRunning[numInterpreter] == false) {
                                timeout = false;
                                break;
                            }
                            numInterpreter++;
                        }
                        if (!timeout) break; // need to break twice!
                        numInterpreter = 0;
                        now = [NSDate date];
                        timeInterval = [now timeIntervalSinceDate:start];
                    }
                    if (timeout) {
                        display_alert(@"Too many ssh commands", @"There are too many ssh commands running at the same time. Try closing some of them.");
                        ios_log("%{public}@", @"Too many ssh scripts running simultaneously.\n");
                        function = &too_many_scripts;
                        functionName = @"notAValidCommand";
                        currentSession->global_errno = ENOENT;
                        argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                    }
                }
                if ((numInterpreter >= 0) && (numInterpreter < numSshCommands)) {
                    params->numInterpreter = numInterpreter;
                    sshIsRunning[numInterpreter] = true;
                    ios_log("Starting a ssh command: %d", params->numInterpreter);
                    if (numInterpreter > 0) {
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        NSString *sshLibrary = [@"ssh_cmd" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                        libraryName = [libraryName stringByReplacingOccurrencesOfString:@"ssh_cmd" withString:sshLibrary];
                    }
                }
            } else if ([commandName isEqualToString: @"curl"]) {
                if (curlIsRunning) {
                    display_alert(@"Only one curl command at a time", @"Please wait for the other one to end.");
                    ios_log("%{public}@", @"Too many curl commands running simultaneously.\n");
                    function = &too_many_scripts;
                    functionName = @"notAValidCommand";
                    currentSession->global_errno = ENOENT;
                    argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                } else {
                    curlIsRunning = true;
                }
            } else if ([commandName isEqualToString: @"scp"] || [commandName isEqualToString: @"sftp"]) {
                if (scpIsRunning) {
                    display_alert(@"Only one scp or sftp command at a time", @"Please wait for the other one to end.");
                    ios_log("%{public}@", @"Too many scp/sftp commands running simultaneously.\n");
                    function = &too_many_scripts;
                    functionName = @"notAValidCommand";
                    currentSession->global_errno = ENOENT;
                    argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                } else {
                    scpIsRunning = true;
                }
            } else if ([commandName isEqualToString: @"rsync"] || [commandName isEqualToString: @"openrsync"]) {
                // It's a rsync command. rsync between local directories requires two different commands.
                // start by increasing the number of the interpreter, until we're out.
                int numInterpreter = 0;
                if (currentRsyncCommand < numRsyncCommands) {
                    numInterpreter = currentRsyncCommand;
                    currentRsyncCommand++;
                } else {
                    while  (numInterpreter < numRsyncCommands) {
                        if (rsyncIsRunning[numInterpreter] == false) break;
                        numInterpreter++;
                    }
                    if (numInterpreter >= numRsyncCommands) {
                        display_alert(@"Too many rsync commands", @"There are too many rsync commands running at the same time. Try closing some of them.");
                        ios_log("%{public}@", @"Too many rsync running simultaneously.\n");
                        function = &too_many_scripts;
                        functionName = @"notAValidCommand";
                        currentSession->global_errno = ENOENT;
                        argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                    }
                }
                if ((numInterpreter >= 0) && (numInterpreter < numRsyncCommands)) {
                    params->numInterpreter = numInterpreter;
                    rsyncIsRunning[numInterpreter] = true;
                    ios_log("Starting a rsync command: %d", params->numInterpreter);
                    if (numInterpreter > 0) {
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        commandName = [@"openrsync" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                        libraryName = [libraryName stringByReplacingOccurrencesOfString:@"openrsync" withString:commandName];
                    }
                }
            }
            // Don't load the function if we already set it to &too_many_scripts.
            if (function == NULL) {
                if ([libraryName isEqualToString: @"SELF"]) handle = RTLD_SELF;  // commands defined in ios_system.framework
                else if ([libraryName isEqualToString: @"MAIN"]) handle = RTLD_MAIN_ONLY; // commands defined in main program
                else handle = dlopen(libraryName.UTF8String, RTLD_LAZY | RTLD_GLOBAL); // commands defined in dynamic library
                if (handle == NULL) {
                    char* errorLoading = strdup(dlerror());
                    fprintf(thread_stderr, "Failed loading %s from %s, cause = %s\n", commandName.UTF8String, libraryName.UTF8String, errorLoading);
                    fflush(thread_stderr);
                    ios_log("Failed loading %{public}s from %{public}s, cause = %{public}s\n", commandName.UTF8String, libraryName.UTF8String, errorLoading);
                    NSString* fileLocation = [[NSBundle mainBundle] pathForResource:libraryName ofType:nil];
                    free(errorLoading);
                } else {
                    function = dlsym(handle, functionName.UTF8String);
                    // RTLD_MAIN_ONLY fail in some cases (iOS 18?), but RTLD_DEFAULT works:
                    if ((function == NULL) && (handle == RTLD_MAIN_ONLY))
                        function = dlsym(RTLD_DEFAULT, functionName.UTF8String);
                    // NSLog(@"Loading %s from %s", functionName.UTF8String, libraryName.UTF8String);
                    if (function == NULL) {
                        char* errorLoading = strdup(dlerror());
                        fprintf(thread_stderr, "Failed loading %s from %s, cause = %s\n", functionName.UTF8String, libraryName.UTF8String, errorLoading);
                        fflush(thread_stderr);
                        ios_log("Failed loading %{public}s from %{public}s, cause = %{public}s\n", commandName.UTF8String, libraryName.UTF8String, errorLoading);
                        free(errorLoading);
                    }
                }
            }
        }
        if (function == NULL && !params->hostCommand && !params->requiresPaneWorker) {
            function = &command_not_found;
            currentSession->global_errno = ENOENT;
            // function = dlsym(RTLD_SELF, "command_not_found");
        }
        if (function || params->hostCommand || params->requiresPaneWorker) {
            // We run the function in a thread because there are several
            // points where we can exit from a shell function.
            // Commands call pthread_exit instead of exit
            // thread is attached, could also be un-attached
            // A shebang supplies its own interpreter name and login mode.
            if (params->dashInterpreter && shellName && !usesShebang) {
                free(argv[0]);
                argv[0] = shellName;
                shellName = NULL;
            }
            params->argc = argc;
            params->argv = argv;
            params->function = function;
            params->dlHandle = handle;
            params->isPipeIn = (params->stdin != thread_stdin);
            params->isPipeOut = (params->stdout != thread_stdout);
            params->isPipeErr = (params->stderr != thread_stderr) && (params->stderr != params->stdout);
            params->storeRootThread = false;
            pid_t candidate = ios_currentPid();
            params->pid = ios_getThreadId(candidate) == (pthread_t)-1 ? candidate : -1;
            params->asyncSpawn = spawnAsync;
            const char *rootMarker = ios_getenv("ASHELL_WORKER_ROOT_PID");
            char *rootEnd = NULL;
            long rootPid = rootMarker ? strtol(rootMarker, &rootEnd, 10) : -1;
            bool workerRoot = rootMarker && rootEnd != rootMarker && *rootEnd == '\0' &&
                rootPid >= 0 && params->pid >= 0 && rootPid == params->pid;
            if (canRelay) {
                params->workerEligible = workerRequired(commandName.UTF8String)
                    ? (spawnedChild || !workerRoot)
                    : workerWanted(commandName.UTF8String) &&
                        (spawnedChild || ios_getenv("ASHELL_WORKER_PID") == NULL);
            }
            if (params->asyncSpawn) params->backgroundCommand = true;
            // params->session = currentSession;
            // Before starting, do we have enough file descriptors available?
            int numFileDescriptorsOpen = 0;
            bool debugPath = false; // to understand where the file descr was allocated
            for (int fd = 0; fd < limitFilesOpen.rlim_cur; fd++) {
                errno = 0;
                int flags = fcntl(fd, F_GETFD, 0);
                if (flags == -1 && errno) {
                    continue;
                }
                if (debugPath) {
                    char filePath[MAXPATHLEN];
                    if (fcntl(fd, F_GETPATH, filePath) >= 0)
                        ios_log("Descriptor still open = %d path= %{public}s\n", fd, filePath);
                    else
                        ios_log("Descriptor still open = %d (no path)\n", fd);
                }
                ++numFileDescriptorsOpen ;
            }
            ios_log("\nNum file descriptors opened = %d limit= %llu\n", numFileDescriptorsOpen, limitFilesOpen.rlim_cur);
            // fprintf(stderr, "Num file descriptor = %d\n", numFileDescriptorsOpen);
            // We assume 128 file descriptors will be enough for a single command.
            if (numFileDescriptorsOpen + 128 > limitFilesOpen.rlim_cur) {
                limitFilesOpen.rlim_cur += 1024;
                int res = setrlimit(RLIMIT_NOFILE, &limitFilesOpen);
                // Check the result:
                getrlimit(RLIMIT_NOFILE, &limitFilesOpen);
                if (res == 0) ios_log("[Info] Increased file descriptors limit to = %llu OPEN_MAX= %d\n", limitFilesOpen.rlim_cur, OPEN_MAX);
                else ios_log("[Warning] Failed to increased file descriptors limit to = %llu\n", limitFilesOpen.rlim_cur);
            }
            const char* startingCommand = commandName.UTF8String;
            ios_log("Starting command: %{public}.*s%s, currentSession->isMainThread: %d", COMMAND_LOG_ARGS(startingCommand), currentSession->isMainThread);
            if (function && [commandName isEqualToString:@"wasm"])
                params->webAssemblyOrder = startedPreparingWebAssemblyCommand();
            // Command cleanup can free params before createOwnedCommand returns.
            const bool asyncSpawn = params->asyncSpawn;
            __block int launchError = 0;
            if (currentSession->isMainThread) {
                const bool shouldJoin = joinMainThread && !asyncSpawn;
                params->storeRootThread = true;
                // I'm still not sure why this is needed specially for dash and no other commands:
                // Needed for pipes
                if (isDash) {
                    params->storeRootThread = false;
                }
                bool commandOperatesOnFiles = ([commandStructure[3] isEqualToString:@"file"] ||
                                               [commandStructure[3] isEqualToString:@"directory"] ||
                                               params->isPipeOut || params->isPipeErr);
                NSString* currentPath = [NSFileManager.defaultManager currentDirectoryPath];
                commandOperatesOnFiles &= (currentPath != nil);
                if (commandOperatesOnFiles) {
                    // Send a signal to the system that we're going to change the current directory:
                    NSURL* currentURL = [NSURL fileURLWithPath:currentPath];
                    NSFileCoordinator *fileCoordinator =  [[NSFileCoordinator alloc] initWithFilePresenter:nil];
                    __block volatile pthread_t _tid = NULL;
                    __block bool entered = false;
                    NSError *coordinationError = nil;
                    [fileCoordinator coordinateWritingItemAtURL:currentURL options:0 error:&coordinationError byAccessor:^(NSURL *currentURL) {
                        entered = true;
                        currentSession->isMainThread = false;
                        params->storeMainThread = true;
                        launchError = createOwnedCommand(&_tid, params, false);
                        if (launchError) return;
                        // ios_storeThreadId(_tid);
                        if (!shouldJoin) pthread_detach(_tid); // a thread must be either joined or detached
                    }];
                    // A refused coordinated write skips the accessor. No
                    // thread can release the reserved interpreter in that case.
                    if (!entered) {
                        prepareOwnedCommand(params);
                        launchError = [coordinationError.domain isEqualToString:NSPOSIXErrorDomain] && coordinationError.code
                            ? (int)coordinationError.code : EIO;
                    }
                    if (!launchError && shouldJoin && _tid) {
                        joinCommand(_tid, dashCancellation, shellName, originalCommand);
                        dashCancellation = -1;
                    }
                    currentSession->isMainThread = true;
                } else {
                    currentSession->isMainThread = false;
                    params->storeMainThread = true;
                    volatile pthread_t _tid = NULL;
                    launchError = createOwnedCommand(&_tid, params, false);
                    if (!launchError) {
                        // ios_storeThreadId(_tid);
                        // Wait for this process to finish:
                        if (shouldJoin) {
                            joinCommand(_tid, dashCancellation, shellName, originalCommand);
                            dashCancellation = -1;
                        } else {
                            pthread_detach(_tid); // a thread must be either joined or detached
                        }
                    }
                    currentSession->isMainThread = true;
                }
            } else {
                ios_log("Starting command %{public}.*s%s, global_errno= %d\n", COMMAND_LOG_ARGS(command), currentSession->global_errno);
                // Don't send signal if not in main thread. Also, don't join threads.
                volatile pthread_t _tid_local = NULL;
                launchError = createOwnedCommand(&_tid_local, params, !asyncSpawn);
                if (!launchError && asyncSpawn) pthread_detach(_tid_local);
            }
            if (launchError) {
                if (dashCancellation == -1)
                    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &dashCancellation);
                failedPid = failOwnedCommand(params, launchError);
            }
        } else {
            fprintf(params->stderr, "%s: command not found\n", argv[0]);
            ios_log("%{public}.*s%s: command not found\n", COMMAND_LOG_ARGS(argv[0]));
            free(argv);
            // If command output was redirected to a pipe, we still need to close it.
            // (to warn the other command that it can stop waiting)
            // We still need this step because there can be multiple pipes.
            if ((params->stdout != currentSession->stdout) && !callerOwnsStream(params->stdout)) {
                fclose(params->stdout);
            }
            if ((params->stderr != currentSession->stderr) && (params->stderr != params->stdout) && !callerOwnsStream(params->stderr)) {
                fclose(params->stderr);
            }
            if ((handle != NULL) && (handle != RTLD_SELF)
                && (handle != RTLD_MAIN_ONLY)
                && (handle != RTLD_DEFAULT) && (handle != RTLD_NEXT))
                dlclose(handle);
            if (params->dashInterpreter) releaseDashInterpreter(params->numInterpreter);
            free(params); // Allocated in ios_system
            currentSession->global_errno = 127;
            ios_storePidStatus(ios_currentPid(), 127);
            ios_storeThreadId(0);
            // TODO: this should also raise an exception, for python scripts
        } // if (function)
    } else { // argc != 0
        ios_storePidStatus(ios_currentPid(), currentSession->global_errno);
        ios_storeThreadId(0);
        free(argv); // argv is otherwise freed in cleanup_function
        free(params);
    }
    ios_log("returning from ios_system, global_errno= %d\n", currentSession->global_errno);
    free(shellName);
    free(originalCommand); // releases cmd, which was a strdup of inputCommand
    if (failedPid < 0 && dashCancellation != -1) pthread_setcancelstate(dashCancellation, NULL);
    // A pipeline reader can still be waiting for its producer to run.
    if (thread_stdin && !callerOwnsStream(thread_stdin) && ftrylockfile(thread_stdin) == 0) {
        fflush(thread_stdin);
        funlockfile(thread_stdin);
    }
    fflush(thread_stdout);
    fflush(thread_stderr);
    if (failedPid >= 0) {
        ios_completeCommandThread(failedPid, (pthread_t)-1);
        pthread_setcancelstate(dashCancellation, NULL);
        return 126;
    }
    return currentSession->global_errno;
}

NSArray<NSString *> * pathNormalizeArray(NSArray<NSString *> * parts, BOOL allowAboveRoot) {
  NSMutableArray<NSString *> * res = [[NSMutableArray alloc] init];
  for (NSString * p in parts) {
    // ignore empty parts
    if (p.length == 0 || [p isEqualToString:@"."] || [p isEqualToString:@"/"]) {
      continue;
    }
    
    if ([p isEqualToString: @".."]) {
      if (res.count && ![@".." isEqualToString: [res lastObject]]) {
        [res removeLastObject];
      } else if (allowAboveRoot) {
        [res addObject: p];
      }
     } else {
      [res addObject: p];
    }
  }
  
  return res;
}

NSString * pathNormalize(NSString *path) {
  BOOL isAbsolute = [path hasPrefix:@"/"];
  BOOL trailingSlash = [path hasSuffix:@"/"];
  
  NSString * result = [pathNormalizeArray([path pathComponents], !isAbsolute) componentsJoinedByString: @"/"];
  
  if (!result.length && !isAbsolute) {
    result = @".";
  }
  
  if (result.length && trailingSlash) {
    result = [result stringByAppendingString:@"/"];
  }
  
  return [(isAbsolute ? @"/" : @"") stringByAppendingString:result];
}


NSString * pathJoin(NSString * segmentA, NSString * segmentB) {
  NSMutableString *path = [[NSMutableString alloc] init];
  NSString * a = segmentA ?: @"";
  NSString * b = segmentB ?: @"";
  
  if ([b hasPrefix:@"/"]) {
    return pathNormalize(b);
  }
  
  if (a.length) {
    [path appendString: a];
    if (b.length) {
      [path appendString:@"/"];
      [path appendString:b];
    }
  } else if (b.length) {
    [path appendString: b];
  }
  
  return pathNormalize(path);
}

//
char* ios_getPythonLibraryName(void) {
    // Ability to start multiple python3 scripts, expanded for commands that start python3 as a dynamic library.
    // (mostly vim, right now)
    // start by increasing the number of the interpreter, until we're out.
    int numInterpreter = 0;
    if ((currentPythonInterpreter < numPythonInterpreters) && (!PythonIsRunning[currentPythonInterpreter])) {
        numInterpreter = currentPythonInterpreter;
        currentPythonInterpreter++;
    } else {
        while  (numInterpreter < numPythonInterpreters) {
            if (PythonIsRunning[numInterpreter] == false) break;
            numInterpreter++;
        }
        if (numInterpreter >= numPythonInterpreters) {
            // NSLog(@"ios_getPythonLibraryName: returning NULL\n");
            return NULL;
        } else {
            currentPythonInterpreter = numInterpreter;
        }
    }
    char* libraryName = NULL;
    if ((numInterpreter >= 0) && (numInterpreter < numPythonInterpreters)) {
        PythonIsRunning[numInterpreter] = true;
        if (numInterpreter > 0) {
            libraryName = strdup("pythonA");
            libraryName[6] = 'A' + (numInterpreter - 1);
        } else {
            libraryName = strdup("Python");
        }
        ios_log("ios_getPythonLibraryName: returning %{public}s\n", libraryName);
        return libraryName;
    }
    ios_log("ios_getPythonLibraryName: returning NULL\n");
    return NULL;
}

void ios_releasePythonLibraryName(char* name) {
    ios_log("ios_releasePythonLibraryName: releasing %{public}s\n", name);
    if (strlen(name) == 6) {
        PythonIsRunning[0] = false;
    } else {
        char libNumber = name[6];
        libNumber -= 'A' - 1;
        if ((libNumber > 0) && (libNumber < MaxPythonInterpreters))
            PythonIsRunning[libNumber] = false;
    }
    free(name);
}
