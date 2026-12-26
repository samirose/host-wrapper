// A request, then the path its command resolves to.
#define WRAPPER_ARENA_SIZE (REQUEST_ARENA_SIZE + RESOLVED_COMMAND_SIZE(MAX_ARG_LEN))

/**
 * Serves one request, allocated from arena, which holds WRAPPER_ARENA_SIZE
 * bytes. Returns the target's exit status, or 125 or 126 having reported why.
 */
static int run_wrapper(ParserContext *ctx, Arena arena,
                       const Allowlist *allowlist, const AuditLog *audit,
                       Str workspace) {
    int target_argc = 0;

    Terminal term;
    if (parse_header(ctx, arena, &term) == -1) return EXIT_INTERNAL_ERROR;
    char **target_argv = parse_target_args(ctx, &arena, &target_argc);
    if (!target_argv) return EXIT_INTERNAL_ERROR;

    Str why;
    Str command = { target_argv[0], strlen(target_argv[0]) };
    Str exec_path = resolve_command(command, workspace, &arena, &why);
    if (!exec_path.len) {
        log_error("Error: Command '%s' %.*s\n", target_argv[0], STR_ARGS(why));
        (void)audit_log(audit, "DENIED ", target_argc, target_argv);
        return EXIT_DENIED;
    }

    const AllowlistEntry *entry = find_entry(allowlist, exec_path);
    if (!entry) {
        log_error("Error: Command '%s' not in allowlist\n", target_argv[0]);
        (void)audit_log(audit, "DENIED ", target_argc, target_argv);
        return EXIT_DENIED;
    }

    // The entry precedes the command, so a trail that cannot be written is
    // still a command that has not run.
    if (audit_log(audit, "ALLOWED", target_argc, target_argv) == -1) {
        log_error("Error: refusing to run a request that was not recorded\n");
        return EXIT_INTERNAL_ERROR;
    }

#ifndef FUZZING
    // The target runs in the allowlist directory, so its arguments can name
    // paths relative to it.
    if (chdir(workspace.data) != 0) {
        log_error("chdir to %.*s: %s\n", STR_ARGS(workspace), strerror(errno));
        return EXIT_INTERNAL_ERROR;
    }

    // Unset otherwise, so that the entry alone decides whether a target has one.
    if ((entry->has_term && term.name[0] ? setenv("TERM", term.name, 1)
                                         : unsetenv("TERM")) == -1) {
        log_error("TERM: %s\n", strerror(errno));
        return EXIT_INTERNAL_ERROR;
    }

    unsigned on_pty = entry->has_pty ? term.tty & (TTY_STDOUT | TTY_STDERR) : 0;
    return execute_command(exec_path.data, target_argv, term, entry->has_stdin,
                           on_pty);
#else
    (void)term;
    return 0;
#endif
}
