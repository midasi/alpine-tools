#!/bin/ash
#
# rcctl - control OpenRC services with systemctl-like commands
#
# Wrapper for the Alpine Linux OpenRC tools rc-service, rc-update and rc-status.
# It controls multiple services at once using systemd-like commands.
# Usually installed as /usr/bin/rcctl.
# NOTE: The info command is compatible with the systemctl output expected by
# grommunio-admin-api.
#
# Copyright (c) 2024-2026 Miguel Da Silva, Contauro AG
# SPDX-License-Identifier: MIT
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in
# all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#
# Version: 0.6 - 2026-12-15
# Last change: shorter usage without arguments, the exit status only in
#              --help, status --all also lists services in no runlevel,
#              the status overview marks disabled services
#

# Short usage, shown without arguments and on usage errors (exit 1)
# and as the first part of --help (exit 0)
usage() {
    name=$(basename "$0")
    cat >&2 <<EOF
Control OpenRC services with systemctl-like commands, several at once.

Usage: $name [options] <command> <service> [service...]
       e.g. $name restart nginx php-fpm83

Commands:
  start, stop, restart, reload    control the services
  try-restart                     restart the services that are not stopped
  reload-or-restart               reload if supported, else restart;
                                  start stopped services
  try-reload-or-restart           same, but skip stopped services
  enable, disable                 add to / remove from the default runlevel
  status [service...]             state of the services; without service:
                                  overview of the current runlevel
  need-restart [service...]       services using replaced binaries or
                                  libraries; without service: all started
  info <service...>               systemctl-style properties

Options:
  -a, --all     status overview: all runlevels and services in none
  -q, --quiet   run quietly
  -h, --help    full help, including the exit status
EOF
    [ $# -gt 0 ] && exit "$1"
    return 0
}

# Full help: the short usage, notes and the exit status
help() {
    usage
    cat >&2 <<EOF

Services are separated by blanks, a .service suffix is ignored. Every service
is handled, even if an earlier one fails.

status and need-restart report services that use replaced binaries or
libraries (e.g. after apk upgrade); need-restart explains when it cannot
check a service. Run them as root.

The status overview marks services in no runlevel as disabled: those started
by hand and, with --all, the ones listed under "Not in any runlevel".

Exit status:
  0  success
  1  error (unknown service or failed action)
  2  need-restart: at least one service needs a restart
  3  status: at least one service is not running;
     need-restart: at least one service could not be checked
EOF
    exit 0
}

# Print an error in OpenRC style, coloured only on a terminal
error() {
    if [ -t 2 ]; then
        printf >&2 '\033[1;31m * \033[0m%s\n' "$*"
    else
        printf >&2 ' * %s\n' "$*"
    fi
}

# Print an info line in OpenRC style, coloured only on a terminal
say() {
    [ -n "$quiet" ] && return 0
    if [ -t 1 ]; then
        printf '\033[1;32m * \033[0m%s\n' "$*"
    else
        printf ' * %s\n' "$*"
    fi
}

# Print a warning in OpenRC style, coloured only on a terminal
warn() {
    [ -n "$quiet" ] && return 0
    if [ -t 1 ]; then
        printf '\033[1;33m * \033[0m%s\n' "$*"
    else
        printf ' * %s\n' "$*"
    fi
}

# Find the processes of a service. Sets $pids and $pidinfo: "ok", "unknown"
# (a daemon without pidfile) or "none" (the service started no daemon).
# 1. OpenRC cgroup (OpenRC 0.53 or later, cgroups service): all processes,
#    including sub-cgroups that some daemons create.
# 2. Without cgroup, the main process recorded by supervise-daemon
#    (child_pid) or by the default start function (pidfile).
# 3. Daemons recorded by start-stop-daemon and supervise-daemon, also when an
#    init script calls them from its own start function. No record means
#    the service started no daemon (sysctl, modules, ...): nothing to check.
#    Daemons started without these tools are not found.
find_pids() {
    pids=""; pidinfo="ok"
    for dir in "$cgroupdir/openrc.$1" "$cgroupdir/unified/openrc.$1"; do
        if [ -d "$dir" ]; then
            pids=$(find "$dir" -name cgroup.procs -exec cat {} + 2>/dev/null)
            return
        fi
    done

    opts="$svcdir/options/$1"
    if [ -r "$opts/child_pid" ]; then
        pids=$(cat "$opts/child_pid")
        return
    fi
    if [ -r "$opts/pidfile" ]; then
        pidfile=$(cat "$opts/pidfile")
        if [ -r "$pidfile" ]; then
            pids=$(head -n 1 "$pidfile")
            return
        fi
    fi

    found=0
    for record in "$svcdir/daemons/$1"/*; do
        [ -f "$record" ] || continue
        found=1
        pidfile=$(sed -n 's/^pidfile=//p' "$record")
        if [ -n "$pidfile" ] && [ -r "$pidfile" ]; then
            pids="$pids $(head -n 1 "$pidfile")"
        else
            pidinfo="unknown"
        fi
    done
    [ $found -eq 0 ] && pidinfo="none"
}

# Check whether a running service still uses binaries or libraries that were
# replaced or deleted since it started, typically by an apk upgrade.
# Needs root to read the memory maps of other users' processes.
# Not detected: updated script modules (Python, Perl, PHP), changed 
# configuration files, kernel updates.
# Returns 0 restart needed, 1 not needed, 2 processes unknown, 
# 3 permission denied, 4 no daemon
need_restart() {
    find_pids "$1"
    [ "$pidinfo" = "none" ] && return 4
    for pid in $pids; do
        case "$pid" in ""|*[!0-9]*) continue ;; esac
        maps="$procdir/$pid/maps"
        # Only files from system directories count: deleted temporary files,
        # memfd and shared memory segments are normal for many daemons.
        grep -Eq '[[:space:]]/(s?bin|lib|lib64|usr|opt)/.* \(deleted\)$' "$maps" 2>/dev/null
        case $? in
            0) return 0 ;;
            2) [ -e "$maps" ] && return 3 ;;  # unreadable; ignore exited processes
        esac
    done
    [ "$pidinfo" = "unknown" ] && return 2
    return 1
}

# Print the rc-status overview and mark services that need a restart:
# "[ started, restart needed ]" in yellow, and services that are disabled
# but started by hand or listed with --all: "[ stopped, disabled ]".
# rc-status loses its colours in a
# pipe, so the service lines are drawn again here, right-aligned like
# rc-status does and coloured with OpenRC's default colours on a terminal.
# Lines that cannot be parsed are printed unchanged. Only listed services 
# are checked; rc-status hides sysinit and boot unless called with -a.
status_overview() {
    # Line width as rc-status computes it: COLUMNS, terminal width, or 80
    tty=0; [ -t 1 ] && tty=1
    cols=$COLUMNS
    case "$cols" in ""|*[!0-9]*)
        cols=""
        [ $tty -eq 1 ] && cols=$(stty size 2>/dev/null | cut -d' ' -f2) ;;
    esac
    case "$cols" in ""|*[!0-9]*) cols=80 ;; esac

    out=$(COLUMNS=$cols rc-status $showall)
    rc=$?

    # With --all, also the services in no runlevel: rc-status -a omits a
    # stopped service that is not enabled, e.g. one started by hand and
    # stopped again. Services already listed (started ones appear under
    # needed/wanted or manual) are not repeated.
    if [ -n "$showall" ]; then
        unused=$(COLUMNS=$cols rc-status -u) || rc=$?
        listed=$(printf '%s\n' "$out" | sed -n 's/^ \([^ ]*\) .*\]$/\1/p')
        unused=$(printf '%s\n' "$unused" | awk -v listed="$listed" '
            BEGIN { n = split(listed, l, "\n"); for (i = 1; i <= n; i++) seen[l[i]] = 1 }
            /^ [^ ]+ +\[ .* \]$/ && !($1 in seen)')
        [ -n "$unused" ] && out="$out
Not in any runlevel
$unused"
    fi

    # Services started by hand that are in no runlevel are disabled, like
    # "info" reports them. The manual section also lists services that are
    # enabled in another runlevel, hence the link check. Services started as
    # dependency (needed/wanted) or by hotplug are not meant to be enabled
    # and stay unmarked.
    disabled=""
    for svc in $(printf '%s\n' "$out" | awk '
            /Runlevel: / { manual = ($0 == "Dynamic Runlevel: manual"); next }
            manual && /^ [^ ]+ +\[ .* \]$/ { print $1 }'); do
        enabled=0
        for link in "$runleveldir"/*/"$svc"; do
            [ -L "$link" ] && enabled=1 && break
        done
        [ $enabled -eq 0 ] && disabled="$disabled $svc"
    done

    # Check the started services in the list
    restart=""
    if [ -z "$quiet" ]; then
        for svc in $(printf '%s\n' "$out" |
                     sed -n 's/^ \([^ ]*\) .*\[  *started[ ,].*\]$/\1/p'); do
            need_restart "$svc" && restart="$restart $svc"
        done
    fi

    printf '%s\n' "$out" | awk -v cols="$cols" -v tty=$tty -v restart="$restart" \
            -v disabled="$disabled" '
        BEGIN {
            n = split(restart, r, " ")
            for (i = 1; i <= n; i++) need[r[i]] = 1
            n = split(disabled, d, " ")
            for (i = 1; i <= n; i++) dis[d[i]] = 1
            if (tty) {
                B = "\033[1;34m"; G = "\033[1;32m"; Y = "\033[1;33m"
                R = "\033[1;31m"; H = "\033[1;36m"; N = "\033[0m"
            }
        }
        # Current section: the manual runlevel or the services in no runlevel
        /Runlevel: / { manual = ($0 == "Dynamic Runlevel: manual"); unused = 0 }
        /^Not in any runlevel$/ { manual = 0; unused = 1 }
        # Service line: " name<spaces> [ msg ]"
        /^ [^ ]+ +\[ .* \]$/ {
            name = $1
            msg = $0
            sub(/^ [^ ]+ +\[ /, "", msg)
            sub(/ \]$/, "", msg)
            word = msg
            sub(/^ +/, "", word)
            sub(/ .*/, "", word)
            c = R
            if (word == "started") c = G
            else if (word ~ /^(starting|inactive|scheduled|failed)$/) c = Y

            # Suffixes inside the padding of rc-status: "stopped" becomes
            # "stopped, disabled", "started 2 day(s) ..." gets them at the end
            trail = sub(/ $/, "", msg) ? " " : ""

            # Disabled: started by hand or listed in no runlevel. Stopped is
            # normal then and not shown in red.
            if (unused || (manual && name in dis)) {
                msg = msg ", disabled"
                if (word == "stopped") c = N
            }

            # Restart needed: "started, restart needed" in yellow
            if (name in need) {
                msg = msg ", restart needed"
                c = Y
            }
            msg = msg trail
            pad = cols - (length(msg) + 5) - (length(name) + 1)
            spaces = ""
            for (i = 0; i < pad; i++) spaces = spaces " "
            printf " %s%s %s[%s %s %s]%s\n", name, spaces, B, c, msg, B, N
            next
        }
        # Runlevel headers: level name highlighted
        tty && /Runlevel: / {
            p = index($0, "Runlevel: ") + 9
            print substr($0, 1, p) H substr($0, p + 1) N
            next
        }
        tty && /^Not in any runlevel$/ { print H $0 N; next }
        { print }'
    return $rc
}

# Print the state of a service (started, stopped, crashed, ...).
# Parses the "status: <state>" line instead of relying on exit codes,
# because init scripts may define their own status function.
service_state() {
    rc-service "$1" status 2>&1 | sed -n 's/.*status: *//p' | head -n 1
}

# Succeed if the init script defines a reload function
has_reload() {
    grep -Eq '^[[:space:]]*reload[[:space:]]*\(\)' "$1"
}

# System paths, overridable for tests only
runleveldir=${RCCTL_RUNLEVELDIR:-/etc/runlevels}
cgroupdir=${RCCTL_CGROUPDIR:-/sys/fs/cgroup}
procdir=${RCCTL_PROCDIR:-/proc}
svcdir=${RCCTL_SVCDIR:-/run/openrc}

# Show usage by default
[ $# -eq 0 ] && usage 1

# Parse options (allowed anywhere), the command and the services.
# The services remain as positional parameters.
quiet=""; showall=""; action=""; optend=0
for arg do
    shift
    [ $optend -eq 0 ] && case "$arg" in
        -q|--quiet) quiet="-q"; continue ;;
        -a|--all)   showall="-a"; continue ;;
        -h|--help)  help ;;
        --)         optend=1; continue ;;
        -*)         error "unknown option: $arg"; usage 1 ;;
    esac
    if [ -z "$action" ]; then
        action="$arg"
        continue
    fi
    set -- "$@" "$arg"
