#define MAX_ARGS 1024
#define MAX_ARG_LEN 65536
// macOS's ARG_MAX, the smallest among the hosts: execv refuses a larger argv.
#define MAX_ARGV_BYTES 1048576

// The most a request allocates at once: argv, then each argument and its NUL.
// The header's netstrings come and go before them, one at a time.
#define REQUEST_ARENA_SIZE \
    ((MAX_ARGS + 1) * (sizeof(char *) + 1 + ARENA_OVERHEAD) + MAX_ARGV_BYTES)

/**
 * Reads from buf when it is set, from fd otherwise.
 */
typedef struct {
    int fd;
    const unsigned char *buf;
    size_t size;
    size_t pos;
} ParserContext;

typedef struct {
    unsigned tty; // TTY_ bits.
    int cols;
    int rows;
    char name[MAX_TERM_LEN + 1]; // TERM, empty when the client sent none.
} Terminal;

/**
 * Returns the next byte, EOF at the end of input, or -2 on a read error.
 */
static int get_next_byte(ParserContext *ctx) {
    if (ctx->buf) {
        if (ctx->pos < ctx->size) {
            return (int)ctx->buf[ctx->pos++];
        }
        return EOF;
    }

    unsigned char c;
    while (1) {
        ssize_t n = read(ctx->fd, &c, 1);
        if (n == 1) return (int)c;
        if (n == 0) return EOF;
        if (errno == EINTR) continue;
        return -2;
    }
}

/**
 * Parses the next netstring's length and the colon after it. Returns 0 with
 * the length, at most MAX_ARG_LEN, in *out, or -1 having reported why.
 */
static int parse_netstring_length(ParserContext *ctx, size_t *out) {
    size_t len = 0;
    int digits = 0;
    int c;

    while ((c = get_next_byte(ctx)) >= 0 && isdigit(c)) {
        if (digits > 0 && len == 0) {
            log_error("Error: Netstring length has a leading zero\n");
            return -1;
        }
        len = len * 10 + (size_t)(c - '0');
        if (len > MAX_ARG_LEN) {
            log_error("Error: Netstring too long (over %d bytes)\n", MAX_ARG_LEN);
            return -1;
        }
        digits++;
    }

    if (c != ':') {
        log_error("Error: Malformed netstring (expected ':')\n");
        return -1;
    }
    if (digits == 0) {
        log_error("Error: Malformed netstring (no length)\n");
        return -1;
    }
    *out = len;
    return 0;
}

/**
 * Reads a netstring's len bytes of data, none of them NUL, into data, and the
 * comma after them. Returns 0, or -1 having reported why.
 */
static int read_netstring_data(ParserContext *ctx, char *data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        int c = get_next_byte(ctx);
        if (c < 0) {
            log_error("Error: Unexpected EOF or error in netstring data\n");
            return -1;
        }
        // The argument execv gets would end here, hiding the bytes after it.
        if (c == '\0') {
            log_error("Error: Netstring contains a NUL byte\n");
            return -1;
        }
        data[i] = (char)c;
    }

    if (get_next_byte(ctx) != ',') {
        log_error("Error: Malformed netstring (expected ',')\n");
        return -1;
    }
    return 0;
}

/**
 * Parses the next netstring. Returns 0 with its data, allocated from arena, in
 * *out, or -1 having reported why.
 */
static int parse_netstring(ParserContext *ctx, Arena *arena, Str *out) {
    size_t len;
    if (parse_netstring_length(ctx, &len) == -1) return -1;
    char *data = new(arena, len, char);
    if (read_netstring_data(ctx, data, len) == -1) return -1;
    *out = (Str){ data, len };
    return 0;
}

/**
 * Parses decimal digits without a leading zero, 1 to max. Returns 0 with the
 * value in *out, or -1.
 */
static int parse_positive(Str value, int max, int *out) {
    affirm(max < INT_MAX / 10);
    int n = 0;
    if (value.len == 0 || value.data[0] == '0') return -1;
    for (size_t i = 0; i < value.len; i++) {
        if (!isdigit((unsigned char)value.data[i])) return -1;
        n = n * 10 + (value.data[i] - '0');
        if (n > max) return -1;
    }
    *out = n;
    return 0;
}

/**
 * Parses a set of TTY_ bits: one digit, 0 to 7. Returns 0 with the set in
 * *out, or -1.
 */
