/**
 * Resolves a command to the absolute path of the file to run: either named
 * absolutely, or relative to the allowlist directory, which is where the
 * target runs.
 *
 * Returns the path, allocated from arena with a NUL after it for execv, or an
 * empty Str with *why set to the reason.
 */
static Str resolve_command(Str path, Str workspace, Arena *arena,
                           Str *why) {
    if (!path.len) {
        *why = S("is empty");
        return (Str){ 0 };
    }

    // A ".." component would make the string compared and the file run two
    // different things.
    for (size_t i = 0; i + 1 < path.len; i++) {
        if ((i == 0 || path.data[i - 1] == '/') && path.data[i] == '.' &&
            path.data[i + 1] == '.' &&
            (i + 2 == path.len || path.data[i + 2] == '/')) {
            *why = S("contains a '..' component");
            return (Str){ 0 };
        }
    }

    Str dir = { 0 };
    if (path.data[0] != '/') {
        if (!memchr(path.data, '/', path.len)) {
            *why = S("has no directory; write it absolutely,"
                     " or prefix ./ for the allowlist directory");
            return (Str){ 0 };
        }
        while (path.len >= 2 && path.data[0] == '.' && path.data[1] == '/') {
            path.data += 2;
            path.len -= 2;
        }
        if (!path.len) {
            *why = S("names a directory, not a command");
            return (Str){ 0 };
        }
        dir = workspace;
    }

    Str resolved = { new(arena, dir.len + 1 + path.len + 1, char), 0 };
    if (dir.len) {
        memcpy(resolved.data, dir.data, dir.len);
        resolved.data[dir.len] = '/';
        resolved.len = dir.len + 1;
    }
    memcpy(resolved.data + resolved.len, path.data, path.len);
    resolved.len += path.len;
    return resolved;
}

// The most resolve_command allocates for a command of len bytes.
#define RESOLVED_COMMAND_SIZE(len) (PATH_MAX + 1 + (len) + ARENA_OVERHEAD)

// Twice Linux's PATH_MAX: the longest path, then its options and a comment.
#define MAX_ALLOWLIST_LINE 8192
#define MAX_ALLOWLIST_ENTRIES 256

typedef struct {
    Str path;
    int has_stdin;
    int has_pty;
    int has_term;
} AllowlistEntry;

// The most reading an allowlist allocates: its directory, the line being read,
// the entries and the path each resolves to.
#define ALLOWLIST_ARENA_SIZE \
    (PATH_MAX + ARENA_OVERHEAD \
     + MAX_ALLOWLIST_LINE + ARENA_OVERHEAD \
     + MAX_ALLOWLIST_ENTRIES * sizeof(AllowlistEntry) + ARENA_OVERHEAD \
     + MAX_ALLOWLIST_ENTRIES * RESOLVED_COMMAND_SIZE(MAX_ALLOWLIST_LINE))

/**
 * Parses one allowlist line, without its newline, into the command it names,
 * and sets the options on entry, leaving its path alone. Returns an empty Str
 * for a blank or comment-only line.
 *
 * *bad_option is the first token that is not an option this wrapper knows, or
 * an empty Str. Both point into line.
 */
static Str allowlist_entry(Str line, AllowlistEntry *entry, Str *bad_option) {
    Str blanks = S(" \t");
    entry->has_stdin = 0;
    entry->has_pty = 0;
    entry->has_term = 0;
    *bad_option = (Str){ 0 };

    line = str_cut(line, '\r').head;
    line = str_cut(line, '#').head;
    Str command = str_token(&line, blanks);

    for (Str token; (token = str_token(&line, blanks)).len;) {
        if (str_equal(token, S("+stdin"))) {
            entry->has_stdin = 1;
        } else if (str_equal(token, S("+pty"))) {
            entry->has_pty = 1;
        } else if (str_equal(token, S("+term"))) {
            entry->has_term = 1;
        } else if (!bad_option->len) {
            *bad_option = token;
        }
    }
    return command;
}

typedef struct {
    AllowlistEntry *entries;
    size_t count;
} Allowlist;

/**
 * Reads the next line of fp into buf, without its newline, storing no more
 * than buf.len bytes of it. Returns 0 with the line's whole length in *len,
 * which exceeds buf.len when the line did not fit, or -1 at end of file.
 */
static int read_line(FILE *fp, Str buf, size_t *len) {
    int c = getc(fp);
    if (c == EOF) return -1;
    size_t n = 0;
    for (; c != EOF && c != '\n'; c = getc(fp)) {
        if (n < buf.len) buf.data[n] = (char)c;
        n++;
    }
    *len = n;
    return 0;
}

