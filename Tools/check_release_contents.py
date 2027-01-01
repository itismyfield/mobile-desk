import argparse
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ("App", "Widgets", "ShareExtension", "Route", "ThirdParty")
RELEASE_FLAGS = {"MOBILE_DESK_CONTROL_ENGINE": True}
LOCAL_FLAGS = {
    "DEBUG": False,
    "MOBILE_DESK_LOCAL_TUNNEL_TEST": False,
    "MOBILE_DESK_DEVICE_CHECK": False,
    "CARD_GALLERY": False,
    "CATCHUP_CARD_CHECK": False,
    "CONTROL_ENGINE_BRIDGE_CHECK": False,
}
MISSING_MODULES = {"FoundationNetworking", "dnssd"}
LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
LOCAL_ONLY = re.compile(r'"-[a-z-]*demo[a-z-]*"|\b\w*SampleData\b(?!\s*:)|\bCallTestSynthetic\w*|https?://[^\"]*\.example\b')


def holds(condition):
    flags = RELEASE_FLAGS | LOCAL_FLAGS
    text = re.sub(r"canImport\((\w+)\)", lambda m: str(m.group(1) not in MISSING_MODULES), condition)
    text = re.sub(r"os\((\w+)\)", lambda m: str(m.group(1) == "iOS"), text)
    text = re.sub(r"targetEnvironment\(\w+\)", "False", text)
    text = re.sub(r"(?:compiler|swift)\([^)]*\)", "True", text)
    for name in set(re.findall(r"[A-Za-z_]\w*", text)) - {"True", "False"}:
        if name not in flags:
            raise SystemExit(f"Unknown build condition {name}: say whether release builds set it")
        text = re.sub(rf"\b{name}\b", str(flags[name]), text)
    return eval(text.replace("&&", " and ").replace("||", " or ").replace("!", " not "), {"__builtins__": {}})


def split(text):
    release, local, stack = [], [], []
    for number, line in enumerate(text.splitlines(), 1):
        mark = line.strip()
        if mark.startswith("#if "):
            value = holds(mark[4:])
            stack.append([value, value])
        elif mark.startswith("#elseif "):
            value = not stack[-1][1] and holds(mark[8:])
            stack[-1] = [value, stack[-1][1] or value]
        elif mark == "#else":
            stack[-1] = [not stack[-1][1], True]
        elif mark == "#endif":
            stack.pop()
        else:
            (release if all(active for active, _ in stack) else local).append((number, line))
    return release, local


def scan(files):
    problems, release_literals, local_literals = [], set(), set()
    for path, text in files:
        release, local = split(text)
        problems += [f"{path}:{number}: {line.strip()}" for number, line in release if LOCAL_ONLY.search(line)]
        release_literals |= {item for _, line in release for item in LITERAL.findall(line)}
        local_literals |= {item for _, line in local for item in LITERAL.findall(line)}
    only_local = {item for item in local_literals - release_literals if len(item.encode()) > 24 and "\\" not in item}
    return problems, only_local


def sources():
    for name in SOURCES:
        for path in sorted((ROOT / name).rglob("*.swift")):
            yield str(path.relative_to(ROOT)), path.read_text()


def self_test():
    shared = 'let title = "A label that both kinds of build contain"\n'
    sample = 'let name = "A sample agent that only local builds know"\n'
    hidden = shared + "#if DEBUG\n" + shared + sample + 'let flag = "-chat-demo"\n#endif\n'
    assert scan([("a", hidden)]) == ([], {"A sample agent that only local builds know"})
    assert scan([("a", "#if DEBUG || os(iOS)\n" + 'let flag = "-chat-demo"\n' + "#endif\n")])[0]
    assert not scan([("a", "#if !DEBUG\n#else\nlet deck = CatchUpSampleData.deck()\n#endif\n")])[0]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path)
    options = parser.parse_args()
    self_test()
    problems, only_local = scan(sources())
    if not only_local:
        raise SystemExit("No local test text was found, so this check proves nothing")
    if options.app:
        binaries = [path for path in options.app.rglob("*") if path.is_file() and b"\xcf\xfa\xed\xfe" == path.read_bytes()[:4]]
        if not binaries:
            raise SystemExit(f"No program was found in {options.app}")
        for path in binaries:
            contents = path.read_bytes()
            problems += [f"{path.name} contains test text: {item}" for item in sorted(only_local) if item.encode() in contents]
        print(f"Checked {len(binaries)} programs for {len(only_local)} test texts")
    if problems:
        raise SystemExit("\n".join(problems))
    print("Release sources contain no test profiles")


if __name__ == "__main__":
    main()
