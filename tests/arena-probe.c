// Exercises arena.c where its misuse has to end the process.
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../affirm.h"
#include "../arena.c"

int main(int argc, char *argv[]) {
    const char *mode = argc > 1 ? argv[1] : "";
    char *mem = malloc(256);
    if (!mem) return 1;
    Arena arena = arena_new(mem, 256);

    if (strcmp(mode, "reuse") == 0) {
        Arena scratch = arena;
        memset(new(&scratch, 64, char), 'x', 64);
        const char *again = new(&arena, 64, char);
        for (int i = 0; i < 64; i++) {
            if (again[i] != 0) return 1;
        }
        printf("zeroed\n");
        free(mem);
    } else if (strcmp(mode, "overflow") == 0) {
        volatile char *first = new(&arena, 13, char);
        (void)new(&arena, 13, char);
        first[13] = 'x';
        printf("not caught\n");
    } else if (strcmp(mode, "exhaust") == 0) {
        for (int i = 0; i < 257; i++) (void)new(&arena, 1, char);
        printf("not caught\n");
    } else {
        return 2;
    }
    return 0;
}
