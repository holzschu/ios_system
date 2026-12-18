// SPDX-License-Identifier: 0BSD
// Coordinate a real cwd change and a superseding shell at OS lock boundaries.
#include <dispatch/dispatch.h>
#include <errno.h>
#include <pthread.h>
#include <unistd.h>

static _Thread_local int observe;
static dispatch_semaphore_t entered, proceed;

void arm_exec_contention(int mode, dispatch_semaphore_t ready, dispatch_semaphore_t resume) {
    entered = ready;
    proceed = resume;
    observe = mode;
}

static int hold_directory(int fd) {
    if (observe == 1) {
        observe = 0;
        dispatch_semaphore_signal(proceed);
        dispatch_semaphore_wait(entered, DISPATCH_TIME_FOREVER);
    }
    return fchdir(fd);
}

static int observe_busy(pthread_mutex_t *mutex) {
    int result = pthread_mutex_trylock(mutex);
    if (observe == 2 && result == EBUSY) {
        observe = 0;
        dispatch_semaphore_signal(entered);
    }
    return result;
}

static int pause_admission(pthread_mutex_t *mutex) {
    if (observe == 3) {
        observe = 0;
        dispatch_semaphore_signal(entered);
        dispatch_semaphore_wait(proceed, DISPATCH_TIME_FOREVER);
    }
    return pthread_mutex_lock(mutex);
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *replacement;
    const void *original;
} hooks[] = {
    {(const void *)hold_directory, (const void *)fchdir},
    {(const void *)observe_busy, (const void *)pthread_mutex_trylock},
    {(const void *)pause_admission, (const void *)pthread_mutex_lock},
};
