#!/usr/bin/env bash
# Install (or upgrade) waterpump from a release, as a systemd service serving
# HTTPS with a local admin login:
#
#   curl -fsSL https://deploy.halicode.com/waterpump.sh | bash        # user service
#   curl -fsSL https://deploy.halicode.com/waterpump.sh | sudo bash   # system service
#
# As a user it installs the `systemctl --user` unit that runs as you. It
# fixes nothing about the host: you must already be able to use the LXD or
# Incus socket, and lingering must be on so the service runs without a login.
# Every check runs first, and any failure stops it before anything is
# changed, with the command that fixes it. As root it installs the system
# unit, running as a dedicated `waterpump` account.
#
# Re-running it upgrades to the release it names and keeps the configuration.
# A first install asks for the admin password on the terminal.
#
# Environment:
#   WATERPUMP_VERSION   release to install, e.g. 0.12.0 (default: @VERSION@,
#                       or the latest release)
#   WATERPUMP_ADMIN     admin user name (default: your user name; root: admin)
#   WATERPUMP_PASSWORD  admin password, for running with no terminal
#   WATERPUMP_HOST      address to listen on once configured (default 0.0.0.0;
#                       127.0.0.1 keeps it to this host)
#   WATERPUMP_FLAVOR    lxd or incus, when both daemons are on this host
#   WATERPUMP_BASE_URL  where release archives are fetched from (testing)
set -euo pipefail

STAMPED_VERSION="@VERSION@"
REPO="hali-coding/waterpump"
PORT=8099
MIN_PASSWORD=8

# --- output ------------------------------------------------------------------

