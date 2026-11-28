"""Root runtime helper for the Echoes companion session and backend.

With systemd as PID 1 the session runs exactly as before, through systemd-run and the fixed unit.
Without systemd (for example DwemerDistro's init), this helper supervises the same session itself:
  session          root; holds the session lock, runs web-control.py as the console user and stops the backend on exit
  backend start|stop|status   root through the console user's narrow sudoers entry; start requires a live session
  prepare          root from install-service.sh; migrates storage and reconciles the module without HTTP listeners
The backend runs as mirthwood_echoes through start-stop-daemon with a root-owned pidfile. Stop and status match the
pidfile, the executable and the user, so no other process can be signalled. Nothing here reads caller-supplied paths.
"""
import fcntl
import os
from pathlib import Path
import pwd
import signal
import subprocess
import sys

BASE = Path("/opt/mirthwood-echoes")
APP = BASE / "current"
RUN = Path("/run/mirthwood-echoes")
ENV_FILE = Path("/etc/mirthwood-echoes.env")
STATE = "/var/lib/mirthwood-echoes"
BACKEND_USER = "mirthwood_echoes"
CONSOLE_USER = "mirthwood_echoes_console"
DOTNET = "/usr/bin/dotnet"
SSD = "/usr/sbin/start-stop-daemon"
PIDFILE = RUN / "backend.pid"
SESSION_LOCK = RUN / "session.lock"
SWITCH_LOCK = RUN / "backend.lock"
LOG = RUN / "backend.log"
SYSTEMD_SESSION = ["/usr/bin/systemd-run", "--quiet", "--wait", "--pipe", "--collect",
                   "--service-type=exec", "--unit=mirthwood-echoes-console.service", "--property=User=mirthwood_echoes_console",
                   "--property=EnvironmentFile=/etc/mirthwood-echoes.env", "--property=TimeoutStopSec=10s",
                   "--setenv=MIRTHWOOD_ECHOES_APP=/opt/mirthwood-echoes/current", "/usr/bin/python3", "-u", "-B",
                   "/opt/mirthwood-echoes/current/web-control.py", "--desktop"]


def systemd():
    return os.path.isdir("/run/systemd/system")


def configured():
    """Parse the installer's EnvironmentFile grammar: KEY="value" with \\\\ and \\" escapes, known keys only."""
    values = {}
    for line in ENV_FILE.read_text(encoding="utf-8").splitlines():
        key, sep, raw = line.partition("=")
        if not sep or key not in ("MIRTHWOOD_ECHOES_GAME", "MIRTHWOOD_ECHOES_SAVES") or key in values:
            raise ValueError("Unexpected Echoes environment file.")
        if len(raw) < 2 or raw[0] != '"' or raw[-1] != '"':
            raise ValueError("Unexpected Echoes environment file.")
        out, body, i = [], raw[1:-1], 0
        while i < len(body):
            c = body[i]
            if c == "\\":
                if i + 1 >= len(body) or body[i + 1] not in '\\"':
                    raise ValueError("Unexpected Echoes environment file.")
                c, i = body[i + 1], i + 1
            elif c == '"':
                raise ValueError("Unexpected Echoes environment file.")
            out.append(c)
            i += 1
        values[key] = "".join(out)
    if "MIRTHWOOD_ECHOES_SAVES" not in values:
        raise ValueError("The Echoes environment file has no save folder.")
    return values


def backend_env():
    return {"PATH": "/usr/bin:/bin", "HOME": STATE, "MIRTHWOOD_ECHOES_STATE": STATE, "MIRTHWOOD_ECHOES_PORT": "17842",
            "DOTNET_CLI_TELEMETRY_OPTOUT": "1", "DOTNET_PROCESSOR_COUNT": "2", "DOTNET_gcServer": "0", **configured()}


def prepare_run():
    RUN.mkdir(mode=0o755, exist_ok=True)
    info = os.lstat(RUN)
    if info.st_uid != 0 or not os.path.isdir(RUN) or os.path.islink(RUN) or info.st_mode & 0o022:
        raise OSError("Unsafe Echoes runtime directory.")


