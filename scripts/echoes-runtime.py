"""Root runtime helper for the Echoes web page, the companion session and the backend.

With systemd as PID 1 the session runs exactly as before, through systemd-run and the fixed unit.
Without systemd (for example DwemerDistro's init), this helper supervises the same session itself:
  web start|stop|status   root from DwemerDistro startup and the installer. A detached supervisor holds the session lock,
                   runs web-control.py --browser as the console user and stops the backend on exit. No browser or stdin owns it.
  session          root; the desktop companion's session, which ends when its window closes stdin
  capabilities     prints the browser runtime contract; older helpers exit with a usage error
  backend start|stop|status   root through the console user's narrow sudoers entry; start requires a live session
  prepare          root from install-service.sh; migrates storage and reconciles the module without HTTP listeners
The backend runs as mirthwood_echoes in its own session. Its root-owned record holds the PID and the kernel start
time; stop and status also match the user and the command line, and signal through a pidfd. A reused PID or a replaced
dotnet executable cannot confuse them. Nothing here reads caller-supplied paths.
"""
import fcntl
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import pwd
import select
import signal
import stat as modes
import subprocess
import sys
import time

BASE = Path("/opt/mirthwood-echoes")
APP = BASE / "current"
RUN = Path("/run/mirthwood-echoes")
ENV_FILE = Path("/etc/mirthwood-echoes.env")
STATE = "/var/lib/mirthwood-echoes"
BACKEND_USER = "mirthwood_echoes"
CONSOLE_USER = "mirthwood_echoes_console"
DOTNET = "/usr/bin/dotnet"
PIDFILE = RUN / "backend.pid"
SESSION_LOCK = RUN / "session.lock"
SWITCH_LOCK = RUN / "backend.lock"
LOG = RUN / "backend.log"
LOG_LIMIT = 8 << 20  # The session truncates the private backend log beyond this size.
PYTHON = "/usr/bin/python3"
WEB_LOCK = RUN / "web.lock"
WEB_RECORD = RUN / "web.pid"
CONSOLE_RECORD = RUN / "console.pid"
WEB_LOG = RUN / "web.log"
WEB_PORT = 17841
# The exact supervisor command line; stop and status match it, so it never depends on the caller.
SUPERVISOR = [PYTHON, "-I", "-B", str(APP / "echoes-runtime.py"), "web", "supervise"]
CONTRACT = 1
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


def proc_stat(pid):
    """Fields after the command name in /proc/<pid>/stat: [0] is the state and [19] the start time in clock ticks."""
    return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()


def expected_command(command):
    # Recorded at exec and unaffected by a later dotnet upgrade; the installer's prepare run adds --prepare-install.
    return (len(command) == 2 and command[0] in (DOTNET, os.path.realpath(DOTNET))
            and command[1].startswith(os.path.realpath(BASE) + "/") and command[1].endswith("/Mirthwood.Echoes.Server.dll"))


def console_command(mode):
    return [PYTHON, "-u", "-B", str(APP / "web-control.py"), "--" + mode]