if [ -t 2 ]; then
    B=$'\e[1m' R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' D=$'\e[2m' N=$'\e[0m'
else
    B="" R="" G="" Y="" D="" N=""
fi
step() { printf '%s==>%s %s%s%s\n' "$B" "$N" "$B" "$*" "$N" >&2; }
ok()   { printf '  %sok%s %s\n' "$G" "$N" "$*" >&2; }
note() { printf '  %s!%s  %s\n' "$Y" "$N" "$*" >&2; }
dim()  { printf '  %s%s%s\n' "$D" "$*" "$N" >&2; }
die() {
    printf '\n%serror:%s %s\n' "$R$B" "$N" "$1" >&2
    shift
    for line in "$@"; do printf '       %s\n' "$line" >&2; done
    exit 1
}

# Preflight collects every failure before stopping, so one run shows all of them.
PROBLEMS=()
problem() { PROBLEMS+=("$1"); printf '  %sx%s  %s\n' "$R" "$N" "$1" >&2; }
fix() { PROBLEMS[${#PROBLEMS[@]}-1]+=$'\n'"       fix: $1"; printf '     %sfix:%s %s\n' "$D" "$N" "$1" >&2; }

# --- python helpers --------------------------------------------------------------
# Everything that speaks HTTP or JSON goes through python3, which the service
# needs anyway: no dependency on curl, jq or wget being installed. Children
# never read stdin -- under `curl | bash` stdin is this script.

py() {
    local rc=0
    /usr/bin/python3 -I -c "$PYHELPER" "$@" </dev/null || rc=$?
    if [ "$rc" -eq 3 ]; then
        # Often inside $(...), where die would end only the subshell: kill the
        # whole run so a bug is never mistaken for a failed check.
        printf '\n%serror:%s the installer itself failed (helper "%s"); please report this with the output above\n' \
            "$R$B" "$N" "$1" >&2
        kill -TERM "$INSTALLER_PID" 2>/dev/null
        exit 3
    fi
    return "$rc"
}
INSTALLER_PID=$$

# Python, not shell: nothing in it is meant to expand.
# shellcheck disable=SC2016
PYHELPER='
import json, os, socket, ssl, stat, sys, time, urllib.request, urllib.error, http.client

# A crash here is a bug in this installer, not a problem with the host: say
# so, and exit 3 so the shell side never reads it as a failed check.
def _bug(kind, value, tb):
    import traceback
    print("installer bug: %s" % "".join(traceback.format_exception_only(kind, value)).strip(),
          file=sys.stderr)
    traceback.print_exception(kind, value, tb)
    sys.stdout.flush()
    os._exit(3)
sys.excepthook = _bug

def out(value):
    print(value if isinstance(value, str) else json.dumps(value))

def unix_get(path, url="/1.0"):
    class C(http.client.HTTPConnection):
        def connect(self):
            self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.sock.settimeout(10)
            self.sock.connect(path)
    c = C("localhost", timeout=10)
    c.request("GET", url)
    r = c.getresponse()
    return r.status, json.loads(r.read() or b"{}")

def request(method, url, body=None, cookie=None):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE        # our own new self-signed cert, on loopback
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    if cookie:
        req.add_header("Cookie", cookie)
    try:
        with urllib.request.urlopen(req, timeout=15, context=ctx) as r:
            return r.status, json.loads(r.read() or b"{}"), r.headers.get("Set-Cookie")
    except urllib.error.HTTPError as e:
        try:
            payload = json.loads(e.read() or b"{}")
        except ValueError:
            payload = {}
        return e.code, payload, None

cmd, args = sys.argv[1], sys.argv[2:]

if cmd == "version-ok":
    sys.exit(0 if sys.version_info >= (3, 10) else 1)

elif cmd == "socket-probe":
    # Connect as this process and ask the daemon who we are.
    try:
        code, payload = unix_get(args[0])
    except OSError as exc:
        out("connect failed: %s" % exc.strerror); sys.exit(1)
    meta = payload.get("metadata") or {}
    if code != 200:
        out("HTTP %s: %s" % (code, payload.get("error"))); sys.exit(1)
    if meta.get("auth") != "trusted":
        out("the daemon does not trust this user (auth: %s)" % meta.get("auth")); sys.exit(1)
    env = meta.get("environment") or {}
    out("%s %s" % (env.get("server_name") or "daemon", env.get("server_version") or "?"))

elif cmd == "may-access":
    # Could a process with these credentials open the socket? Reads the
    # groups of a running process from /proc, since that is what counts.
    path, pid = args
    st = os.stat(path)
    uid = gids = None
    with open("/proc/%s/status" % pid) as f:
        for line in f:
            if line.startswith("Uid:"):
                uid = int(line.split()[2])
            elif line.startswith("Gid:"):
                gids = {int(line.split()[2])}
            elif line.startswith("Groups:"):
                extra = {int(g) for g in line.split()[1:]}
    gids |= extra
    want = stat.S_IRUSR | stat.S_IWUSR
    if uid == 0 or (st.st_uid == uid and st.st_mode & want == want):
        sys.exit(0)
    want = stat.S_IRGRP | stat.S_IWGRP
    if st.st_gid in gids and st.st_mode & want == want:
        sys.exit(0)
    want = stat.S_IROTH | stat.S_IWOTH
    sys.exit(0 if st.st_mode & want == want else 1)

elif cmd == "port-busy":
    # Bind where serve will once configured, not connect to loopback: a
    # listener on one LAN address answers nothing on 127.0.0.1 but still
    # stops 0.0.0.0 -- after the unit is written, at the HTTPS restart.
    # SO_REUSEADDR so a socket in TIME_WAIT is not taken for a listener.
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.bind(("0.0.0.0", int(args[0])))
    except OSError:
        sys.exit(0)
    finally:
        s.close()
    sys.exit(1)

elif cmd == "fetch":
    url, dest = args
    req = urllib.request.Request(url, headers={"User-Agent": "waterpump-installer"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r, open(dest, "wb") as f:
            while True:
                chunk = r.read(1 << 16)
                if not chunk:
                    break
                f.write(chunk)
    except (urllib.error.URLError, OSError) as exc:
        out("%s: %s" % (url, getattr(exc, "reason", exc))); sys.exit(1)

elif cmd == "latest":
    req = urllib.request.Request("https://api.github.com/repos/%s/releases/latest" % args[0],
                                 headers={"User-Agent": "waterpump-installer",
                                          "Accept": "application/vnd.github+json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            tag = json.load(r)["tag_name"]
    except (urllib.error.URLError, OSError, ValueError, KeyError) as exc:
        out("%s" % getattr(exc, "reason", exc)); sys.exit(1)
    out(tag[1:] if tag.startswith("v") else tag)

elif cmd == "json-get":
    # json-get FILE key.path -- prints the value, or nothing if absent.
    try:
        with open(args[0]) as f:
            value = json.load(f)
    except (OSError, ValueError):
        sys.exit(1)
    for key in args[1].split("."):
        value = value.get(key) if isinstance(value, dict) else None
    if value is None:
        sys.exit(1)
    out(json.dumps(value) if isinstance(value, (dict, list, bool)) else str(value))

elif cmd == "status-check":
    # The payload of `waterpump status --json`, as read from stdin of a file.
    with open(args[0]) as f:
        status = json.load(f)
    if not status.get("connected"):
        out(status.get("error") or "not connected to the daemon"); sys.exit(1)
    out("%s %s at %s" % (status.get("product"), status.get("server_version"),
                         status.get("socket")))
    for issue in status.get("issues") or []:
        print("issue: %s" % issue)

elif cmd == "wait":
    # wait PID RUNTIME_JSON SECONDS WANT_TLS -- until serve with this PID
    # wrote its runtime and answers where it says. The address is re-read
    # every time: a configure re-execs under the same PID onto HTTPS.
    pid, runtime, seconds, want_tls = args
    deadline = time.time() + int(seconds)
    last = "nothing yet"
    while time.time() < deadline:
        try:
            with open(runtime) as f:
                rt = json.load(f)
        except (OSError, ValueError):
            rt = {}
        if str(rt.get("pid")) != pid:
            last = "runtime.json is not from the service process yet"
        elif want_tls == "yes" and not (rt.get("tls") and not rt.get("unconfigured")):
            last = "serve has not restarted with HTTPS yet"
        else:
            host = rt.get("host") or "127.0.0.1"
            url = "%s://%s:%s" % ("https" if rt.get("tls") else "http",
                                  "127.0.0.1" if host == "0.0.0.0" else host, rt.get("port"))
            try:
                code, _, _ = request("GET", url + "/api/auth")
                if code == 200:
                    sys.exit(0)
                last = "%s/api/auth answered %s" % (url, code)
            except (OSError, urllib.error.URLError) as exc:
                last = "%s: %s" % (url, getattr(exc, "reason", exc))
        time.sleep(1)
    out(last); sys.exit(1)

elif cmd == "configure":
    # configure URL USER HOST -- the password comes from the environment.
    url, user, host = args
    code, payload, _ = request("POST", url + "/api/configure", {
        "username": user, "password": os.environ["WP_PASSWORD"],
        "tls": {"mode": "generate"}, "host": host})
    if code != 200:
        out(payload.get("error") or "HTTP %s" % code); sys.exit(1)
    out(payload["data"])

elif cmd == "login-check":
    url, user = args
    code, payload, _ = request("GET", url + "/api/auth")
    info = payload.get("data") or {}
    if not info.get("enabled"):
        out("the server does not ask for a login (auth is off)"); sys.exit(1)
    code, payload, cookie = request("POST", url + "/api/auth/login",
                                 {"username": user, "password": os.environ["WP_PASSWORD"]})
    if code != 200:
        out("login as %s failed: %s" % (user, payload.get("error") or code)); sys.exit(1)
    request("POST", url + "/api/auth/logout", {}, cookie=cookie.split(";")[0] if cookie else None)

elif cmd == "addresses":
    # Addresses to print in the URL: the one used for the default route first.
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 9))
        out(s.getsockname()[0])
    except OSError:
        out("127.0.0.1")
'

# --- context ---------------------------------------------------------------------

# The service's own view of things. MODE is user or system.
setup_context() {
    if [ "$(id -u)" -eq 0 ]; then
        MODE=system
        SVC_USER=waterpump
        SVC_HOME=/var/lib/waterpump
        PREFIX=/opt/waterpump
        UNIT_FILE=/etc/systemd/system/waterpump.service
        ADMIN=${WATERPUMP_ADMIN:-admin}
    else
        MODE=user
        SVC_USER=$(id -un)
        SVC_HOME=$HOME
        PREFIX=$HOME/.local/lib/waterpump
        UNIT_FILE=$HOME/.config/systemd/user/waterpump.service
        ADMIN=${WATERPUMP_ADMIN:-$SVC_USER}
        # An ssh session normally has these; `su -` and cron do not, and
        # systemctl --user then cannot find the manager.
        export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    fi
    DATA_DIR=$SVC_HOME/.local/share/waterpump
    RUNTIME=$DATA_DIR/runtime.json
    LISTEN_HOST=${WATERPUMP_HOST:-0.0.0.0}
    BASE_URL=${WATERPUMP_BASE_URL:-https://github.com/$REPO/releases/download}
}

sctl() {
    if [ "$MODE" = user ]; then systemctl --user "$@" </dev/null; else systemctl "$@" </dev/null; fi
}

# Run a command as the service would: inside the user manager (so with *its*
# groups, which is what the unit gets), or as the service account.
as_service() {
    if [ "$MODE" = user ]; then
        local env=()
        [ -n "${FLAVOR_PIN:-}" ] && env=(--setenv=WATERPUMP_FLAVOR="$FLAVOR_PIN")
        systemd-run --user --quiet --wait --pipe --collect ${env[@]+"${env[@]}"} -- "$@" </dev/null
    else
        runuser -u "$SVC_USER" -- env HOME="$SVC_HOME" ${FLAVOR_PIN:+WATERPUMP_FLAVOR=$FLAVOR_PIN} \
            "$@" </dev/null
    fi
}

journal_tail() {
    if [ "$MODE" = user ]; then
        journalctl --user -u waterpump -n 40 --no-pager </dev/null 2>&1 || true
    else
        journalctl -u waterpump -n 40 --no-pager </dev/null 2>&1 || true
    fi
}

# --- phase 1: preflight ----------------------------------------------------------

# Same list as lxd.py SOCKET_CANDIDATES, in the same order.
SOCKETS=(
    "lxd /var/snap/lxd/common/lxd/unix.socket"
    "lxd /var/lib/lxd/unix.socket"
    "incus /var/lib/incus/unix.socket"
    "incus /run/incus/unix.socket"
    "incus /var/lib/incus/unix.socket.user"
)

# The systemd socket unit listening on a path, if any.
socket_unit() {
    systemctl list-sockets --all --no-legend --full </dev/null 2>/dev/null \
        | awk -v p="$1" '$1 == p { print $2; exit }'
}

find_daemon() {
    local entry flavor path unit lxd_path="" incus_path="" placeholder=""
    for entry in "${SOCKETS[@]}"; do
        flavor=${entry%% *} path=${entry#* }
        [ -S "$path" ] || continue
        unit=$(socket_unit "$path")
        # Ubuntu's lxd-installer puts a socket where LXD's would be, and the
        # first connection to it installs the LXD snap. Never touch it.
        case "$unit" in
            lxd-installer*) placeholder=$path; continue ;;
        esac
        if [ "$flavor" = lxd ] && [ -z "$lxd_path" ]; then lxd_path=$path; fi
        if [ "$flavor" = incus ] && [ -z "$incus_path" ]; then incus_path=$path; fi
    done

    FLAVOR_PIN=""
    case "${WATERPUMP_FLAVOR:-}" in
        "") ;;
        lxd|incus) FLAVOR_PIN=$WATERPUMP_FLAVOR ;;
        *) problem "WATERPUMP_FLAVOR is '$WATERPUMP_FLAVOR'"; fix "set it to lxd or incus"; return ;;
    esac

    if [ -n "$lxd_path" ] && [ -n "$incus_path" ] && [ -z "$FLAVOR_PIN" ]; then
        problem "both LXD ($lxd_path) and Incus ($incus_path) are on this host"
        fix "say which one waterpump should use: re-run with WATERPUMP_FLAVOR=lxd or WATERPUMP_FLAVOR=incus (e.g. curl ... | WATERPUMP_FLAVOR=incus bash)"
        return
    fi
    case "${FLAVOR_PIN:-}" in
        lxd)   SOCKET=$lxd_path ;;
        incus) SOCKET=$incus_path ;;
        *)     SOCKET=${lxd_path:-$incus_path} ;;
    esac
    if [ -z "$SOCKET" ]; then
        problem "no ${FLAVOR_PIN:-LXD or Incus} daemon socket found"
        fix "install and initialise one first: 'snap install lxd && lxd init --auto', or 'apt install incus && incus admin init --auto'"
        return
    fi
    FLAVOR=$([ "$SOCKET" = "$lxd_path" ] && echo lxd || echo incus)
    # waterpump takes the first socket that exists, placeholder included, so
    # pin the flavor in the unit whenever something earlier could win.
    if [ -n "$placeholder" ] && [ "$FLAVOR" = incus ]; then
        FLAVOR_PIN=incus
        note "ignoring $placeholder (lxd-installer's placeholder: connecting to it installs LXD)"
    fi
    if [ -z "$FLAVOR_PIN" ] && [ -n "$lxd_path" ] && [ -n "$incus_path" ]; then
        FLAVOR_PIN=$FLAVOR
    fi
    ADMIN_GROUP=$([ "$FLAVOR" = lxd ] && echo lxd || echo incus-admin)
    ok "$FLAVOR socket: $SOCKET${FLAVOR_PIN:+ (pinned with WATERPUMP_FLAVOR=$FLAVOR_PIN)}"
    if [ "$SOCKET" = /var/lib/incus/unix.socket.user ]; then
        note "this is Incus's restricted per-user socket: waterpump will only see your own project"
    fi
}

check_common() {
    if [ "$(uname -s)" != Linux ]; then
        problem "this is $(uname -s), not Linux"; return
    fi
    if [ "$(cat /proc/1/comm 2>/dev/null)" != systemd ]; then
        problem "systemd is not running as PID 1 (found: $(cat /proc/1/comm 2>/dev/null || echo unknown))"
        fix "waterpump installs as a systemd service; run it by hand instead (see the README)"
    fi
    if [ ! -x /usr/bin/python3 ]; then
        problem "/usr/bin/python3 is missing (the service runs exactly that path)"
        fix "install Python 3.10 or newer from your distribution, e.g. 'apt install python3' or 'dnf install python3'"
    elif ! py version-ok; then
        problem "/usr/bin/python3 is $(/usr/bin/python3 -V 2>&1 </dev/null); waterpump needs 3.10 or newer"
        fix "upgrade the distribution's python3"
    else
        ok "$(/usr/bin/python3 -V 2>&1 </dev/null)"
    fi
    local tool
    # openssl because a first install has the node make its certificate
    # with it (cluster.generate_certificate()); asked for always, since
    # whether the node is configured is only known after the download.
    for tool in tar sha256sum systemctl journalctl openssl; do
        command -v "$tool" >/dev/null || { problem "'$tool' is not installed"; fix "install it from your distribution"; }
    done
}

check_user() {
    local uid; uid=$(id -u)
    if [ -n "${SOCKET:-}" ]; then
        local who
        if who=$(py socket-probe "$SOCKET"); then
            ok "this session can use the daemon ($who)"
        else
            problem "this session cannot use $SOCKET: $who"
            fix "sudo usermod -aG $(stat -c %G "$SOCKET") $SVC_USER   -- then log out and back in"
        fi
    fi

    local state
    state=$(systemctl --user is-system-running </dev/null 2>/dev/null || true)
    case "$state" in
        running|degraded) ok "user service manager is $state" ;;
        *)
            problem "cannot reach your systemd user manager (state: ${state:-none})"
            fix "log in over ssh or a console as $SVC_USER (not 'su'/'sudo -u'), so a user manager is started"
            ;;
    esac

    # The unit runs under the user manager, which got its groups when it
    # started -- a group added since reaches new logins but not the manager.
    local mpid
    mpid=$(systemctl show "user@$uid.service" -p MainPID --value </dev/null 2>/dev/null || true)
    if [ -n "${SOCKET:-}" ] && [ -n "$mpid" ] && [ "$mpid" != 0 ]; then
        if py may-access "$SOCKET" "$mpid"; then
            ok "the user manager can use the daemon socket"
        else
            problem "your user manager (PID $mpid) is not in group '$(stat -c %G "$SOCKET")', so the service could not reach the daemon"
            if id -nG "$SVC_USER" | tr ' ' '\n' | grep -qx "$(stat -c %G "$SOCKET")"; then
                fix "the group was added after it started: sudo systemctl restart user@$uid.service  (or reboot)"
            else
                fix "sudo usermod -aG $(stat -c %G "$SOCKET") $SVC_USER && sudo systemctl restart user@$uid.service"
            fi
        fi
    fi

    if [ -e "/var/lib/systemd/linger/$SVC_USER" ] \
            || [ "$(loginctl show-user "$SVC_USER" -p Linger --value </dev/null 2>/dev/null)" = yes ]; then
        ok "lingering is on for $SVC_USER (the service runs without a login)"
    else
        problem "lingering is off for $SVC_USER: the service would stop when you log out and not start at boot"
        fix "sudo loginctl enable-linger $SVC_USER"
    fi

    command -v systemd-run >/dev/null || { problem "'systemd-run' is not installed"; fix "install systemd"; }

    if ! mkdir -p "$DATA_DIR" 2>/dev/null || [ ! -w "$DATA_DIR" ]; then
        problem "$DATA_DIR is not writable"
        fix "check its ownership: ls -ld $DATA_DIR"
    fi
    if ! mkdir -p "$PREFIX" 2>/dev/null || [ ! -w "$PREFIX" ]; then
        problem "$PREFIX is not writable"
    fi
}

