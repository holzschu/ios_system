//
//  libc_replacement.c
//  ios_system
//
//  Created by Nicolas Holzschuch on 30/04/2018.
//  Copyright © 2018 Nicolas Holzschuch. All rights reserved.
//
#include <stdlib.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <wchar.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <sys/wait.h>
#include <sys/param.h>
#include <stdatomic.h>
#include <dlfcn.h>  // for dlopen()/dlsym()/dlclose()
#include <os/log.h>

#include "ios_error.h"
#include "ios_spawn.h"
#include "ios_pid_slots.h"
#undef write
#undef fwrite
#undef puts
#undef fputs
#undef fputc
#undef putw
#undef putp
#undef fflush
#undef getenv
#undef setenv
#undef unsetenv

// in order to run webAssembly commands sequentially, we first stack them, then run them in command line order:
// At this point, this could just be a mutex.

_Atomic int preparingWebAssemblyCommands = 0;
_Atomic int orderOfWebAssemblyCommands = 0;
__thread int currentWebAssemblyCommandOrder = 0;
int startedPreparingWebAssemblyCommand(void) {
    preparingWebAssemblyCommands += 1;
    return atomic_fetch_add(&orderOfWebAssemblyCommands, 1) + 1;
}

int webAssemblyCommandOrder(void) {
    return currentWebAssemblyCommandOrder;
}

void finishedPreparingWebAssemblyCommand(void) {
    if (preparingWebAssemblyCommands > 0)
        preparingWebAssemblyCommands -= 1;
}

static void executeWebAssemblyCommandsInOrder(void) {
    static _Atomic(void (*)(void)) cachedFunction = NULL;
    void (*function)(void) = atomic_load(&cachedFunction);
    if (function == NULL) {
        function = dlsym(RTLD_MAIN_ONLY, "executeWebAssemblyCommands");
    }
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, "executeWebAssemblyCommands");
    }
    atomic_store(&cachedFunction, function);
    if (function != NULL) {
        while (preparingWebAssemblyCommands > 0) {
            // Empty loops create problems in Release mode.
            if (thread_stdout != NULL) { fflush(thread_stdout); }
            if (thread_stderr != NULL) { fflush(thread_stderr); }
        }
        function();
    }
    orderOfWebAssemblyCommands = 0;
}


int printf (const char *format, ...) {
    va_list arg;
    int done;
    
    va_start (arg, format);
    done = vfprintf (thread_stdout, format, arg);
    va_end (arg);
    
    return done;
}

// #define debugPrint
int fprintf(FILE * restrict stream, const char * restrict format, ...) {
    va_list arg;
    int done;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (thread_stdout == NULL) thread_stdout = stdout;

    va_start (arg, format);
    if (fileno(stream) == STDOUT_FILENO) done = vfprintf (thread_stdout, format, arg);
#ifndef debugPrint
    else if (fileno(stream) == STDERR_FILENO) done = vfprintf (thread_stderr, format, arg);
#else
    // iOS, debug:
    else if ((fileno(stream) == STDERR_FILENO) || (fileno(stream) == fileno(thread_stderr))) done = vfprintf (stderr, format, arg);
#endif
    else done = vfprintf (stream, format, arg);
    va_end (arg);
    
    return done;
}
int scanf (const char *format, ...) {
    int             count;
    va_list ap;
    
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stdin == NULL) thread_stdin = stdin;

    fflush(thread_stdout);
    fflush(thread_stderr);
    va_start (ap, format);
    count = vfscanf (thread_stdin, format, ap);
    va_end (ap);
    return (count);
}
int ios_fflush(FILE *stream) {
    if (stream == NULL) return 0;
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;

    if (fileno(stream) == STDOUT_FILENO) return fflush(thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return fflush(thread_stderr);
    return fflush(stream);
}
ssize_t ios_write(int fildes, const void *buf, size_t nbyte) {
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fildes == STDOUT_FILENO) return write(fileno(thread_stdout), buf, nbyte);
    if (fildes == STDERR_FILENO) return write(fileno(thread_stderr), buf, nbyte);
    return write(fildes, buf, nbyte);
}
size_t ios_fwrite(const void *restrict ptr, size_t size, size_t nitems, FILE *restrict stream) {
#ifdef debugPrint
    return fwrite(ptr, size, nitems, stderr);
#endif
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fileno(stream) == STDOUT_FILENO) return fwrite(ptr, size, nitems, thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return fwrite(ptr, size, nitems, thread_stderr);
    return fwrite(ptr, size, nitems, stream);
}
int ios_puts(const char *s) {
    if (thread_stdout == NULL) thread_stdout = stdout;
    // puts adds a newline at the end.
    int returnValue = fputs(s, thread_stdout);
    fputc('\n', thread_stdout);
    return returnValue;
}
int ios_fputs(const char* s, FILE *stream) {
#ifdef debugPrint
    return fputs(s, stderr);
#endif
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fileno(stream) == STDOUT_FILENO) return fputs(s, thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return fputs(s, thread_stderr);
    return fputs(s, stream);
}
int ios_fputc(int c, FILE *stream) {
#ifdef debugPrint
    return fputc(c, stderr);
#endif
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fileno(stream) == STDOUT_FILENO) return fputc(c, thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return fputc(c, thread_stderr);
    return fputc(c, stream);
}

