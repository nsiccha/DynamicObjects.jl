#!/usr/bin/env bash
# Installed by DynamicObjects.install_worker_launcher (protocol @@PROTOCOL@@).
# Starts one DynamicObjects queue worker alongside the application process so
# both Julia starts (such as a large system image) overlap, then execs the
# application so the worker remains its direct child.
set -euo pipefail

PROTOCOL="@@PROTOCOL@@"
DO_UUID="@@DO_UUID@@"
DO_NAME="@@DO_NAME@@"

die() {
    printf 'with-queue-worker: %s\n' "$*" >&2
    exit 2
}

usage() {
    cat >&2 <<'EOF'
Usage: with-queue-worker [OPTIONS] -- <julia-command...>

Options:
  --preload=PkgA,PkgB   Comma-separated packages (Name or UUID:Name) to preload
                        in the early worker. May be repeated.
  --worker-flag=FLAG    Pass one explicit worker Julia flag (matches
                        configure_queue!(; worker_exeflags=...)). May be repeated.
  --worker [FLAGS...]   Treat all following arguments up to `--` as explicit
                        worker Julia flags.
  --julia=PATH          Override the Julia executable for the worker.
  --timeout=SECS        Seconds the early worker waits for the app before
                        exiting on its own (default: 60).
  -h, --help            Show this message.
EOF
}

PRELOADS=()
WORKER_FLAGS=()
WORKER_JULIA=""
TIMEOUT="60"

add_preloads() {
    local raw="$1" item
    local IFS=','
    for item in $raw; do
        [[ -n "$item" ]] && PRELOADS+=("$item")
    done
}