check_system() {
    if [ -n "${FLAVOR:-}" ] && ! getent group "$ADMIN_GROUP" >/dev/null; then
        problem "the daemon's admin group '$ADMIN_GROUP' does not exist"
        fix "it is created with the daemon; check the $FLAVOR install"
    fi
    command -v runuser >/dev/null || { problem "'runuser' is not installed"; fix "install util-linux"; }
    command -v useradd >/dev/null || { problem "'useradd' is not installed"; fix "install passwd/shadow-utils"; }
    if [ -n "${SUDO_USER:-}" ]; then
        local home; home=$(getent passwd "$SUDO_USER" | cut -d: -f6)
        if [ -n "$home" ] && [ -f "$home/.config/systemd/user/waterpump.service" ]; then
            note "$SUDO_USER also has a user waterpump service; only one can listen on port $PORT"
        fi
    fi
}

# Is port 8099 taken, and if so by our own unit?
check_port() {
    if ! py port-busy "$PORT"; then
        ok "port $PORT is free"
        return
    fi
    local main rtpid
    main=$(sctl show waterpump.service -p MainPID --value 2>/dev/null || echo 0)
    rtpid=$(py json-get "$RUNTIME" pid 2>/dev/null || true)
    if [ -n "$main" ] && [ "$main" != 0 ] && [ "$main" = "$rtpid" ]; then
        ok "port $PORT is this $MODE service's own waterpump (PID $main): upgrading it"
        return
    fi
    problem "port $PORT is already in use by something other than this $MODE service"
    local who; who=$(ss -ltnpH "sport = :$PORT" 2>/dev/null </dev/null | head -1 || true)
    [ -n "$who" ] && dim "$who"
    fix "stop whatever listens there (a waterpump started by hand, or the other of the user/system services)"
}

