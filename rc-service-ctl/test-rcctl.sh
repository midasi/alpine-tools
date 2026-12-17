#!/bin/ash
#
# Tests for rcctl (rc-service-ctl.sh) using mocked OpenRC tools.
# No root needed, no real service is touched.
#
# Usage: ./test-rcctl.sh [path/to/rc-service-ctl.sh]
#
# SPDX-License-Identifier: MIT

script=$(realpath "${1:-$(dirname "$0")/rc-service-ctl.sh}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pass=0; fail=0
unset COLUMNS   # tests set the width themselves

mock="$work/mock"
mkdir -p "$mock/bin" "$mock/init.d" "$mock/state" "$mock/fail" \
    "$mock/runlevels/default" "$mock/runlevels/boot"

# --- mocks -------------------------------------------------------------------

# rc-service [-q] -r <svc> | rc-service [-q] <svc> <cmd>
# State in $MOCK/state/<svc>, failures forced by $MOCK/fail/<svc>-<cmd>
cat > "$mock/bin/rc-service" <<'EOF'
#!/bin/sh
echo "rc-service $*" >> "$MOCK/calls"
q=0; [ "$1" = "-q" ] && q=1 && shift
if [ "$1" = "-r" ]; then
    [ -f "$MOCK/init.d/$2" ] && echo "$MOCK/init.d/$2" && exit 0
    echo " * rc-service: service \`$2' does not exist" >&2; exit 1
fi
svc=$1; cmd=$2
[ -f "$MOCK/init.d/$svc" ] || { echo " * rc-service: service \`$svc' does not exist" >&2; exit 1; }
state=$(cat "$MOCK/state/$svc" 2>/dev/null || echo stopped)
[ -e "$MOCK/fail/$svc-$cmd" ] && { echo " * ERROR: $svc failed to $cmd" >&2; exit 1; }
say() { [ $q -eq 1 ] || echo "$@"; }
case "$cmd" in
    status)
        say " * status: $state"
        case "$state" in started) exit 0 ;; crashed) exit 32 ;; *) exit 3 ;; esac ;;
    start|restart) echo started > "$MOCK/state/$svc"; say " * Starting $svc ... [ ok ]" ;;
    stop) echo stopped > "$MOCK/state/$svc"; say " * Stopping $svc ... [ ok ]" ;;
    reload)
        grep -q '^reload()' "$MOCK/init.d/$svc" || {
            echo " * ERROR: $svc does not have a reload function" >&2; exit 1; }
        say " * Reloading $svc ... [ ok ]" ;;
    *) echo " * ERROR: unknown function $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$mock/bin/rc-update" <<'EOF'
#!/bin/sh
echo "rc-update $*" >> "$MOCK/calls"
[ "$1" = "-q" ] && shift
[ -e "$MOCK/fail/$2-$1" ] && { echo " * rc-update: failed" >&2; exit 1; }
echo " * service $2 ${1}ed"
EOF