#include <assert.h>

int ios_putw(int w, FILE *stream) {
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fileno(stream) == STDOUT_FILENO) return putw(w, thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return putw(w, thread_stderr);
    return putw(w, stream);
}

// Fake process IDs to go with fake forking:
// You will still need to edit your code to make sure you go through both branches.
static _Atomic(pthread_t) thread_ids[IOS_PID_SLOTS];
static _Atomic int command_status[IOS_PID_SLOTS];
// A completed strict worker still owns its slot until ios_wait4 reaps it.
static _Atomic bool reservedWorkerPid[IOS_PID_SLOTS];
static pthread_mutex_t thread_completion_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t thread_completed = PTHREAD_COND_INITIALIZER;

static void notify_thread_completion(void) {
    pthread_mutex_lock(&thread_completion_mutex);
    pthread_cond_broadcast(&thread_completed);
    pthread_mutex_unlock(&thread_completion_mutex);
}
// A session can have several children; its last status does not identify a PID.
void ios_storePidStatus(pid_t pid, int status) {
    if (pid > 0 && pid < IOS_PID_SLOTS)
        atomic_store(&command_status[pid], status & 0xff);
}

void ios_storeCommandStatus(int status) {
    pthread_t thread = pthread_self();
    for (int pid = 1; pid < IOS_PID_SLOTS; pid++) {
        if (atomic_load(&thread_ids[pid]) == thread) {
            ios_storePidStatus(pid, status);
            return;
        }
    }
}

int ios_pidStatus(pid_t pid) {
    return pid > 0 && pid < IOS_PID_SLOTS ? atomic_load(&command_status[pid]) : -1;
}

static int wait_status(pid_t pid) {
    return pid > 0 && pid < IOS_PID_SLOTS ?
        atomic_load(&command_status[pid]) : ios_getCommandStatus();
}

static int numVariablesSet[IOS_FIRST_WORKER_PID];
static char** environment[IOS_FIRST_WORKER_PID];
static char** copyEnvironment[IOS_FIRST_WORKER_PID];
static char previousDirectory[IOS_FIRST_WORKER_PID][MAXPATHLEN];
static _Atomic(pid_t) previousPid[IOS_FIRST_WORKER_PID];

static int pid_overflow = 0;
static _Atomic(pid_t) current_pid = 0;
static _Atomic(pthread_t) ordinaryReservationOwner;
// We need to lock current_pid during operations
pthread_mutex_t pid_mtx = PTHREAD_MUTEX_INITIALIZER;
// Number of commands that are ending. Callers that change the directory or take a pid wait until it is zero.
static _Atomic(int) cleanup_counter = 0;
static pthread_mutex_t cleanup_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cleanup_idle = PTHREAD_COND_INITIALIZER;
static pid_t last_allocated_pid = 0;

void ios_cleanupBegin(void) {
    pthread_mutex_lock(&cleanup_mutex);
    cleanup_counter++;
    pthread_mutex_unlock(&cleanup_mutex);
}

void ios_cleanupEnd(void) {
    pthread_mutex_lock(&cleanup_mutex);
    if (--cleanup_counter == 0) pthread_cond_broadcast(&cleanup_idle);
    pthread_mutex_unlock(&cleanup_mutex);
}

