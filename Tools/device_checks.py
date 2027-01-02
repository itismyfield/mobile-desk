import json
import re
from pathlib import Path

FOLDER = Path(__file__).resolve().parents[1] / "Tests/Device"
APPS = {"app", "calculator", "safari"}
PATTERNS = {"tap", "see", "gone"}
FLAGS = {"share", "hang_up", "clear_calculator"}
STEPS = {"open", "say", "start", "stop", "sample", "type"} | PATTERNS | FLAGS
LIMITS = {"within", "max", "into", "then"}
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
    sample = steps[0] == {"sample": "automations"}
    for number, step in enumerate(steps, 1):
        if isinstance(step, dict):
            if "sample" in step and (number != 1 or not sample):
                found.append(f"step {number}: sample must start the check with automations")
            if sample and number > 1 and (set(step) & STEPS) - (PATTERNS | {"type", "start", "stop"}):
                found.append(f"step {number}: cannot leave the sample")
            if "type" in step and (not sample or not isinstance(step.get("into"), str) or not step["into"]):
                found.append(f"step {number}: type needs a sample and a field in into")
            if "into" in step and "type" not in step:
                found.append(f"step {number}: into needs type")
            removal = sample and step.get("tap") == "^견본 작업 삭제$"
            if not removal and re.search("삭제|delete", str(step.get("tap", "")), re.I):
                found.append(f"step {number}: only sample automations can be deleted")
            if "then" in step and (not removal or step["then"] != "되돌리기"):
                found.append(f"step {number}: then can only undo a sample deletion")
        found += [f"step {number}: {problem}" for problem in step_problems(step, numbers, timers)]
    return found


def step_problems(step, numbers, timers):
    if not isinstance(step, dict):
        return ["must be an object"]
    found = [f"unknown step or field {name!r}" for name in sorted(set(step) - STEPS - LIMITS)]
    verbs = STEPS & set(step)
    if len(verbs) != 1:
        return found + [f"needs exactly one of {', '.join(sorted(STEPS))}"]
    for name in sorted({"within", "max"} & set(step)):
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
    if verb in PATTERNS | {"say", "type"}:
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
