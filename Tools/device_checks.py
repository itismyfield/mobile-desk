import json
import re
from pathlib import Path

FOLDER = Path(__file__).resolve().parents[1] / "Tests/Device"
APPS = {"app", "calculator", "safari"}
PATTERNS = {"tap", "see", "gone"}
FLAGS = {"share", "hang_up", "clear_calculator", "restart", "lock"}
STEPS = {"open", "say", "start", "stop"} | PATTERNS | FLAGS
LIMITS = {"within", "max"}
PRODUCT = re.compile(r"\{([a-z](?:\s*\*\s*[a-z])*)\}")


def whole(value):
    return type(value) is int


def problems(plan):
    if not isinstance(plan, dict):
        return ["the file must hold one object"]
    found = [f"unknown field {name!r}" for name in sorted(set(plan) - {"steps", "numbers", "repeat"})]
    numbers = plan.get("numbers", {})
    if not isinstance(numbers, dict):
        return found + ["numbers must be an object"]
    for name, span in numbers.items():
        if not re.fullmatch("[a-z]", name):
            found.append(f"number {name!r} must be named with one lowercase letter")
        if not (isinstance(span, list) and len(span) == 2 and all(map(whole, span)) and span[0] <= span[1]):
            found.append(f"number {name!r} must be [lowest, highest]")
    repeat = plan.get("repeat", 1)
    if not whole(repeat) or not 1 <= repeat <= 5:
        found.append("repeat must be from 1 to 5")
    steps = plan.get("steps")
    if not isinstance(steps, list) or not steps:
        return found + ["steps must be a list with at least one step"]
    timers = set()
    for number, step in enumerate(steps, 1):
        found += [f"step {number}: {problem}" for problem in step_problems(step, numbers, timers)]
    return found


def step_problems(step, numbers, timers):
    if not isinstance(step, dict):
        return ["must be an object"]
    found = [f"unknown step or field {name!r}" for name in sorted(set(step) - STEPS - LIMITS)]
    verbs = STEPS & set(step)
    if len(verbs) != 1:
        return found + [f"needs exactly one of {', '.join(sorted(STEPS))}"]
    for name in sorted(LIMITS & set(step)):
        if type(step[name]) not in (int, float) or step[name] <= 0:
            found.append(f"{name} must be a number of seconds above 0")
    verb = verbs.pop()
    value = step[verb]
    if verb in FLAGS:
        return found if value is True else found + [f"{verb} must be true"]
    if not isinstance(value, str) or not value:
        return found + [f"{verb} must be text"]
    if verb == "open" and value not in APPS:
        found.append(f"app {value!r} is not allowed, use one of {', '.join(sorted(APPS))}")
    if verb == "start":
        timers.add(value)
    if verb == "stop" and value not in timers:
        found.append(f"timer {value!r} was not started")
    if verb in PATTERNS | {"say"}:
        unknown = {name for use in PRODUCT.findall(value) for name in re.findall("[a-z]", use)} - set(numbers)
        found += [f"number {name!r} is not in numbers" for name in sorted(unknown)]
    if verb in PATTERNS:
        try:
            re.compile(PRODUCT.sub("1", value))
        except re.error as error:
            found.append(f"invalid pattern {value!r}: {error}")
    return found


def check(folder=FOLDER):
    files = sorted(folder.rglob("*.json"))
    found = []
    for path in files:
        try:
            plan = json.loads(path.read_text(encoding="utf-8"))
        except ValueError as error:
            found.append(f"{path.name}: {error}")
            continue
        found += [f"{path.name}: {problem}" for problem in problems(plan)]
    if found:
        raise SystemExit("device checks failed:\n" + "\n".join(found))
    print(f"device checks passed ({len(files)} files)")