def owned(record=PIDFILE, user=BACKEND_USER, matches=expected_command):
    """A pidfd for the recorded process, or None. The pidfd is opened before the identity checks, so it cannot be reused."""
    try:
        fields = record.read_text().split()
    except FileNotFoundError:
        return None
    if not 1 <= len(fields) <= 2 or not all(f.isdigit() for f in fields):
        raise OSError("Unexpected Echoes process record.")
    pid = int(fields[0])
    try:
        handle = os.pidfd_open(pid)
    except ProcessLookupError:
        return None
    try:
        stat = proc_stat(pid)
        uid = int(next(l for l in Path(f"/proc/{pid}/status").read_text().splitlines() if l.startswith("Uid:")).split()[1])
        command = [a.decode() for a in Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")[:-1]]
        # A record from the first direct-mode release holds only the PID; the user and command line still bound it.
        if (stat[0] != "Z" and (len(fields) == 1 or stat[19] == fields[1])
                and uid == pwd.getpwnam(user).pw_uid and matches(command)):
            return handle
    except (FileNotFoundError, ProcessLookupError, IndexError, StopIteration, UnicodeDecodeError):
        pass
    os.close(handle)
    return None


def status():
    handle = owned()
    if handle is None:
        return False
    os.close(handle)
    return True


def exited(handle, seconds):
    poller = select.poll()
    poller.register(handle, select.POLLIN)
    return bool(poller.poll(seconds * 1000))


def stop(record=PIDFILE, user=BACKEND_USER, matches=expected_command, grace=10):
    # TERM, then KILL after ten seconds, as the systemd unit's TimeoutStopSec does.
    handle = owned(record, user, matches)
    if handle is not None:
        try:
            for signum, seconds in ((signal.SIGTERM, grace), (signal.SIGKILL, 5)):
                try:
                    signal.pidfd_send_signal(handle, signum)
                except ProcessLookupError:
                    break
                if exited(handle, seconds):
                    break
            else:
                raise OSError("An Echoes process did not stop.")
        finally:
            os.close(handle)
    record.unlink(missing_ok=True)


def open_log(path=LOG):
    # Root-owned and private; each start begins a fresh log, and the session bounds its size.
    handle = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, 0o600)
    info = os.fstat(handle)
    if not modes.S_ISREG(info.st_mode) or info.st_nlink != 1:
        os.close(handle)
        raise OSError("Unsafe Echoes backend log.")
    os.fchown(handle, 0, 0)
    os.fchmod(handle, 0o600)
    os.ftruncate(handle, 0)
    return handle


