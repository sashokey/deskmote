from __future__ import annotations

import sys
from collections import Counter
from pathlib import Path

from validated_data import json_value, mapping, sequence, text


Execution = tuple[str, str]


def executions(report: object, *, named_arguments: bool = False) -> list[Execution]:
    rows: list[Execution] = []

    def collect(raw: object, parent: str, prefix: str) -> None:
        node = mapping(raw)
        kind = text(node.get("nodeType"))
        result = text(node.get("result"))
        children = sequence(node.get("children", list[object]()))
        if kind in {"Test Case", "Arguments"}:
            url = text(node.get("nodeIdentifierURL"))
            if not url.startswith(prefix) or url == prefix:
                raise ValueError(f"Unexpected test identifier {url}")
            if kind == "Arguments":
                if parent != "Test Case" or "?args=" not in url or children:
                    raise ValueError(f"Invalid parameterized test {url}")
                if named_arguments:
                    url = url.split("?", 1)[0] + "?value=" + text(node.get("name"))
            elif parent not in {"Test Suite", "Unit test bundle"}:
                raise ValueError(f"Missing test bundle for {url}")
            if not children:
                framework = "Swift Testing" if url.split("?", 1)[0].endswith(")") else "XCTest"
                rows.append((f"{framework} {url}", result))
                return
            prefix = url + "?args="
        elif kind == "Unit test bundle" and parent == "Test Plan":
            prefix += text(node.get("name")) + "/"
        elif kind == "Test Suite" and parent in {"Unit test bundle", "Test Suite"}:
            prefix += text(node.get("name")) + "/"
        elif kind != "Test Plan" or parent:
            raise ValueError(f"Unexpected result node {kind} below {parent}")
        if result != "Passed" or not children:
            raise ValueError(f"Unsuccessful or empty {kind}: {result}")
        for child in children:
            collect(child, kind, prefix)

    plans = sequence(mapping(report).get("testNodes"))
    if len(plans) != 1:
        raise ValueError("Expected one Xcode test plan")
    collect(plans[0], "", "test://com.apple.xcode/DeskMote/")
    return rows


def compare(expected: list[Execution], actual: list[Execution]) -> list[str]:
    errors = []
    for label, rows in (("expected", expected), ("actual", actual)):
        if not rows:
            errors.append(f"{label}: empty inventory")
        for identifier, count in Counter(key for key, _ in rows).items():
            if count > 1:
                errors.append(f"{label}: duplicate {identifier}")
        errors.extend(f"{label}: {key} {result}" for key, result in rows if result != "Passed")
    errors.extend(f"missing {key}" for key, _ in sorted(set(expected) - set(actual)))
    errors.extend(f"unexpected {key}" for key, _ in sorted(set(actual) - set(expected)))
    return errors


def check_inventory(inventory: Path, results: Path) -> int:
    expected: list[Execution] = []
    for name in sequence(json_value(inventory.read_bytes())):
        key = text(name)
        framework = "Swift Testing" if key.split("?", 1)[0].endswith(")") else "XCTest"
        expected.append((f"{framework} test://com.apple.xcode/DeskMote/DeskMoteTests/{key}", "Passed"))
    actual = executions(json_value(results.read_bytes()), named_arguments=True)
    errors = compare(expected, actual)
    if errors:
        raise SystemExit("\n".join(errors))
    print(f"Verified {len(actual)} declared Xcode test executions")
    return 0


def main(paths: list[str]) -> int:
    if len(paths) != 3:
        raise SystemExit("Expected reference, script and native result files")
    try:
        if paths[0] == "--inventory":
            return check_inventory(Path(paths[1]), Path(paths[2]))
        expected, script, native = [executions(json_value(Path(path).read_bytes())) for path in paths]
    except (ValueError, OSError) as error:
        raise SystemExit(f"Unreadable Xcode results: {error}") from error
    for label, left, right in (("script", expected, script), ("native", expected, native), ("parity", script, native)):
        errors = compare(left, right)
        if errors:
            raise SystemExit(label + ": " + "\n".join(errors))
    print(f"Matched {len(native)} successful test executions in both Xcode results")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
