#include <stdio.h>
#include <stdlib.h>
#define ck_assert_int_eq(a, b)                                                                        \
    do {                                                                                              \
        long x_ = (a), y_ = (b);                                                                      \
        if (x_ != y_) {                                                                               \
            printf("ck %s:%d %ld!=%ld\n", __FILE__, __LINE__, x_, y_);                                \
            exit(2);                                                                                  \
        }                                                                                             \
    } while (0)
#define ck_assert(a) ck_assert_int_eq(!!(a), 1)
#define ck_assert_int_ne(a, b) ck_assert((a) != (b))
#define ck_assert_ptr_ne(a, b) ck_assert((a) != (b))
#define ck_assert_ptr_nonnull(a) ck_assert((a) != NULL)
#define ck_assert_int_ge(a, b) ck_assert((a) >= (b))