SAW_SEP=0
while (( $# > 0 )); do
    case "$1" in
        --preload=*)
            add_preloads "${1#--preload=}"
            shift
            ;;
        --preload)
            (( $# >= 2 )) || die "--preload requires an argument"
            add_preloads "$2"
            shift 2
            ;;
        --worker-flag=*)
            WORKER_FLAGS+=("${1#--worker-flag=}")
            shift
            ;;
        --worker-flag)
            (( $# >= 2 )) || die "--worker-flag requires an argument"
            WORKER_FLAGS+=("$2")
            shift 2
            ;;
        --worker)
            shift
            while (( $# > 0 )) && [[ "$1" != "--" ]]; do
                WORKER_FLAGS+=("$1")
                shift
            done
            ;;
        --julia=*)
            WORKER_JULIA="${1#--julia=}"
            shift
            ;;
        --julia)
            (( $# >= 2 )) || die "--julia requires an argument"
            WORKER_JULIA="$2"
            shift 2
            ;;
        --timeout=*)
            TIMEOUT="${1#--timeout=}"
            shift
            ;;
        --timeout)
            (( $# >= 2 )) || die "--timeout requires an argument"
            TIMEOUT="$2"
            shift 2
            ;;
        --)
            SAW_SEP=1
            shift
            break
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option '$1' (separate the application command with '--')"
            ;;
    esac
done

(( SAW_SEP == 1 && $# > 0 )) || die "missing '-- <julia-command...>'"
APP_CMD=("$@")
[[ -n "$WORKER_JULIA" ]] || WORKER_JULIA="${APP_CMD[0]}"

# Extract Julia startup options from the app command that DynamicObjects'
# normal worker spawn inherits from the parent (`Base.julia_cmd()` + project +
# heap-size-hint + default threads).
CHANNEL=()
INHERITED=()
APP_THREADS=""

idx=1
nargs=${#APP_CMD[@]}
if (( idx < nargs )) && [[ "${APP_CMD[$idx]}" == +* ]]; then
    CHANNEL=("${APP_CMD[$idx]}")
    idx=$(( idx + 1 ))
fi

while (( idx < nargs )); do
    arg="${APP_CMD[$idx]}"
    case "$arg" in
        --)
            break
            ;;
        -J|--sysimage|-C|--cpu-target|--heap-size-hint|--gcthreads|-O|--optimize|--min-optlevel|-g|--compile|--depwarn|--check-bounds|--inline|--math-mode|--compiled-modules|--pkgimages|--warn-overwrite|--warn-scope)
            if (( idx + 1 < nargs )); then
                INHERITED+=("$arg" "${APP_CMD[$(( idx + 1 ))]}")
                idx=$(( idx + 2 ))
            else
                idx=$(( idx + 1 ))
            fi
            ;;
        -J*|--sysimage=*|-C*|--cpu-target=*|--project|--project=*|--heap-size-hint=*|--gcthreads=*|-O*|--optimize=*|--min-optlevel=*|-g*|--compile=*|--depwarn=*|--check-bounds=*|--inline=*|--math-mode=*|--code-coverage|--code-coverage=*|--track-allocation|--track-allocation=*|--compiled-modules=*|--pkgimages=*|--warn-overwrite=*|--warn-scope=*)
            INHERITED+=("$arg")
            idx=$(( idx + 1 ))
            ;;
        -t|--threads)
            if (( idx + 1 < nargs )); then
                APP_THREADS="${APP_CMD[$(( idx + 1 ))]}"
                idx=$(( idx + 2 ))
            else
                idx=$(( idx + 1 ))
            fi
            ;;
        -t*)
            APP_THREADS="${arg#-t}"
            idx=$(( idx + 1 ))
            ;;
        --threads=*)
            APP_THREADS="${arg#--threads=}"
            idx=$(( idx + 1 ))
            ;;
        -L|--load|-e|--eval|-E|--print|-p|--procs|--machine-file|--trace-compile|--trace-compile-timing|--output-o|--output-bc|--output-ji|--output-incremental|--bug-report|--banner|--color|--startup-file|--history-file|--handle-signals|--sysimage-native-code|--strip-metadata|--strip-ir|--image-codegen)
            if (( idx + 1 < nargs )); then
                idx=$(( idx + 2 ))
            else
                idx=$(( idx + 1 ))
            fi
            ;;
        -L*|--load=*|-e*|--eval=*|-E*|--print=*|-p*|--procs=*|--machine-file=*|--trace-compile=*|--trace-compile-timing=*|--output-o=*|--output-bc=*|--output-ji=*|--output-incremental=*|--bug-report=*|--banner=*|--color=*|--startup-file=*|--history-file=*|--handle-signals=*|--sysimage-native-code=*|--strip-metadata=*|--strip-ir=*|--image-codegen=*|-i|-q|--quiet|-v|--version|-h|--help|--help-hidden)
            idx=$(( idx + 1 ))
            ;;
        -*)
            # Unrecognized flag: skip without assuming an argument.
            idx=$(( idx + 1 ))
            ;;
        *)
            # First positional argument (the application script): stop scanning Julia flags.
            break
            ;;
    esac
done

