"""Validate the standalone LiveContainer folder before publishing a build."""
from pathlib import Path
import sys


def check(folder):
    library = folder / "YTMusicUltimate.dylib"
    if list(folder.rglob("*.dylib")) != [library]:
        raise ValueError("Expected YTMusicUltimate as the only tweak")
    resources = folder / "YTMusicUltimate.bundle"
    strings = resources / "en.lproj" / "Localizable.strings"
    if not strings.is_file() or not any((resources / "icons").glob("*.png")):
        raise ValueError("Missing settings translations or icons")
    binary = library.read_bytes()
    for marker in (b"UIKeyboardDockView", b"UIKeyboardLayoutStar", b"UIKBRenderConfig"):
        if marker in binary:
            raise ValueError(f"Unexpected private keyboard class in build: {marker!r}")


if __name__ == "__main__":
    check(Path(sys.argv[1]))
