#ifndef IOS_PID_SLOTS_H
#define IOS_PID_SLOTS_H

// Keep the legacy command range and its blocking allocator independent of
// the worker tokens, which survive completion until a caller reaps them.
enum {
    IOS_FIRST_WORKER_PID = 128,
    IOS_PID_SLOTS = 256,
};

#endif
