from __future__ import annotations

import ast
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tokenize
from collections.abc import Iterator
from collections import ChainMap


ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(os.environ.get("DESKMOTE_TOOLS", ROOT / ".build/checks")).resolve()
PYTHON = TOOLS / "venv/bin/python"
SHELLCHECK = TOOLS / "shellcheck"
LOCK_HASH = "fd56f9d8be0399742d4918d1c88f8a27588a808fb28422e2ab2c69138276133c"
PACKAGE_HASH = "6d4ee3ed237291c2d78af997942b8080889325a454aecac14656443c44599ee2"
SHELLCHECK_HASH = "ef0bab89fa35e41211ebbca73777ccfec91031cd117dab0b3749d0bef922d034"
MYPY = (
    "--strict", "--disallow-any-expr", "--disallow-any-explicit", "--disallow-any-unimported",
    "--disallow-any-decorated", "--disallow-any-generics", "--disallow-subclassing-any",
    "--warn-unreachable", "--strict-equality-for-none", "--warn-unused-configs",
    "--strict-bytes", "--no-implicit-optional", "--disallow-redefinition",
)
DIAGNOSTICS = (
    "possibly-undefined", "redundant-expr", "unused-awaitable", "exhaustive-match", "explicit-override",
    "ignore-without-code", "mutable-override", "redundant-self", "deprecated", "unimported-reveal",
)
DECODERS = {"json.load", "json.loads", "plistlib.load", "plistlib.loads",
            "json.JSONDecoder.decode", "json.JSONDecoder.raw_decode"}
BYPASSES = {"cast", "no_type_check", "no_type_check_decorator"}


def package_hash() -> str:
    packages = TOOLS / "venv/lib/python3.15/site-packages"
    digest = hashlib.sha256()
    for path in sorted(packages.rglob("*")):
        if path.is_file() and path.suffix in {".py", ".so", ".pyi", ".pth", ".toml", ".txt"} and ".dist-info" not in str(path):
            digest.update(str(path.relative_to(packages)).encode())
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def verify_tools() -> None:
    if hashlib.sha256((ROOT / "Scripts/checks.lock").read_bytes()).hexdigest() != LOCK_HASH:
        raise ValueError("Invalid checks.lock")
    if not PYTHON.is_file() or not SHELLCHECK.is_file():
        raise ValueError("Run bash Scripts/prepare_checks.sh to install the pinned analysis tools")
    if package_hash() != PACKAGE_HASH or hashlib.sha256(SHELLCHECK.read_bytes()).hexdigest() != SHELLCHECK_HASH:
        raise ValueError("Static analysis tool checksum mismatch")
    version = subprocess.check_output([PYTHON, "-I", "-B", "-Werror", "-m", "mypy", "--version"], text=True)
    shell = subprocess.check_output([SHELLCHECK, "--version"], text=True)
    if version.strip() != "mypy 2.5.0 (compiled: yes)" or "version: 0.12.0" not in shell.splitlines():
        raise ValueError("Unexpected static analysis tool version")


def sources() -> Iterator[Path]:
    for directory, children, files in os.walk(ROOT):
        if Path(directory) == ROOT:
            children[:] = sorted(set(children) - {".git", ".build", "build", "dist", "DerivedData"})
        for name in sorted(files):
            yield Path(directory) / name


def qualified(node: ast.expr, names: ChainMap[str, str]) -> str:
    if isinstance(node, ast.Name):
        return names.get(node.id, node.id)
    if isinstance(node, ast.Attribute):
        return qualified(node.value, names) + "." + node.attr
    if isinstance(node, ast.Call) and qualified(node.func, names) == "json.JSONDecoder":
        return "json.JSONDecoder"
    return ""