WORKER_CMD=("$WORKER_JULIA")
if (( ${#CHANNEL[@]} > 0 )); then
    WORKER_CMD+=("${CHANNEL[@]}")
fi
WORKER_CMD+=(--startup-file=no)
if (( ${#INHERITED[@]} > 0 )); then
    WORKER_CMD+=("${INHERITED[@]}")
fi

if (( ${#WORKER_FLAGS[@]} > 0 )); then
    WORKER_CMD+=("${WORKER_FLAGS[@]}")
else
    # Mirror DynamicObjects._worker_exeflags default single-worker thread count: N_default,1
    src_threads="$APP_THREADS"
    if [[ -z "$src_threads" ]] && [[ -n "${JULIA_NUM_THREADS+x}" ]]; then
        src_threads="$JULIA_NUM_THREADS"
    fi
    def_threads="${src_threads%%,*}"
    if [[ -z "$def_threads" ]]; then
        def_threads="1"
    fi
    WORKER_CMD+=("--threads=${def_threads},1")
fi

# Create private (0700) handoff directory, one-time token, and startup inputs,
# preserving the caller's umask for both the worker and the application.
ORIG_UMASK=$(umask)
umask 077
DIR=$(mktemp -d "${TMPDIR:-/tmp}/do-early-worker.XXXXXX")
chmod 700 "$DIR"

cleanup_on_fail() {
    local rc=$?
    if [[ -n "${WORKER_PID:-}" ]]; then
        kill -9 "$WORKER_PID" 2>/dev/null || true
    fi
    rm -rf "$DIR" 2>/dev/null || true
    exit "$rc"
}
trap cleanup_on_fail ERR

TOKEN=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \t\r\n')
[[ ${#TOKEN} -eq 64 ]] || die "failed to generate one-time handshake token"
printf '%s' "$TOKEN" > "$DIR/token"
chmod 600 "$DIR/token"

: > "$DIR/worker_flags"
if (( ${#WORKER_FLAGS[@]} > 0 )); then
    printf '%s\0' "${WORKER_FLAGS[@]}" > "$DIR/worker_flags"
fi
chmod 600 "$DIR/worker_flags"

: > "$DIR/preload"
if (( ${#PRELOADS[@]} > 0 )); then
    printf '%s\0' "${PRELOADS[@]}" > "$DIR/preload"
fi
chmod 600 "$DIR/preload"

cat > "$DIR/worker_startup.jl" <<'@@STARTUP_DELIM@@'
@@WORKER_STARTUP_SOURCE@@
@@STARTUP_DELIM@@
chmod 600 "$DIR/worker_startup.jl"

umask "$ORIG_UMASK"

WORKER_OPENBLAS="${OPENBLAS_NUM_THREADS-1}"

# Wire worker stdout/stderr through anonymous OS pipe(2) descriptors rather than mkfifo:
# on macOS/Darwin, kqueue does not deliver a last-writer-disconnect EV_EOF event on S_IFIFO
# (libuv src/unix/kqueue.c), leaving unterminated trailing lines unread after worker death.
# Dup the read ends onto unused FDs >= 20 so shell wrappers using FDs 3..9 cannot collide,
# close write ends in the launcher, and exec the app so the worker remains its direct child.
N_WORKER=$(( ${#WORKER_CMD[@]} + 1 ))
if command -v perl >/dev/null 2>&1; then
    trap - ERR
    exec perl -e '
        use strict;
        use warnings;
        no warnings "exec";
        use Fcntl qw(F_DUPFD);
        my ($dir, $proto, $timeout, $do_uuid, $do_name, $w_openblas, $nw) = splice(@ARGV, 0, 7);
        my @wcmd = splice(@ARGV, 0, $nw);
        my @acmd = @ARGV;
        my $cleanup = sub { system("rm", "-rf", "--", $dir); };
        # Perl sets SIGFPE to SIG_IGN at startup; restore default before fork/exec.
        $SIG{FPE} = "DEFAULT";
        my ($out_r, $out_w, $err_r, $err_w);
        if (!pipe($out_r, $out_w) || !pipe($err_r, $err_w)) {
            my $err = $!;
            $cleanup->();
            die "with-queue-worker: pipe: $err\n";
        }
        my $pid = fork();
        if (!defined $pid) {
            my $err = $!;
            $cleanup->();
            die "with-queue-worker: fork: $err\n";
        }
        if ($pid == 0) {
            close $out_r;
            close $err_r;
            open(STDIN, "<", "/dev/null") or do { print STDERR "with-queue-worker: /dev/null: $!\n"; exit 127; };
            open(STDOUT, ">&", $out_w) or do { print STDERR "with-queue-worker: dup stdout: $!\n"; exit 127; };
            open(STDERR, ">&", $err_w) or exit 127;
            close $out_w;
            close $err_w;
            $ENV{DO_EARLY_WORKER_MODE} = "worker";
            $ENV{DO_EARLY_WORKER_DIR} = $dir;
            $ENV{DO_EARLY_WORKER_PROTOCOL} = $proto;
            $ENV{DO_EARLY_WORKER_TIMEOUT} = $timeout;
            $ENV{DO_EARLY_WORKER_DO_UUID} = $do_uuid;
            $ENV{DO_EARLY_WORKER_DO_NAME} = $do_name;
            $ENV{OPENBLAS_NUM_THREADS} = $w_openblas;
            exec { $wcmd[0] } @wcmd;
            print STDERR "with-queue-worker: exec $wcmd[0]: $!\n";
            eval { require POSIX; POSIX::_exit(127); };
            exit 127;
        }
        close $out_w;
        close $err_w;
        my $out_fd = fcntl($out_r, F_DUPFD, 20);
        my $err_fd = defined($out_fd) ? fcntl($err_r, F_DUPFD, 20) : undef;
        if (!defined($out_fd) || !defined($err_fd)) {
            my $err = $!;
            kill 9, $pid;
            waitpid($pid, 0);
            $cleanup->();
            die "with-queue-worker: fcntl(F_DUPFD): $err\n";
        }
        close $out_r;
        close $err_r;
        delete $ENV{DO_EARLY_WORKER_MODE};
        $ENV{DO_EARLY_WORKER_DIR} = $dir;
        $ENV{DO_EARLY_WORKER_PID} = $pid;
        $ENV{DO_EARLY_WORKER_STDOUT_FD} = $out_fd;
        $ENV{DO_EARLY_WORKER_STDERR_FD} = $err_fd;
        $ENV{DO_EARLY_WORKER_PROTOCOL} = $proto;
        exec { $acmd[0] } @acmd;
        my $err = $!;
        kill 9, $pid;
        waitpid($pid, 0);
        $cleanup->();
        print STDERR "with-queue-worker: exec $acmd[0]: $err\n";
        exit 127;
    ' -- "$DIR" "$PROTOCOL" "$TIMEOUT" "$DO_UUID" "$DO_NAME" "$WORKER_OPENBLAS" "$N_WORKER" \
        "${WORKER_CMD[@]}" "$DIR/worker_startup.jl" "${APP_CMD[@]}"
elif command -v python3 >/dev/null 2>&1; then
    trap - ERR
    exec python3 -c '
import fcntl, os, shutil, signal, sys
d, proto, timeout, do_uuid, do_name, w_openblas, nw = sys.argv[1:8]
nw = int(nw)
wcmd = sys.argv[8:8 + nw]
acmd = sys.argv[8 + nw:]
signal.signal(signal.SIGPIPE, signal.SIG_DFL)
signal.signal(signal.SIGXFSZ, signal.SIG_DFL)
try:
    out_r, out_w = os.pipe()
    err_r, err_w = os.pipe()
    pid = os.fork()
except Exception as e:
    shutil.rmtree(d, ignore_errors=True)
    sys.stderr.write(f"with-queue-worker: {e}\n")
    sys.exit(2)
if pid == 0:
    try:
        os.close(out_r)
        os.close(err_r)
        if out_w <= 2:
            n = fcntl.fcntl(out_w, fcntl.F_DUPFD, 20)
            os.close(out_w)
            out_w = n
        if err_w <= 2:
            n = fcntl.fcntl(err_w, fcntl.F_DUPFD, 20)
            os.close(err_w)
            err_w = n
        devnull = os.open(os.devnull, os.O_RDONLY)
        os.dup2(devnull, 0)
        if devnull > 2:
            os.close(devnull)
        os.dup2(out_w, 1)
        os.dup2(err_w, 2)
        os.close(out_w)
        os.close(err_w)
        os.environ["DO_EARLY_WORKER_MODE"] = "worker"
        os.environ["DO_EARLY_WORKER_DIR"] = d
        os.environ["DO_EARLY_WORKER_PROTOCOL"] = proto
        os.environ["DO_EARLY_WORKER_TIMEOUT"] = timeout
        os.environ["DO_EARLY_WORKER_DO_UUID"] = do_uuid
        os.environ["DO_EARLY_WORKER_DO_NAME"] = do_name
        os.environ["OPENBLAS_NUM_THREADS"] = w_openblas
        os.execvp(wcmd[0], wcmd)
    except Exception as e:
        try:
            os.write(2, f"with-queue-worker: exec {wcmd[0]}: {e}\n".encode())
        except Exception:
            pass
        os._exit(127)
os.close(out_w)
os.close(err_w)
try:
    out_fd = fcntl.fcntl(out_r, fcntl.F_DUPFD, 20)
    err_fd = fcntl.fcntl(err_r, fcntl.F_DUPFD, 20)
    os.close(out_r)
    os.close(err_r)
    os.environ.pop("DO_EARLY_WORKER_MODE", None)
    os.environ["DO_EARLY_WORKER_DIR"] = d
    os.environ["DO_EARLY_WORKER_PID"] = str(pid)
    os.environ["DO_EARLY_WORKER_STDOUT_FD"] = str(out_fd)
    os.environ["DO_EARLY_WORKER_STDERR_FD"] = str(err_fd)
    os.environ["DO_EARLY_WORKER_PROTOCOL"] = proto
    os.execvp(acmd[0], acmd)
except Exception as e:
    try:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    except Exception:
        pass
    shutil.rmtree(d, ignore_errors=True)
    sys.stderr.write(f"with-queue-worker: exec {acmd[0]}: {e}\n")
    sys.exit(127)
' "$DIR" "$PROTOCOL" "$TIMEOUT" "$DO_UUID" "$DO_NAME" "$WORKER_OPENBLAS" "$N_WORKER" \
        "${WORKER_CMD[@]}" "$DIR/worker_startup.jl" "${APP_CMD[@]}"
else
    # Fallback for minimal Linux containers lacking both perl and python3.
    USED_FDS=" "
    pick_free_fd() {
        local outvar="$1" fd
        for fd in 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59; do
            case "$USED_FDS" in
                *" $fd "*) continue ;;
            esac
            if ! { true <&"$fd"; } 2>/dev/null; then
                USED_FDS="${USED_FDS}${fd} "
                eval "$outvar=\$fd"
                return 0
            fi
        done
        die "could not allocate free file descriptors for worker stdio"
    }

    umask 077
    pick_free_fd OUT_RW
    pick_free_fd ERR_RW
    pick_free_fd OUT_R
    pick_free_fd ERR_R
    pick_free_fd OUT_W
    pick_free_fd ERR_W

    mkfifo -m 600 "$DIR/out.fifo" "$DIR/err.fifo"
    eval "exec ${OUT_RW}<>\"\$DIR/out.fifo\" ${ERR_RW}<>\"\$DIR/err.fifo\""
    eval "exec ${OUT_R}<\"\$DIR/out.fifo\" ${ERR_R}<\"\$DIR/err.fifo\""
    eval "exec ${OUT_W}>\"\$DIR/out.fifo\" ${ERR_W}>\"\$DIR/err.fifo\""
    eval "exec ${OUT_RW}>&- ${ERR_RW}>&-"
    rm -f "$DIR/out.fifo" "$DIR/err.fifo"
    umask "$ORIG_UMASK"

    eval "DO_EARLY_WORKER_MODE=worker \
        DO_EARLY_WORKER_DIR=\"\$DIR\" \
        DO_EARLY_WORKER_PROTOCOL=\"\$PROTOCOL\" \
        DO_EARLY_WORKER_TIMEOUT=\"\$TIMEOUT\" \
        DO_EARLY_WORKER_DO_UUID=\"\$DO_UUID\" \
        DO_EARLY_WORKER_DO_NAME=\"\$DO_NAME\" \
        OPENBLAS_NUM_THREADS=\"\$WORKER_OPENBLAS\" \
        \"\${WORKER_CMD[@]}\" \"\$DIR/worker_startup.jl\" \
        </dev/null 1>&${OUT_W} 2>&${ERR_W} ${OUT_R}>&- ${ERR_R}>&- ${OUT_W}>&- ${ERR_W}>&- &"
    WORKER_PID=$!

    # Drop launcher's write ends so the worker is the sole writer (ensures clean EOF on worker exit).
    eval "exec ${OUT_W}>&- ${ERR_W}>&-"

    unset DO_EARLY_WORKER_MODE
    export DO_EARLY_WORKER_DIR="$DIR"
    export DO_EARLY_WORKER_PID="$WORKER_PID"
    export DO_EARLY_WORKER_STDOUT_FD="$OUT_R"
    export DO_EARLY_WORKER_STDERR_FD="$ERR_R"
    export DO_EARLY_WORKER_PROTOCOL="$PROTOCOL"

    trap - ERR
    set +e
    exec "${APP_CMD[@]}"
    rc=$?
    kill -9 "$WORKER_PID" 2>/dev/null || true
    rm -rf "$DIR" 2>/dev/null || true
    exit "$rc"
fi