cat > "$mock/bin/rc-status" <<'EOF'
#!/bin/sh
echo "rc-status $*" >> "$MOCK/calls"
# Plain (non-terminal) format of rc-status: " name<spaces> [ msg ]",
# right-aligned to COLUMNS (default 80); boot services only with -a
line() {
    cols=$(( ${COLUMNS:-80} - (${#2} + 5) ))
    printf ' %s' "$1"
    i=$(( ${#1} + 1 ))
    while [ $i -lt $cols ]; do printf ' '; i=$((i + 1)); done
    printf ' [ %s ]\n' "$2"
}
svcline() {
    msg=" $(cat "$MOCK/state/$1") "
    [ -f "$MOCK/uptime/$1" ] && msg=" started $(cat "$MOCK/uptime/$1")"
    line "$1" "$msg"
}
# -u: services without runlevel link, including those listed under default
if [ "$1" = "-u" ]; then
    for f in "$MOCK"/init.d/*; do
        svc=${f##*/}
        ls "$MOCK"/runlevels/*/"$svc" >/dev/null 2>&1 || svcline "$svc"
    done
    exit 0
fi
if [ "$1" = "-a" ]; then
    echo "Runlevel: boot"
    for f in "$MOCK"/runlevels/boot/*; do [ -L "$f" ] && svcline "${f##*/}"; done
fi
# Services in $MOCK/unused are in no runlevel and stopped: only -u lists them.
# Services in $MOCK/needed and $MOCK/manual are listed in these sections.
echo "Runlevel: default"
for f in "$MOCK"/init.d/*; do
    svc=${f##*/}
    [ -e "$MOCK/runlevels/boot/$svc" ] && continue
    [ -e "$MOCK/unused/$svc" ] && continue
    [ -e "$MOCK/needed/$svc" ] && continue
    [ -e "$MOCK/manual/$svc" ] && continue
    svcline "$svc"
done
echo "Dynamic Runlevel: needed/wanted"
for f in "$MOCK"/needed/*; do [ -e "$f" ] && svcline "${f##*/}"; done
echo "Dynamic Runlevel: manual"
for f in "$MOCK"/manual/*; do [ -e "$f" ] && svcline "${f##*/}"; done
exit 0
EOF
chmod +x "$mock/bin/"*

# Create a service: mksvc <name> <state> [initscript lines...]
mksvc() {
    name=$1; state=$2; shift 2
    printf '#!/sbin/openrc-run\n' > "$mock/init.d/$name"
    for line do printf '%s\n' "$line" >> "$mock/init.d/$name"; done
    echo "$state" > "$mock/state/$name"
    rm -f "$mock/unused/$name" "$mock/needed/$name" "$mock/manual/$name"
    # OpenRC lists started and crashed services in <svcdir>/started
    rm -f "$mock/svcdir/started/$name"
    case "$state" in started|crashed)
        ln -s "$mock/init.d/$name" "$mock/svcdir/started/$name" ;;
    esac
}

# A stopped service in no runlevel, listed only by rc-status -u: mkunused <name>
mkunused() {
    mksvc "$1" stopped
    touch "$mock/unused/$1"
}

# A started service in a dynamic runlevel: mkdynamic <needed|manual> <name>
mkdynamic() {
    mksvc "$2" started
    touch "$mock/$1/$2"
}

# Record the main process without cgroup:
# mkpidfile <svc> <pid> (start-stop-daemon), mkchildpid <svc> <pid> (supervise-daemon)
mkpidfile() {
    mkdir -p "$mock/svcdir/options/$1" "$mock/pids"
    echo "$2" > "$mock/pids/$1.pid"
    echo "$mock/pids/$1.pid" > "$mock/svcdir/options/$1/pidfile"
}
mkchildpid() {
    mkdir -p "$mock/svcdir/options/$1"
    echo "$2" > "$mock/svcdir/options/$1/child_pid"
}

# Daemon record as start-stop-daemon/supervise-daemon write it:
# mkdaemon <svc> [pid]; without pid the record has no pidfile
mkdaemon() {
    dir="$mock/svcdir/daemons/$1"
    mkdir -p "$dir" "$mock/pids"
    n=$(( $(ls "$dir" | wc -l) + 1 ))
    record="$dir/$(printf '%03d' $n)"
    printf 'exec=/usr/sbin/%s\nargv_0=/usr/sbin/%s\npidfile=' "$1" "$1" > "$record"
    if [ -n "$2" ]; then
        echo "$2" > "$mock/pids/$1-$n.pid"
        printf '%s' "$mock/pids/$1-$n.pid" >> "$record"
    fi
    printf '\n' >> "$record"
}

# A process outside any cgroup: mkmaps <pid> [maps lines...]
mkmaps() {
    mkdir -p "$mock/proc/$1"
    maps="$mock/proc/$1/maps"
    shift
    : > "$maps"
    for line do printf '%s\n' "$line" >> "$maps"; done
}

# Put a process into a service cgroup: mkproc <cgroup path> <pid> [maps lines...]
mkproc() {
    mkdir -p "$mock/cgroup/$1"
    echo "$2" >> "$mock/cgroup/$1/cgroup.procs"
    shift
    mkmaps "$@"
}

# Typical maps lines
lib_ok='7f00-7f10 r-xp 00000000 fd:00 1234    /usr/lib/libssl.so.3'
lib_del='7f00-7f10 r-xp 00000000 fd:00 1234    /usr/lib/libssl.so.3 (deleted)'
exe_del='5600-5610 r-xp 00000000 fd:00 99      /usr/sbin/nginx (deleted)'
memfd_del='7f20-7f30 rw-s 00000000 00:01 77     /memfd:pulseaudio (deleted)'
tmp_del='7f40-7f50 rw-s 00000000 fd:00 88      /tmp/ib12345 (deleted)'
shm_del='7f60-7f70 rw-s 00000000 00:01 66      /SYSV00000000 (deleted)'

reset() {
    rm -rf "$mock/init.d/"* "$mock/state/"* "$mock/fail/"* \
        "$mock/runlevels/"*/* "$mock/calls" "$work/pwned" \
        "$mock/cgroup" "$mock/proc" "$mock/svcdir" "$mock/pids" "$mock/uptime" \
        "$mock/unused" "$mock/needed" "$mock/manual"
    mkdir -p "$mock/cgroup" "$mock/proc" "$mock/svcdir/started" "$mock/uptime" \
        "$mock/unused" "$mock/needed" "$mock/manual"
    : > "$mock/calls"
    mksvc nginx   started 'description="Nginx web server"' \
        'extra_started_commands="reload"' 'reload() {' '  :' '}'
    mksvc crond   stopped "description='Cron daemon'"
    mksvc ntpd    crashed 'description="NTP daemon, 100% accurate, a=b"'
    mksvc openntpd started
    ln -s "$mock/init.d/openntpd" "$mock/runlevels/default/openntpd"
    ln -s "$mock/init.d/nginx" "$mock/runlevels/boot/nginx"
}

# --- helpers -----------------------------------------------------------------

# run <args...>: run rcctl, set $out, $errout, $rc
run() {
    MOCK=$mock PATH="$mock/bin:$PATH" RCCTL_RUNLEVELDIR="$mock/runlevels" \
        RCCTL_CGROUPDIR="$mock/cgroup" RCCTL_PROCDIR="$mock/proc" \
        RCCTL_SVCDIR="$mock/svcdir" COLUMNS="${COLUMNS:-}" \
        /bin/ash "$script" "$@" > "$work/out" 2> "$work/err"
    rc=$?
    out=$(cat "$work/out"); errout=$(cat "$work/err")
}

ok()  { pass=$((pass + 1)); }
bad() {
    fail=$((fail + 1))
    echo "FAIL: $tname: $*"
    echo "  rc=$rc"; echo "  stdout: $out" | head -n 12; echo "  stderr: $errout"
}

expect_rc()       { [ "$rc" -eq "$1" ] && ok || bad "expected rc $1"; }
expect_out()      { printf '%s\n' "$out" | grep -qF -- "$1" && ok || bad "stdout lacks '$1'"; }
expect_no_out()   { printf '%s\n' "$out" | grep -qF -- "$1" && bad "stdout has '$1'" || ok; }
expect_err()      { printf '%s\n' "$errout" | grep -qF -- "$1" && ok || bad "stderr lacks '$1'"; }
expect_call()     { grep -qxF -- "$1" "$mock/calls" && ok || bad "no call '$1'"; }
expect_no_call()  { grep -qF -- "$1" "$mock/calls" && bad "unexpected call '$1'" || ok; }
expect_out_exact() { [ "$out" = "$1" ] && ok || bad "stdout differs, expected:
$1"; }
t() { tname=$1; reset; }

# --- usage and parsing ---------------------------------------------------------

t "no arguments shows the short usage without exit status"
run; expect_rc 1; expect_err "Usage:"; expect_err "several at once"
expect_err "<service> [service...]"; expect_err "e.g. rc-service-ctl.sh restart"
printf '%s\n' "$errout" | grep -q "Exit status" && bad "exit status in short usage" || ok

t "help shows usage, notes and exit status"
run -h; expect_rc 0; expect_err "Usage:"; expect_err "Exit status:"
expect_err "Every service"
run --help; expect_rc 0; expect_err "Exit status:"

t "usage error shows the short usage"
run -x; expect_rc 1; expect_err "Usage:"
printf '%s\n' "$errout" | grep -q "Exit status" && bad "exit status in short usage" || ok

t "unknown command"
run frobnicate nginx; expect_rc 1; expect_err "unknown command"

t "unknown option"
run -x start nginx; expect_rc 1; expect_no_call "nginx start"

t "only options, no command"
run -q; expect_rc 1; expect_err "no command"

t "command without service"
run start; expect_rc 1; expect_err "specify one or multiple services"

t "status without service runs rc-status and keeps its exit code"
run status; expect_rc 0; expect_call "rc-status "; expect_out "Runlevel: default"

t "quiet option before the command"
run -q start crond; expect_rc 0; expect_call "rc-service -q crond start"

t "quiet option after the command"
run start -q crond; expect_rc 0; expect_call "rc-service -q crond start"

t ".service suffix is removed"
run start crond.service; expect_rc 0; expect_call "rc-service crond start"

# --- input validation (no command injection) ---------------------------------

t "command substitution in service name is not executed"
run status "nginx \$(touch $work/pwned)"
expect_rc 1; expect_err "invalid service name"
[ -e "$work/pwned" ] && bad "injected command ran" || ok

t "semicolon in service name is rejected"
run start "nginx;touch $work/pwned"
expect_rc 1; [ -e "$work/pwned" ] && bad "injected command ran" || ok
expect_no_call "nginx;"

t "service name starting with dash is rejected"
run start -- -r; expect_rc 1; expect_err "invalid service name"

t "empty argument does not stop processing"
run start "" crond; expect_rc 1; expect_call "rc-service crond start"

# --- simple actions and exit codes -------------------------------------------

t "start several services"
run start crond nginx; expect_rc 0
expect_call "rc-service crond start"; expect_call "rc-service nginx start"

t "failed start exits 1"
touch "$mock/fail/crond-start"
run start crond; expect_rc 1

t "failure of first service does not stop the second"
touch "$mock/fail/crond-stop"
run stop crond nginx; expect_rc 1; expect_call "rc-service nginx stop"

t "unknown service exits 1, others are handled"
run restart nosuch nginx; expect_rc 1; expect_err "nosuch: unknown service"
expect_call "rc-service nginx restart"

t "unknown service: only one error message"
run start nosuch
[ "$(printf '%s\n' "$errout" | grep -c nosuch)" -eq 1 ] && ok || bad "duplicate error"

t "no colour codes on a non-terminal"
run start nosuch; printf '%s' "$errout" | grep -q "$(printf '\033')" && bad "colour codes" || ok

t "enable and disable"
run enable crond; expect_rc 0; expect_call "rc-update add crond"
run disable -q crond; expect_rc 0; expect_call "rc-update -q del crond"

t "failed enable exits 1"
touch "$mock/fail/crond-add"
run enable crond; expect_rc 1

t "enable does not query the status"
run enable crond; expect_no_call "crond status"

# --- status ------------------------------------------------------------------

t "status of a running service"
run status nginx; expect_rc 0; expect_out " * nginx: started"

t "status of a stopped service exits 3"
run status crond; expect_rc 3; expect_out " * crond: stopped"

t "status of a crashed service exits 3"
run status ntpd; expect_rc 3; expect_out " * ntpd: crashed"

t "status of several services shows each name"
run status nginx crond; expect_rc 3
expect_out " * nginx: started"; expect_out " * crond: stopped"

t "status with unknown service exits 1"
run status nginx nosuch; expect_rc 1

t "quiet status prints nothing but keeps the exit code"
run -q status crond; expect_rc 3; expect_out_exact ""

# --- restart detection (via status nginx) ------------------------------------

t "replaced library in cgroup: restart needed, exit code unchanged"
mkproc openrc.nginx 101 "$lib_del"
run status nginx; expect_rc 0
expect_out_exact " * nginx: started, restart needed"

t "status of several services: one line each"
mkproc openrc.nginx 101 "$lib_del"
mkproc openrc.openntpd 105 "$lib_ok"
run status nginx openntpd crond; expect_rc 3
expect_out_exact " * nginx: started, restart needed
 * openntpd: started
 * crond: stopped"

t "replaced executable: restart needed"
mkproc openrc.nginx 101 "$exe_del"
run status nginx; expect_out " * nginx: started, restart needed"

t "current files: nothing shown"
mkproc openrc.nginx 101 "$lib_ok"
run status nginx; expect_rc 0; expect_out_exact " * nginx: started"

t "memfd, temp files and shared memory do not count"
mkproc openrc.nginx 101 "$memfd_del" "$tmp_del" "$shm_del" "$lib_ok"
run status nginx; expect_out_exact " * nginx: started"

t "second process of the service needs restart"
mkproc openrc.nginx 101 "$lib_ok"
mkproc openrc.nginx 102 "$lib_del"
run status nginx; expect_out " * nginx: started, restart needed"

t "process in a sub-cgroup is checked"
mkproc openrc.nginx/worker 103 "$lib_del"
run status nginx; expect_out " * nginx: started, restart needed"

t "hybrid mode cgroup path"
mkproc unified/openrc.nginx 104 "$lib_del"
run status nginx; expect_out " * nginx: started, restart needed"

t "exited process is ignored"
mkdir -p "$mock/cgroup/openrc.nginx"; echo 999 > "$mock/cgroup/openrc.nginx/cgroup.procs"
run status nginx; expect_rc 0; expect_out_exact " * nginx: started"

t "only the affected service is reported"
mkproc openrc.nginx 101 "$lib_del"
mkproc openrc.openntpd 105 "$lib_ok"
run status nginx openntpd
expect_out " * nginx: started, restart needed"; expect_no_out "openntpd: started, restart needed"

t "no cgroup, no pidfile: status shows nothing extra"
run status nginx openntpd; expect_rc 0
expect_out_exact " * nginx: started
 * openntpd: started"

t "pidfile fallback (start-stop-daemon)"
mkpidfile nginx 201; mkmaps 201 "$lib_del"
run status nginx; expect_out " * nginx: started, restart needed"

t "child_pid fallback (supervise-daemon)"
mkchildpid nginx 202; mkmaps 202 "$exe_del"
run status nginx; expect_out " * nginx: started, restart needed"

t "pidfile fallback, current files: nothing shown"
mkpidfile nginx 201; mkmaps 201 "$lib_ok"
run status nginx; expect_out_exact " * nginx: started"

t "cgroup takes precedence over pidfile"
mkproc openrc.nginx 101 "$lib_ok"
mkpidfile nginx 201; mkmaps 201 "$lib_del"
run status nginx; expect_out_exact " * nginx: started"

t "garbage in pidfile is ignored"
mkpidfile nginx "../../etc"
run status nginx; expect_rc 0; expect_out_exact " * nginx: started"

t "stopped service is not checked"
mkpidfile crond 203; mkmaps 203 "$lib_del"
run status crond; expect_no_out "restart needed"

t "quiet status shows nothing"
mkproc openrc.nginx 101 "$lib_del"
run -q status nginx; expect_rc 0; expect_out_exact ""

t "other commands do not check"
mkproc openrc.nginx 101 "$lib_del"
run info nginx; expect_no_out "restart needed"

if [ "$(id -u)" -ne 0 ]; then
    t "unreadable maps (not root): status shows nothing extra"
    mkproc openrc.nginx 101 "$lib_del"
    chmod 000 "$mock/proc/101/maps"
    run status nginx; expect_rc 0; expect_out_exact " * nginx: started"
else
    echo "SKIP: unreadable maps test (running as root)"
fi

# --- status without service --------------------------------------------------

# Output of the mocked rc-status itself, for comparison
raw_status() { MOCK=$mock COLUMNS=${1:-80} "$mock/bin/rc-status"; }

t "status overview without problems is identical to rc-status"
mkproc openrc.openntpd 105 "$lib_ok"
run status; expect_rc 0; expect_out_exact "$(raw_status 80)"

t "status overview: identical with COLUMNS=120"
COLUMNS=120 run status; expect_out_exact "$(raw_status 120)"

t "status overview: identical with uptime (supervise-daemon)"
echo "23 day(s) 15:39:00 (0)" > "$mock/uptime/openntpd"
run status; expect_out_exact "$(raw_status 80)"

t "status overview: restart needed next to started, same width"
mkproc openrc.openntpd 105 "$lib_del"
run status; expect_rc 0
line=$(printf '%s\n' "$out" | grep '^ openntpd')
expect_out "[  started, restart needed  ]"
[ ${#line} -eq 80 ] && ok || bad "width ${#line}, expected 80"
expect_out "$(raw_status 80 | grep '^ crond')"
expect_out "$(raw_status 80 | grep '^ ntpd')"

t "status overview: restart needed with uptime"
echo "23 day(s) 15:39:00 (0)" > "$mock/uptime/openntpd"
mkproc openrc.openntpd 105 "$lib_del"
run status; expect_out "[  started 23 day(s) 15:39:00 (0), restart needed ]"

t "status overview: service not listed by rc-status is not reported or checked"
mkproc openrc.nginx 101 "$lib_del"
run status; expect_rc 0; expect_out_exact "$(raw_status 80)"

t "status overview: stopped and crashed services are not checked"
mkproc openrc.crond 106 "$lib_del"
mkproc openrc.ntpd 107 "$lib_del"
run status; expect_out_exact "$(raw_status 80)"

t "status --all passes -a to rc-status, boot service marked inline"
mkproc openrc.nginx 101 "$lib_del"
run status --all; expect_rc 0; expect_call "rc-status -a"
expect_out "Runlevel: boot"
expect_out " nginx"
printf '%s\n' "$out" | grep '^ nginx' | grep -qF "[  started, restart needed  ]" && ok \
    || bad "nginx not marked inline"
expect_no_out " * nginx: restart needed"

t "status -a without problems is identical to rc-status -a"
run status -a; expect_rc 0
expect_out_exact "$(MOCK=$mock COLUMNS=80 "$mock/bin/rc-status" -a)"

t "status --all: services in no runlevel in a last section, marked disabled"
mkunused sshd; mkunused rsyncd
run status --all; expect_rc 0; expect_call "rc-status -u"
pad() { printf ' %-*s [  stopped, disabled  ]' $((80 - 25)) "$1"; }
expect_out_exact "$(MOCK=$mock COLUMNS=80 "$mock/bin/rc-status" -a)
Not in any runlevel
$(pad rsyncd)
$(pad sshd)"

t "status --all: disabled lines keep the width"
mkunused sshd
run status --all
line=$(printf '%s\n' "$out" | grep '^ sshd')
[ ${#line} -eq 80 ] && ok || bad "width ${#line}, expected 80"

t "status: service started by hand in no runlevel is marked disabled"
mkdynamic manual sshd
run status; expect_rc 0
expect_out "$(printf ' %-*s [  started, disabled  ]' $((80 - 25)) sshd)"

t "status: started by hand but enabled in another runlevel is not marked"
mkdynamic manual sshd
mkdir -p "$mock/runlevels/nonetwork"
ln -s "$mock/init.d/sshd" "$mock/runlevels/nonetwork/sshd"
run status; expect_out "$(raw_status 80 | grep '^ sshd')"; expect_no_out "disabled"

t "status: needed/wanted services are not marked disabled"
mkdynamic needed sysfs
run status; expect_out_exact "$(raw_status 80)"

t "status: disabled and restart needed"
mkdynamic manual sshd
mkproc openrc.sshd 108 "$lib_del"
run status; expect_out "[  started, disabled, restart needed  ]"

t "status: disabled with uptime"
mkdynamic manual sshd
echo "2 day(s) 01:00:00 (0)" > "$mock/uptime/sshd"
run status; expect_out "[  started 2 day(s) 01:00:00 (0), disabled ]"

t "status: only services in the manual section are marked"
# crond is in no runlevel too, but listed under default by the mock
run status; expect_no_out "disabled"

t "status --all: services already listed are not repeated"
mkunused sshd
run status --all
# crond and ntpd are in no runlevel too, but listed under default
[ "$(printf '%s\n' "$out" | grep -c '^ crond ')" -eq 1 ] && ok || bad "crond repeated"
[ "$(printf '%s\n' "$out" | grep -c '^ ntpd ')" -eq 1 ] && ok || bad "ntpd repeated"

t "status --all: no section if nothing is left"
run status --all; expect_no_out "Not in any runlevel"

t "status --all: section follows COLUMNS"
mkunused sshd
COLUMNS=120 run status --all
line=$(printf '%s\n' "$out" | grep '^ sshd')
[ ${#line} -eq 120 ] && ok || bad "width ${#line}, expected 120"

t "status without --all does not list services in no runlevel"
mkunused sshd
run status; expect_no_call "rc-status -u"; expect_no_out "sshd"

t "--all with a service is rejected"
run status -a nginx; expect_rc 1; expect_err "--all only works with status"

t "--all with another command is rejected"
run -a need-restart; expect_rc 1; expect_err "--all only works with status"

t "status overview: narrow terminal does not break lines"
mkproc openrc.openntpd 105 "$lib_del"
COLUMNS=20 run status
expect_out " openntpd [  started, restart needed  ]"

t "status overview: no colour codes on a non-terminal"
mkproc openrc.openntpd 105 "$lib_del"
run status; printf '%s' "$out" | grep -q "$(printf '\033')" && bad "colour codes" || ok

t "status overview: quiet marks nothing"
mkproc openrc.openntpd 105 "$lib_del"
run -q status; expect_no_out "restart needed"

# --- need-restart --------------------------------------------------------------

t "need-restart: service needing a restart exits 2"
mkproc openrc.nginx 101 "$lib_del"
run need-restart nginx; expect_rc 2
expect_out " * nginx: restart needed (uses replaced binaries or libraries)"

t "need-restart: service without restart need exits 0"
mkproc openrc.nginx 101 "$lib_ok"
run need-restart nginx; expect_rc 0; expect_out " * nginx: no restart needed"

t "need-restart: stopped service"
run need-restart crond; expect_rc 0; expect_out " * crond: not running"

t "need-restart: service without daemon (one-shot) exits 0"
run need-restart nginx; expect_rc 0
expect_out_exact " * nginx: no daemon, nothing to check"

t "need-restart: one-shot service without cgroup while others have one"
mkproc openrc.openntpd 105 "$lib_ok"
run need-restart nginx; expect_rc 0; expect_out " * nginx: no daemon, nothing to check"

t "need-restart: daemon from own start function, found by its record"
mkdaemon nginx 301; mkmaps 301 "$lib_del"
run need-restart nginx; expect_rc 2; expect_out "nginx: restart needed"

t "need-restart: daemon record, current files"
mkdaemon nginx 301; mkmaps 301 "$lib_ok"
run need-restart nginx; expect_rc 0; expect_out " * nginx: no restart needed"

t "need-restart: several daemon records, second needs restart"
mkdaemon nginx 301; mkmaps 301 "$lib_ok"
mkdaemon nginx 302; mkmaps 302 "$lib_del"
run need-restart nginx; expect_rc 2

t "need-restart: daemon without pidfile cannot be checked, exit 3"
mkdaemon nginx
run need-restart nginx; expect_rc 3
expect_out "nginx: cannot check: daemon without pidfile"

t "need-restart: daemon without pidfile, other daemon needs restart"
mkdaemon nginx
mkdaemon nginx 302; mkmaps 302 "$lib_del"
run need-restart nginx; expect_rc 2

t "status: daemon record found, restart needed shown"
mkdaemon nginx 301; mkmaps 301 "$exe_del"
run status nginx; expect_out " * nginx: started, restart needed"

t "need-restart: restart needed wins over not checked"
mkpidfile nginx 201; mkmaps 201 "$lib_del"
mkdaemon openntpd
run need-restart nginx openntpd; expect_rc 2
expect_out "nginx: restart needed"; expect_out "openntpd: cannot check"

t "need-restart: unknown service exits 1"
mkproc openrc.nginx 101 "$lib_del"
run need-restart nginx nosuch; expect_rc 1; expect_out "nginx: restart needed"

t "need-restart: quiet keeps the exit code"
mkproc openrc.nginx 101 "$lib_del"
run -q need-restart nginx; expect_rc 2; expect_out_exact ""

if [ "$(id -u)" -ne 0 ]; then
    t "need-restart: unreadable maps asks for root"
    mkproc openrc.nginx 101 "$lib_del"
    chmod 000 "$mock/proc/101/maps"
    run need-restart nginx; expect_rc 3
    expect_out "nginx: cannot check: permission denied, run as root"
fi

t "need-restart without service: only problems and a summary"
mkproc openrc.nginx 101 "$lib_del"
mkproc openrc.openntpd 105 "$lib_ok"
run need-restart; expect_rc 2
expect_out_exact " * nginx: restart needed (uses replaced binaries or libraries)

Restart affected services: rc-service-ctl.sh restart nginx"

t "need-restart: restart command lists all affected services, last line"
mkproc openrc.nginx 101 "$lib_del"
mkdaemon openntpd 301; mkmaps 301 "$exe_del"
run need-restart; expect_rc 2
[ "$(printf '%s\n' "$out" | tail -n 1)" = "Restart affected services: rc-service-ctl.sh restart nginx openntpd" ] \
    && ok || bad "last line"

t "need-restart: restart command after the not-checked summary"
mkproc openrc.nginx 101 "$lib_del"
mkdaemon openntpd
run need-restart; expect_rc 2
expect_out_exact " * nginx: restart needed (uses replaced binaries or libraries)

Not checked, daemon without pidfile: openntpd
Restart affected services: rc-service-ctl.sh restart nginx"

t "need-restart with services: empty line before the restart command"
mkproc openrc.nginx 101 "$lib_del"
mkproc openrc.openntpd 105 "$lib_ok"
run need-restart nginx openntpd; expect_rc 2
expect_out_exact " * nginx: restart needed (uses replaced binaries or libraries)
 * openntpd: no restart needed

Restart affected services: rc-service-ctl.sh restart nginx"

t "need-restart with services: no summary if nothing needs a restart"
mkproc openrc.nginx 101 "$lib_ok"
run need-restart nginx crond; expect_rc 0
expect_out_exact " * nginx: no restart needed
 * crond: not running"

t "need-restart with services: restart command only for affected ones"
mkproc openrc.nginx 101 "$lib_del"
mkproc openrc.openntpd 105 "$lib_ok"
run need-restart nginx openntpd; expect_rc 2
expect_out "Restart affected services: rc-service-ctl.sh restart nginx"
expect_no_out "restart nginx openntpd"

t "need-restart: no restart command if nothing needs a restart"
mkproc openrc.nginx 101 "$lib_ok"
run need-restart nginx; expect_rc 0; expect_no_out "Restart affected services"

t "need-restart: command name follows the installed name"
mkproc openrc.nginx 101 "$lib_del"
ln -s "$script" "$work/rcctl"
script_orig=$script; script="$work/rcctl"
run need-restart nginx; expect_out "Restart affected services: rcctl restart nginx"
script=$script_orig

t "status does not show the restart command"
mkproc openrc.nginx 101 "$lib_del"
run status nginx; expect_no_out "Restart affected services"

t "need-restart without service: crashed service is not reported"
mkproc openrc.nginx 101 "$lib_ok"
run need-restart; expect_rc 0
expect_out_exact "No checked service needs a restart"

t "need-restart without service: unchecked services in one line"
mkdaemon nginx; mkdaemon openntpd
run need-restart; expect_rc 3
expect_out_exact "Not checked, daemon without pidfile: nginx openntpd
No checked service needs a restart"

t "need-restart without service: services without daemon are not mentioned"
run need-restart; expect_rc 0
expect_out_exact "No checked service needs a restart"

t "need-restart without service: nothing started"
rm -f "$mock/svcdir/started/"*
run need-restart; expect_rc 0; expect_out_exact " * no started services"

# --- try-restart ---------------------------------------------------------------

t "try-restart restarts a running service"
run try-restart nginx; expect_rc 0; expect_call "rc-service nginx restart"

t "try-restart skips a stopped service"
run try-restart crond; expect_rc 0; expect_no_call "crond restart"

t "try-restart restarts a crashed service"
run try-restart ntpd; expect_rc 0; expect_call "rc-service ntpd restart"

t "try-restart restarts an inactive service"
echo inactive > "$mock/state/crond"
run try-restart crond; expect_rc 0; expect_call "rc-service crond restart"

t "failed try-restart exits 1"
touch "$mock/fail/nginx-restart"
run try-restart nginx; expect_rc 1

# --- reload-or-restart -------------------------------------------------------

t "reload-or-restart reloads if supported"
run reload-or-restart nginx; expect_rc 0
expect_call "rc-service nginx reload"; expect_no_call "nginx restart"

t "failed reload is an error, no restart"
touch "$mock/fail/nginx-reload"
run reload-or-restart nginx; expect_rc 1; expect_no_call "nginx restart"

t "reload-or-restart restarts if reload is not supported"
run reload-or-restart openntpd; expect_rc 0
expect_call "rc-service openntpd restart"; expect_no_call "openntpd reload"

t "reload-or-restart starts a stopped service"
run reload-or-restart crond; expect_rc 0; expect_call "rc-service crond start"

t "try-reload-or-restart skips a stopped service"
run try-reload-or-restart crond; expect_rc 0
expect_no_call "crond start"; expect_no_call "crond restart"

t "try-reload-or-restart restarts a crashed service, even with reload support"
mksvc ntpd crashed 'reload() {' '  :' '}'
run try-reload-or-restart ntpd; expect_rc 0
expect_call "rc-service ntpd restart"; expect_no_call "ntpd reload"

t "reload-or-restart restarts a crashed service"
run reload-or-restart ntpd; expect_rc 0
expect_call "rc-service ntpd restart"; expect_no_call "ntpd start"

t "try-reload-or-restart reloads a running service"
run try-reload-or-restart nginx; expect_rc 0; expect_call "rc-service nginx reload"

# --- info ----------------------------------------------------------------------

t "info of a running, enabled service"
run info nginx; expect_rc 0
expect_out_exact "Names=nginx.service
Description=Nginx web server
ActiveState=active
SubState=running
UnitFileState=enabled
ActiveEnterTimestampMonotonic=0
InactiveEnterTimestampMonotonic=0"

t "info: single-quoted description, stopped, disabled"
run info crond; expect_rc 0
expect_out "Description=Cron daemon"; expect_out "ActiveState=inactive"
expect_out "SubState=dead"; expect_out "UnitFileState=disabled"

t "info: percent sign and equals sign in description"
run info ntpd; expect_rc 0
expect_out "Description=NTP daemon, 100% accurate, a=b"
expect_out "ActiveState=failed"

t "info: enabled check matches the exact name only"
# openntpd is enabled, ntpd is not
run info ntpd; expect_out "UnitFileState=disabled"

t "info: blank line between services, none at the end"
run info nginx crond
[ "$(printf '%s\n' "$out" | grep -c '^$')" -eq 1 ] && ok || bad "blank lines"
[ "$(printf '%s\n' "$out" | tail -n 1)" = "InactiveEnterTimestampMonotonic=0" ] && ok \
    || bad "trailing line"

t "info: unknown service is silent and exits 1"
run info nosuch nginx; expect_rc 1; expect_err ""
[ -z "$errout" ] && ok || bad "stderr not empty"
expect_out "Names=nginx.service"
[ "$(printf '%s\n' "$out" | head -n 1)" = "Names=nginx.service" ] && ok || bad "leading blank line"

# --- summary -------------------------------------------------------------------

echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
