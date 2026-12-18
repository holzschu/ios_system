// Observe successful OS teardown of the blocked command after caller cancellation.
#include <pthread.h>
#include <stdatomic.h>

static _Atomic(pthread_t) watched;
static atomic_int releases;

void watch_command_thread(void) { atomic_store(&watched, pthread_self()); }
int command_thread_releases(void) { return atomic_load(&releases); }

static int observeDetach(pthread_t thread) {
    int result = pthread_detach(thread);
    if (!result && thread == atomic_load(&watched)) atomic_fetch_add(&releases, 1);
    return result;
}

static int observeJoin(pthread_t thread, void **value) {
    int result = pthread_join(thread, value);
    if (!result && thread == atomic_load(&watched)) atomic_fetch_add(&releases, 1);
    return result;
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *replacement;
    const void *original;
} hooks[] = {
    {(const void *)observeDetach, (const void *)pthread_detach},
    {(const void *)observeJoin, (const void *)pthread_join},
};
