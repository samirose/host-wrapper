#!/bin/sh

# The protocol suite: host-proxy and host-wrapper end to end, with a stub
# connector in place of ssh.

. "$(dirname "$0")/test-lib.sh"

HOST_PROXY="${HOST_PROXY:-./host-proxy}"
HOST_WRAPPER="${HOST_WRAPPER:-./host-wrapper}"

make_test_dir host-wrapper-protocol
cp "$HOST_PROXY" "$TEST_DIR/host-proxy"
cp "$HOST_WRAPPER" "$TEST_DIR/host-wrapper"

TEST_HELPER_DIR="${TEST_HELPER_DIR:-$(dirname "$0")/tests}"
for helper in winsize-probe run-on-pty arena-probe str-probe; do
    if [ ! -x "$TEST_HELPER_DIR/$helper" ]; then
        echo "Error: $TEST_HELPER_DIR/$helper is missing. Run 'make test'." >&2
        exit 1
    fi
    cp "$TEST_HELPER_DIR/$helper" "$TEST_DIR/$helper"
done
# The probe again, under an allowlist entry without +pty.
ln -s winsize-probe "$TEST_DIR/winsize-probe-piped"

# The example wrappers are host-side programs the wrapper execs, so the files
# the examples ship are what the scenarios below run.
mkdir -p "$TEST_DIR/wrappers"
for wrapper in git-sign.sh cc.sh; do
    cp "$(dirname "$0")/examples/wrappers/$wrapper" "$TEST_DIR/wrappers/" || exit 1
done

cd "$TEST_DIR" || exit 1

ALLOWLIST="./allowlist"
# Named, as the forced command names it, to keep it out of the workspace the
# scenarios inspect.
AUDIT_LOG="./audit.log"
LOCAL_HOST_PROXY="./host-proxy"
LOCAL_HOST_WRAPPER="./host-wrapper"
# What host-proxy sends ahead of argv without a terminal: the protocol magic,
# the options, and the empty netstring that ends them.
HEADER="3:HW1,5:tty=0,7:cols=80,7:rows=24,0:,"

