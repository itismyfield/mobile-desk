import os
from pathlib import Path
import re
import subprocess
import sys

rules = {
    "signing team": r"""(?:DEVELOPMENT_TEAM|MOBILE_DESK_SIGNING_TEAM|TeamIdentifier)["']?\s*[:=]\s*["']?[A-Z0-9]{10}\b""",
    "private key": r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----",
    "token": r"\b(?:gh[pousr]_|github_pat_|sk-|tskey-|xox[baprs]-)[a-zA-Z0-9_-]{20,}",
    "bearer": r"(?i)\bBearer\s+[\w.-]{20,}",
    "credential": r"""(?i)\b(?:api[_-]?key|access[_-]?token|auth[_-]?token)["']?\s*[:=]\s*["']?[\w.-]{20,}""",
    "personal path": r"(?:/Users/|/home/|~/(?:licensed|[.]adk|[.]ssh)/)[\w.-]+",
    "personal label": r"[가-힣]{2,4}(?:네비서|부장님|과장님)",
    "tailnet": r"(?i)\btail[0-9a-f]{6,}\b",
    "device identifier": r"""(?i)\b(?:DEVICE|UDID|DEVICE_ID)["']?\s*[:=]\s*["']?[a-f0-9]{8}-[a-f0-9]{16}\b""",
    "device alias": r"(?i)\b(?:m\d+[_-]?ipad|iphone[_-]?\d{2,}|ipad(?:mini|pro)\d*)\w*",
    "source attribution": r"(?i)\bPorted\s+from\b",
    "discord id": r"(?<![0-9A-Za-z])(?<!\d\.)\d{17,20}(?![0-9A-Za-z])(?!\.\d)",
}
synthetic_ids = {
    "111222333444555666",
    "123456789012345678",
    "987654321098765432",
    "100000000000000000",
    "18446744073709551616",
}
checks = {name: re.compile(pattern) for name, pattern in rules.items()}
failed = False
for entry in subprocess.check_output(["git", "ls-files", "-z"]).split(b"\0"):
    if not entry:
        continue
    path = Path(os.fsdecode(entry))
    if path.is_symlink():
        continue
    data = path.read_bytes()
    if b"\0" in data:
        continue
    for number, line in enumerate(data.decode(errors="replace").splitlines(), 1):
        for name, check in checks.items():
            if any(match.group() not in synthetic_ids for match in check.finditer(line)):
                print(f"{path}:{number}: {name}", file=sys.stderr)
                failed = True
sys.exit(failed)