void ios_cleanupWait(void) {
    // pthread_cond_wait is a cancellation point and returns with cleanup_mutex held: a cancelled command would run
    // cleanup_function, whose ios_cleanupBegin locks cleanup_mutex again and never returns. The spin it replaces
    // was not a cancellation point; the cancel now arrives at the next one after the wait.
    int cancellation;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    pthread_mutex_lock(&cleanup_mutex);
    while (cleanup_counter > 0) pthread_cond_wait(&cleanup_idle, &cleanup_mutex);
    pthread_mutex_unlock(&cleanup_mutex);
    pthread_setcancelstate(cancellation, NULL);
}


// A new ordinary reservation can need the interpreter held by a pending
// exec. Wake that exec as soon as the PID changes, even before registration
// releases pid_mtx. An unrelated worker reservation only delays the exec.
static void unlockCleanupMutex(void *unused) {
    (void)unused;
    pthread_mutex_unlock(&cleanup_mutex);
}

bool ios_lockExecPid(pid_t pid) {
    bool acquired = false;
    pthread_mutex_lock(&cleanup_mutex);
    pthread_cleanup_push(unlockCleanupMutex, NULL);
    while (current_pid == pid) {
        if (!cleanup_counter && pthread_mutex_trylock(&pid_mtx) == 0) {
            acquired = true;
            break;
        }
        pthread_cond_wait(&cleanup_idle, &cleanup_mutex);
    }
    pthread_cleanup_pop(1);
    return acquired;
}

void ios_unlockPid(void) {
    pthread_mutex_lock(&cleanup_mutex);
    pthread_mutex_unlock(&pid_mtx);
    pthread_cond_broadcast(&cleanup_idle);
    pthread_mutex_unlock(&cleanup_mutex);
}

void makeGlobal(void) {
    copyEnvironment[current_pid] = environment[current_pid];
    environment[current_pid] = NULL; // makes it really global
}
void makeLocal(void) {
    environment[current_pid] = copyEnvironment[current_pid];
    copyEnvironment[current_pid] = NULL;
}

inline pthread_t ios_getThreadId(pid_t pid) {
    // return ios_getLastThreadId(); // previous behaviour
    if (pid < 0 || pid >= IOS_PID_SLOTS) { return -1; }
    return thread_ids[pid];
}

void newPreviousDirectory(void) {
    // Called when a command calls "cd". Actually changes the directory for that command.
    getwd(previousDirectory[current_pid]);
}

static bool pidSlotAvailable(pid_t pid) {
    return atomic_load(&thread_ids[pid]) == 0 && !atomic_load(&reservedWorkerPid[pid]);
}

// Called with thread_completion_mutex held: is there a pid that no command uses?
static int pidSlotIsFree(void) {
    for (int p = 1; p < IOS_FIRST_WORKER_PID; p++)
        if (pidSlotAvailable(p)) return 1;
    return 0;
}

void ios_dropWorkerPid(pid_t pid) {
    atomic_store(&reservedWorkerPid[pid], false);
}

// The caller holds pid_mtx. Workers get a slot, not a host thread's cwd or environment.
void storeEnvironment(char* envp[]);
extern void ios_resetPidWorkerState(pid_t pid);
static pid_t claimPidSlot(pid_t pid, bool worker) {
    if (!worker) last_allocated_pid = pid;
    reservedWorkerPid[pid] = worker;
    command_status[pid] = 130; // Cancellation before a recorded exit.
    ios_resetPidWorkerState(pid);
    thread_ids[pid] = -1; // Not yet started
    if (worker) {
        ios_unlockPid();
    } else {
        // Link the new slot before a retiring predecessor can unlink itself.
        pthread_mutex_lock(&cleanup_mutex);
        pid_t parent = current_pid;
        previousPid[pid] = parent;
        current_pid = pid;
        pthread_cond_broadcast(&cleanup_idle);
        pthread_mutex_unlock(&cleanup_mutex);
        char **currentEnvironment = environmentVariables(parent);
        numVariablesSet[pid] = 0;
        environment[pid] = NULL;
        storeEnvironment(currentEnvironment);
        getwd(previousDirectory[pid]);
        atomic_store(&ordinaryReservationOwner, pthread_self());
        // Ordinary command registration releases pid_mtx.
    }
    return pid;
}