/**
 * Reads the allowlist from fp into list, allocated from arena, each entry's
 * command resolved.
 *
 * Returns 0, or -1 with list empty, having reported every entry the wrapper
 * cannot enforce as written.
 */
static int load_allowlist(FILE *fp, Str path, Str workspace,
                          Arena *arena, Allowlist *list) {
    Str buf = { new(arena, MAX_ALLOWLIST_LINE, char), MAX_ALLOWLIST_LINE };
    AllowlistEntry *entries = new(arena, MAX_ALLOWLIST_ENTRIES, AllowlistEntry);
    size_t count = 0;
    int lineno = 0;
    int bad = 0;

    *list = (Allowlist){ 0 };

    size_t len;
    while (read_line(fp, buf, &len) == 0) {
        AllowlistEntry entry;
        Str bad_option;
        lineno++;
        if (len > MAX_ALLOWLIST_LINE) {
            log_error("Error: %.*s:%d: line longer than %d bytes\n",
                      STR_ARGS(path), lineno, MAX_ALLOWLIST_LINE);
            bad = 1;
            continue;
        }
        Str command = allowlist_entry((Str){ buf.data, len }, &entry, &bad_option);
        if (!command.len) continue;

        if (bad_option.len) {
            log_error("Error: %.*s:%d: unknown option '%.*s'\n",
                      STR_ARGS(path), lineno, STR_ARGS(bad_option));
            bad = 1;
        }

        // Kept only once it is stored, so that the lines past a refusal, which
        // are still checked, allocate nothing.
        Arena scratch = *arena;
        Str why;
        Str resolved = resolve_command(command, workspace, &scratch, &why);
        if (!resolved.len) {
            log_error("Error: %.*s:%d: '%.*s' %.*s\n", STR_ARGS(path), lineno,
                      STR_ARGS(command), STR_ARGS(why));
            bad = 1;
            continue;
        }
        if (bad) continue;

        if (count == MAX_ALLOWLIST_ENTRIES) {
            log_error("Error: %.*s:%d: more than %d entries\n",
                      STR_ARGS(path), lineno, MAX_ALLOWLIST_ENTRIES);
            bad = 1;
            continue;
        }
        *arena = scratch;
        entry.path = resolved;
        entries[count++] = entry;
    }

    if (bad) return -1;
    *list = (Allowlist){ entries, count };
    return 0;
}

/**
 * Returns the first entry naming cmd, a resolved path, or NULL.
 */
static const AllowlistEntry* find_entry(const Allowlist *list, Str cmd) {
    for (size_t i = 0; i < list->count; i++) {
        if (str_equal(list->entries[i].path, cmd)) return &list->entries[i];
    }
    return NULL;
}

/**
 * Returns the directory holding the allowlist, canonical and allocated from
 * arena with a NUL after it, or an empty Str having reported why. Canonical, so
 * that how the forced command spells the allowlist path does not change what a
 * relative entry resolves to.
 */
static Str workspace_dir(Str allowlist_path, Arena *arena) {
    if (allowlist_path.len >= PATH_MAX) {
        log_error("allowlist path: %s\n", strerror(ENAMETOOLONG));
        return (Str){ 0 };
    }

    char *workspace = new(arena, PATH_MAX, char);
    Arena scratch = *arena;
    char *path_copy = new(&scratch, allowlist_path.len + 1, char);
    memcpy(path_copy, allowlist_path.data, allowlist_path.len);
    if (!realpath(dirname(path_copy), workspace)) {
        log_error("allowlist directory: %s\n", strerror(errno));
        return (Str){ 0 };
    }
    return (Str){ workspace, strlen(workspace) };
}

/**
 * Reads the allowlist at path, which has a NUL after it, into list, and its
 * directory into *workspace, both allocated from arena. Returns 0, or -1 having
 * reported why.
 */
static int read_allowlist(Str path, Arena *arena, Allowlist *list,
                          Str *workspace) {
    affirm(path.data[path.len] == '\0');
    FILE *fp = fopen(path.data, "r");
    if (!fp) {
        log_error("fopen allowlist: %s\n", strerror(errno));
        return -1;
    }
    *workspace = workspace_dir(path, arena);
    int loaded = workspace->len
        ? load_allowlist(fp, path, *workspace, arena, list) : -1;
    fclose(fp);
    return loaded;
}
