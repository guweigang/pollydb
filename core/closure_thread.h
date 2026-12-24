#ifndef POLLY_CLOSURE_THREAD_H
#define POLLY_CLOSURE_THREAD_H

#include <pthread.h>
#include <stdint.h>

static inline uint64_t polly_closure_thread_id(void) {
    return (uint64_t)(uintptr_t)pthread_self();
}

#endif