static pid_t ios_nextAvailablePid(bool worker) {
    if (!worker) ios_cleanupWait(); // Don't start an ordinary command while another is ending.
    pthread_mutex_lock(&pid_mtx);
    if (worker) {
        for (pid_t pid = IOS_FIRST_WORKER_PID; pid < IOS_PID_SLOTS; pid++)
            if (pidSlotAvailable(pid)) return claimPidSlot(pid, true);
        ios_unlockPid();
        errno = EAGAIN;
        return -1;
    }
    // We do not recycle ordinary process ids too quickly to avoid collisions.
    if (!pid_overflow && last_allocated_pid < IOS_FIRST_WORKER_PID - 1 &&
        pidSlotAvailable(last_allocated_pid + 1))
        return claimPidSlot(last_allocated_pid + 1, false);

    pid_overflow = 1;
    for (;;) {
        for (int scanned = 0; scanned < IOS_FIRST_WORKER_PID - 1; scanned++) {
            pid_t candidate = last_allocated_pid == IOS_FIRST_WORKER_PID - 1 ? 1 : last_allocated_pid + 1;
            last_allocated_pid = candidate;
            if (pidSlotAvailable(candidate)) return claimPidSlot(candidate, false);
        }
        ios_unlockPid();
        // Keep pid_mtx released so ending commands can free their slots.
        int cancellation;
        pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
        pthread_mutex_lock(&thread_completion_mutex);
        while (!pidSlotIsFree())
            pthread_cond_wait(&thread_completed, &thread_completion_mutex);
        pthread_mutex_unlock(&thread_completion_mutex);
        pthread_setcancelstate(cancellation, NULL);
        pthread_mutex_lock(&pid_mtx);
    }
}

// Strict proxies do not participate in ordinary command registration or cwd restoration.
void ios_storeWorkerThread(pid_t pid, pthread_t thread) {
    atomic_store(&thread_ids[pid], thread);
    if (!thread) notify_thread_completion();
}

// Commands can finish out of order. Unlink a retiring slot before publishing
// completion so a later exit cannot restore a dead or recycled PID. The
// launcher may already hold pid_mtx while it waits for this command to exit.
static void ios_restoreParentPid(pid_t pid) {
    if (pid <= 0 || pid >= IOS_FIRST_WORKER_PID) return;
    pthread_mutex_lock(&cleanup_mutex);
    pid_t head = current_pid;
    if (head == pid) {
        current_pid = previousPid[pid];
    } else {
        for (pid_t p = head; p != 0; p = previousPid[p]) {
            if (previousPid[p] == pid) {
                previousPid[p] = previousPid[pid];
                break;
            }
        }
    }
    pthread_mutex_unlock(&cleanup_mutex);
}

void ios_storeThreadIdForPid(pid_t pid, pthread_t thread) {
    // To avoid issues when a command starts a command without forking,
    // we only store thread IDs for the first thread of the "process".
    // fprintf(stderr, "Unlocking pid %d, storing thread %x current value: %x\n", pid, thread,  thread_ids[pid]);
    if (thread_ids[pid] == -1) {
        // A rejected launch has no command thread to restore its parent PID.
        if (!thread && pid > 0 && pid < IOS_FIRST_WORKER_PID) ios_restoreParentPid(pid);
        thread_ids[pid] = thread;
        if (pid > 0 && pid < IOS_FIRST_WORKER_PID) atomic_store(&ordinaryReservationOwner, NULL);
        if (!thread) notify_thread_completion();
    }
    ios_unlockPid();
}

pid_t ios_callerReservedPid(void) {
    pthread_t owner = atomic_load(&ordinaryReservationOwner);
    // Only the reservation owner may read current_pid here: it still owns pid_mtx.
    if (!owner || !pthread_equal(owner, pthread_self())) return -1;
    return current_pid > 0 && current_pid < IOS_FIRST_WORKER_PID && thread_ids[current_pid] == (pthread_t)-1
        ? current_pid : -1;
}

// A failed launch still owns its reserved slot until diagnostics and
// cleanup finish. Drop the admission lock now so cleanup can proceed.
__attribute__((visibility("hidden")))
pid_t ios_releaseFailedReservation(void) {
    pid_t pid = ios_callerReservedPid();
    if (pid < 0) return -1;
    ios_storePidStatus(pid, 126);
    ios_restoreParentPid(pid);
    atomic_store(&ordinaryReservationOwner, NULL);
    ios_unlockPid();
    return pid;
}

inline void ios_storeThreadId(pthread_t thread) {
    ios_storeThreadIdForPid(current_pid, thread);
}


