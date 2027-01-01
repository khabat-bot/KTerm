#ifndef _ASSERT_H
#define _ASSERT_H

void __assert_rtn(const char *function, const char *file, int line, const char *expression);

#ifdef NDEBUG
#define assert(expression) ((void)0)
#else
#define assert(expression) ((expression) ? (void)0 : __assert_rtn(__func__, __FILE__, __LINE__, #expression))
#endif

#ifndef static_assert
#define static_assert _Static_assert
#endif

#endif
