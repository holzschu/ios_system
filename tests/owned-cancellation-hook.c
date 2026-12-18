// Observe successful OS teardown of the blocked command after caller cancellation.
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>

static _Atomic(pthread_t) watched;
static atomic_int releases;

void watch_command_thread(void) { atomic_store(&watched, pthread_self()); }
int command_thread_releases(void) { return atomic_load(&releases); }

// Pause at the OS signal boundary while the target finishes cleanup.
static dispatch_semaphore_t resumeCleanup, detached;
static atomic_int resizeResult;
static dispatch_semaphore_t joining;
static pthread_t joiner;

void cancel_during_resize(dispatch_semaphore_t ready) { joining = ready; }

void watch_resize(dispatch_semaphore_t resume) {
    resumeCleanup = resume;
    detached = dispatch_semaphore_create(0);
    watch_command_thread();
}

int resize_result(void) { return atomic_load(&resizeResult); }

static int observeKill(pthread_t thread, int sig) {
    int result = pthread_kill(thread, sig);
    if (sig == SIGWINCH && thread == atomic_load(&watched) && resumeCleanup) {
        if (joining && pthread_cancel(joiner)) return -1;
        dispatch_semaphore_signal(resumeCleanup);
        long timeout = dispatch_semaphore_wait(detached, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC));
        atomic_store(&resizeResult, !result && timeout ? 1 : -1);
    }
    return result;
}

static dispatch_semaphore_t retiring, resumeDetach;

void watch_detach(dispatch_semaphore_t entered, dispatch_semaphore_t resume) {
    retiring = entered;
    resumeDetach = resume;
    watch_command_thread();
}

static int observeDetach(pthread_t thread) {
    if (thread == atomic_load(&watched) && retiring) {
        dispatch_semaphore_signal(retiring);
        dispatch_semaphore_wait(resumeDetach, DISPATCH_TIME_FOREVER);
    }
    int result = pthread_detach(thread);
    if (!result && thread == atomic_load(&watched)) {
        atomic_fetch_add(&releases, 1);
        if (detached) dispatch_semaphore_signal(detached);
    }
    return result;
}

static int observeJoin(pthread_t thread, void **value) {
    if (joining && thread == atomic_load(&watched)) {
        joiner = pthread_self();
        dispatch_semaphore_signal(joining);
    }
    int result = pthread_join(thread, value);
    if (!result && thread == atomic_load(&watched)) atomic_fetch_add(&releases, 1);
    return result;
}

// Only pause the dispatcher's first flush of its caller-owned output.
static _Thread_local FILE *output;
static _Thread_local dispatch_semaphore_t flushing, resumeFlush;

void watch_flush(FILE *stream, dispatch_semaphore_t ready, dispatch_semaphore_t resume) {
    output = stream;
    flushing = ready;
    resumeFlush = resume;
}

static int observeFlush(FILE *stream) {
    if (output && stream == output) {
        output = NULL;
        dispatch_semaphore_signal(flushing);
        dispatch_semaphore_wait(resumeFlush, DISPATCH_TIME_FOREVER);
    }
    return fflush(stream);
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *replacement;
    const void *original;
} hooks[] = {
    {(const void *)observeFlush, (const void *)fflush},
    {(const void *)observeKill, (const void *)pthread_kill},
    {(const void *)observeDetach, (const void *)pthread_detach},
    {(const void *)observeJoin, (const void *)pthread_join},
};