char* libc_getenv(const char* variableName) {
    if (environment[current_pid] != NULL) {
        if (variableName == NULL) { return NULL; }
        // fprintf(stderr, "libc_getenv: %s\n", variableName); fflush(stderr);
        char** envp = environment[current_pid];
        unsigned long varNameLen = strlen(variableName);
        if (varNameLen == 0) { return NULL; }
        for (int i = 0; i < numVariablesSet[current_pid]; i++) {
            if (envp[i] == NULL) { continue; }
            if (strlen(envp[i]) < varNameLen) { continue; }
            if (strncmp(variableName, envp[i], varNameLen) == 0) {
                if (strlen(envp[i]) > varNameLen) {
                    if (envp[i][varNameLen] == '=') {
                        return envp[i] + varNameLen + 1;
                    }
                }
            }
            /*
            char* position = strchr(envp[i],'=');
            if (strncmp(variableName, envp[i], position - envp[i]) == 0) {
                char* value = position + 1;
                return value;
            }
             */
        }
        return NULL;
    } else {
        return getenv(variableName);
    }
}

extern void set_session_errno(int n);
int ios_setenv_pid(const char* variableName, const char* value, int overwrite, int pid) {
    if (environment[pid] != NULL) {
        if (variableName == NULL) {
            set_session_errno(EINVAL);
            return -1;
        }
        if (strlen(variableName) == 0) {
            set_session_errno(EINVAL);
            return -1;
        }
        char* position = strchr(variableName,'=');
        if (position != NULL) {
            set_session_errno(EINVAL);
            return -1;
        }
        char** envp = environment[pid];
        unsigned long varNameLen = strlen(variableName);
        for (int i = 0; i < numVariablesSet[pid]; i++) {
            if (envp[i] == NULL) { continue; }
            if (strncmp(variableName, envp[i], varNameLen) == 0) {
                if (strlen(envp[i]) > varNameLen) {
                    if (envp[i][varNameLen] == '=') {
                        // This variable is defined in the current environment:
                        if (overwrite == 0) { return 0; }
                        envp[i] = realloc(envp[i], strlen(variableName) + strlen(value) + 2);
                        sprintf(envp[i], "%s=%s", variableName, value);
                        return 0;
                    }
                }
            }
        }
        // Not found so far, add it to the list:
        int pos = numVariablesSet[pid];
        environment[pid] = realloc(envp, (numVariablesSet[pid] + 2) * sizeof(char*));
        environment[pid][pos] = malloc(strlen(variableName) + strlen(value) + 2);
        environment[pid][pos + 1] = NULL;
        sprintf(environment[pid][pos], "%s=%s", variableName, value);
        numVariablesSet[pid] += 1;
        return 0;
    } else {
        return setenv(variableName, value, overwrite);
    }
}

int ios_setenv_parent(const char* variableName, const char* value, int overwrite) {
    return ios_setenv_pid(variableName, value, overwrite, previousPid[current_pid]);
}

int ios_setenv(const char* variableName, const char* value, int overwrite) {
    return ios_setenv_pid(variableName, value, overwrite, current_pid);
}

int ios_putenv(char* string) {
    if (environment[current_pid] != NULL) {
        unsigned length;
        char     *temp;

        /*  Find the length of the "NAME="  */
        temp = strchr(string,'=');
        if ( temp == 0 ) {
            set_session_errno(EINVAL);
            return( -1 );
        }
        length = (unsigned) (temp - string + 1);

        /*  Scan through the environment looking for "NAME="  */
        char** envp = environment[current_pid];

        for (int i = 0; i < numVariablesSet[current_pid]; i++) {
            if (envp[i] == NULL) { continue; }
            if ( strncmp( string, envp[i], length ) == 0 ) {
                // Found it. Copy in place.
                envp[i] = realloc(envp[i], strlen(string) + 1);
                memcpy(envp[i], string, strlen(string) + 1);
                return 0;
            }
        }
        // Not found so far, add it to the list:
        int pos = numVariablesSet[current_pid];
        environment[current_pid] = realloc(envp, (numVariablesSet[current_pid] + 2) * sizeof(char*));
        environment[current_pid][pos] = malloc(strlen(string) + 1);
        environment[current_pid][pos + 1] = NULL;
        memcpy(environment[current_pid][pos], string, strlen(string) + 1);
        numVariablesSet[current_pid] += 1;
        return 0;
    } else {
        return putenv(string);
    }
}