# An existing unit must be one this installer wrote, or we would quietly move
# a hand-made install (a checkout, another path) onto ours.
check_existing_unit() {
    [ -f "$UNIT_FILE" ] || return 0
    if grep -q "^ExecStart=.*$PREFIX/current/waterpump" "$UNIT_FILE"; then
        ok "existing install found ($UNIT_FILE)"
    else
        problem "$UNIT_FILE exists but runs waterpump from somewhere else: $(grep '^ExecStart=' "$UNIT_FILE" | head -1)"
        fix "remove it first with that copy's 'systemd/install-service.sh --uninstall$([ "$MODE" = system ] && echo ' --system')' (your data is kept), then re-run"
    fi
}

preflight() {
    step "Checking this host ($MODE install, as $SVC_USER)"
    check_common
    find_daemon
    if [ "$MODE" = user ]; then check_user; else check_system; fi
    check_existing_unit
    check_port
    if [ "${#PROBLEMS[@]}" -gt 0 ]; then
        printf '\n%serror:%s %d problem(s) to fix before waterpump can be installed:\n' \
            "$R$B" "$N" "${#PROBLEMS[@]}" >&2
        local p
        for p in "${PROBLEMS[@]}"; do printf '\n  - %s\n' "$p" >&2; done
        printf '\nNothing was installed. Fix the above and re-run.\n' >&2
        exit 1
    fi
}

