// Exercises str.c on the empty and boundary cases its callers do not reach.
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../affirm.h"
#include "../str.c"

static int failed;

#define check(c) ((c) ? (void)0 : (void)(failed = 1, fprintf(stderr, "failed: %s\n", #c)))

static int cut_is(StrCut r, Str head, Str tail, int found) {
    return str_equal(r.head, head) && str_equal(r.tail, tail) && r.found == found;
}

int main(int argc, char *argv[]) {
    const char *mode = argc > 1 ? argv[1] : "";
    Str empty = { 0 };
    char buf[3];
    Str dst = { buf, sizeof(buf) };

    if (strcmp(mode, "equal") == 0) {
        check(str_equal(empty, empty));
        check(str_equal(empty, S("")));
        check(!str_equal(empty, S("a")));
        check(!str_equal(S("ab"), S("ac")));
        check(!str_equal(S("ab"), S("abc")));
    } else if (strcmp(mode, "cut") == 0) {
        check(cut_is(str_cut(empty, '='), empty, empty, 0));
        check(cut_is(str_cut(S("ab"), '='), S("ab"), empty, 0));
        check(cut_is(str_cut(S("="), '='), empty, empty, 1));
        check(cut_is(str_cut(S("=ab"), '='), empty, S("ab"), 1));
        check(cut_is(str_cut(S("ab="), '='), S("ab"), empty, 1));
        check(cut_is(str_cut(S("a=b=c"), '='), S("a"), S("b=c"), 1));
    } else if (strcmp(mode, "token") == 0) {
        Str blanks = S(" \t");
        Str s = empty;
        check(str_token(&s, blanks).len == 0 && s.len == 0);
        s = S(" \t ");
        check(str_token(&s, blanks).len == 0 && s.len == 0);
        s = S("a");
        check(str_equal(str_token(&s, blanks), S("a")) && s.len == 0);
        s = S("\t ab  c\t");
        check(str_equal(str_token(&s, blanks), S("ab")) && str_equal(s, S("  c\t")));
        check(str_equal(str_token(&s, blanks), S("c")) && str_equal(s, S("\t")));
        check(str_token(&s, blanks).len == 0 && s.len == 0);
    } else if (strcmp(mode, "copy") == 0) {
        check(str_copy(empty, empty).len == 0);
        Str copy = str_copy(dst, empty);
        check(copy.data == buf && copy.len == 0);
        copy = str_copy(dst, S("abc"));
        check(copy.data == buf && str_equal(copy, S("abc")));
    } else if (strcmp(mode, "overflow") == 0) {
        (void)str_copy(dst, S("abcd"));
        printf("not caught\n");
        return 0;
    } else {
        return 2;
    }
    if (failed) return 1;
    printf("ok\n");
    return 0;
}
