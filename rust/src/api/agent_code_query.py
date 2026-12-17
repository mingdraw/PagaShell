"""Read-only SSH project queries. One bounded JSON request on stdin, no installation."""
import fnmatch
import json
import os
import re
import signal
import stat
import sys

EXCLUDED = {".git", ".svn", ".hg", ".ssh", ".gnupg", ".aws", ".kube", ".docker",
            "shadow", "gshadow", "shadow-", "gshadow-", "master.passwd",
            ".my.cnf", ".pgpass", "pgpass", ".netrc", ".npmrc", ".pypirc",
            "credentials", "secrets", "secret", "login.keychain-db", ".git-credentials", ".env"}
GENERATED = {"node_modules", ".dart_tool", ".gradle", ".venv", "__pycache__",
             ".next", "dist", "build", "target", ".cache"}
PRIVATE = re.compile(r"-----BEGIN [^\n]*PRIVATE KEY", re.I)
CREDENTIAL = re.compile(
    r"""(?i)(?:password|passwd|requirepass|masterauth|api[-_]?key|token|secret|authorization|primary_conninfo|sslpassword)\b["']?(?:\s*[=:]\s*|[ \t]+)\S|://[^/\s:@]+:[^/\s@]+@""")
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]")
BINARY = re.compile(rb"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
MAX_FILE = 2 * 1024 * 1024
MAX_SCAN = 96 * 1024 * 1024
MAX_ITEMS = 50000


def blocked(name):
    key = name.lower()
    return (key in EXCLUDED or CONTROL.search(name) or ".pagashell." in key
            or key.startswith((".env.", "id_rsa", "id_ed25519", "ssh_host_"))
            or key.endswith((".key", ".pem", ".p12", ".pfx", ".kdbx", ".jks")))


def allowed(path):
    return (os.path.isabs(path) and os.path.normpath(path) == path
            and not path.startswith("//") and len(path) <= 1500
            and not (path.lower() + "/").startswith(("/proc/", "/dev/", "/sys/"))
            and not any(blocked(name) for name in path.split("/")))


def matches(path, pattern):
    # A basename glob applies at any depth. Only ** may cross path separators.
    if "/" not in pattern:
        return fnmatch.fnmatchcase(path.rsplit("/", 1)[-1], pattern)
    parts = path.split("/")
    positions = {0}
    for piece in pattern.split("/"):
        if not positions:
            return False
        if piece == "**":
            positions = set(range(min(positions), len(parts) + 1))
        else:
            positions = {i + 1 for i in positions if i < len(parts)
                         and fnmatch.fnmatchcase(parts[i], piece)}
    return len(parts) in positions


def load_text(directory, name, expected, encoding):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with os.fdopen(fd, "rb") as f:
        checked = os.fstat(fd)
        if (not stat.S_ISREG(checked.st_mode) or not os.path.samestat(expected, checked)
                or checked.st_size != expected.st_size):
            return None
        data = f.read(MAX_FILE + 1)
    if len(data) > MAX_FILE or BINARY.search(data):
        return None
    text = data.decode(encoding)
    if PRIVATE.search(text):
        return None
    return text


def run(q):
    root = q["root"]
    if not allowed(root) or not allowed(os.path.realpath(root)) or os.path.islink(root):
        return {"error": "invalid_or_protected_root"}
    if not os.path.isdir(root) or not os.access(root, os.R_OK | os.X_OK):
        return {"error": "directory_unavailable"}
    search = q["op"] == "search"
    if not search and q["op"] != "find":
        return {"error": "invalid_operation"}
    encoding = q.get("encoding", "utf-8")
    if encoding not in ("utf-8", "big5", "gb18030", "windows-1252"):
        return {"error": "invalid_encoding"}
    mode = q.get("mode", "content")
    if search:
        pattern = q["pattern"]
        if not q.get("regex"):
            pattern = re.escape(pattern)
        try:
            matcher = re.compile(pattern, re.I if q.get("ignore_case") else 0)
        except (re.error, OverflowError, RecursionError):
            return {"error": "invalid_regex"}
    globs = q.get("globs", [])
    include = [g for g in globs if not g.startswith("!")]
    exclude = [g[1:] for g in globs if g.startswith("!")]
    context = q.get("context", 0)
    rows = []
    out = {"rows": rows, "skipped": 0, "more": False}
    scanned = seen = used = checked = 0

    def emit(row):
        nonlocal seen, used
        seen += 1
        if seen <= q["offset"]:
            return True
        length = len(json.dumps(row, ensure_ascii=False).encode("utf-8"))
        if len(rows) >= 1000 or used + length > 256 * 1024:
            out["more"] = True
            return False
        used += length
        rows.append(row)
        return True

    def unreadable(_):
        out["skipped"] += 1

    for base, dirs, names, directory in os.fwalk(root, onerror=unreadable, follow_symlinks=False):
        checked += len(dirs)
        if checked > MAX_ITEMS:
            out["incomplete"] = "scan_limit"
            return out
        dirs[:] = sorted(d for d in dirs if not blocked(d)
                         and not (base == "/" and d in ("proc", "dev", "sys"))
                         and (q.get("include_generated") or d not in GENERATED))
        for name in sorted(names):
            checked += 1
            if checked > MAX_ITEMS:
                out["incomplete"] = "scan_limit"
                return out
            if blocked(name):
                continue
            path = os.path.relpath(os.path.join(base, name), root)
            if (len(os.path.join(base, name).encode('utf-16-le')) > 3000
                    or any(matches(path, g) for g in exclude)
                    or (include and not any(matches(path, g) for g in include))):
                continue
            try:
                meta = os.stat(name, dir_fd=directory, follow_symlinks=False)
                if not stat.S_ISREG(meta.st_mode):
                    continue
                if not search:
                    if not emit({"path": path, "size": meta.st_size}):
                        return out
                    continue
                if meta.st_size > MAX_FILE:
                    out["skipped"] += 1
                    continue
                scanned += meta.st_size
                if scanned > MAX_SCAN:
                    out["incomplete"] = "scan_limit"
                    return out
                text = load_text(directory, name, meta, encoding)
            except (OSError, UnicodeError):
                text = None
            if text is None:
                out["skipped"] += 1
                continue
            lines = (text[1:] if text.startswith("\ufeff") else text).splitlines()
            count = 0
            for index, line in enumerate(lines):
                if CREDENTIAL.search(line):
                    continue
                match = matcher.search(line)
                if not match:
                    continue
                count += 1
                if mode == "files":
                    if not emit({"path": path}):
                        return out
                    break
                if mode == "count":
                    continue
                start = max(0, match.start() - 160) if len(line) > 600 else 0
                # Columns are 1-based UTF-16 offsets, shared with read_remote_code.
                column = len(line[:match.start()].encode("utf-16-le")) // 2 + 1
                row = {"path": path, "line": index + 1, "column": column,
                       "text": line[start:start + 600]}
                if len(line) > 600:
                    row["clipped"] = True
                if context:
                    row["context"] = [
                        [i + 1, lines[i][:240]]
                        for i in range(max(index - context, 0), min(index + context + 1, len(lines)))
                        if i != index and not CREDENTIAL.search(lines[i])]
                if not emit(row):
                    return out
            if count and mode == "count" and not emit({"path": path, "lines": count}):
                return out
    return out


class QueryTimeout(Exception):
    """Separate from OSError so a skipped file cannot consume the deadline."""


def expired(*_):
    raise QueryTimeout()


signal.signal(signal.SIGALRM, expired)
signal.alarm(20)
try:
    result = run(json.loads(sys.stdin.buffer.read(32769)))
except QueryTimeout:
    result = {"error": "query_timeout"}
except (ValueError, KeyError, TypeError, OSError, RecursionError, OverflowError):
    result = {"error": "invalid_query_or_directory"}
signal.alarm(0)
sys.stdout.buffer.write(json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8"))