# --- phase 2: fetch and verify -------------------------------------------------------

resolve_version() {
    if [ -n "${WATERPUMP_VERSION:-}" ]; then
        VERSION=${WATERPUMP_VERSION#v}
    elif [ "$STAMPED_VERSION" != "@VERSION@" ]; then
        VERSION=$STAMPED_VERSION
    else
        local out
        out=$(py latest "$REPO") || die "could not find the latest release: $out" \
            "set WATERPUMP_VERSION=x.y.z to name one"
        VERSION=$out
    fi
    case "$VERSION" in
        *[!0-9A-Za-z.+-]*|"") die "'$VERSION' is not a version number" ;;
    esac
}

fetch() {
    step "Fetching waterpump $VERSION"
    WORK=$(mktemp -d)
    local name="waterpump-$VERSION" out
    for file in "$name.tar.gz" SHA256SUMS; do
        out=$(py fetch "$BASE_URL/v$VERSION/$file" "$WORK/$file") \
            || die "download failed: $out" "is $VERSION a published release? (WATERPUMP_VERSION)"
    done
    (cd "$WORK" && grep " $name.tar.gz\$" SHA256SUMS | sha256sum -c --quiet - >/dev/null 2>&1) \
        || die "$name.tar.gz does not match the release's SHA256SUMS" \
               "the download is corrupt or was tampered with; nothing was unpacked"
    ok "checksum verified"
    mkdir "$WORK/x"
    tar -xzf "$WORK/$name.tar.gz" -C "$WORK/x" --no-same-owner \
        || die "could not unpack $name.tar.gz"
    [ -x "$WORK/x/$name/waterpump" ] && [ -f "$WORK/x/$name/web/dist/index.html" ] \
        && [ -f "$WORK/x/$name/systemd/install-service.sh" ] \
        || die "$name.tar.gz is not a waterpump release (launcher, web UI or systemd files missing)"

    # Into place under its version; `current` moves only once it passed the
    # checks below, so a failed run leaves the running version alone.
    mkdir -p "$PREFIX"
    NEW=$PREFIX/$VERSION
    if [ -d "$NEW" ] && [ "$(readlink -f "$PREFIX/current" 2>/dev/null)" = "$(readlink -f "$NEW")" ]; then
        ok "$VERSION is already the installed version; reinstalling the service"
    else
        rm -rf "$NEW.tmp"
        mv "$WORK/x/$name" "$NEW.tmp"
        rm -rf "$NEW"
        mv "$NEW.tmp" "$NEW"
    fi
    [ "$MODE" = system ] && chmod -R a+rX "$NEW"
    ok "unpacked to $NEW"
}

