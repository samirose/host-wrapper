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