# The allowlist matches verbatim, so a scenario has to name the binary the
# wrapper will exec, and that path differs per system.
#
# PATH is searched directly: `command -v` answers with a bare name for printf,
# pwd and false, all three being shell builtins.
find_bin() {
    _found=""
    _oldifs="$IFS"
    IFS=:
    for _dir in $PATH; do
        [ -n "$_dir" ] || _dir="."
        if [ -x "$_dir/$1" ] && [ ! -d "$_dir/$1" ]; then
            _found="$_dir/$1"
            break
        fi
    done
    IFS="$_oldifs"
    case "$_found" in
        /*) printf '%s' "$_found" ;;
        *) echo "Error: the suite needs $1 on PATH as an absolute path." >&2
           exit 1 ;;
    esac
}

UNAME_BIN=$(find_bin uname)
PRINTF_BIN=$(find_bin printf)
WC_BIN=$(find_bin wc)
ID_BIN=$(find_bin id)
FALSE_BIN=$(find_bin false)
CAT_BIN=$(find_bin cat)
SH_BIN=$(find_bin sh)
# A shell under an entry with +pty, to report what its streams are.
ln -s "$SH_BIN" "$TEST_DIR/sh-pty"
# And one under an entry with +term.
ln -s "$SH_BIN" "$TEST_DIR/sh-term"
PWD_BIN=$(find_bin pwd)
LS_BIN=$(find_bin ls)
UNAME_OUT=$(uname -s)

cat <<EOF > "$ALLOWLIST"
$UNAME_BIN
$PRINTF_BIN
$WC_BIN +stdin
$CAT_BIN +stdin
$TEST_DIR/winsize-probe +pty
$TEST_DIR/winsize-probe-piped
$TEST_DIR/sh-pty +pty
$TEST_DIR/sh-term +term
EOF

# The connector: host-wrapper itself, in place of ssh.
cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
exec "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
EOF
chmod +x "host-proxy-ssh.sh"

CAPTURE_OUT="./capture-stdout"
CAPTURE_ERR="./capture-stderr"

# _run_test_base <name> <expected_exit> <stream> <expected_out> <stdin_data> <cmd...>
#
# expected_exit: "zero" or an exact status such as 126.
# stream:        "out", "err" or "both" -- which capture expected_out has to
#                appear in. An empty expected_out matches anything.
_run_test_base() {
    name="$1"
    expected_exit="$2"
    stream="$3"
    expected_out="$4"
    stdin_data="$5"
    shift 5

    if [ -n "$stdin_data" ]; then
        printf '%s' "$stdin_data" | "$@" >"$CAPTURE_OUT" 2>"$CAPTURE_ERR"
    else
        "$@" </dev/null >"$CAPTURE_OUT" 2>"$CAPTURE_ERR"
    fi
    exit_code=$?

    actual_out=$(cat "$CAPTURE_OUT")
    actual_err=$(cat "$CAPTURE_ERR")
    case "$stream" in
        out) haystack="$actual_out" ;;
        err) haystack="$actual_err" ;;
        *)   haystack="$actual_out
$actual_err" ;;
    esac

    exit_pass=false
    case "$expected_exit" in
        zero)    [ "$exit_code" -eq 0 ] && exit_pass=true ;;
        *)       [ "$exit_code" -eq "$expected_exit" ] && exit_pass=true ;;
    esac

    out_pass=false
    if [ -z "$expected_out" ]; then
        out_pass=true
    else
        case "$haystack" in
            *"$expected_out"*) out_pass=true ;;
        esac
    fi

    detail=""
    if [ "$exit_pass" = false ]; then
        detail="  Exit code: expected $expected_exit, actual $exit_code"
    fi
    if [ "$out_pass" = false ]; then
        [ -n "$detail" ] && detail="$detail
"
        detail="$detail  Expected on $stream: $expected_out
  stdout: $actual_out
  stderr: $actual_err"
    fi

    if [ "$out_pass" = true ] && [ "$exit_pass" = true ]; then
        report "$name" yes
    else
        report "$name" no "$detail"
    fi
}

# run_test <name> <expected_out> <stdin_data> <cmd...>
run_test() {
    _name="$1"
    shift
    _run_test_base "$_name" zero out "$@"
}
# run_test_exit <name> <expected_code> <expected_err> <stdin_data> <cmd...>
run_test_exit() {
    _name="$1"
    _code="$2"
    shift 2
    _run_test_base "$_name" "$_code" err "$@"
}

run_test "Arena memory is zeroed when reused" "zeroed" "" ./arena-probe reuse
./arena-probe overflow > "$CAPTURE_OUT" 2> "$CAPTURE_ERR"
assert_contains "ASan reports running off an arena allocation" "$(cat "$CAPTURE_ERR")" "use-after-poison"
run_test_exit "An exhausted arena aborts" 134 "" "" ./arena-probe exhaust

run_test "Str equality, empty strings included" "ok" "" ./str-probe equal
run_test "Str cut at the edges and without a separator" "ok" "" ./str-probe cut
run_test "Str tokens between blanks, at the edges and none" "ok" "" ./str-probe token
run_test "Str copy of an empty string and to the brim" "ok" "" ./str-probe copy
run_test_exit "A Str copy that does not fit aborts" 134 "" "" ./str-probe overflow

run_test "Basic execution (uname)" "$UNAME_OUT" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"

run_test "Spaces in args" "[hello space]" "" "$LOCAL_HOST_PROXY" "$PRINTF_BIN" "[%s]\n" "hello space"

run_test "Stdin piping (wc)" "12" "hello stream" "$LOCAL_HOST_PROXY" "$WC_BIN" -c

run_test_exit "Blocked command" 126 "Error: Command '$ID_BIN' not in allowlist" "" "$LOCAL_HOST_PROXY" "$ID_BIN"

run_test "Multi-args" "arg1-arg2" "" "$LOCAL_HOST_PROXY" "$PRINTF_BIN" "%s-%s\n" arg1 arg2

echo "$FALSE_BIN" >> "$ALLOWLIST"
run_test_exit "Exit code propagation" 1 "" "" "$LOCAL_HOST_PROXY" "$FALSE_BIN"

run_test_exit "Malformed header" 125 "Error: Malformed netstring" "malformed" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

run_test_exit "Header too long limit" 125 "Error: Netstring too long (over 65536 bytes)" "999999:toobig," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

run_test_exit "Header digits overflow" 125 "Error: Netstring too long (over 65536 bytes)" "12345678901234567890:toobig," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

run_test_exit "Missing length" 125 "Error: Malformed netstring (no length)" ":HW1," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

# A length has one spelling; "03:HW1," is not "3:HW1,". An
# empty netstring is still "0:,".
run_test_exit "Leading zero in length" 125 "Error: Netstring length has a leading zero" "03:HW1,0:,1:1,${#UNAME_BIN}:$UNAME_BIN," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

# The header is versioned and its options are keyed. Anything the wrapper does
# not understand refuses the request rather than being skipped.
UNAME_ARGV="1:1,${#UNAME_BIN}:$UNAME_BIN,"
run_test_exit "Unversioned header" 125 "Error: protocol version mismatch: rebuild host-proxy" "5:80,24,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Unknown header option" 125 "Error: Unknown header option 'lang'" "3:HW1,6:lang=C,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Repeated header option" 125 "Error: Repeated header option 'cols'" "3:HW1,7:cols=80,7:cols=90,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Invalid header option" 125 "Error: Invalid header option 'cols=0'" "3:HW1,6:cols=0,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Dimension over the limit" 125 "Error: Invalid header option 'cols=4097'" "3:HW1,9:cols=4097,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Dimension with a leading zero" 125 "Error: Invalid header option 'cols=080'" "3:HW1,8:cols=080,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Dimension with a non-digit" 125 "Error: Invalid header option 'rows=24x'" "3:HW1,8:rows=24x,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Invalid tty option" 125 "Error: Invalid header option 'tty=yes'" "3:HW1,7:tty=yes,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Unknown tty bit" 125 "Error: Invalid header option 'tty=8'" "3:HW1,5:tty=8,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
# Without the terminator, argc is read as an option.
run_test_exit "Missing option terminator" 125 "Error: Malformed header option" "3:HW1,7:cols=80,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test "Header without options" "$UNAME_OUT" "3:HW1,0:,$UNAME_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

# refuses_nul <name> <printf format> <printf args...>
# The runners pass stdin through printf '%s', which cannot carry a NUL.
refuses_nul() {
    _name="$1"
    _format="$2"
    shift 2
    printf "$_format" "$@" |
        "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST" >"$CAPTURE_OUT" 2>"$CAPTURE_ERR"
    assert_equals "$_name" "$?:$(cat "$CAPTURE_ERR")" "125:Error: Netstring contains a NUL byte"
}
refuses_nul "NUL inside the magic" '5:HW1\000x,0:,%s' "$UNAME_ARGV"
refuses_nul "NUL inside a header option" '3:HW1,8:cols=8\0000,0:,%s' "$UNAME_ARGV"
refuses_nul "NUL inside argc" '3:HW1,0:,3:1\000x,%s' "${#UNAME_BIN}:$UNAME_BIN,"
refuses_nul "NUL inside an argument" '3:HW1,0:,1:1,%d:%s\000x,' "$((${#UNAME_BIN} + 2))" "$UNAME_BIN"

# The command finishes while stdin is still open and idle.
FIFO="./test_fifo"
mkfifo "$FIFO"

( exec 3> "$FIFO"; sleep 2 ) &
WRITER_PID=$!

$LOCAL_HOST_PROXY "$UNAME_BIN" < "$FIFO" > "no_hang_out" 2>&1 &
PROXY_PID=$!

sleep 0.5
if ! kill -0 $PROXY_PID 2>/dev/null; then
    if grep -q "$UNAME_OUT" "no_hang_out"; then
        report "No-hang on open stdin" yes
    else
        report "No-hang on open stdin" no "  Unexpected output: $(cat no_hang_out)"
    fi
else
    kill $PROXY_PID 2>/dev/null
    wait $PROXY_PID 2>/dev/null
    report "No-hang on open stdin" no "  Still running: an open stdin kept the proxy alive"
fi

kill $WRITER_PID 2>/dev/null
wait $WRITER_PID 2>/dev/null
rm "$FIFO"

# A connector that exits without reading the request.
cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
exit 1
EOF

# About 1 MB of request, well past what a pipe buffers.
LONG_ARG=$(printf '%1000s' '' | tr ' ' 'A')
ARGS=""
i=0
while [ "$i" -lt 1000 ]; do
    ARGS="$ARGS $LONG_ARG"
    i=$((i + 1))
done

# The proxy reports the undelivered request as its own failure, not SIGPIPE's 141.
run_test_exit "SIGPIPE resilience" 125 "" "" "$LOCAL_HOST_PROXY" "$LS_BIN" $ARGS

run_test_exit "Invalid argc (0)" 125 "Error: Invalid target argc (0)" "${HEADER}1:0," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

run_test_exit "Argc too large" 125 "Error: Invalid target argc (1025)" "${HEADER}4:1025," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

# 4294967297 is 1 in 32 bits.
for bad_argc in 4294967297 +1 " 1" 01 -1 1x; do
    run_test_exit "Invalid argc ($bad_argc)" 125 "Error: Invalid target argc ($bad_argc)" \
        "${HEADER}${#bad_argc}:$bad_argc,${#UNAME_BIN}:$UNAME_BIN," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
done
run_test_exit "Empty argc" 125 "Error: Invalid target argc ()" "${HEADER}0:," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

UNAME_PREFIX=${UNAME_BIN%??}
run_test_exit "Allowlist prefix match" 126 "Error: Command '$UNAME_PREFIX' not in allowlist" "${HEADER}1:1,${#UNAME_PREFIX}:$UNAME_PREFIX," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

run_test_exit "Premature EOF" 125 "Error: Malformed netstring (expected ',')" "2:1,1:1" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

# An allowlist line longer than any fixed buffer: a path near PATH_MAX, in
# components no longer than NAME_MAX, then a long comment.
SYS_MAX=$(getconf PATH_MAX / 2>/dev/null || echo 1024)
TARGET_LEN=$((SYS_MAX - 50))
CHUNK=$(printf '%200s' '' | tr ' ' 'A')

LONG_PATH="/usr/bin"
while [ ${#LONG_PATH} -lt $TARGET_LEN ]; do
    LONG_PATH="$LONG_PATH/$CHUNK"
done
LONG_PATH=$(printf '%s' "$LONG_PATH" | cut -c "1-$TARGET_LEN")

LONG_COMMENT=$(printf '%2000s' '' | tr ' ' 'C')
echo "$LONG_PATH # $LONG_COMMENT" >> "$ALLOWLIST"
# The child reports a failed exec on the target's stderr, which arrives framed.
_run_test_base "Long allowlist line match" 127 out "2execv: No such file or directory" "${HEADER}1:1,${#LONG_PATH}:$LONG_PATH," "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

mkdir -p ./subdir
SUB_ALLOWLIST="./subdir/allowlist"
cat <<EOF > "$SUB_ALLOWLIST"
$PWD_BIN
EOF

ACTUAL_PWD=$("$(pwd)/host-wrapper" "$SUB_ALLOWLIST" <<EOF 2>&1
${HEADER}1:1,${#PWD_BIN}:$PWD_BIN,
EOF
)

assert_contains "Context-aware Working Directory (chdir)" "$ACTUAL_PWD" "/subdir"

# Restore the connector.
cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
exec "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
EOF
chmod +x "host-proxy-ssh.sh"

echo "$SH_BIN" >> "$ALLOWLIST"

OUT_FILE="./stdout_capture"
ERR_FILE="./stderr_capture"

"$LOCAL_HOST_PROXY" "$SH_BIN" -c 'echo "OUT_DATA"; echo "ERR_DATA" >&2' > "$OUT_FILE" 2> "$ERR_FILE"

OUT_VAL=$(cat "$OUT_FILE")
ERR_VAL=$(cat "$ERR_FILE")

if [ "$OUT_VAL" = "OUT_DATA" ] && [ "$ERR_VAL" = "ERR_DATA" ]; then
    report "Stdout/Stderr separation" yes
else
    report "Stdout/Stderr separation" no "  Expected stdout: OUT_DATA, Actual: $OUT_VAL
  Expected stderr: ERR_DATA, Actual: $ERR_VAL"
fi

# Writes to the two streams keep their order once the target
# pauses between them. Back-to-back writes to both may arrive in either order:
# they come off two pipes.
ALTERNATE='echo OUT1; sleep 0.2; echo ERR1 >&2; sleep 0.2; echo OUT2; sleep 0.2; echo ERR2 >&2'
"$LOCAL_HOST_PROXY" "$SH_BIN" -c "$ALTERNATE" > "$OUT_FILE" 2>&1
assert_equals "Alternating streams keep their order" "$(cat "$OUT_FILE")" "OUT1
ERR1
OUT2
ERR2"
"$LOCAL_HOST_PROXY" "$SH_BIN" -c "$ALTERNATE" > "$OUT_FILE" 2> "$ERR_FILE"
assert_equals "Alternating streams stay separate" "$(cat "$OUT_FILE")/$(cat "$ERR_FILE")" "OUT1
OUT2/ERR1
ERR2"

TEMP_ALLOWLIST="./temp_allowlist"
cat <<EOF > "$TEMP_ALLOWLIST"
$WC_BIN
EOF

cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
exec "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$TEMP_ALLOWLIST"
EOF

ACTUAL_OUT=$(printf '%s' "hello stream" | "$LOCAL_HOST_PROXY" "$WC_BIN" -c 2>&1)
case "$ACTUAL_OUT" in
    *12*) report "Stdin restriction (no +stdin option)" no \
        "  wc -c saw the stdin data, so +stdin was not required
  Actual Output: $ACTUAL_OUT" ;;
    *0*) report "Stdin restriction (no +stdin option)" yes ;;
    *) report "Stdin restriction (no +stdin option)" no \
        "  Expected wc -c to print 0
  Actual Output: $ACTUAL_OUT" ;;
esac

# Restore the connector.
cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
exec "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
EOF

# Compared by size and checksum: a substring match cannot see a discarded
# tail.
LARGE_IN="./large-in"
LARGE_OUT="./large-out"
awk 'BEGIN {
    line = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde"
    for (i = 0; i < 4096; i++) print line
}' > "$LARGE_IN"

"$LOCAL_HOST_PROXY" "$CAT_BIN" < "$LARGE_IN" > "$LARGE_OUT" 2> "$CAPTURE_ERR"
large_code=$?

in_size=$(wc -c < "$LARGE_IN" | tr -d ' ')
out_size=$(wc -c < "$LARGE_OUT" | tr -d ' ')
in_sum=$(cksum < "$LARGE_IN" | cut -d' ' -f1)
out_sum=$(cksum < "$LARGE_OUT" | cut -d' ' -f1)

if [ "$large_code" -eq 0 ] && [ "$out_size" = "$in_size" ] && [ "$out_sum" = "$in_sum" ]; then
    report "Large output integrity ($in_size bytes)" yes
else
    report "Large output integrity ($in_size bytes)" no \
        "  Exit code: $large_code
  Bytes:     sent $in_size, received $out_size
  Checksum:  sent $in_sum, received $out_sum
  stderr:    $(cat "$CAPTURE_ERR")"
fi

# run-on-pty puts a 120x40 terminal on host-proxy's stdout and stderr only.
WINSIZE_OUT=$(./run-on-pty 120 40 "$LOCAL_HOST_PROXY" "$TEST_DIR/winsize-probe" \
    < "$LARGE_IN" 2> "$CAPTURE_ERR")
assert_equals "Window size survives a redirected stdin" "$WINSIZE_OUT" "120,40"

PROBE_BIN="$TEST_DIR/winsize-probe"
PROBE_ARGV="1:1,${#PROBE_BIN}:$PROBE_BIN,"
run_test "Window size defaults on a terminal" "80,24" "3:HW1,5:tty=2,0:,$PROBE_ARGV" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

run_test "Dimensions up to the limit" "4096,4096" "3:HW1,5:tty=2,9:cols=4096,9:rows=4096,0:,$PROBE_ARGV" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

WINSIZE_OUT=$(./run-on-pty 5000 40 "$LOCAL_HOST_PROXY" "$TEST_DIR/winsize-probe" \
    < /dev/null 2> "$CAPTURE_ERR")
assert_equals "A larger terminal is sent at the limit" "$WINSIZE_OUT" "4096,40"

run_test_exit "Pipes without a client terminal" 1 "TIOCGWINSZ on fd 1 failed" "" \
    "$LOCAL_HOST_PROXY" "$TEST_DIR/winsize-probe"

# TERM as a target sees it, "unset" when it has none. Through printenv, because
# bash gives itself an unexported TERM=dumb.
TERM_SCRIPT='printf "[%s]" "$(printenv TERM || echo unset)"'
SH_TERM_BIN="$TEST_DIR/sh-term"
TERM_ARGV="1:3,${#SH_TERM_BIN}:$SH_TERM_BIN,2:-c,${#TERM_SCRIPT}:$TERM_SCRIPT,"
SH_PTY_BIN="$TEST_DIR/sh-pty"
NO_TERM_ARGV="1:3,${#SH_PTY_BIN}:$SH_PTY_BIN,2:-c,${#TERM_SCRIPT}:$TERM_SCRIPT,"
LONGEST_TERM=$(printf '%064d' 0)

run_test "TERM reaches an entry with +term" "[xterm-256color]" "3:HW1,19:term=xterm-256color,0:,$TERM_ARGV" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test "TERM up to the limit" "[$LONGEST_TERM]" "3:HW1,69:term=$LONGEST_TERM,0:,$TERM_ARGV" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test "No TERM without +term" "[unset]" "3:HW1,10:term=xterm,0:,$NO_TERM_ARGV" \
    env TERM=inherited "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test "No TERM when the client sent none" "[unset]" "3:HW1,0:,$TERM_ARGV" \
    env TERM=inherited "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "TERM over the limit" 125 "Error: Invalid header option 'term=${LONGEST_TERM}0'" "3:HW1,70:term=${LONGEST_TERM}0,0:,$TERM_ARGV" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "TERM with a hostile character" 125 "Error: Invalid header option 'term=a;b'" "3:HW1,8:term=a;b,0:,$TERM_ARGV" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Empty TERM" 125 "Error: Invalid header option 'term='" "3:HW1,5:term=,0:,$TERM_ARGV" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
run_test_exit "Repeated TERM" 125 "Error: Repeated header option 'term'" "3:HW1,10:term=xterm,10:term=xterm,0:,$TERM_ARGV" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

# The connector inherits host-proxy's TERM, and the wrapper replaces whatever it
# inherits, so what the target reports came through the header.
run_test "host-proxy sends TERM" "[screen.xterm_1-2]" "" \
    env TERM=screen.xterm_1-2 "$LOCAL_HOST_PROXY" "$SH_TERM_BIN" -c "$TERM_SCRIPT"
run_test "host-proxy without TERM" "[unset]" "" \
    env -u TERM "$LOCAL_HOST_PROXY" "$SH_TERM_BIN" -c "$TERM_SCRIPT"
run_test "host-proxy leaves out a TERM it cannot send" "[unset]" "" \
    env "TERM=a b" "$LOCAL_HOST_PROXY" "$SH_TERM_BIN" -c "$TERM_SCRIPT"
run_test "host-proxy leaves out a TERM over the limit" "[unset]" "" \
    env "TERM=${LONGEST_TERM}0" "$LOCAL_HOST_PROXY" "$SH_TERM_BIN" -c "$TERM_SCRIPT"

run_test_exit "Pipes without +pty" 1 "TIOCGWINSZ on fd 1 failed" "" \
    "$LOCAL_HOST_PROXY" "$TEST_DIR/winsize-probe-piped"

PIPED_OUT=$(./run-on-pty 120 40 "$LOCAL_HOST_PROXY" "$TEST_DIR/winsize-probe-piped" \
    < /dev/null 2> "$CAPTURE_ERR")
assert_equals "Pipes at a terminal without +pty" "$?:$PIPED_OUT" \
    "1:TIOCGWINSZ on fd 1 failed"

_run_test_base "Pipes for a terminal on stdin alone" 1 out "2TIOCGWINSZ on fd 1 failed" \
    "3:HW1,5:tty=1,0:,$PROBE_ARGV" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

# Each of the target's output streams is on the terminal exactly when
# host-proxy's is.
STREAM_KINDS='[ -t 1 ] && o=terminal || o=pipe; [ -t 2 ] && e=terminal || e=pipe
echo "stdout $o"; echo "stderr $e" >&2'

SHARED_OUT=$(./run-on-pty 120 40 "$LOCAL_HOST_PROXY" "$TEST_DIR/sh-pty" \
    -c 'tty <&1; tty <&2' < /dev/null)
case "$SHARED_OUT" in
    /dev/*)
        if [ "$(printf '%s\n' "$SHARED_OUT" | sort -u | wc -l | tr -d ' ')" = 1 ]; then
            report "Stdout and stderr share one terminal" yes
        else
            report "Stdout and stderr share one terminal" no "  Devices: $SHARED_OUT"
        fi ;;
    *) report "Stdout and stderr share one terminal" no "  Output: $SHARED_OUT" ;;
esac

ON_TERMINAL=$(./run-on-pty 120 40 "$SH_BIN" -c 'exec "$@" 2> "$0"' "$ERR_FILE" \
    "$LOCAL_HOST_PROXY" "$TEST_DIR/sh-pty" -c "$STREAM_KINDS" < /dev/null)
assert_equals "A redirected stderr stays a pipe" "$ON_TERMINAL/$(cat "$ERR_FILE")" \
    "stdout terminal/stderr pipe"

ON_TERMINAL=$(./run-on-pty 120 40 "$SH_BIN" -c 'exec "$@" > "$0"' "$OUT_FILE" \
    "$LOCAL_HOST_PROXY" "$TEST_DIR/sh-pty" -c "$STREAM_KINDS" < /dev/null)
assert_equals "A redirected stdout stays a pipe" "$ON_TERMINAL/$(cat "$OUT_FILE")" \
    "stderr terminal/stdout pipe"

# Exactly one diagnostic: a child that unwound through main would repeat
# whatever was buffered at the fork.
MISSING_BIN="$TEST_DIR/no-such-tool"
echo "$MISSING_BIN" >> "$ALLOWLIST"
run_test_exit "Exec failure exits 127" 127 "execv: No such file or directory" "" "$LOCAL_HOST_PROXY" "$MISSING_BIN"
assert_equals "Exec failure reported once" "$(grep -c 'execv:' "$CAPTURE_ERR")" "1"

# A request whose arguments total 1 MiB plus $1 bytes, in netstrings of at most
# $2 bytes, naming the command $3, by default the missing tool, so that one
# within the limit fails at exec.
total_args_request() {
    awk -v hdr="$HEADER" -v cmd="${3:-$MISSING_BIN}" -v extra="$1" -v max="$2" 'BEGIN {
        chunk = "x"
        while (length(chunk) < 65536) chunk = chunk chunk
        fill = 1048576 - length(cmd) + extra
        argc = 1 + int((fill + max - 1) / max)
        printf "%s%d:%d,%d:%s,", hdr, length(argc), argc, length(cmd), cmd
        for (; fill > 0; fill -= n) {
            n = fill < max ? fill : max
            printf "%d:%s,", n, substr(chunk, 1, n)
        }
    }'
}
total_args_request 0 65536 > ./args-at-limit
total_args_request 1 65536 > ./args-over-limit
# The command and 1023 more.
total_args_request 0 1025 > ./args-at-both-limits
_run_test_base "Arguments up to the total limit" 127 out "2execv: No such file or directory" "" \
    "$SH_BIN" -c 'exec "$@" < "$0"' ./args-at-limit "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
_run_test_base "Arguments up to the total and count limits" 127 out "2execv: No such file or directory" "" \
    "$SH_BIN" -c 'exec "$@" < "$0"' ./args-at-both-limits "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
assert_contains "The request at both limits has 1024 arguments" "$(head -c 60 ./args-at-both-limits)" "${HEADER}4:1024,"
# The longest relative command, the rest of the total in the other 1023.
LONGEST_COMMAND=$(awk 'BEGIN { s = "x/"; while (length(s) < 65536) s = s "y"; print s }')
total_args_request 0 961 "$LONGEST_COMMAND" > ./longest-command-at-both-limits
assert_contains "The longest command's request has 1024 arguments" "$(head -c 60 ./longest-command-at-both-limits)" "${HEADER}4:1024,"
run_test_exit "Arguments over the total limit" 125 "Error: Arguments too long (over 1048576 bytes in total)" "" \
    "$SH_BIN" -c 'exec "$@" < "$0"' ./args-over-limit "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"

run_test_exit "Signal exits 128+n" 143 "" "" "$LOCAL_HOST_PROXY" "$SH_BIN" -c 'kill -TERM $$'

# A shell ignoring a signal it inherited ignored cannot catch it, so this shows
# the wrapper's own SIGPIPE disposition does not reach the target.
run_test_exit "Target keeps the default SIGPIPE" 141 "" "" "$LOCAL_HOST_PROXY" "$SH_BIN" -c 'kill -PIPE $$; echo survived'

# wait_until <seconds> <command...>: retries the command every tenth of a
# second until it succeeds or the time runs out.
wait_until() {
    _tries=$(($1 * 10))
    shift
    while [ "$_tries" -gt 0 ]; do
        "$@" && return 0
        sleep 0.1
        _tries=$((_tries - 1))
    done
    return 1
}

not_running() {
    ! kill -0 "$1" 2>/dev/null
}

# start_silent_target <script>: runs a target that writes nothing through
# host-proxy in the background, setting PROXY_PID and, once the target is up,
# TARGET_PID and WRAPPER_PID. The script runs after the pid files are written.
start_silent_target() {
    rm -f target.pid wrapper.pid got-hup
    "$LOCAL_HOST_PROXY" "$SH_BIN" -c "echo \$PPID > wrapper.pid; echo \$\$ > target.pid; $1" \
        < /dev/null > /dev/null 2>&1 &
    PROXY_PID=$!
    wait_until 5 test -s target.pid
    TARGET_PID=$(cat target.pid)
    WRAPPER_PID=$(cat wrapper.pid)
}

# Leaves nothing running, whatever the scenario's outcome.
stop_silent_target() {
    kill -KILL "$TARGET_PID" "$WRAPPER_PID" "$PROXY_PID" 2>/dev/null
    wait "$PROXY_PID" 2>/dev/null
}

TRAP_HUP='trap "echo hup > got-hup; exit 129" HUP; while :; do sleep 0.1; done'

start_silent_target "$TRAP_HUP"
kill -TERM "$PROXY_PID"
if wait_until 5 test -f got-hup; then
    report "A vanished client hangs up the target" yes
else
    report "A vanished client hangs up the target" no "  The target saw no SIGHUP"
fi
stop_silent_target

start_silent_target "$TRAP_HUP"
kill -TERM "$WRAPPER_PID"
wait "$PROXY_PID"
assert_equals "A terminated wrapper hangs up the target" "$?:$(cat got-hup 2>/dev/null)" "129:hup"
stop_silent_target

start_silent_target 'sleep 60 & echo $! > child.pid; wait'
wait_until 5 test -s child.pid
kill -TERM "$PROXY_PID"
if wait_until 5 not_running "$(cat child.pid)"; then
    report "A hangup reaches the target's children" yes
else
    report "A hangup reaches the target's children" no "  The target's child is still running"
    kill "$(cat child.pid)" 2>/dev/null
fi
stop_silent_target

start_silent_target 'trap "" HUP; while :; do sleep 0.1; done'
kill -TERM "$PROXY_PID"
if wait_until 8 not_running "$TARGET_PID"; then
    report "A target ignoring SIGHUP is killed" yes
else
    report "A target ignoring SIGHUP is killed" no "  The target is still running"
fi
stop_silent_target

# A connector that relays like ssh: it reads the wrapper's stdout through a
# pipe, holds the response pipe, and ends the relay when it ends, so a
# host-proxy that ended alone would leave the wrapper a reader. A FIFO would
# not do: macOS never reports POLLHUP on one.
cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
echo \$\$ > relay.pid
"$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST" <&0 | cat &
relay=\$!
trap 'kill \$relay' TERM
wait
EOF

start_silent_target "$TRAP_HUP"
kill -TERM "$PROXY_PID"
wait "$PROXY_PID"
proxy_code=$?
wait_until 5 test -f got-hup
assert_equals "A terminated host-proxy ends its connector" "$proxy_code:$(cat got-hup 2>/dev/null)" "143:hup"
stop_silent_target
kill "$(cat relay.pid)" 2>/dev/null

# Restore the connector.
cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
exec "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
EOF

run_test_exit "Missing allowlist exits 125" 125 "fopen allowlist:" "" "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" ./no-such-allowlist

# The entry and the request resolve against the allowlist directory, so a
# project can keep its tools beside its allowlist.
cat <<'EOF' > "./tool.sh"
#!/bin/sh
printf 'tool ran in %s\n' "$(pwd)"
EOF
chmod +x "./tool.sh"
echo "./tool.sh" >> "$ALLOWLIST"
run_test "Workspace-relative command" "tool ran in" "" "$LOCAL_HOST_PROXY" ./tool.sh

# Resolution is what is compared, so the two ways of naming that file meet.
# pwd -P, because the wrapper resolves against the directory getcwd reports.
WORKSPACE=$(pwd -P)
run_test "Absolute request meets a relative entry" "tool ran in" "" \
    "$LOCAL_HOST_PROXY" "$WORKSPACE/tool.sh"

# Denied by the resolution rule, not by the lookup: the unwound form names an
# allowlisted file, and a bare name is one PATH lookup away from one.
UNAME_DIR=${UNAME_BIN%/*}
UNWOUND_UNAME="$UNAME_DIR/../${UNAME_DIR##*/}/${UNAME_BIN##*/}"
run_test_exit "Bare command name denied" 126 \
    "Error: Command 'uname' has no directory; write it absolutely" \
    "" "$LOCAL_HOST_PROXY" uname
run_test_exit "Unwound path denied" 126 \
    "Error: Command '$UNWOUND_UNAME' contains a '..' component" "" \
    "$LOCAL_HOST_PROXY" "$UNWOUND_UNAME"
run_test_exit "Escaping relative path denied" 126 \
    "Error: Command './../tool.sh' contains a '..' component" "" \
    "$LOCAL_HOST_PROXY" ./../tool.sh

# An entry the wrapper cannot enforce is a configuration error, so it is caught
# when the list is read rather than when a request happens to name it.
UNRESOLVABLE_ALLOWLIST="./unresolvable_allowlist"
cat <<EOF > "$UNRESOLVABLE_ALLOWLIST"
$UNAME_BIN
wc +stdin
EOF
run_test_exit "Unresolvable allowlist entry refused" 125 \
    "Error: $UNRESOLVABLE_ALLOWLIST:2: 'wc' has no directory" \
    "${HEADER}1:1,${#UNAME_BIN}:$UNAME_BIN," \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$UNRESOLVABLE_ALLOWLIST"

# An option the wrapper does not know would otherwise be read as no option at
# all, so a misspelled +stdin would silently deny the stdin it asks for.
UNKNOWN_OPTION_ALLOWLIST="./unknown_option_allowlist"
cat <<EOF > "$UNKNOWN_OPTION_ALLOWLIST"
$UNAME_BIN
$WC_BIN +sdtin
EOF
run_test_exit "Unknown allowlist option refused" 125 \
    "Error: $UNKNOWN_OPTION_ALLOWLIST:2: unknown option '+sdtin'" \
    "${HEADER}1:1,${#UNAME_BIN}:$UNAME_BIN," \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$UNKNOWN_OPTION_ALLOWLIST"

# An allowlist of one line, $1 bytes long: the uname entry padded by a comment.
padded_allowlist() {
    awk -v cmd="$UNAME_BIN" -v len="$1" 'BEGIN {
        line = cmd " #"
        while (length(line) < len) line = line "x"
        print line
    }'
}
padded_allowlist 8192 > ./longest_line_allowlist
padded_allowlist 8193 > ./long_line_allowlist
run_test "Allowlist line up to the limit" "./longest_line_allowlist: 1 entry, no problems found" "" \
    "$LOCAL_HOST_WRAPPER" --check ./longest_line_allowlist
