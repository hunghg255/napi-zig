#ifndef ANSWER_H
#define ANSWER_H

#include <stdint.h>

#define ANSWER 42

/* The build defines ANSWER_BITS: 64 makes `answer_t` a bigint in JS. */
#if ANSWER_BITS == 64
typedef int64_t answer_t;
#else
typedef int32_t answer_t;
#endif

answer_t twice(answer_t x);

#endif
