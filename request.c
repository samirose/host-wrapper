#define MAX_ARGS 1024
#define MAX_ARG_LEN 65536
// macOS's ARG_MAX, the smallest among the hosts: execv refuses a larger argv.
#define MAX_ARGV_BYTES 1048576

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
    int tty;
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
 * Parses the next netstring's length and the colon after it. Returns the
 * length, at most MAX_ARG_LEN, or -1 having reported why.
 */
static long parse_netstring_length(ParserContext *ctx) {
    char len_buf[16];
    int i = 0;
    int c;

    while ((c = get_next_byte(ctx)) >= 0 && isdigit(c)) {
        if (i < (int)sizeof(len_buf) - 1) {
            len_buf[i++] = (char)c;
        } else {
            log_error("Error: Netstring length too long\n");
            return -1;
        }
    }
    len_buf[i] = '\0';

    if (c != ':') {
        log_error("Error: Malformed netstring (expected ':')\n");
        return -1;
    }

    if (i > 1 && len_buf[0] == '0') {
        log_error("Error: Netstring length has a leading zero\n");
        return -1;
    }

    char *endptr;
    errno = 0;
    unsigned long long parsed_len = strtoull(len_buf, &endptr, 10);

    if (errno == ERANGE || endptr == len_buf || *endptr != '\0') {
        log_error("Error: Invalid netstring length format\n");
        return -1;
    }

    if (parsed_len > MAX_ARG_LEN) {
        log_error("Error: Argument too long (%llu bytes)\n", parsed_len);
        return -1;
    }
    return (long)parsed_len;
}

/**
 * Reads a netstring's len bytes of data and the comma after them. Returns the
 * data, malloc'd and NUL-terminated, or NULL having reported why.
 */
static char* parse_netstring_data(ParserContext *ctx, size_t len) {
    char *data = malloc(len + 1);
    if (!data) {
        log_error("malloc: %s\n", strerror(errno));
        return NULL;
    }

    for (size_t j = 0; j < len; j++) {
        int c = get_next_byte(ctx);
        if (c < 0) {
            log_error("Error: Unexpected EOF or error in netstring data\n");
            free(data);
            return NULL;
        }
        data[j] = (char)c;
    }
    data[len] = '\0';

    if (get_next_byte(ctx) != ',') {
        log_error("Error: Malformed netstring (expected ',')\n");
        free(data);
        return NULL;
    }
    return data;
}

/**
 * Returns the next netstring's data, malloc'd and NUL-terminated, with its
 * length in *out_len. Returns NULL having reported why.
 */
static char* parse_netstring(ParserContext *ctx, size_t *out_len) {
    long len = parse_netstring_length(ctx);
    if (len == -1) return NULL;
    char *data = parse_netstring_data(ctx, (size_t)len);
    if (data && out_len) *out_len = (size_t)len;
    return data;
}

/**
 * Parses a terminal dimension: decimal digits without a leading zero, 1 to
 * MAX_DIMENSION. Returns the value, or -1.
 */
static int parse_dimension(const char *value) {
    int n = 0;
    if (*value == '\0' || *value == '0') return -1;
    for (const char *p = value; *p; p++) {
        if (!isdigit((unsigned char)*p)) return -1;
        n = n * 10 + (*p - '0');
        if (n > MAX_DIMENSION) return -1;
    }
    return n;
}

/**
 * Parses a set of TTY_ bits: one digit, 0 to 7. Returns the value, or -1.
 */
static int parse_tty(const char *value) {
    if (value[0] < '0' || value[0] > '7' || value[1] != '\0') return -1;
    return value[0] - '0';
}

/**
 * Applies one key=value header option of len bytes to term, recording its key
 * in seen. Returns 0, or -1 on failure, having reported why.
 */