int ios_unsetenv_pid(const char* variableName, int pid) {
    // Someone calls unsetenv once the process has been terminated.
    // Best thing to do is erase the environment and return
    if (environment[pid] != NULL) {
        if (variableName == NULL) {
            set_session_errno(EINVAL);
            return -1;
        }
        if (strlen(variableName) == 0) {
            set_session_errno(EINVAL);
            return -1;
        }
        char* position = strchr(variableName,'=');
        if (position != NULL) {
            set_session_errno(EINVAL);
            return -1;
        }
        char** envp = environment[pid];
        unsigned long varNameLen = strlen(variableName);
        for (int i = 0; i < numVariablesSet[pid]; i++) {
            if (envp[i] == NULL) { continue; }
            if (strncmp(variableName, envp[i], varNameLen) == 0) {
                if (strlen(envp[i]) > varNameLen) {
                    if (envp[i][varNameLen] == '=') {
                        // This variable is defined in the current environment:
                        free(envp[i]);
                        envp[i] = NULL;
                        if (i < numVariablesSet[pid] - 1) {
                            for (int j = i; j < numVariablesSet[pid] - 1; j++) {
                                envp[j] = envp[j+1];
                            }
                            envp[numVariablesSet[pid] - 1] = NULL;
                        }
                        numVariablesSet[pid] -= 1;
                        environment[pid] = realloc(envp, (numVariablesSet[pid] + 1) * sizeof(char*));
                        return 0;
                    }
                }
            }
        }
        /*
         for (int i = 0; i < numVariablesSet[pid]; i++) {
         char* position = strstr(envp[i],"=");
         if (strncmp(variableName, envp[i], position - envp[i]) == 0) {
         }
         } */
        // Not found:
        return 0;
    } else {
        return unsetenv(variableName);
    }
}

int ios_unsetenv_parent(const char* variableName) {
    return ios_unsetenv_pid(variableName, previousPid[current_pid]);
}

int ios_unsetenv(const char* variableName) {
    return ios_unsetenv_pid(variableName, current_pid);
}


// store environment variables (called from execve)
// Copy the entire environment:
extern char** environ;
void resetEnvironment(pid_t pid);
void storeEnvironment(char* envp[]) {
    if (environment[current_pid] != NULL) {
        // We already allocated one environment. Let's clean it:
        resetEnvironment(current_pid);
    }
    int i = 0;
    while (envp[i] != NULL) {
        i++;
    }
    numVariablesSet[current_pid] = i;
    environment[current_pid] = malloc((numVariablesSet[current_pid] + 1) * sizeof(char*));
    for (int i = 0; i < numVariablesSet[current_pid]; i++) {
        if (envp[i] != NULL)
            environment[current_pid][i] = strdup(envp[i]);
        else
            environment[current_pid][i] = NULL;
    }
    // Keep NULL-termination:
    environment[current_pid][numVariablesSet[current_pid]] = NULL;
}

// when the command is terminated, release the environment variables that were added.
void resetEnvironment(pid_t pid) {
    if (environment[pid] != NULL) {
        // Free the variables allocated:
        for (int i = 0; i < numVariablesSet[pid]; i++) {
            if (environment[pid][i] == NULL) { continue; }
            free(environment[pid][i]);
            environment[pid][i] = NULL;
        }
        free(environment[pid]);
        environment[pid] = NULL;
        numVariablesSet[pid] = 0;
    }
}

// The registered worker owns the running PID and holds pid_mtx. The incoming
// vector was copied at admission, so committing cannot run out of memory.
void ios_adoptExecEnvironment(pid_t pid, char **variables, int count) {
    resetEnvironment(pid);
    environment[pid] = variables;
    numVariablesSet[pid] = count;
}

// Used by "env -i": clear all environment variables, but don't clear the environment itself
void clearEnvironment(pid_t pid) {
    if (environment[pid] != NULL) {
        // Free the variables allocated:
        for (int i = 0; i < numVariablesSet[pid]; i++) {
            if (environment[pid][i] == NULL) { continue; }
            free(environment[pid][i]);
            environment[pid][i] = NULL;
        }
        numVariablesSet[pid] = 0;
    }
}


char** environmentVariables(pid_t pid) {
    if (environment[pid] != NULL) {
        return environment[pid];
    } else {
        return environ;
    }
}