# --- phase 3: the real code, run as the service will be ---------------------------

ensure_account() {
    [ "$MODE" = system ] || return 0
    # The same account install-service.sh --system makes, made here first so
    # the checks below can run as it.
    if ! id "$SVC_USER" >/dev/null 2>&1; then
        useradd --system --home-dir "$SVC_HOME" --create-home --shell /usr/sbin/nologin \
            --gid "$ADMIN_GROUP" "$SVC_USER"
        ok "created system account $SVC_USER (group $ADMIN_GROUP, home $SVC_HOME)"
    else
        usermod -aG "$ADMIN_GROUP" "$SVC_USER"
    fi
}

verify_runtime() {
    step "Checking waterpump $VERSION can reach the daemon as the service"
    local out status
    status=$WORK/status.json
    if ! as_service "$NEW/waterpump" status --json >"$status" 2>"$WORK/status.err"; then
        die "waterpump could not reach the daemon when run as the service would be:" \
            "$(cat "$WORK/status.err" "$status" 2>/dev/null | tail -5)"
    fi
    out=$(py status-check "$status") || die "waterpump status: $out"
    local first=1 line
    while IFS= read -r line; do
        if [ $first = 1 ]; then ok "$line"; first=0; else note "${line#issue: }"; fi
    done <<<"$out"
    local seen; seen=$(py json-get "$status" flavor || true)
    [ "$seen" = "$FLAVOR" ] || die "waterpump picked $seen, but this install checked $FLAVOR at $SOCKET" \
        "set WATERPUMP_FLAVOR=$FLAVOR and re-run"

    if as_service "$NEW/waterpump" configure node --show --json >"$WORK/node.json" 2>"$WORK/node.err"; then
        CONFIGURED=$(py json-get "$WORK/node.json" configured || echo false)
    else
        die "cannot read this node's saved settings:" "$(tail -3 "$WORK/node.err")"
    fi
    if [ "$CONFIGURED" = true ]; then
        ok "node is already configured (login and HTTPS); keeping its settings"
    else
        ok "node is not configured yet: will set up HTTPS and admin '$ADMIN'"
    fi
}

# --- phase 4: the service ------------------------------------------------------------

ask_password() {
    [ "$CONFIGURED" = true ] && return 0
    if [ -n "${WATERPUMP_PASSWORD:-}" ]; then
        [ "${#WATERPUMP_PASSWORD}" -ge "$MIN_PASSWORD" ] \
            || die "WATERPUMP_PASSWORD must be at least $MIN_PASSWORD characters"
        PASSWORD=$WATERPUMP_PASSWORD
        return
    fi
    { : </dev/tty; } 2>/dev/null \
        || die "no terminal to ask for the admin password on" \
               "run it from an interactive shell, or set WATERPUMP_PASSWORD"
    step "Admin login for the web UI"
    dim "user name: $ADMIN  (WATERPUMP_ADMIN changes it)"
    local again
    while :; do
        printf '  Password for %s: ' "$ADMIN" >/dev/tty
        IFS= read -rs PASSWORD </dev/tty || die "cancelled"
        printf '\n  Again: ' >/dev/tty
        IFS= read -rs again </dev/tty || die "cancelled"
        printf '\n' >/dev/tty
        if [ "$PASSWORD" != "$again" ]; then
            note "the passwords do not match; try again"
        elif [ "${#PASSWORD}" -lt "$MIN_PASSWORD" ]; then
            note "use at least $MIN_PASSWORD characters"
        else
            break
        fi
    done
}