def validate_scope(path: Path, tree: ast.AST, outer: ChainMap[str, str]) -> None:
    names = outer.new_child()
    expressions: list[ast.expr] = []
    checked: set[ast.expr] = set()
    nested: list[ast.AST] = []
    pending = list(ast.iter_child_nodes(tree))
    for node in pending:
        if isinstance(node, (ast.List, ast.Tuple)) and node.elts:
            first = node.elts[0]
            if isinstance(first, ast.Constant) and isinstance(first.value, str):
                interpreter = Path(first.value).name
                if interpreter in {"python", "python3", "bash", "sh"} and any(
                    isinstance(arg, ast.Constant) and arg.value == "-c" for arg in node.elts
                ):
                    raise ValueError(f"{path}:{node.lineno}: inline interpreter source must be in a checked file")
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            nested.append(node)
            pending.extend(node.decorator_list)
            continue
        pending.extend(ast.iter_child_nodes(node))
        if isinstance(node, ast.Import):
            for item in node.names:
                names[item.asname or item.name] = item.name
        elif isinstance(node, ast.ImportFrom) and node.module:
            for item in node.names:
                names[item.asname or item.name] = f"{node.module}.{item.name}"
        elif isinstance(node, ast.AnnAssign) and isinstance(node.annotation, ast.Name):
            if node.annotation.id == "object" and isinstance(node.value, ast.Call):
                checked.add(node.value.func)
        elif isinstance(node, (ast.Name, ast.Attribute)):
            expressions.append(node)
    for assignment in pending:
        if isinstance(assignment, (ast.Assign, ast.AnnAssign)) and assignment.value is not None:
            if qualified(assignment.value, names) == "json.JSONDecoder":
                targets = assignment.targets if isinstance(assignment, ast.Assign) else [assignment.target]
                for target in targets:
                    if isinstance(target, ast.Name):
                        names[target.id] = "json.JSONDecoder"
    for expression in expressions:
        name = qualified(expression, names)
        module, _, member = name.rpartition(".")
        if module in {"typing", "typing_extensions"} and member in BYPASSES:
            raise ValueError(f"{path}:{expression.lineno}: forbidden {name}")
        if name in DECODERS and expression not in checked:
            raise ValueError(f"{path}:{expression.lineno}: bind untrusted data to object and validate it")
    for scope in nested:
        validate_scope(path, scope, names)


def check_python(path: Path) -> None:
    with path.open("rb") as stream:
        for token in tokenize.tokenize(stream.readline):
            if token.type == tokenize.COMMENT and re.search(r"\b(?:mypy\s*:|type\s*:\s*ignore\b)", token.string):
                raise ValueError(f"{path}:{token.start[0]}: mypy suppression or ignore")
    tree = ast.parse(path.read_bytes(), filename=str(path))
    validate_scope(path, tree, ChainMap())


def language(path: Path) -> str:
    if path.suffix in {".py", ".pyi"}:
        return "python"
    if path.suffix in {".sh", ".bash"}:
        return "bash"
    if not path.suffix and path.is_file():
        with path.open("rb") as stream:
            first = stream.readline(256)
        if first.startswith(b"#!"):
            if re.search(rb"\bpython[0-9.]*\b", first):
                return "python"
            if re.search(rb"\b(?:ba)?sh\b", first):
                return "bash"
    return ""


def run_checks() -> None:
    verify_tools()
    python: list[str] = []
    shells: list[str] = []
    for path in sources():
        kind = language(path)
        if kind == "python":
            check_python(path)
            python.append(str(path.relative_to(ROOT)))
        elif kind == "bash":
            if re.search(r"#\s*shellcheck\b", path.read_text()):
                raise ValueError(f"{path}: ShellCheck suppression")
            subprocess.run(["/bin/bash", "-n", path], check=True)
            shells.append(str(path.relative_to(ROOT)))
    if not shells or not python:
        raise ValueError("No first-party scripts found")
    env = {key: value for key, value in os.environ.items() if not key.startswith(("MYPY", "SHELLCHECK", "PYTHON"))}
    subprocess.run([SHELLCHECK, "--norc", "-s", "bash", "-x", "--enable=all", *shells], check=True, cwd=ROOT, env=env)
    options = [f"--enable-error-code={code}" for code in DIAGNOSTICS]
    subprocess.run([PYTHON, "-I", "-B", "-Werror", "-m", "mypy", "--config-file=", "--no-incremental",
                    "--cache-dir=/dev/null", *MYPY, *options, *python], check=True, cwd=ROOT, env=env)


def main() -> int:
    try:
        run_checks()
    except subprocess.CalledProcessError as error:
        return error.returncode or 1
    except (OSError, ValueError, SyntaxError, tokenize.TokenError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
