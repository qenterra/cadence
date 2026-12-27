#!/usr/bin/env python3
"""Regenerate the embedded design package's three Swift adapters without network."""
import json
from pathlib import Path
import runpy

VENDOR = Path(__file__).resolve().parents[1] / "vendor/design-system"
INPUTS = VENDOR / "inputs"


def read(relative: str):
    return json.loads((INPUTS / relative).read_bytes())


def main() -> None:
    tools = runpy.run_path(str(INPUTS / "scripts/lib/token_tools.py"))
    token = {p.stem: read(f"tokens/{p.name}") for p in (INPUTS / "tokens").glob("*.json")}
    outputs = {
        "GeneratedIcons": tools["generate_swift_icons"](read("registry/icons.json")),
        "GeneratedProductProfiles": tools["generate_swift_product_profiles"](token["products"], token["platforms"], token["components"]),
        "GeneratedTokens": tools["generate_swift"](*(token[k] for k in ("foundation", "semantic", "typography", "motion", "components"))),
    }
    for name, generated in outputs.items():
        committed = VENDOR / "packages/Sources/QenTerra/DesignTokens" / f"{name}.swift"
        if committed.read_bytes() != generated.encode("utf-8"):
            raise SystemExit(f"{name}.swift differs from its regenerated input")
    print("Verified three embedded Swift token adapters offline.")


if __name__ == "__main__":
    main()