write_dropin() {
    local dir=${UNIT_FILE}.d file
    file=$dir/flavor.conf
    if [ -n "${FLAVOR_PIN:-}" ]; then
        mkdir -p "$dir"
        printf '# Written by the waterpump installer: more than one daemon socket is\n# present, so say which one to use.\n[Service]\nEnvironment=WATERPUMP_FLAVOR=%s\n' \
            "$FLAVOR_PIN" >"$file"
        ok "pinned the service to $FLAVOR_PIN ($file)"
    else
        rm -f "$file"
    fi
}

switch_current() {
    PREVIOUS=$(readlink "$PREFIX/current" 2>/dev/null || true)
    ln -sfn "$VERSION" "$PREFIX/.current.new"
    mv -T "$PREFIX/.current.new" "$PREFIX/current"
}

rollback() {
    if [ -n "${PREVIOUS:-}" ] && [ "$PREVIOUS" != "$VERSION" ] && [ -d "$PREFIX/$PREVIOUS" ]; then
        ln -sfn "$PREVIOUS" "$PREFIX/.current.new"
        mv -T "$PREFIX/.current.new" "$PREFIX/current"
        sctl restart waterpump.service || true
        note "rolled back to $PREVIOUS"
    fi
}

# Where the running serve answers, from what it recorded about itself.
serve_url() {
    local tls host port
    tls=$(py json-get "$RUNTIME" tls 2>/dev/null || echo false)
    host=$(py json-get "$RUNTIME" host 2>/dev/null || echo 127.0.0.1)
    port=$(py json-get "$RUNTIME" port 2>/dev/null || echo "$PORT")
    [ "$host" = 0.0.0.0 ] && host=127.0.0.1
    if [ "$tls" = true ]; then echo "https://$host:$port"; else echo "http://$host:$port"; fi
}

# Wait until the unit's own process wrote runtime.json and answers there.
wait_ready() {
    local want_tls=$1 main out i=0
    while :; do
        main=$(sctl show waterpump.service -p MainPID --value 2>/dev/null || echo 0)
        [ -n "$main" ] && [ "$main" != 0 ] && break
        i=$((i + 1))
        [ $i -lt 30 ] || { journal_tail >&2; return 1; }
        sleep 1
    done
    # The URL depends on what serve recorded, so poll until the pid matches,
    # then ask at the address it gives.
    i=0
    until [ "$(py json-get "$RUNTIME" pid 2>/dev/null || true)" = "$main" ]; do
        i=$((i + 1))
        if [ $i -ge 60 ]; then
            note "the service (PID $main) never wrote $RUNTIME"
            journal_tail >&2
            return 1
        fi
        sleep 1
    done
    if ! out=$(py wait "$main" "$RUNTIME" 60 "$want_tls"); then
        note "$out"
        journal_tail >&2
        return 1
    fi
}

install_service() {
    step "Installing the $MODE service"
    write_dropin
    # Whenever it runs, not only when the port check saw it: a service bound
    # to one LAN address or another port is invisible to that, and left up it
    # keeps running the old code under a pid wait_ready would accept.
    # check_existing_unit has already said the unit is ours.
    if sctl is-active --quiet waterpump.service; then
        sctl stop waterpump.service
    fi
    switch_current
    ok "$PREFIX/current -> $VERSION"
    local log=$WORK/install-service.log args=()
    [ "$MODE" = system ] && args=(--system)
    # Through the symlink, so the unit names .../current and an upgrade is
    # only a new link -- install-service.sh keeps the path it was called by.
    # WATERPUMP_FLAVOR always, pinned or not: it is what picks the unit's
    # Group= (and the helper's sudoers group) on a host with both sockets.
    if ! (cd "$PREFIX/current" && WATERPUMP_FLAVOR=$FLAVOR ./systemd/install-service.sh ${args[@]+"${args[@]}"}) >"$log" 2>&1 </dev/null; then
        cat "$log" >&2
        rollback
        die "systemd/install-service.sh failed (output above)"
    fi
    grep -q "^ExecStart=.*$PREFIX/current/waterpump" "$UNIT_FILE" \
        || die "the unit at $UNIT_FILE does not run $PREFIX/current/waterpump" \
               "$(grep '^ExecStart=' "$UNIT_FILE")"
    if [ "$MODE" = system ] && ! grep -qx "Group=$ADMIN_GROUP" "$UNIT_FILE"; then
        rollback
        die "the unit at $UNIT_FILE does not run as group $ADMIN_GROUP, so it cannot use $SOCKET" \
            "$(grep '^Group=' "$UNIT_FILE" || echo 'no Group= line')"
    fi
    # install-service.sh succeeds without starting when the port is taken, and
    # does not restart one already running, so make sure ours is the one up.
    sctl daemon-reload
    sctl enable waterpump.service >/dev/null 2>&1
    sctl is-active --quiet waterpump.service || sctl start waterpump.service
    if ! sctl is-active --quiet waterpump.service; then
        journal_tail >&2
        rollback
        die "the waterpump service did not start (journal above)"
    fi
    if ! wait_ready "$CONFIGURED_TLS"; then
        rollback
        die "waterpump started but never answered on port $PORT (journal above)"
    fi
    ok "waterpump $VERSION is running ($(serve_url))"
    prune
}

