from __future__ import annotations

import json
from pathlib import Path
import plistlib


def mapping(value: object) -> dict[str, object]:
    if not isinstance(value, dict):
        raise ValueError("Expected a dictionary")
    fields: dict[object, object] = value
    result: dict[str, object] = {}
    for key, item in fields.items():
        if not isinstance(key, str):
            raise ValueError("Expected a string key")
        result[key] = item
    return result


def sequence(value: object) -> list[object]:
    if not isinstance(value, list):
        raise ValueError("Expected an array")
    items: list[object] = value
    return items


def text(value: object) -> str:
    if not isinstance(value, str):
        raise ValueError("Expected a string")
    return value


def json_value(data: bytes | str) -> object:
    value: object = json.loads(data)
    return value


def plist(data: bytes) -> dict[str, object]:
    value: object = plistlib.loads(data)
    return mapping(value)


def dictionaries(value: object) -> dict[str, dict[str, object]]:
    return {key: mapping(item) for key, item in mapping(value).items()}


def catalog_strings(path: Path) -> dict[str, dict[str, str]]:
    catalog = mapping(json_value(path.read_bytes()))
    result: dict[str, dict[str, str]] = {}
    for key, entry in dictionaries(catalog["strings"]).items():
        translations = dictionaries(entry.get("localizations", {}))
        result[key] = {language: text(mapping(item["stringUnit"])["value"])
                       for language, item in translations.items()}
    return result
