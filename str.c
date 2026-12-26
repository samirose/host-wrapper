// Bytes and their count. A function that needs a NUL after them, to hand data
// to C, says so. All-zero is the empty string.
typedef struct {
    char *data;
    size_t len;
} Str;

// A string literal as a Str.
#define S(literal) ((Str){ literal, sizeof(literal) - 1 })

// The arguments a "%.*s" takes.
#define STR_ARGS(s) (int)(s).len, (s).data

static int str_equal(Str a, Str b) {
    return a.len == b.len && (a.len == 0 || memcmp(a.data, b.data, a.len) == 0);
}

// A Str split at a separator, as str_cut returns it.
typedef struct {
    Str head;
    Str tail;
    int found;
} StrCut;

/**
 * Splits s at the first c. Returns the bytes before it as head and those after
 * it as tail, with found 1; or all of s as head, with found 0, when s holds no
 * c.
 */
static StrCut str_cut(Str s, char c) {
    char *at = s.len ? memchr(s.data, c, s.len) : NULL;
    if (!at) return (StrCut){ .head = s };
    size_t head_len = (size_t)(at - s.data);
    return (StrCut){
        .head = { s.data, head_len },
        .tail = { at + 1, s.len - head_len - 1 },
        .found = 1,
    };
}

/**
 * Copies src to the start of dst, which must have room for it. Returns the
 * copy.
 */
static Str str_copy(Str dst, Str src) {
    affirm(src.len <= dst.len);
    if (src.len) memcpy(dst.data, src.data, src.len);
    return (Str){ dst.data, src.len };
}

/**
 * Takes the first token off *s: skips the bytes of blanks, which must not be
 * empty, and returns the run of other bytes after them. *s is left holding
 * what follows the token. Returns an empty Str, with *s emptied, when *s
 * holds only blanks.
 */
static Str str_token(Str *s, Str blanks) {
    affirm(blanks.len);
    size_t start = 0;
    while (start < s->len && memchr(blanks.data, s->data[start], blanks.len)) {
        start++;
    }
    if (start == s->len) {
        *s = (Str){ 0 };
        return (Str){ 0 };
    }
    size_t end = start;
    while (end < s->len && !memchr(blanks.data, s->data[end], blanks.len)) {
        end++;
    }
    Str token = { s->data + start, end - start };
    *s = (Str){ s->data + end, s->len - end };
    return token;
}