extern int chdir_nolock(const char* path); // defined in ios_system.m
// Keep the PID occupied while the command withdraws its session handles.
__attribute__((visibility("hidden")))
pid_t ios_restoreCommandThread(pthread_t thread, bool background) {
    if (!thread) return -1;
    for (pid_t pid = 0; pid < IOS_FIRST_WORKER_PID; pid++) {
        if (thread_ids[pid] != thread) continue;
        if (!background) chdir_nolock(previousDirectory[pid]);
        ios_restoreParentPid(pid);
        return pid;
    }
    return -1;
}

__attribute__((visibility("hidden")))
void ios_completeCommandThread(pid_t pid, pthread_t thread) {
    if (pid >= 0 && atomic_compare_exchange_strong(&thread_ids[pid], &thread, NULL))
        notify_thread_completion();
}

void ios_releaseThread(pthread_t thread) {
    ios_completeCommandThread(ios_restoreCommandThread(thread, false), thread);
}

void ios_releaseBackgroundThread(pthread_t thread) {
    ios_completeCommandThread(ios_restoreCommandThread(thread, true), thread);
}

void ios_releaseBackgroundThreadId(pid_t pid) {
    if (pid < 0 || pid >= IOS_FIRST_WORKER_PID) return;
    if (thread_ids[pid] != 0) {
        ios_restoreParentPid(pid);
        thread_ids[pid] = 0;
        notify_thread_completion();
    }
}

void ios_releaseThreadId(pid_t pid) {
    if (pid < 0 || pid >= IOS_FIRST_WORKER_PID) return;
    // Don't reset the environment; sometimes, commands try to change the environment while it is being erased.
    // resetEnvironment(pid);
    if (thread_ids[pid] != 0) {
        // fprintf(stderr, "Locking for pid %d in ios_releaseThreadId\n", pid);
        // fprintf(stderr, "Reset current directory to %s because process %d terminates\n", previousDirectory[pid], pid);
        chdir_nolock(previousDirectory[pid]);
        ios_restoreParentPid(pid);
        thread_ids[pid] = 0;
        notify_thread_completion();
        // fprintf(stderr, "Unlocking for pid %d in ios_releaseThreadId\n", pid);
    } else {
        // fprintf(stderr, "ios_releaseThreadId: pid %d was already terminated.\n", pid);
    }
}

pid_t ios_currentPid(void) {
    return current_pid;
}

// Note to self: do not redefine getpid() unless you have a way to make it consistent even when a "process" starts a new thread.
// 0MQ and asyncio rely on this.
pid_t fork(void) { return ios_nextAvailablePid(false); } // increases current_pid by 1.
pid_t ios_fork(void) { return ios_nextAvailablePid(false); } // increases current_pid by 1.
pid_t vfork(void) { return ios_nextAvailablePid(false); }
pid_t ios_reserveWorkerPid(void) { return ios_nextAvailablePid(true); }

static void unlockThreadCompletion(void *unused) {
    (void)unused;
    pthread_mutex_unlock(&thread_completion_mutex);
}

void ios_waitForThreadCompletion(pid_t pid) {
    // ios_system detaches command threads, so pthread_join cannot wait for them.
    // Include the allocated-but-not-started (-1) state and recheck under the
    // notification mutex to avoid losing an exit between the check and wait.
    pthread_mutex_lock(&thread_completion_mutex);
    pthread_cleanup_push(unlockThreadCompletion, NULL);
    while (atomic_load(&thread_ids[pid]) != 0)
        pthread_cond_wait(&thread_completed, &thread_completion_mutex);
    pthread_cleanup_pop(1);
}

// simple replacement of waitpid for swift programs
// We use "optnone" to prevent optimization, otherwise the while loops never end.
__attribute__ ((optnone)) void ios_waitpid(pid_t pid) {
    
    executeWebAssemblyCommandsInOrder();
    
    pthread_t threadToWaitFor;
    // Old system: no explicit pid, just store last thread Id.
    if ((pid == -1) || (pid == 0)) {
        threadToWaitFor = ios_getLastThreadId();
        while (threadToWaitFor != 0) {
            threadToWaitFor = ios_getLastThreadId();
        }
        return;
    }
    // New system: thread Id is store with pid:
    if (pid < 0 || pid >= IOS_PID_SLOTS) return;
    ios_waitForThreadCompletion(pid);
    // fprintf(stderr, "Returning from ios_waitpid for %d \n", pid);
    return;
}

pid_t waitpid(pid_t pid, int *stat_loc, int options) {
    return ios_full_waitpid(pid, stat_loc, options);
}

