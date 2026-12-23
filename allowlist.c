/**
 * Resolves a command to the absolute path of the file to run: either named
 * absolutely, or relative to the allowlist directory, which is where the
 * target runs.
 *
 * Returns the path, allocated from arena, or NULL with *why set to the reason.
 */
static char* resolve_command(const char *path, const char *workspace,
                             Arena *arena, const char **why) {
    if (!path || !*path) {
        *why = "is empty";
        return NULL;
    }

    // A ".." component would make the string compared and the file run two
    // different things. Each index is read only once the byte before it has
    // tested non-NUL, so reordering these tests would read past the string.
    for (const char *p = path; *p; p++) {
        if ((p == path || p[-1] == '/') && p[0] == '.' && p[1] == '.' &&
            (p[2] == '/' || p[2] == '\0')) {
            *why = "contains a '..' component";
            return NULL;
        }
    }

    if (path[0] == '/') {
        size_t len = strlen(path);
        return memcpy(new(arena, len + 1, char), path, len);
    }

    if (!strchr(path, '/')) {
        *why = "has no directory; write it absolutely,"
               " or prefix ./ for the allowlist directory";
        return NULL;
    }

    while (path[0] == '.' && path[1] == '/') path += 2;
    if (!*path) {
        *why = "names a directory, not a command";
        return NULL;
    }

    size_t len = strlen(workspace) + 1 + strlen(path) + 1;
    char *resolved = new(arena, len, char);
    snprintf(resolved, len, "%s/%s", workspace, path);
    return resolved;
}

// The most resolve_command allocates for a command of len bytes.
#define RESOLVED_COMMAND_SIZE(len) (PATH_MAX + 1 + (len) + ARENA_OVERHEAD)

// Twice Linux's PATH_MAX: the longest path, then its options and a comment.
#define MAX_ALLOWLIST_LINE 8192
#define MAX_ALLOWLIST_ENTRIES 256

typedef struct {
    char *path;
    int has_stdin;
    int has_pty;
    int has_term;
} AllowlistEntry;

// The most reading an allowlist allocates: its directory, the line being read,
// the entries and the path each resolves to.
#define ALLOWLIST_ARENA_SIZE \
    (PATH_MAX + ARENA_OVERHEAD \
     + MAX_ALLOWLIST_LINE + 1 + ARENA_OVERHEAD \
     + MAX_ALLOWLIST_ENTRIES * sizeof(AllowlistEntry) + ARENA_OVERHEAD \
     + MAX_ALLOWLIST_ENTRIES * RESOLVED_COMMAND_SIZE(MAX_ALLOWLIST_LINE))

/**
 * Reduces one allowlist line, in place, to the command it names, and sets the
 * options on entry, leaving its path alone. Returns NULL for a blank or
 * comment-only line.
 *
 * *bad_option is the first token that is not an option this wrapper knows, and
 * points into line.
 */
static char* allowlist_entry(char *line, AllowlistEntry *entry, const char **bad_option) {
    entry->has_stdin = 0;
    entry->has_pty = 0;
    entry->has_term = 0;
    *bad_option = NULL;

    line[strcspn(line, "\r\n")] = 0;

    char *p = line;
    while (isspace(*p)) p++;

    char *comment = strchr(p, '#');
    if (comment) {
        *comment = '\0';
    }

    if (*p == '\0') return NULL;

    char *end = p + strlen(p) - 1;
    while (end > p && isspace(*end)) {
        *end = '\0';
        end--;
    }

    char *saveptr;
    char *cmd_token = strtok_r(p, " \t\r\n", &saveptr);
    if (!cmd_token) return NULL;

    char *token;
    while ((token = strtok_r(NULL, " \t\r\n", &saveptr)) != NULL) {
        if (strcmp(token, "+stdin") == 0) {
            entry->has_stdin = 1;
        } else if (strcmp(token, "+pty") == 0) {
            entry->has_pty = 1;
        } else if (strcmp(token, "+term") == 0) {
            entry->has_term = 1;
        } else if (!*bad_option) {
            *bad_option = token;
        }
    }
    return cmd_token;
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
static int load_allowlist(FILE *fp, const char *path, const char *workspace,
                          Arena *arena, Allowlist *list) {
    Str line = { new(arena, MAX_ALLOWLIST_LINE + 1, char), MAX_ALLOWLIST_LINE + 1 };
    AllowlistEntry *entries = new(arena, MAX_ALLOWLIST_ENTRIES, AllowlistEntry);
    size_t count = 0;
    int lineno = 0;
    int bad = 0;

    *list = (Allowlist){ 0 };

    size_t len;
    while (read_line(fp, line, &len) == 0) {
        AllowlistEntry entry;
        const char *bad_option;
        lineno++;
        if (len > MAX_ALLOWLIST_LINE) {
            log_error("Error: %s:%d: line longer than %d bytes\n", path, lineno,
                      MAX_ALLOWLIST_LINE);
            bad = 1;
            continue;
        }
        line.data[len] = '\0';
        char *cmd_token = allowlist_entry(line.data, &entry, &bad_option);
        if (!cmd_token) continue;

        if (bad_option) {
            log_error("Error: %s:%d: unknown option '%s'\n", path, lineno,
                      bad_option);
            bad = 1;
        }

        // Kept only once it is stored, so that the lines past a refusal, which
        // are still checked, allocate nothing.
        Arena scratch = *arena;
        const char *why;
        char *resolved = resolve_command(cmd_token, workspace, &scratch, &why);
        if (!resolved) {
            log_error("Error: %s:%d: '%s' %s\n", path, lineno, cmd_token, why);
            bad = 1;
            continue;
        }
        if (bad) continue;

        if (count == MAX_ALLOWLIST_ENTRIES) {
            log_error("Error: %s:%d: more than %d entries\n", path, lineno,
                      MAX_ALLOWLIST_ENTRIES);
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
static const AllowlistEntry* find_entry(const Allowlist *list, const char *cmd) {
    for (size_t i = 0; i < list->count; i++) {
        if (strcmp(list->entries[i].path, cmd) == 0) return &list->entries[i];
    }
    return NULL;
}

/**
 * Returns the directory holding the allowlist, canonical and allocated from
 * arena, or NULL having reported why. Canonical, so that how the forced command
 * spells the allowlist path does not change what a relative entry resolves to.
 */
static char* workspace_dir(const char *allowlist_path, Arena *arena) {
    size_t len = strlen(allowlist_path);
    if (len >= PATH_MAX) {
        log_error("allowlist path: %s\n", strerror(ENAMETOOLONG));
        return NULL;
    }

    char *workspace = new(arena, PATH_MAX, char);
    Arena scratch = *arena;
    char *path_copy = memcpy(new(&scratch, len + 1, char), allowlist_path, len);
    if (!realpath(dirname(path_copy), workspace)) {
        log_error("allowlist directory: %s\n", strerror(errno));
        return NULL;
    }
    return workspace;
}

/**
 * Reads the allowlist at path into list, and its directory into *workspace,
 * both allocated from arena. Returns 0, or -1 having reported why.
 */
static int read_allowlist(const char *path, Arena *arena, Allowlist *list,
                          char **workspace) {
    FILE *fp = fopen(path, "r");
    if (!fp) {
        log_error("fopen allowlist: %s\n", strerror(errno));
        return -1;
    }
    *workspace = workspace_dir(path, arena);
    int loaded = *workspace ? load_allowlist(fp, path, *workspace, arena, list) : -1;
    fclose(fp);
    return loaded;
}
