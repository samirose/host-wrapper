// GCC and recent clangs define the macro, older clangs only the feature.
#if defined(__SANITIZE_ADDRESS__)
#define ARENA_POISON 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define ARENA_POISON 1
#endif
#endif

// Under ASan, at least ARENA_GAP poisoned bytes follow each allocation, so
// that running off one is reported rather than landing in the next.
#ifdef ARENA_POISON
#include <sanitizer/asan_interface.h>
#define ARENA_GAP 8
#else
#define ASAN_POISON_MEMORY_REGION(p, n) ((void)(p), (void)(n))
#define ASAN_UNPOISON_MEMORY_REGION(p, n) ((void)(p), (void)(n))
#define ARENA_GAP 0
#endif

#define ARENA_ALIGN 16

// The most an allocation takes beyond its own size.
#define ARENA_OVERHEAD (ARENA_GAP + ARENA_ALIGN - 1)

/**
 * Memory handed out from beg up to end. A copy allocates from the same memory,
 * so what is allocated through a copy is released by going back to the
 * original.
 */
typedef struct {
    char *beg;
    char *end;
} Arena;

/**
 * Returns an arena handing out the size bytes at mem, which stay the caller's
 * to free once neither the arena nor any copy of it is in use.
 */
static Arena arena_new(char *mem, size_t size) {
    // volatile: GCC takes the call for a read of uninitialized memory.
    ASAN_POISON_MEMORY_REGION((char *volatile){ mem }, size);
    return (Arena){ mem, mem + size };
}

// An array of n zeroed objects of type t.
#define new(a, n, t) ((t *)arena_alloc(a, n, sizeof(t)))

/**
 * Returns count zeroed objects of size bytes. Aborts when they do not fit: an
 * arena is sized for the most its user can ask of it.
 */
static void *arena_alloc(Arena *a, size_t count, size_t size) {
    size_t available = (size_t)(a->end - a->beg);
    affirm(size > 0 && count <= available / size);
    size_t bytes = count * size;
    size_t span = (bytes + ARENA_OVERHEAD) / ARENA_ALIGN * ARENA_ALIGN;
    affirm(span <= available);

    char *p = a->beg;
    a->beg += span;
    ASAN_UNPOISON_MEMORY_REGION(p, bytes);
    ASAN_POISON_MEMORY_REGION(p + bytes, span - bytes);
    return memset(p, 0, bytes);
}