// The previous function is designed to override the standard version of waitpid.
// With Python 3.13, it doesn't work and the standard version is called instead.
// When that happens, we explicitly call this function (a copy of the previous one).
// Also useful in Swift calls
__attribute__ ((optnone)) pid_t ios_full_waitpid(pid_t pid, int *stat_loc, int options) {
    if (pid >= IOS_FIRST_WORKER_PID && pid < IOS_PID_SLOTS) {
        // The worker reports termination only, not job-control state changes.
        // Keep accepting these waitpid options without claiming stop/continue support.
        return ios_wait4(pid, stat_loc, options & ~(WUNTRACED | WCONTINUED), NULL, NULL);
    }
    // pthread_join won't work,  because the thread might have been detached.
    // (and you can't re-join a detached thread).
    // -1 = the call waits for any child process (not good yet)
    //  0 = the call waits for any child process in the process group of the caller
    
    if (options && WNOHANG) {
        executeWebAssemblyCommandsInOrder(); // start executing webAssembly commands
        // WNOHANG: just check that the process is still running:
        pthread_t threadToWaitFor;
        if ((pid == -1) || (pid == 0)) threadToWaitFor = ios_getLastThreadId();
        else threadToWaitFor = ios_getThreadId(pid);
        if (threadToWaitFor != 0) // the process is still running
            return 0;
        else {
            if (stat_loc) *stat_loc = W_EXITCODE(wait_status(pid), 0);
            fflush(thread_stdout);
            fflush(thread_stderr);
            return pid; // was "-1". See man page and https://github.com/holzschu/ios_system/issues/89
        }
    } else {
        // Wait until the process is terminated:
        ios_waitpid(pid);
        if (stat_loc) *stat_loc = W_EXITCODE(wait_status(pid), 0);
        return pid;
    }
}



//
void vwarn(const char *fmt, va_list args)
{
    if (thread_stderr == NULL) thread_stderr = stderr;
    fputs(ios_progname(), thread_stderr);
    if (fmt != NULL)
    {
        fputs(": ", thread_stderr);
        vfprintf(thread_stderr, fmt, args);
    }
    fputs(": ", thread_stderr);
    fputs(strerror(errno), thread_stderr);
    putc('\n', thread_stderr);
}

void vwarnx(const char *fmt, va_list args)
{
    if (thread_stderr == NULL) thread_stderr = stderr;
    fputs(ios_progname(), thread_stderr);
    fputs(": ", thread_stderr);
    if (fmt != NULL)
        vfprintf(thread_stderr, fmt, args);
    putc('\n', thread_stderr);
}
// void err(int eval, const char *fmt, ...);
void err(int eval, const char *fmt, ...) {
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        vwarn(fmt, argptr);
        va_end(argptr);
    }
    ios_exit(eval);
}
// void errc(int eval, int errorcode, const char *fmt, ...);
void errc(int eval, int errorcode, const char *fmt, ...) {
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        fputs(ios_progname(), thread_stderr);
        fputs(": ", thread_stderr);
        vfprintf(thread_stderr, fmt, argptr);
        fputs(": ", thread_stderr);
        fputs(strerror(errorcode), thread_stderr);
        putc('\n', thread_stderr);
        va_end(argptr);
    }
    ios_exit(eval);
}
//     void errx(int eval, const char *fmt, ...);
void errx(int eval, const char *fmt, ...) {
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        vwarnx(fmt, argptr);
        va_end(argptr);
    }
    ios_exit(eval);
}
//   void warn(const char *fmt, ...);
void warn(const char *fmt, ...) {
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        vwarn(fmt, argptr);
        va_end(argptr);
    }
}
//   void warnx(const char *fmt, ...);
void warnx(const char *fmt, ...) {
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        vwarnx(fmt, argptr);
        va_end(argptr);
    }
}
// void warnc(int code, const char *fmt, ...);
void warnc(int code, const char *fmt, ...) {
    if (thread_stderr == NULL) thread_stderr = stderr;
    fputs(ios_progname(), thread_stderr);
    if (fmt != NULL)
    {
        va_list argptr;
        va_start(argptr, fmt);
        fputs(": ", thread_stderr);
        vfprintf(thread_stderr, fmt, argptr);
        vwarn(fmt, argptr);
        va_end(argptr);
    }
    fputs(": ", thread_stderr);
    fputs(strerror(code), thread_stderr);
    putc('\n', thread_stderr);
}
