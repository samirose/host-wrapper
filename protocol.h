// The first netstring of every request.
#define PROTOCOL_MAGIC "HW1"

// Shell convention: 0-124 belong to the target.
#define EXIT_INTERNAL_ERROR 125
#define EXIT_DENIED         126
#define EXIT_EXEC_FAILED    127

// A response frame's first byte. The status frame is always the last.
#define TAG_STDOUT '1'
#define TAG_STDERR '2'
#define TAG_STATUS 'x'

// The tty option's bits, one per client stream that is a terminal.
#define TTY_STDIN  1
#define TTY_STDOUT 2
#define TTY_STDERR 4

// The largest terminal dimension, columns or rows, a request may carry.
#define MAX_DIMENSION 4096

// The longest TERM a request may carry.
#define MAX_TERM_LEN 64

// The longest frame: a tag byte and a 64 KiB chunk.
#define MAX_FRAME (65536 + 1)

/**
 * Returns 1 when value, of len bytes, can cross the protocol as TERM: 1 to
 * MAX_TERM_LEN letters, digits, dots, underscores or hyphens. Returns 0
 * otherwise.
 */
static int valid_term(const char *value, size_t len) {
    if (len == 0 || len > MAX_TERM_LEN) return 0;
    for (size_t i = 0; i < len; i++) {
        if (!isalnum((unsigned char)value[i]) && !memchr("._-", value[i], 3)) return 0;
    }
    return 1;
}
