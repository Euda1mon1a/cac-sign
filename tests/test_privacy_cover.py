"""The privacy lock covers the main window only; each panel has to carry its own cover."""
import pathlib
import re

MACOS = pathlib.Path(__file__).resolve().parent.parent / "macos"


def test_every_panel_is_covered_while_the_screen_is_locked():
    for source in MACOS.glob("*.swift"):
        text = source.read_text(encoding="utf-8")
        if source.name != "PrivacyCover.swift":
            assert not re.search(r"\.sheet\(", text), f"{source.name}: use .coveredSheet, not .sheet"
        for alert in re.findall(r"\.alert\(.*?\) \{", text, re.S):
            assert ".hidden(while:" in alert, f"{source.name}: an alert can't be covered, so hide it while locked"