def locked(path, exclusive_wait):
    handle = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | (0 if exclusive_wait else fcntl.LOCK_NB))
    except BlockingIOError:
        os.close(handle)
        return None
    return handle


def session_live():
    probe = locked(SESSION_LOCK, False)
    if probe is None:
        return True
    os.close(probe)
    return False


def match():
    dotnet = os.path.realpath(DOTNET)
    return ["--pidfile", str(PIDFILE), "--exec", dotnet, "--user", BACKEND_USER]


def status():
    return subprocess.run([SSD, "--status", *match()], check=False).returncode == 0


def stop():
    # TERM, then KILL after ten seconds, as the systemd unit's TimeoutStopSec does.
    subprocess.run([SSD, "--stop", "--quiet", "--oknodo", "--retry", "TERM/10/KILL/5", "--remove-pidfile", *match()],
                   check=True, timeout=40)


def start():
    if not session_live():
        raise OSError("Open the Mirthwood: Echoes companion to start the server.")
    if status():
        return
    app = os.path.realpath(APP)
    subprocess.run([SSD, "--start", "--quiet", "--background", "--make-pidfile", *match(),
                    "--chuid", BACKEND_USER, "--chdir", app, "--umask", "077", "--output", str(LOG),
                    "--startas", os.path.realpath(DOTNET), "--", os.path.join(app, "Mirthwood.Echoes.Server.dll")],
                   env=backend_env(), check=True, timeout=20)


def backend(operation):
    prepare_run()
    handle = locked(SWITCH_LOCK, True)
    try:
        if operation == "status":
            return 0 if status() else 3
        start() if operation == "start" else stop()
        return 0
    finally:
        os.close(handle)


def prepare():
    account = pwd.getpwnam(BACKEND_USER)
    release = os.path.realpath(APP)
    return subprocess.run([DOTNET, os.path.join(release, "Mirthwood.Echoes.Server.dll"), "--prepare-install"],
                          env=backend_env(), cwd=release, user=account.pw_uid, group=account.pw_gid, extra_groups=[],
                          umask=0o077, stdin=subprocess.DEVNULL, check=False).returncode


def session():
    if systemd():
        os.execv(SYSTEMD_SESSION[0], SYSTEMD_SESSION)
    prepare_run()
    lock = locked(SESSION_LOCK, False)
    if lock is None:
        print("Another Mirthwood: Echoes companion is already open.", file=sys.stderr)
        return 1
    account = pwd.getpwnam(CONSOLE_USER)
    env = {"PATH": "/usr/bin:/bin", "HOME": "/nonexistent", "MIRTHWOOD_ECHOES_APP": str(APP),
           "MIRTHWOOD_ECHOES_RUNTIME": "direct", **configured()}
    console = None
    ending = []

    def end(signum, _frame):
        ending.append(signum)
        if console is not None and console.poll() is None:
            console.terminate()
    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, end)
    try:
        backend("stop")  # A previous session cannot leave a backend running into this one.
        # stdin and stdout belong to the visible Windows window. EOF on stdin ends the console.
        console = subprocess.Popen(["/usr/bin/python3", "-u", "-B", str(APP / "web-control.py"), "--desktop"],
                                   env=env, cwd="/", user=account.pw_uid, group=account.pw_gid, extra_groups=[],
                                   umask=0o077, close_fds=True)
        if ending:
            console.terminate()
        while True:
            try:
                code = console.wait(timeout=15)
                break
            except subprocess.TimeoutExpired:
                if ending:
                    console.kill()
        return code
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        try:
            backend("stop")
        finally:
            os.close(lock)


def main(args):
    if os.geteuid() != 0:
        raise SystemExit("Run the Echoes runtime helper as root.")
    if args == ["session"]:
        return session()
    if args == ["prepare"]:
        return prepare()
    if len(args) == 2 and args[0] == "backend" and args[1] in ("start", "stop", "status"):
        if systemd():
            raise SystemExit("This distro runs systemd; use mirthwood-echoes.service.")
        return backend(args[1])
    raise SystemExit("Usage: echoes-runtime.py session | prepare | backend start|stop|status")


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print("Echoes runtime: " + str(error), file=sys.stderr)
        sys.exit(1)