done

case "$action" in
    start|stop|reload|restart|enable|disable|status|info|\
    try-restart|reload-or-restart|try-reload-or-restart|need-restart) ;;
    "") error "no command given"; usage 1 ;;
    *)  error "unknown command: $action"; exit 1 ;;
esac

if [ -n "$showall" ] && { [ "$action" != "status" ] || [ $# -gt 0 ]; }; then
    error "--all only works with status without service"
    exit 1
fi

# status and need-restart are allowed without service
all=0
if [ $# -eq 0 ]; then
    case "$action" in
        status)
            status_overview
            exit $? ;;
        need-restart)
            # Check all started services, report only problems
            all=1
            for link in "$svcdir"/started/*; do
                [ -L "$link" ] && set -- "$@" "${link##*/}"
            done
            [ $# -eq 0 ] && say "no started services" && exit 0 ;;
        *)
            error "specify one or multiple services as argument"
            exit 1 ;;
    esac
fi

err=0; notrunning=0; first=1; restart=0; torestart=""; noinfo=""; noperm=""
listed=0

# Loop over services
for arg do
    # Remove suffix '.service' if available
    service=${arg%.service}

    # Only accept plain service names
    case "$service" in
        ""|-*|*[!A-Za-z0-9._@+-]*)
            error "$arg: invalid service name"
            err=1
            continue ;;
    esac

    # Retrieve initscript. If not found, skip this service.
    initscript=$(rc-service -r "$service" 2>/dev/null)
    if [ -z "$initscript" ]; then
        [ "$action" != "info" ] && error "$service: unknown service"
        err=1
        continue
    fi

    case "$action" in
        start|stop|reload|restart)
            rc-service $quiet "$service" "$action" || err=1
            ;;

        enable)
            rc-update $quiet add "$service" || err=1
            ;;

        disable)
            rc-update $quiet del "$service" || err=1
            ;;

        status)
            out=$(rc-service "$service" status 2>&1)
            state=$(printf '%s\n' "$out" | sed -n 's/.*status: *//p' | head -n 1)
            [ "$state" = "started" ] || notrunning=1
            [ -n "$quiet" ] && continue

            # Replace "status" by the service name for multiple services.
            # A needed restart is shown in the same line, in yellow;
            # nothing is shown if the check is not possible (need-restart explains).
            if [ "$state" = "started" ] && need_restart "$service"; then
                printf '%s\n' "$out" | sed "/status: started\$/d; s/status:/$service:/"
                warn "$service: started, restart needed"
            else
                printf '%s\n' "$out" | sed "s/status:/$service:/"
            fi
            ;;

        need-restart)
            # With services named, every service gets a line
            [ $all -eq 0 ] && listed=1
            if [ "$(service_state "$service")" != "started" ]; then
                [ $all -eq 0 ] && say "$service: not running"
                continue
            fi
            need_restart "$service"
            case $? in
                0) restart=1; listed=1; torestart="$torestart $service"
                   warn "$service: restart needed (uses replaced binaries or libraries)" ;;
                1) [ $all -eq 0 ] && say "$service: no restart needed" ;;
                2) noinfo="$noinfo $service"
                   [ $all -eq 0 ] && warn "$service: cannot check: daemon without pidfile" ;;
                3) noperm="$noperm $service"
                   [ $all -eq 0 ] && warn "$service: cannot check: permission denied, run as root" ;;
                4) [ $all -eq 0 ] && say "$service: no daemon, nothing to check" ;;
            esac
            ;;

        try-restart)
            # Skip only stopped services. Unlike systemctl,
            # crashed services are restarted too, so that they come back up.
            [ "$(service_state "$service")" = "stopped" ] && continue
            rc-service $quiet "$service" restart || err=1
            ;;

        reload-or-restart|try-reload-or-restart)
            # Same as try-restart: crashed services are restarted,
            # not reloaded (a reload fails without a running daemon)
            state=$(service_state "$service")
            if [ "$state" = "stopped" ]; then
                [ "$action" = "try-reload-or-restart" ] && continue
                rc-service $quiet "$service" start || err=1
            elif [ "$state" = "started" ] && has_reload "$initscript"; then
                # A failed reload is an error, never a reason to restart:
                # with a broken configuration the restart would stop the service.
                rc-service $quiet "$service" reload || err=1
            else
                rc-service $quiet "$service" restart || err=1
            fi
            ;;

        info)
            # Retrieve description from init.d file, strip surrounding quotes
            description=$(sed -n 's/^description=//p' "$initscript" | head -n 1)
            description=${description#[\"\']}
            description=${description%[\"\']}

            # Service is enabled if it is linked in any runlevel
            unitstate="disabled"
            for link in "$runleveldir"/*/"$service"; do
                [ -L "$link" ] && unitstate="enabled" && break
            done

            # Translate service state to systemd-like activestate and substate
            case "$(service_state "$service")" in
                started)  activestate="active";       substate="running" ;;
                starting) activestate="activating";   substate="start" ;;
                stopping) activestate="deactivating"; substate="stop" ;;
                stopped)  activestate="inactive";     substate="dead" ;;
                inactive) activestate="inactive";     substate="dead" ;;
                crashed)  activestate="failed";       substate="failed" ;;
                *)        activestate="unknown";      substate="unknown" ;;
            esac

            # Print out required variables. Print a newline between items
            [ $first -eq 1 ] || printf '\n'
            first=0
            printf 'Names=%s.service\n' "$service"
            printf 'Description=%s\n' "$description"
            printf 'ActiveState=%s\n' "$activestate"
            printf 'SubState=%s\n' "$substate"
            printf 'UnitFileState=%s\n' "$unitstate"
            printf 'ActiveEnterTimestampMonotonic=0\n'
            printf 'InactiveEnterTimestampMonotonic=0\n'
            ;;
    esac
done

# need-restart summary, separated from the service lines by an empty line:
# for all services the ones not checked, and the restart command
# (whether a restart is safe now is up to the operator)
summary=""
if [ $all -eq 1 ]; then
    [ -n "$noinfo" ] && summary="${summary}Not checked, daemon without pidfile:$noinfo
"
    [ -n "$noperm" ] && summary="${summary}Not checked, permission denied (run as root):$noperm
"
    [ $restart -eq 0 ] && summary="${summary}No checked service needs a restart
"
fi
[ -n "$torestart" ] && summary="${summary}Restart affected services: $(basename "$0") restart$torestart
"
if [ -n "$summary" ] && [ -z "$quiet" ]; then
    [ $listed -eq 1 ] && printf '\n'
    printf '%s' "$summary"
fi

# Exit with 1 if a service is unknown or an action failed,
# with 2 if need-restart found a service to restart,
# with 3 if status found a service not running or need-restart could not check a service
[ $err -ne 0 ] && exit 1
[ $restart -ne 0 ] && exit 2
[ $notrunning -ne 0 ] && exit 3
[ -n "$noinfo$noperm" ] && exit 3
exit 0
