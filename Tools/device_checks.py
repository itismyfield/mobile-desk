import json
import re
from pathlib import Path

FOLDER = Path(__file__).resolve().parents[1] / "Tests/Device"
APPS = {"app", "calculator", "safari"}
PATTERNS = {"tap", "see", "gone"}
FLAGS = {"share", "hang_up", "clear_calculator", "restart", "lock"}
STEPS = {"open", "say", "start", "stop", "batch"} | PATTERNS | FLAGS
LIMITS = {"within", "max"}
FIELDS = LIMITS | {"timeout_shows"}
TEXT_WAITS = {"wait_for_text", "wait_for_text_gone"}
ACTIONS = {
    "open": {"app"},
    "tap_text": {"text", "exact"},
    "type": {"text"},
    "wait_for_text": {"text", "exact", "timeout_ms"},
    "wait_for_text_gone": {"text", "exact", "timeout_ms"},
    "wait_for_stable": {"timeout_ms"},
}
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
    found = [f"unknown step or field {name!r}" for name in sorted(set(step) - STEPS - FIELDS)]
    verbs = STEPS & set(step)
    if len(verbs) != 1:
        return found + [f"needs exactly one of {', '.join(sorted(STEPS))}"]
    for name in sorted(LIMITS & set(step)):
        if type(step[name]) not in (int, float) or step[name] <= 0:
            found.append(f"{name} must be a number of seconds above 0")
    verb = verbs.pop()
    value = step[verb]
    if "timeout_shows" in step and verb != "batch":
        found.append("timeout_shows can only be used with batch")
    if verb in FLAGS:
        return found if value is True else found + [f"{verb} must be true"]
    if verb == "batch":
        return found + batch_problems(value, step, numbers)
    if not isinstance(value, str) or not value:
        return found + [f"{verb} must be text"]
    if verb == "open" and value not in APPS:
        found.append(f"app {value!r} is not allowed, use one of {', '.join(sorted(APPS))}")
    if verb == "start":
        timers.add(value)
    if verb == "stop" and value not in timers:
        found.append(f"timer {value!r} was not started")
    if verb in PATTERNS:
        found += pattern_problems(value, numbers)
    if verb == "say":
        found += number_problems(value, numbers)
    return found


def number_problems(text, numbers):
    unknown = {name for use in PRODUCT.findall(text) for name in re.findall("[a-z]", use)} - set(numbers)
    return [f"number {name!r} is not in numbers" for name in sorted(unknown)]


def pattern_problems(pattern, numbers):
    found = number_problems(pattern, numbers)
    try:
        re.compile(PRODUCT.sub("1", pattern))
    except re.error as error:
        found.append(f"invalid pattern {pattern!r}: {error}")
    return found


def batch_problems(actions, step, numbers):
    if not isinstance(actions, list) or not actions:
        return ["batch must be a list with at least one action"]
    found = []
    for number, action in enumerate(actions, 1):
        found += [f"action {number}: {problem}" for problem in action_problems(action, numbers)]
    if "timeout_shows" in step:
        pattern, last = step["timeout_shows"], actions[-1]
        if not isinstance(pattern, str) or not pattern:
            found.append("timeout_shows must be text")
        else:
            found += pattern_problems(pattern, numbers)
        if not isinstance(last, dict) or last.get("op") not in TEXT_WAITS:
            found.append("timeout_shows needs wait_for_text or wait_for_text_gone as the last action")
    return found


def action_problems(action, numbers):
    if not isinstance(action, dict):
        return ["must be an object"]
    op = action.get("op")
    if not isinstance(op, str) or op not in ACTIONS:
        return [f"op {op!r} is not allowed, use one of {', '.join(sorted(ACTIONS))}"]
    found = [f"unknown field {name!r} for {op}" for name in sorted(set(action) - ACTIONS[op] - {"op"})]
    if op == "open" and action.get("app") not in APPS:
        found.append(f"app {action.get('app')!r} is not allowed, use one of {', '.join(sorted(APPS))}")
    if "text" in ACTIONS[op]:
        text = action.get("text")
        if not isinstance(text, str) or not text:
            found.append("text must be text")
        else:
            found += number_problems(text, numbers)
    if op == "tap_text" and action.get("exact") is not True:
        found.append("tap_text needs exact set to true")
    if "exact" in action and type(action["exact"]) is not bool:
        found.append("exact must be true or false")
    if "timeout_ms" in action and (not whole(action["timeout_ms"]) or action["timeout_ms"] <= 0):
        found.append("timeout_ms must be a whole number above 0")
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