def trim_log(path=LOG):
    try:
        handle = os.open(path, os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:  # no log yet, or not a plain file
        return
    try:
        info = os.fstat(handle)
        if modes.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size > LOG_LIMIT:
            os.ftruncate(handle, 0)  # The backend appends, so it continues at the start of the emptied file.
    finally:
        os.close(handle)


def write_record(record, pid):
    """Atomically record a PID with its kernel start time. The caller keeps the child unreaped until this returns."""
    staged = record.with_name("." + record.name + ".new")
    staged.unlink(missing_ok=True)
    handle = os.open(staged, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o644)
    with os.fdopen(handle, "w") as out:
        out.write(f"{pid} {proc_stat(pid)[19]}\n")
    staged.replace(record)


def start():
    if not session_live():
        raise OSError("Start the Mirthwood: Echoes web page to switch the server on.")
    if status():
        return
    account = pwd.getpwnam(BACKEND_USER)
    app = os.path.realpath(APP)
    log = open_log()
    try:
        child = subprocess.Popen([DOTNET, os.path.join(app, "Mirthwood.Echoes.Server.dll")], env=backend_env(), cwd=app,
                                 user=account.pw_uid, group=account.pw_gid, extra_groups=[], umask=0o077,
                                 start_new_session=True, stdin=subprocess.DEVNULL, stdout=log, stderr=log, close_fds=True)
    finally:
        os.close(log)
    # The unreaped child keeps its PID until this helper exits, so its start time is read from the right process.
    try:
        write_record(PIDFILE, child.pid)
    except BaseException:
        child.kill()  # Never leave a backend that stop and status cannot find.
        child.wait()
        raise


def backend(operation, session_lock=None):
    prepare_run()
    handle = locked(SWITCH_LOCK, True)
    try:
        if operation == "status":
            return 0 if status() else 3
        start() if operation == "start" else stop()
        return 0
    finally:
        # An ending session releases its lock before the switch lock, so a waiting start finds no session and refuses.
        if session_lock is not None:
            os.close(session_lock)
        os.close(handle)


def prepare():
    account = pwd.getpwnam(BACKEND_USER)
    release = os.path.realpath(APP)
    return subprocess.run([DOTNET, os.path.join(release, "Mirthwood.Echoes.Server.dll"), "--prepare-install"],
                          env=backend_env(), cwd=release, user=account.pw_uid, group=account.pw_gid, extra_groups=[],
                          umask=0o077, stdin=subprocess.DEVNULL, check=False).returncode


def session(mode="desktop"):
    if systemd() and mode == "desktop":
        os.execv(SYSTEMD_SESSION[0], SYSTEMD_SESSION)
    prepare_run()
    lock = locked(SESSION_LOCK, False)
    if lock is None:
        print("Mirthwood: Echoes is already open in its web page or companion.", file=sys.stderr)
        return 1
    account = pwd.getpwnam(CONSOLE_USER)
    env = {"PATH": "/usr/bin:/bin", "HOME": "/nonexistent", "MIRTHWOOD_ECHOES_APP": str(APP),
           "MIRTHWOOD_ECHOES_RUNTIME": "direct", **configured()}
    console = None
    ending = []
    browser = mode == "browser"
    # The companion's console uses the window's stdin and stdout. The browser console has neither.
    streams = {}

    def end(signum, _frame):
        ending.append(signum)
        if console is not None and console.poll() is None:
            console.terminate()
    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, end)
    try:
        backend("stop")  # A previous session cannot leave a backend running into this one.
        if browser:
            stop(CONSOLE_RECORD, CONSOLE_USER, lambda c: c == console_command("browser"))
            log = open_log(WEB_LOG)
            streams = {"stdin": subprocess.DEVNULL, "stdout": subprocess.DEVNULL, "stderr": log}
        # In the companion, stdin and stdout belong to the visible Windows window. EOF on stdin ends the console.
        try:
            console = subprocess.Popen(console_command(mode), env=env, cwd="/", user=account.pw_uid,
                                       group=account.pw_gid, extra_groups=[], umask=0o077, close_fds=True, **streams)
        finally:
            if browser:
                os.close(log)
        if browser:
            write_record(CONSOLE_RECORD, console.pid)
        if ending:
            console.terminate()
        while True:
            try:
                code = console.wait(timeout=15)
                break
            except subprocess.TimeoutExpired:
                if ending:
                    console.kill()
                trim_log()
                if browser:
                    trim_log(WEB_LOG)
        return code
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        if console is not None and console.poll() is None:
            console.kill()
            console.wait()
        if browser:
            CONSOLE_RECORD.unlink(missing_ok=True)
        backend("stop", session_lock=lock)


def supervisor_owned():
    return owned(WEB_RECORD, "root", lambda command: command == SUPERVISOR)


def pidfd_pid(handle):
    """The PID a pidfd refers to, from the kernel's own record of the descriptor."""
    for line in Path(f"/proc/self/fdinfo/{handle}").read_text().splitlines():
        if line.startswith("Pid:"):
            return int(line.split()[1])
    raise OSError("Unexpected Echoes process descriptor.")


def console_of(supervisor):
    """True when the recorded browser console is alive and is a child of this supervisor."""
    handle = owned(CONSOLE_RECORD, CONSOLE_USER, lambda command: command == console_command("browser"))
    if handle is None:
        return False
    try:
        pid = pidfd_pid(handle)
        # Checked after reading the parent, so the PID still names the process the pidfd holds.
        return pid > 0 and int(proc_stat(pid)[1]) == supervisor and not exited(handle, 0)
    except (FileNotFoundError, ProcessLookupError, IndexError, ValueError):
        return False
    finally:
        os.close(handle)