static int parse_tty(Str value, unsigned *out) {
    if (value.len != 1 || value.data[0] < '0' || value.data[0] > '7') return -1;
    *out = (unsigned)(value.data[0] - '0');
    return 0;
}

/**
 * Parses a TERM into buf, NUL-terminated. buf must have room for the longest
 * TERM and its NUL. Returns 0, or -1.
 */
static int parse_term(Str value, Str buf) {
    affirm(buf.len > MAX_TERM_LEN);
    if (!valid_term(value.data, value.len)) return -1;
    Str name = str_copy(buf, value);
    buf.data[name.len] = '\0';
    return 0;
}

/**
 * Applies one key=value header option to term, recording its key in seen.
 * Returns 0, or -1 having reported why, with term's value for the key
 * unspecified.
 */
static int apply_option(Str option, Terminal *term, unsigned *seen) {
    StrCut pair = str_cut(option, '=');
    if (!pair.found) {
        log_error("Error: Malformed header option\n");
        return -1;
    }
    Str key = pair.head;
    Str value = pair.tail;

    unsigned bit;
    int parsed;
    if (str_equal(key, S("tty"))) {
        bit = 1;
        parsed = parse_tty(value, &term->tty);
    } else if (str_equal(key, S("cols"))) {
        bit = 2;
        parsed = parse_positive(value, MAX_DIMENSION, &term->cols);
    } else if (str_equal(key, S("rows"))) {
        bit = 4;
        parsed = parse_positive(value, MAX_DIMENSION, &term->rows);
    } else if (str_equal(key, S("term"))) {
        bit = 8;
        parsed = parse_term(value, (Str){ term->name, sizeof(term->name) });
    } else {
        log_error("Error: Unknown header option '%.*s'\n", STR_ARGS(key));
        return -1;
    }
    if (*seen & bit) {
        log_error("Error: Repeated header option '%.*s'\n", STR_ARGS(key));
        return -1;
    }
    if (parsed == -1) {
        log_error("Error: Invalid header option '%.*s'\n", STR_ARGS(option));
        return -1;
    }
    *seen |= bit;
    return 0;
}

/**
 * Parses the header ahead of argv: the protocol magic, then key=value options
 * up to an empty netstring. A key is known or the request is refused, and none
 * may repeat, so the header cannot carry anything this wrapper would ignore.
 * Returns 0, or -1 on failure, having reported why.
 */
static int parse_header(ParserContext *ctx, Arena arena, Terminal *term) {
    *term = (Terminal){ .cols = 80, .rows = 24 };

    Arena scratch = arena;
    Str magic;
    if (parse_netstring(ctx, &scratch, &magic) == -1) return -1;
    if (!str_equal(magic, S(PROTOCOL_MAGIC))) {
        log_error("Error: protocol version mismatch: rebuild host-proxy\n");
        return -1;
    }

    unsigned seen = 0;
    for (;;) {
        scratch = arena;
        Str option;
        if (parse_netstring(ctx, &scratch, &option) == -1) return -1;
        if (option.len == 0) return 0;
        if (apply_option(option, term, &seen) == -1) return -1;
    }
}

/**
 * Parses the argument count and the arguments following the header. Returns a
 * NULL-terminated argv, allocated from arena, with its count in *out_argc, or
 * NULL having reported why.
 */
static char** parse_target_args(ParserContext *ctx, Arena *arena, int *out_argc) {
    Arena scratch = *arena;
    Str count;
    int argc;
    if (parse_netstring(ctx, &scratch, &count) == -1) return NULL;
    if (parse_positive(count, MAX_ARGS, &argc) == -1) {
        log_error("Error: Invalid target argc (%.*s)\n", STR_ARGS(count));
        return NULL;
    }

    char **argv = new(arena, (size_t)argc + 1, char *);
    size_t total = 0;
    for (int i = 0; i < argc; i++) {
        size_t len;
        if (parse_netstring_length(ctx, &len) == -1) return NULL;
        total += len;
        if (total > MAX_ARGV_BYTES) {
            log_error("Error: Arguments too long (over %d bytes in total)\n",
                      MAX_ARGV_BYTES);
            return NULL;
        }
        // execv takes C strings: the byte past the data stays zero.
        argv[i] = new(arena, len + 1, char);
        if (read_netstring_data(ctx, argv[i], len) == -1) return NULL;
    }

    *out_argc = argc;
    return argv;
}
