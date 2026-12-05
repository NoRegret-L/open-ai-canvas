#!/usr/bin/env python3
"""Losslessly convert referenced production PNG assets to WebP.

Source assets remain PNG for local development. This script runs only on the
production dist directory, rewrites exact static references, and updates the
single dynamic ecommerce-model image template.
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

TEXT_SUFFIXES = {
    ".css", ".html", ".js", ".json", ".map", ".svg", ".txt", ".webmanifest", ".xml"
}


def main() -> int:
    if len(sys.argv) != 2:
        raise SystemExit("usage: optimize-web-pngs.py <dist-directory>")

    root = Path(sys.argv[1]).resolve()
    if not root.is_dir():
        raise SystemExit(f"dist directory not found: {root}")

    if subprocess.run(["cwebp", "-version"], capture_output=True).returncode != 0:
        raise SystemExit("cwebp is required; install the Ubuntu 'webp' package.")

    text_files = [
        path for path in root.rglob("*")
        if path.is_file() and path.suffix.lower() in TEXT_SUFFIXES
    ]
    contents: dict[Path, str] = {}
    for path in text_files:
        try:
            contents[path] = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue

    # The ecommerce model catalog builds its URL dynamically from an ID.
    # Update only the built template; source files remain .png for dev mode.
    dynamic_pattern = re.compile(r"(/ecommerce-models/\$\{[^}]+\})\.png")
    dynamic_rewrites = 0
    for path, content in list(contents.items()):
        rewritten, count = dynamic_pattern.subn(r"\1.webp", content)
        if count:
            contents[path] = rewritten
            path.write_text(rewritten, encoding="utf-8")
            dynamic_rewrites += count

    converted = 0
    original_bytes = 0
    webp_bytes = 0
    converted_names: list[str] = []

    for png in sorted(root.rglob("*.png")):
        relative = png.relative_to(root).as_posix()
        is_ecommerce_model = relative.startswith("ecommerce-models/")
        name = png.name

        if is_ecommerce_model:
            referenced = dynamic_rewrites > 0
        else:
            referenced = any(name in content for content in contents.values())
        if not referenced:
            continue

        webp = png.with_suffix(".webp")
        subprocess.run(
            ["cwebp", "-quiet", "-lossless", "-m", "4", "-z", "6", str(png), "-o", str(webp)],
            check=True,
        )

        # Keep a PNG if WebP is not smaller, except dynamic ecommerce models:
        # their production URL is intentionally switched as one complete set.
        if not is_ecommerce_model and webp.stat().st_size >= png.stat().st_size:
            webp.unlink()
            continue

        if not is_ecommerce_model:
            for path, content in list(contents.items()):
                if name in content:
                    rewritten = content.replace(name, webp.name)
                    contents[path] = rewritten
                    path.write_text(rewritten, encoding="utf-8")

        original_bytes += png.stat().st_size
        webp_bytes += webp.stat().st_size
        converted += 1
        converted_names.append(relative)
        png.unlink()

    if dynamic_rewrites == 0:
        raise SystemExit("The production ecommerce-model image template was not found; refusing to rewrite model assets.")

    # Verify no built text file still references any converted PNG basename.
    for old_name in (Path(name).name for name in converted_names):
        for path in text_files:
            if path.exists():
                try:
                    content = path.read_text(encoding="utf-8")
                except (UnicodeDecodeError, OSError):
                    continue
                if old_name in content:
                    raise SystemExit(f"Stale PNG reference remains in {path}: {old_name}")

    missing = [
        name for name in converted_names
        if not (root / Path(name)).with_suffix(".webp").is_file()
    ]
    if missing:
        raise SystemExit(f"Missing WebP outputs: {missing}")

    saved = original_bytes - webp_bytes
    print(
        f"Lossless WebP: converted {converted} PNG files; "
        f"source={original_bytes:,} bytes; WebP={webp_bytes:,} bytes; "
        f"saved={saved:,} bytes."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
