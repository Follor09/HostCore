"""Element ids must be unique per page: getElementById returns the first match, so a duplicate
silently wires a script to the wrong element (e.g. the e-mail test buttons stopped working)."""

import re
from collections import Counter
from pathlib import Path

import pytest

STATIC = Path(__file__).resolve().parent.parent / "static"


@pytest.mark.parametrize("page", sorted(STATIC.glob("*.html")), ids=lambda p: p.name)
def test_ids_unique(page):
    ids = re.findall(r'\sid="([^"]+)"', page.read_text(encoding="utf-8"))
    dupes = sorted(i for i, n in Counter(ids).items() if n > 1)
    assert not dupes, f"{page.name}: duplicate ids {dupes}"
