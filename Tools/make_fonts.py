#!/usr/bin/env python3
"""Fetch the three Night Console typefaces and instantiate the exact static
weights the app's `Font` helper references, writing them into both the iOS and
macOS font folders. Run once (needs network + fonttools):

    pip install fonttools brotli
    python3 Tools/make_fonts.py

Typefaces (SIL OFL): Space Grotesk, IBM Plex Sans, JetBrains Mono.
"""

import hashlib
import os
import tempfile
import urllib.request
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

# Pinned to a google/fonts commit (HEAD on 2026-12-25), not `main`, and each
# file to its SHA-256: a moved branch or a swapped file then fails loudly here
# instead of being instantiated and shipped inside both apps. To update, pick a
# new commit (git ls-remote https://github.com/google/fonts HEAD), download the
# three files once and record their sha256sum.
COMMIT = "ba5b6e57f9ba58c967fbe54dafb5eaa12fcc77c9"
RAW = f"https://raw.githubusercontent.com/google/fonts/{COMMIT}/ofl"
SRC = {
    "spacegrotesk":  (f"{RAW}/spacegrotesk/SpaceGrotesk%5Bwght%5D.ttf",
                      "acad6de1fc93436f5c0f1f4137751ef04f1aea3063e7036535970ffcfbd79f72"),
    "jetbrainsmono": (f"{RAW}/jetbrainsmono/JetBrainsMono%5Bwght%5D.ttf",
                      "48715a42ec242c21e9f02692891e147d022299a52e48d5e413e1a942193ffeda"),
    "ibmplexsans":   (f"{RAW}/ibmplexsans/IBMPlexSans%5Bwdth,wght%5D.ttf",
                      "3b031aa4216174205bd8471f88a49b91f093169e9e87bd5262242bc5967fe2e3"),
}

# (source key, axes, PostScript name) — the PS name must match Font.custom(...).
TARGETS = [
    ("spacegrotesk",  {"wght": 700},               "SpaceGrotesk-Bold"),
    ("ibmplexsans",   {"wght": 400, "wdth": 100},  "IBMPlexSans-Regular"),
    ("ibmplexsans",   {"wght": 500, "wdth": 100},  "IBMPlexSans-Medium"),
    ("ibmplexsans",   {"wght": 600, "wdth": 100},  "IBMPlexSans-SemiBold"),
    ("jetbrainsmono", {"wght": 400},               "JetBrainsMono-Regular"),
    ("jetbrainsmono", {"wght": 700},               "JetBrainsMono-Bold"),
]

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, ".."))
OUT_DIRS = [
    os.path.join(ROOT, "iOS", "BeamerPresenter", "Fonts"),
    os.path.join(ROOT, "Resources", "Fonts"),
]


def set_names(font, ps):
    family, _, sub = ps.partition("-")
    spaced = family.replace("Grotesk", " Grotesk").replace("PlexSans", " Plex Sans") \
                   .replace("BrainsMono", "Brains Mono")
    name = font["name"]
    for nid, val in [(1, spaced), (2, sub), (4, ps.replace("-", " ")), (6, ps)]:
        name.setName(val, nid, 3, 1, 0x409)   # Windows / Unicode
        name.setName(val, nid, 1, 0, 0)        # Macintosh / Roman


def fetch(url, sha256, path):
    """Download url to path and refuse it unless its SHA-256 is the pinned one."""
    if not url.startswith("https://"):
        raise SystemExit(f"✗ refusing non-HTTPS URL {url}")
    with urllib.request.urlopen(url, timeout=60) as resp:
        data = resp.read()
    got = hashlib.sha256(data).hexdigest()
    if got != sha256:
        raise SystemExit(f"✗ {url}\n    expected sha256 {sha256}\n    got             {got}")
    with open(path, "wb") as f:
        f.write(data)


def main():
    for d in OUT_DIRS:
        os.makedirs(d, exist_ok=True)

    # A fresh private directory every run: a fixed /tmp path could be pre-seeded
    # by another user, and a file left by an earlier run would be reused unchecked.
    with tempfile.TemporaryDirectory(prefix="make_fonts-") as tmp:
        cache = {}
        for key, (url, sha256) in SRC.items():
            path = os.path.join(tmp, f"{key}.ttf")
            print(f"↓ {key}")
            fetch(url, sha256, path)
            cache[key] = path
        build(cache)

    print("done →", ", ".join(OUT_DIRS))


def build(cache):
    for key, axes, ps in TARGETS:
        font = TTFont(cache[key])
        instantiateVariableFont(font, axes, inplace=True, updateFontNames=False)
        set_names(font, ps)
        for d in OUT_DIRS:
            out = os.path.join(d, ps + ".ttf")
            font.save(out)
        print(f"✓ {ps}.ttf")


if __name__ == "__main__":
    main()
