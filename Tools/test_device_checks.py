#!/usr/bin/env python3
import json
from pathlib import Path
import re
import tempfile
import unittest

import device_checks


class DeviceCheckTests(unittest.TestCase):
    def problems(self, *steps, **fields):
        return device_checks.problems({"steps": list(steps), **fields})

    def test_every_step_and_field_is_accepted(self):
        self.assertEqual(self.problems(
            {"open": "app"}, {"open": "calculator"}, {"open": "safari"}, {"tap": "^통화$"},
            {"see": r"^{a * b}\d{2}$", "within": 2.5}, {"gone": "x", "within": 1}, {"share": True}, {"say": "{a}"},
            {"start": "t"}, {"stop": "t", "max": 9}, {"hang_up": True}, {"clear_calculator": True},
            numbers={"a": [1, 2], "b": [3, 3]}, repeat=5), [])

    def test_sample_is_isolated(self):
        sample = {"sample": "automations"}
        undo = {"tap": "^견본 작업 삭제$", "then": "되돌리기"}
        field = {"type": "test-{a}", "into": "지시 내용"}
        self.assertEqual(self.problems(sample, field, undo, numbers={"a": [1, 9]}), [])
        for steps in [(undo,), (field,), (sample, {"tap": "^삭제$"}), (sample, {"open": "app"}, undo),
                      (sample, {"share": True}), (sample, {**undo, "then": "삭제"}), (sample, {"type": "x"})]:
            self.assertTrue(self.problems(*steps, numbers={"a": [1, 9]}))

    def test_each_mistake_is_reported_once(self):
        for step, said in (
            ({"press": "x"}, "unknown step or field 'press'"),
            ({"tap": "x", "wait": 3}, "unknown step or field 'wait'"),
            ({}, "exactly one of"),
            ({"tap": "x", "see": "y"}, "exactly one of"),
            ("tap", "must be an object"),
            ({"see": "("}, "invalid pattern"),
            ({"gone": "["}, "invalid pattern"),
            ({"tap": "*"}, "invalid pattern"),
            ({"see": 3}, "see must be text"),
            ({"see": "{c}"}, "number 'c' is not in numbers"),
            ({"say": "{a*c}"}, "number 'c' is not in numbers"),
            ({"open": "settings"}, "app 'settings' is not allowed"),
            ({"open": ["app"]}, "open must be text"),
            ({"stop": "t"}, "timer 't' was not started"),
            ({"share": False}, "share must be true"),
            ({"see": "x", "within": "3"}, "within must be a number"),
        ):
            with self.subTest(step=step):
                found = self.problems(step, numbers={"a": [1, 2]})
                self.assertTrue(any(said in problem for problem in found), found)

    def test_file_fields(self):
        step = {"open": "app"}
        for fields, said in (
            ({"title": "x"}, "unknown field 'title'"),
            ({"repeat": 0}, "repeat must"),
            ({"repeat": 6}, "repeat must"),
            ({"numbers": {"ab": [1, 2]}}, "one lowercase letter"),
            ({"numbers": {"a": [2, 1]}}, "[lowest, highest]"),
            ({"numbers": {"a": 2}}, "[lowest, highest]"),
        ):
            with self.subTest(fields=fields):
                self.assertIn(said, "\n".join(self.problems(step, **fields)))
        for plan in ([], {}, {"steps": []}, {"steps": {}}):
            with self.subTest(plan=plan):
                self.assertTrue(device_checks.problems(plan))

    def test_a_broken_file_fails_the_folder(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "broken.json"
            for text in ("{", json.dumps({"steps": [{"open": "mail"}]})):
                path.write_text(text, encoding="utf-8")
                with self.assertRaisesRegex(SystemExit, "broken.json"):
                    device_checks.check(Path(folder))

    def test_readme_describes_every_name_and_its_example_is_valid(self):
        text = (device_checks.FOLDER / "README.md").read_text(encoding="utf-8")
        named = set(re.findall(r"^\| `(\w+)` \|", text, re.MULTILINE))
        self.assertEqual(named, device_checks.STEPS | device_checks.LIMITS | {"steps", "numbers", "repeat"})
        example = re.search(r"```json\n(.+?)```", text, re.DOTALL).group(1)
        self.assertEqual(device_checks.problems(json.loads(example)), [])


if __name__ == "__main__":
    unittest.main()