# Keep the running version and the one before it.
prune() {
    local dir keep_prev=${PREVIOUS:-}
    for dir in "$PREFIX"/*/; do
        dir=${dir%/}
        case "${dir##*/}" in
            "$VERSION"|"$keep_prev"|current) ;;
            *) rm -rf "$dir" ;;
        esac
    done
}

# --- phase 5: HTTPS and the admin ------------------------------------------------

configure_node() {
    [ "$CONFIGURED" = true ] && return 0
    step "Turning on HTTPS and the admin login"
    local out
    # Where serve says it is, not http://127.0.0.1:8099: a node with a saved
    # certificate but no login is "not configured" and already on HTTPS, and
    # a saved port moves it.
    out=$(WP_PASSWORD=$PASSWORD py configure "$(serve_url)" "$ADMIN" "$LISTEN_HOST") \
        || die "configuring the node failed: $out" \
               "the service is installed and running in unconfigured mode (loopback, no login);" \
               "finish in the UI's Configure node, or: $(configure_hint)"
    FINGERPRINT=$(printf '%s' "$out" | /usr/bin/python3 -I -c \
        'import json,sys; print(json.load(sys.stdin)["certificate"]["fingerprint_pretty"])' 2>/dev/null || true)
    ok "self-signed certificate generated"
    if ! wait_ready yes; then
        die "waterpump did not come back with HTTPS after configuring (journal above)"
    fi
    out=$(WP_PASSWORD=$PASSWORD py login-check "$(serve_url)" "$ADMIN") \
        || die "HTTPS is up but the login check failed: $out"
    ok "HTTPS is on and $ADMIN can log in"
}

configure_hint() {
    if [ "$MODE" = user ]; then
        echo "$PREFIX/current/waterpump configure node && systemctl --user restart waterpump"
    else
        echo "sudo -u waterpump env HOME=$SVC_HOME $PREFIX/current/waterpump configure node && sudo systemctl restart waterpump"
    fi
}

summary() {
    local url host port addr
    port=$(py json-get "$RUNTIME" port 2>/dev/null || echo "$PORT")
    host=$(py json-get "$RUNTIME" host 2>/dev/null || echo "$LISTEN_HOST")
    case "$host" in
        0.0.0.0) addr=$(py addresses) ;;
        *) addr=$host ;;
    esac
    url="https://$addr:$port"
    [ "$(py json-get "$RUNTIME" tls 2>/dev/null || echo false)" = true ] || url="http://$addr:$port"

    printf '\n%swaterpump %s is installed.%s\n\n' "$G$B" "$VERSION" "$N"
    printf '  Open      %s\n' "$url"
    if [ "$CONFIGURED" != true ]; then
        printf '  Log in as %s\n' "$ADMIN"
        [ -n "${FINGERPRINT:-}" ] && printf '  The certificate is self-signed; its SHA-256 fingerprint is\n            %s\n' "$FINGERPRINT"
    fi
    if [ "$MODE" = user ]; then
        printf '  Command   %s/current/waterpump  (add it to PATH, e.g. ln -s it into ~/.local/bin)\n' "$PREFIX"
        printf '  Logs      journalctl --user -u waterpump -f\n'
        printf '  Remove    %s/current/systemd/install-service.sh --uninstall\n' "$PREFIX"
    else
        printf '  Command   sudo -u waterpump env HOME=%s %s/current/waterpump\n' "$SVC_HOME" "$PREFIX"
        printf '  Logs      journalctl -u waterpump -f\n'
        printf '  Remove    sudo %s/current/systemd/install-service.sh --system --uninstall\n' "$PREFIX"
    fi
    printf '  Upgrade   re-run this installer\n\n'
}

cleanup() {
    [ -n "${WORK:-}" ] && rm -rf "$WORK"
}

main() {
    trap cleanup EXIT
    # py() ends the run with TERM on an installer bug; exit so cleanup runs.
    trap 'exit 3' TERM
    # set -e stops on anything unexpected; say where rather than exit silently.
    trap 'printf "\n%serror:%s unexpected failure (line %s): %s\n" "$R$B" "$N" "$LINENO" "$BASH_COMMAND" >&2' ERR
    setup_context
    preflight
    resolve_version
    fetch
    ensure_account
    verify_runtime
    ask_password
    # An upgrade of a configured node waits for HTTPS; a fresh one for plain HTTP.
    CONFIGURED_TLS=$([ "$CONFIGURED" = true ] && echo yes || echo no)
    install_service
    configure_node
    summary
}

# Last line on purpose: a download cut short runs nothing at all.
main "$@"
