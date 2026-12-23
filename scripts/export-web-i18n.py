#!/usr/bin/env python3
"""Export app/FastShell/Localizable.xcstrings into desktop/src/i18n/catalog.json."""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "app/FastShell/Localizable.xcstrings"
DEST = ROOT / "desktop/src/i18n/catalog.json"


def main():
    raw = json.loads(SOURCE.read_text(encoding="utf-8"))
    en_map: dict[str, str] = {}
    for key, entry in sorted(raw.get("strings", {}).items()):
        if not key or entry.get("extractionState") == "stale":
            continue
        if entry.get("shouldTranslate") is False:
            en_map[key] = key
            continue
        val = (
            entry.get("localizations", {})
            .get("en", {})
            .get("stringUnit", {})
            .get("value", "")
        )
        if isinstance(val, str) and val.strip():
            en_map[key] = val

    DEST.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "sourceLanguage": "zh-Hans",
        "en": en_map,
    }
    DEST.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"Exported {len(en_map)} bilingual entries to {DEST}")


if __name__ == "__main__":
    main()
