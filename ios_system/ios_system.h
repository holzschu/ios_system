#include "ios_spawn.h"
//
//  ios_system.h
//  ios_system
//
//  Created by Nicolas Holzschuch on 04/12/2017.
//  Copyright © 2017 Nicolas Holzschuch. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

//! Project version number for ios_system.
FOUNDATION_EXPORT double ios_systemVersionNumber;

//! Project version string for ios_system.
FOUNDATION_EXPORT const unsigned char ios_systemVersionString[];

// Thread-local input and output streams
extern __thread FILE* thread_stdin;
extern __thread FILE* thread_stdout;
extern __thread FILE* thread_stderr;
extern __thread void* thread_context;

// rust doesn't support extern __thread vars yet
// see https://github.com/rust-lang/rust/issues/30795
// so we provide function accessors for them.
extern FILE* ios_stdin(void);
extern FILE* ios_stdout(void);
extern FILE* ios_stderr(void);
extern void* ios_context(void);

// set to true to have more commands available, more debugging information.
extern bool sideLoading;
// set to false to have the main thread run in detached mode (non blocking)
extern bool joinMainThread;

extern int ios_executable(const char* inputCmd); // does this command exist? (executable file or builtin command)
extern int ios_system(const char* inputCmd); // execute this command (executable file or builtin command)
extern FILE *ios_popen(const char *command, const char *type); // Execute this command and pipe the result
extern int ios_kill(void); // kill the current running command
extern int ios_killpid(pid_t pid, int sig); // kill the current running command
// Cancel a direct command with status 130; worker proxies retain their own status handling.
// Return ESRCH if absent. Does not deliver SIGINT handlers.
extern int ios_interruptpid(pid_t pid);
extern int chdir(const char* path);

extern int ios_isatty(int fd); // test whether a file descriptor refers to a terminal
extern pthread_t ios_getLastThreadId(void);
extern pthread_t ios_getThreadId(pid_t pid);
extern void ios_storeThreadId(pthread_t thread);
extern void ios_releaseThread(pthread_t thread);
extern void ios_releaseThreadId(pid_t pid);
extern pid_t ios_currentPid(void);
// The command running on the calling thread, or -1 outside a command.
extern pid_t ios_commandPid(void);
extern int ios_getCommandStatus(void);
extern const char* ios_progname(void);
extern char * ios_getenv(const char *name);
extern int ios_setenv(const char* variableName, const char* value, int overwrite);
int ios_unsetenv(const char* variableName);
extern char** environmentVariables(pid_t pid);
// Borrow the ordinary command environment until mutation or exit.
// Unregistered callers and worker tokens use the current PID as before.
extern char **ios_commandEnvironment(void);
extern NSArray* environmentAsArray(void);
extern void storeEnvironment(char* envp[]);
extern pid_t ios_fork(void);
extern void ios_waitpid(pid_t pid);
extern pid_t ios_full_waitpid(pid_t pid, int *stat_loc, int options);
extern NSString *ios_getLogicalPWD(const void* sessionId);
void ios_setWindowSize(int width, int height, const void* sessionId);
// Returns 0, EINVAL for a null argument, or ENOENT for an unknown session.
// Leaves outputs unchanged on error. The caller must keep the session alive.
int ios_getWindowSize(int *columns, int *rows, const void* sessionId);

extern NSString* commandsAsString(void);
extern NSArray* commandsAsArray(void);      // set of all commands, in an NSArray
extern NSArray* aliasesAsArray(void);       // set of all aliases defined, in an NSArray
extern NSString* aliasedCommand(NSString* command); // if the command is aliased, return the command it points to
extern NSString* getoptString(NSString* command);
extern NSString* operatesOn(NSString* command);
extern void initializeEnvironment(void);
extern int ios_setMiniRoot(NSString*);  // restricts operations to a certain hierarchy
extern int ios_setMiniRootURL(NSURL*);  // restricts operations to a certain hierarchy
extern int ios_setAllowedPaths(NSArray<NSString *> *paths);  // restricts operations to a certain hierarchy
extern void ios_setBookmarkDictionaryName(NSString*);  // name of the dictionary in user preferences, holding the bookmarks.
extern void ios_switchSession(const void* sessionid);
extern void ios_closeSession(const void* sessionid);
extern void ios_setStreams(FILE* _stdin, FILE* _stdout, FILE* _stderr);
// Register exact caller-owned FILEs before dispatch. Returns 0 or a POSIX error;
// registration must point to NULL. The caller retains ownership of the FILEs.
int ashell_register_owned_streams(FILE *input, FILE *output, FILE *error, void **registration);
// Register borrowed command input separately from the tree cancellation owner.
// Wait/unregister with the existing owned-stream functions before closing input.
int ashell_register_command_input(FILE *input, void **registration);
// Call after ios_waitpid or a joined ios_system call, with no further dispatch
// using the registration. Waits through final command cleanup; cancellation-safe.
void ashell_wait_owned_streams(void *registration);
// Cancel only this registration's command tree, including redirected descendants.
// Cooperative at pthread cancellation points; sticky until unregistering.
// Returns 0 or a POSIX error. Wait for cleanup before closing caller-owned FILEs.
int ashell_cancel_owned_streams(void *registration);
// Waits, removes the registration and sets it to NULL; does not close the FILEs.
// Serialize wait/unregister with other operations on the same registration.
void ashell_unregister_owned_streams(void **registration);
extern void ios_settty(FILE* _tty);
extern void ios_setCommandTTY(FILE* tty);
extern int ios_getCommandTTY(void);
// Borrow both streams until the caller clears the registration before closing them.
extern void ios_setSplitCommandTTY(FILE* input, FILE* output);
extern int ios_getSplitCommandTTYInput(void);
// Preserve the UI terminal default; native jobs opt into actual descriptor checks.
extern void ios_useNativeTTY(bool enabled);
extern int ios_getstdin(void);
extern int ios_gettty(void);
extern int ios_activePager(void);
extern void ios_setContext(const void *context);
extern const void* ios_getContext(void);
extern void ios_setDirectoryURL(NSURL* workingDirectoryURL);
extern void newPreviousDirectory(void);
extern void makeGlobal(void);
extern void makeLocal(void);
extern void replaceCommand(NSString* commandName, NSString* functionName, bool allOccurences);
extern NSError* addCommandList(NSString* fileLocation);
extern NSArray* backgroundCommandList;
extern int numPythonInterpreters;
extern int numPerlInterpreters;
extern int numTeXInterpreters;
extern int cd_main(int argc, char** argv);
extern const char* ios_getBookmarkedVersion(const char* p);
extern void ios_stopInteractive(void);
extern void ios_startInteractive(void);
extern int ios_storeInteractive(void);
extern void finishedPreparingWebAssemblyCommand(void);
extern int webAssemblyCommandOrder(void);