def web_ready(supervisor, child=None, seconds=45):
    """Wait until this supervisor's own console answers for the installed release; stop early if a new supervisor exits.

    A console left behind by a killed supervisor can still answer on the port, so the response alone is not enough:
    the recorded console must be alive with this supervisor as its parent, and report this application and release."""
    release = os.path.basename(os.path.realpath(APP))
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if child is not None and child.poll() is not None:
            break
        conn = HTTPConnection("127.0.0.1", WEB_PORT, timeout=2)
        try:
            conn.request("GET", "/api/control/runtime")
            response = conn.getresponse()
            report = json.load(response) if response.status == 200 else {}
            if (isinstance(report, dict) and report.get("application") == "mirthwood-echoes"
                    and report.get("mode") == "browser" and report.get("release") == release and console_of(supervisor)):
                return True
        except (OSError, ValueError):
            pass
        finally:
            conn.close()
        time.sleep(0.25)
    return False


def web_start():
    handle = supervisor_owned()
    if handle is not None:
        try:
            supervisor = pidfd_pid(handle)
        finally:
            os.close(handle)
        if not web_ready(supervisor):
            raise OSError("The Mirthwood: Echoes web page is running but not answering. Stop it and start it again.")
        print(f"Mirthwood: Echoes: http://127.0.0.1:{WEB_PORT}/")
        return 0
    if session_live():
        print("A Mirthwood: Echoes companion window owns the runtime. Close it, then start the web page.", file=sys.stderr)
        return 4
    WEB_RECORD.unlink(missing_ok=True)
    child = subprocess.Popen(SUPERVISOR, env={"PATH": "/usr/bin:/bin"}, cwd="/", stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True)
    try:
        write_record(WEB_RECORD, child.pid)
        if not web_ready(child.pid, child):
            raise OSError("The Mirthwood: Echoes web page did not start. Check /run/mirthwood-echoes/web.log.")
    except BaseException:
        try:
            web_stop()  # Never leave a half-started supervisor, console or backend.
        finally:
            # Even when web_stop fails, the supervisor this call started must not survive it.
            if child.poll() is None:
                child.kill()
            child.wait()
        raise
    print(f"Mirthwood: Echoes: http://127.0.0.1:{WEB_PORT}/")
    return 0


def web_stop():
    # The supervisor's own exit stops the console and the backend; the remaining steps cover a killed supervisor.
    stop(WEB_RECORD, "root", lambda command: command == SUPERVISOR, grace=30)
    stop(CONSOLE_RECORD, CONSOLE_USER, lambda command: command == console_command("browser"))
    if not session_live():
        backend("stop")
    return 0


def web_status():
    handle = supervisor_owned()
    if handle is not None:
        os.close(handle)
        state, code = "running", 0
    elif session_live():
        state, code = "companion", 4
    else:
        state, code = "stopped", 3
    print(json.dumps({"web": state, "backend": status()}))
    return code


def web(operation):
    if systemd():
        print("This distro runs systemd; open the Mirthwood: Echoes desktop companion.", file=sys.stderr)
        return 2
    if operation == "supervise":
        return session("browser")
    prepare_run()
    handle = locked(WEB_LOCK, True)
    try:
        return {"start": web_start, "stop": web_stop, "status": web_status}[operation]()
    finally:
        os.close(handle)


def main(args):
    if os.geteuid() != 0:
        raise SystemExit("Run the Echoes runtime helper as root.")
    if args == ["session"]:
        return session()
    if args == ["prepare"]:
        return prepare()
    if args == ["capabilities"]:
        print(json.dumps({"application": "mirthwood-echoes", "contract": CONTRACT, "web": not systemd(),
                          "companion": True, "systemd": systemd()}))
        return 0
    if len(args) == 2 and args[0] == "web" and args[1] in ("start", "stop", "status", "supervise"):
        return web(args[1])
    if len(args) == 2 and args[0] == "backend" and args[1] in ("start", "stop", "status"):
        if systemd():
            raise SystemExit("This distro runs systemd; use mirthwood-echoes.service.")
        return backend(args[1])
    raise SystemExit("Usage: echoes-runtime.py web start|stop|status | capabilities | session | prepare | backend start|stop|status")


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print("Echoes runtime: " + str(error), file=sys.stderr)
        sys.exit(1)