static int apply_option(char *option, size_t len, Terminal *term,
                        unsigned *seen) {
    // An embedded NUL would let "cols=80\0junk" read as "cols=80".
    char *value = strchr(option, '=');
    if (strlen(option) != len || !value) {
        log_error("Error: Malformed header option\n");
        return -1;
    }
    *value++ = '\0';

    unsigned key;
    int *field = NULL;
    int (*parse)(const char *) = NULL;
    if (strcmp(option, "tty") == 0) {
        key = 1;
        field = &term->tty;
        parse = parse_tty;
    } else if (strcmp(option, "cols") == 0) {
        key = 2;
        field = &term->cols;
        parse = parse_dimension;
    } else if (strcmp(option, "rows") == 0) {
        key = 4;
        field = &term->rows;
        parse = parse_dimension;
    } else if (strcmp(option, "term") == 0) {
        key = 8;
    } else {
        log_error("Error: Unknown header option '%s'\n", option);
        return -1;
    }
    if (*seen & key) {
        log_error("Error: Repeated header option '%s'\n", option);
        return -1;
    }
    int valid = field ? (*field = parse(value)) != -1 : valid_term(value);
    if (!valid) {
        log_error("Error: Invalid header option '%s=%s'\n", option, value);
        return -1;
    }
    if (!field) strcpy(term->name, value);
    *seen |= key;
    return 0;
}

/**
 * Parses the header ahead of argv: the protocol magic, then key=value options
 * up to an empty netstring. A key is known or the request is refused, and none
 * may repeat, so the header cannot carry anything this wrapper would ignore.
 * Returns 0, or -1 on failure, having reported why.
 */
static int parse_header(ParserContext *ctx, Terminal *term) {
    term->tty = 0;
    term->cols = 80;
    term->rows = 24;
    term->name[0] = '\0';

    char *magic = parse_netstring(ctx, NULL);
    if (!magic) return -1;
    int matches = strcmp(magic, PROTOCOL_MAGIC) == 0;
    free(magic);
    if (!matches) {
        log_error("Error: protocol version mismatch: rebuild host-proxy\n");
        return -1;
    }

    unsigned seen = 0;
    for (;;) {
        size_t len;
        char *option = parse_netstring(ctx, &len);
        if (!option) return -1;
        if (len == 0) {
            free(option);
            return 0;
        }

        int applied = apply_option(option, len, term, &seen);
        free(option);
        if (applied == -1) return -1;
    }
}

static void free_target_args(char **argv, int argc) {
    if (!argv) return;
    for (int i = 0; i < argc; i++) {
        if (argv[i]) free(argv[i]);
    }
    free(argv);
}

/**
 * Parses the argument count and the arguments following the header. Returns a
 * NULL-terminated argv, or NULL having reported why.
 */
static char** parse_target_args(ParserContext *ctx, int *out_argc) {
    char *argc_str = NULL;
    char **target_argv = NULL;
    int target_argc = 0;

    size_t dummy_len;
    argc_str = parse_netstring(ctx, &dummy_len);
    if (!argc_str) return NULL;

    char *endptr;
    errno = 0;
    long target_argc_long = strtol(argc_str, &endptr, 10);

    if (errno == ERANGE || endptr == argc_str || *endptr != '\0') {
        log_error("Error: Invalid target argc format\n");
        goto cleanup;
    }

    target_argc = (int)target_argc_long;
    if (target_argc <= 0 || target_argc > MAX_ARGS) {
        log_error("Error: Invalid target argc (%d)\n", target_argc);
        goto cleanup;
    }

    target_argv = calloc((size_t)target_argc + 1, sizeof(char *));
    if (!target_argv) {
        log_error("calloc: %s\n", strerror(errno));
        goto cleanup;
    }

    size_t total = 0;
    for (int i = 0; i < target_argc; i++) {
        long len = parse_netstring_length(ctx);
        if (len != -1 && (total += (size_t)len) > MAX_ARGV_BYTES) {
            log_error("Error: Arguments too long (over %d bytes in total)\n",
                      MAX_ARGV_BYTES);
            len = -1;
        }
        if (len != -1) target_argv[i] = parse_netstring_data(ctx, (size_t)len);
        if (!target_argv[i]) {
            free_target_args(target_argv, i);
            target_argv = NULL;
            goto cleanup;
        }
    }
    target_argv[target_argc] = NULL;

    if (out_argc) *out_argc = target_argc;

cleanup:
    free(argc_str);
    return target_argv;
}