run_test_exit "Allowlist line over the limit refused" 125 \
    "Error: ./long_line_allowlist:1: line longer than 8192 bytes" \
    "${HEADER}1:1,${#UNAME_BIN}:$UNAME_BIN," \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" ./long_line_allowlist

awk -v cmd="$UNAME_BIN" 'BEGIN { for (i = 0; i < 256; i++) print cmd }' > ./full_allowlist
run_test "Allowlist entries up to the limit" "./full_allowlist: 256 entries, no problems found" "" \
    "$LOCAL_HOST_WRAPPER" --check ./full_allowlist
# A workspace PATH_MAX - 2 bytes deep, the deepest macOS's realpath accepts,
# holding an allowlist at both limits: every entry the longest line, a relative
# command. Every path it resolves is then as long as it can be.
DEEPEST_DIR=$(pwd -P)
_room=$((SYS_MAX - 2 - ${#DEEPEST_DIR}))
while [ "$_room" -gt 0 ]; do
    _n=$((_room > 201 ? 200 : _room - 1))
    [ $((_room - _n - 1)) -eq 1 ] && _n=$((_n - 1))
    DEEPEST_DIR="$DEEPEST_DIR/$(printf "%${_n}s" '' | tr ' ' 'd')"
    _room=$((_room - _n - 1))
done
mkdir -p "$DEEPEST_DIR"
_canonical=$(cd "$DEEPEST_DIR" && pwd -P)
assert_equals "The deepest workspace is PATH_MAX - 2 bytes" "${#_canonical}" "$((SYS_MAX - 2))"
(cd "$DEEPEST_DIR" && awk 'BEGIN { s = "x/"; while (length(s) < 8192) s = s "y"; for (i = 0; i < 256; i++) print s }' > ./allowlist)
run_test "Allowlist at both limits" "./allowlist: 256 entries, no problems found" "" \
    "$SH_BIN" -c 'cd "$0" && exec "$@"' "$DEEPEST_DIR" "$TEST_DIR/host-wrapper" --check ./allowlist
run_test_exit "Longest command against an allowlist at both limits" 126 "not in allowlist" "" \
    "$SH_BIN" -c 'request=$1; shift; cd "$0" && exec "$@" < "$request"' "$DEEPEST_DIR" \
    "$TEST_DIR/longest-command-at-both-limits" "$TEST_DIR/host-wrapper" -l "$TEST_DIR/audit.log" ./allowlist
cp ./full_allowlist ./overfull_allowlist
echo "$UNAME_BIN" >> ./overfull_allowlist
run_test_exit "Allowlist entries over the limit refused" 125 \
    "Error: ./overfull_allowlist:257: more than 256 entries" \
    "${HEADER}1:1,${#UNAME_BIN}:$UNAME_BIN," \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" ./overfull_allowlist

# Every spelling the syntax allows; a token split in the wrong place reads as
# an unknown option.
printf '\n# a comment\n  \t\n\t%s\t+stdin  +pty# a comment\r\n%s +term\r\n %s #\n' \
    "$WC_BIN" "$CAT_BIN" "$UNAME_BIN" > ./spelled_allowlist
run_test "Allowlist blanks, comments and CRLF" "./spelled_allowlist: 3 entries, no problems found" "" \
    "$LOCAL_HOST_WRAPPER" --check ./spelled_allowlist

# --check: the same two refusals, with no request and no audit log.
ENTRY_COUNT=$(grep -cE '^[[:space:]]*[^[:space:]#]' "$ALLOWLIST")
run_test "Check accepts a usable allowlist" \
    "$ALLOWLIST: $ENTRY_COUNT entries, no problems found" "" \
    "$LOCAL_HOST_WRAPPER" --check "$ALLOWLIST"
run_test_exit "Check refuses an unresolvable entry" 125 \
    "Error: $UNRESOLVABLE_ALLOWLIST:2: 'wc' has no directory" "" \
    "$LOCAL_HOST_WRAPPER" --check "$UNRESOLVABLE_ALLOWLIST"
run_test_exit "Check refuses an unknown option" 125 \
    "Error: $UNKNOWN_OPTION_ALLOWLIST:2: unknown option '+sdtin'" "" \
    "$LOCAL_HOST_WRAPPER" --check "$UNKNOWN_OPTION_ALLOWLIST"
run_test_exit "Check without a list names the usage" 125 "--check <allowlist_path>" "" \
    "$LOCAL_HOST_WRAPPER" --check

# Asserted on the entries these two requests added, not on the file existing.
"$LOCAL_HOST_PROXY" "$PRINTF_BIN" audited </dev/null >/dev/null 2>&1
"$LOCAL_HOST_PROXY" "$ID_BIN" </dev/null >/dev/null 2>&1
AUDIT_TAIL=$(tail -n 2 "$AUDIT_LOG" 2>/dev/null)
assert_contains "Audit records an allowed command" \
    "$AUDIT_TAIL" "[ALLOWED] [-] [-] $PRINTF_BIN audited"
assert_contains "Audit records a denied command" \
    "$AUDIT_TAIL" "[DENIED ] [-] [-] $ID_BIN"

# The default trail. Both directories are inside the scratch directory, so the
# suite never writes to the state directory of whoever runs it.
DEFAULT_ALLOWLIST="./default-allowlist"
printf '%s\n' "$UNAME_BIN" > "$DEFAULT_ALLOWLIST"
UNAME_REQUEST="${HEADER}1:1,${#UNAME_BIN}:$UNAME_BIN,"

printf '%s' "$UNAME_REQUEST" | env XDG_STATE_HOME="$TEST_DIR/state" \
    "$LOCAL_HOST_WRAPPER" "$DEFAULT_ALLOWLIST" >/dev/null 2>&1
assert_contains "Default trail goes to the state directory" \
    "$(cat "$TEST_DIR/state/host-wrapper/audit.log" 2>/dev/null)" \
    "[ALLOWED] [-] [-] $UNAME_BIN"

printf '%s' "$UNAME_REQUEST" | env -u XDG_STATE_HOME HOME="$TEST_DIR/home" \
    "$LOCAL_HOST_WRAPPER" "$DEFAULT_ALLOWLIST" >/dev/null 2>&1
assert_contains "Default trail follows HOME" \
    "$(cat "$TEST_DIR/home/.local/state/host-wrapper/audit.log" 2>/dev/null)" \
    "[ALLOWED] [-] [-] $UNAME_BIN"

run_test_exit "No state directory names the option" 125 \
    "name one with -l" "$UNAME_REQUEST" \
    env -u XDG_STATE_HOME -u HOME "$LOCAL_HOST_WRAPPER" "$DEFAULT_ALLOWLIST"

# A newline in an argument would otherwise append an entry of the guest's own
# wording.
FORGED='x
[2020-01-01 00:00:00] [ALLOWED] [admin] [-] /bin/sh'
AUDIT_BEFORE=$(wc -l < "$AUDIT_LOG" | tr -d ' ')
"$LOCAL_HOST_PROXY" "$PRINTF_BIN" "$FORGED" </dev/null >/dev/null 2>&1
AUDIT_AFTER=$(wc -l < "$AUDIT_LOG" | tr -d ' ')
assert_equals "A forged entry stays one entry" \
    "$((AUDIT_AFTER - AUDIT_BEFORE))" "1"
assert_contains "Control bytes in an argument are escaped" \
    "$(tail -n 1 "$AUDIT_LOG")" 'x\x0a[2020-01-01'

# Who ran what: the label names the key the host is serving, and the peer
# comes from sshd rather than from anything the guest sends.
printf '%s' "$UNAME_REQUEST" | env SSH_CONNECTION="192.0.2.5 51000 192.0.2.1 22" \
    "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" -n project-a "$DEFAULT_ALLOWLIST" \
    >/dev/null 2>&1
assert_contains "Audit records the label and the peer" \
    "$(tail -n 1 "$AUDIT_LOG")" \
    "[ALLOWED] [project-a] [192.0.2.5 51000] $UNAME_BIN"

# The trail is outside the workspace, so it outlives a target that empties it.
RM_BIN=$(find_bin rm)
GUARDED_WS="./guarded"
GUARDED_LOG="$TEST_DIR/guarded-audit.log"
mkdir -p "$GUARDED_WS"
printf '%s\n' "$RM_BIN" > "$GUARDED_WS/allowlist"
cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
exec "$LOCAL_HOST_WRAPPER" -l "$GUARDED_LOG" "$GUARDED_WS/allowlist"
EOF
"$LOCAL_HOST_PROXY" "$RM_BIN" -f ./allowlist </dev/null >/dev/null 2>&1
assert_equals "Audited command emptied its workspace" "$(ls "$GUARDED_WS")" ""
assert_contains "Audit survives the command it audits" \
    "$(cat "$GUARDED_LOG" 2>/dev/null)" "[ALLOWED] [-] [-] $RM_BIN -f ./allowlist"

cat <<EOF > "host-proxy-ssh.sh"
#!/bin/sh
exec "$LOCAL_HOST_WRAPPER" -l "$AUDIT_LOG" "$ALLOWLIST"
EOF

# The log is placed under a plain file, which no user can turn into a
# directory: a mode would not stop root, and the Linux run is root.
: > ./notadir
run_test_exit "Unopenable audit log refuses the request" 125 \
    "audit log ./notadir/audit.log: " \
    "${HEADER}1:1,${#UNAME_BIN}:$UNAME_BIN," \
    "$LOCAL_HOST_WRAPPER" -l ./notadir/audit.log "$ALLOWLIST"

# /dev/full fails every write without a disk to fill; macOS has no equivalent.
if [ -c /dev/full ]; then
    run_test_exit "Unwritable entry refuses the request" 125 \
        "Error: refusing to run a request that was not recorded" \
        "${HEADER}1:1,${#UNAME_BIN}:$UNAME_BIN," \
        "$LOCAL_HOST_WRAPPER" -l /dev/full "$ALLOWLIST"
    assert_equals "Unrecorded request did not run" "$(cat "$CAPTURE_OUT")" "4:x125,"
else
    printf '  (no /dev/full: skipping the unwritable-entry scenario)\n'
fi

# The example wrappers. One stub stands in for both tools: what is under test
# is which invocations reach a tool at all.
cat > "./wrappers/stub-tool" <<'EOF'
#!/bin/sh
printf 'ran:'
for a in "$@"; do printf ' [%s]' "$a"; done
printf '\n'
EOF
chmod +x "./wrappers/stub-tool"

# Each wrapper takes the tool from the environment, which belongs to the host: a
# request carries arguments and nothing else.
GIT="$TEST_DIR/wrappers/stub-tool"
CC="$TEST_DIR/wrappers/stub-tool"
export GIT CC

printf '%s\n%s\n' ./wrappers/git-sign.sh ./wrappers/cc.sh >> "$ALLOWLIST"

run_test "Git wrapper signs a commit" "ran: [commit] [-S] [-m] [from the guest]" "" \
    "$LOCAL_HOST_PROXY" ./wrappers/git-sign.sh commit -S -m "from the guest"
run_test_exit "Git wrapper refuses a -c before the subcommand" 2 \
    "unsupported subcommand: -c" "" \
    "$LOCAL_HOST_PROXY" ./wrappers/git-sign.sh -c core.pager=sh commit -S
run_test_exit "Git wrapper refuses another repository" 2 \
    "commit: unsupported argument: --git-dir=/tmp" "" \
    "$LOCAL_HOST_PROXY" ./wrappers/git-sign.sh commit -S --git-dir=/tmp
# The plugin and the response file both end in .c, which is what a source-file
# arm placed ahead of them would have accepted.
run_test_exit "Compiler wrapper refuses a plugin" 2 \
    "unsupported option: -fplugin=evil.c" "" \
    "$LOCAL_HOST_PROXY" ./wrappers/cc.sh -fplugin=evil.c main.c
run_test_exit "Compiler wrapper refuses a response file" 2 \
    "unsupported option: @flags.c" "" \
    "$LOCAL_HOST_PROXY" ./wrappers/cc.sh @flags.c main.c
run_test_exit "Compiler wrapper keeps its output in the workspace" 2 \
    "path outside the workspace: /tmp/out" "" \
    "$LOCAL_HOST_PROXY" ./wrappers/cc.sh -o /tmp/out main.c

run_test_exit "Proxy usage error exits 125" 125 "Usage:" "" "$LOCAL_HOST_PROXY"
run_test_exit "Unrunnable connector exits 125" 125 "execvp failed" "" \
    env HOST_PROXY_SSH_SCRIPT=./no-such-connector "$LOCAL_HOST_PROXY" "$UNAME_BIN"

# Only an x frame reports a status, so a connector that ends without one is a transport failure whatever its own exit.
TRANSPORT_FAILED="Error: transport failed before the command reported status"
MALFORMED="Error: malformed response from host-wrapper"
respond() {
    printf '#!/bin/sh\nprintf %s\n%s\n' "'$1'" "$2" > host-proxy-ssh.sh
}
respond '2:x7,' 'exit 0'
run_test_exit "Status frame decides the exit" 7 "" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"
respond '' 'kill -TERM $$'
run_test_exit "Killed connector exits 125" 125 "$TRANSPORT_FAILED" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"
respond '' 'exit 255'
run_test_exit "Connector exiting 255 exits 125" 125 "$TRANSPORT_FAILED" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"
respond '6:1hello,' 'exit 0'
run_test_exit "Response without a status" 125 "$TRANSPORT_FAILED" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"
assert_equals "Chunks before a failure still arrive" "$(cat "$CAPTURE_OUT")" "hello"
respond '9:1hel' 'exit 0'
run_test_exit "Truncated frame" 125 "$TRANSPORT_FAILED" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"
respond '3:9ab,2:x0,' 'exit 0'
run_test_exit "Unknown frame tag" 125 "$MALFORMED" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"
respond '06:1hello,2:x0,' 'exit 0'
run_test_exit "Frame length with a leading zero" 125 "$MALFORMED" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"
respond '2:x0,6:1hello,' 'exit 0'
run_test_exit "Frame after the status" 125 "$MALFORMED" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"
respond '4:x256,' 'exit 0'
run_test_exit "Status out of range" 125 "$MALFORMED" "" "$LOCAL_HOST_PROXY" "$UNAME_BIN"

test_summary
