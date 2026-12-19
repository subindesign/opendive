"""Accessibility element tables: validation, prompt lines, async store (offline)."""

from __future__ import annotations

import asyncio
import unicodedata
from types import SimpleNamespace
from typing import Any

import pytest
from opendive.act import elements
from opendive.act.elements import ElementStore, ElementTable, parse_table

W, H = 128, 96  # test frame size

FIELD: dict[str, Any] = dict(
    n=1, role="AXTextField", placeholder="Search", id="search-field", x=4, y=10, w=80, h=16
)
SEARCH: dict[str, Any] = dict(
    n=2, role="AXButton", title="Search", id="search-button", x=90, y=10, w=30, h=16
)
SEND: dict[str, Any] = dict(
    n=3, role="AXButton", title="Send", id="send-button", x=4, y=60, w=30, h=16
)
RESULT: dict[str, Any] = dict(
    n=4, role="AXStaticText", value="No search yet", id="result-label", x=4, y=34, w=80, h=14
)


def payload(
    *els: dict[str, Any],
    table_id: str = "t1",
    seq: int = 17,
    size: tuple[int, int] = (W, H),
) -> dict[str, Any]:
    return {
        "table": table_id,
        "frame_seq": seq,
        "frame": [size[0], size[1]],
        "elements": [dict(e) for e in els],
    }


def table(
    *els: dict[str, Any],
    table_id: str = "t1",
    seq: int = 17,
    size: tuple[int, int] = (W, H),
) -> ElementTable:
    return parse_table(payload(*els, table_id=table_id, seq=seq, size=size))


def test_table_privacy_and_validation() -> None:
    off = dict(n=5, role="AXMenuBarItem", title="File", x=0, y=-30, w=30, h=20)  # outside the frame
    t = table(FIELD, off, RESULT)
    assert sorted(t.elements) == [1, 4]
    first = t.get(1)
    assert first is not None and first["placeholder"] == "Search"
    assert first["x"] == 4
    noisy = dict(FIELD, title="a\nb\x00c" + "z" * 500)
    cleaned = table(noisy).get(1)
    assert cleaned is not None and "\n" not in cleaned["title"] and len(cleaned["title"]) == 200
    for bad in [
        dict(payload(FIELD), table=""),
        dict(payload(FIELD), table="t" * 65),
        dict(payload(FIELD), frame=[0, 10]),
        dict(payload(FIELD), frame=[10]),
        dict(payload(FIELD), frame_seq=-1),
        dict(payload(FIELD), frame_seq=True),
        dict(payload(FIELD), elements=[dict(FIELD, n="1")]),
        dict(payload(FIELD), elements=[FIELD, FIELD]),
        dict(payload(FIELD), elements=[dict(FIELD, n=i) for i in range(1, 400)]),
        dict(payload(FIELD), elements=["nope"]),
        dict(payload(FIELD), elements=[dict(FIELD, role="")]),
    ]:
        with pytest.raises(ValueError):
            parse_table(bad)
    many = parse_table(dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 200)]))
    assert len(many) == 150 and many.truncated
    exact = parse_table(dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 151)]))
    assert len(exact) == 150 and not exact.truncated
    assert parse_table(dict(payload(FIELD), truncated=True)).truncated


def test_duplicate_numbers_reject_even_when_the_first_is_offscreen() -> None:
    onscreen = dict(n=1, role="AXButton", title="Save", x=10, y=10, w=40, h=20)
    offscreen_first = dict(onscreen, x=-50)  # centre x = -30: off the frame, so dropped
    with pytest.raises(ValueError):
        table(offscreen_first, onscreen)
    with pytest.raises(ValueError):
        table(onscreen, offscreen_first)
    assert sorted(table(onscreen).elements) == [1]


def test_table_lookup_and_frame_match() -> None:
    t = table(FIELD, SEARCH)
    assert len(t) == 2
    assert t.get(2) is not None and t.get(9) is None
    assert t.fits(W, H) and not t.fits(W, H + 1)
    assert isinstance(t.t, float)


def test_prompt_lines_in_the_models_space() -> None:
    t = table(FIELD, SEARCH, RESULT, dict(SEND, enabled=False))
    lines = t.lines()
    assert lines[0] == '#1 textfield "Search" @44,18'
    assert lines[2] == '#4 statictext "result-label" = "No search yet" @44,41'
    assert lines[3].endswith("(disabled) @19,68")
    assert t.lines("norm1000")[1] == '#2 button "Search" @820,188'
    assert 'statictext "result-label" = "No search yet"' in t.state_text()
    assert t.lines(limit=1) == [lines[0]]
    assert t.state_text(limit=1) == 'textfield "Search"'


def test_layers_and_disabled_are_marked_in_prompt_lines() -> None:
    confirm = dict(SEND, n=5, title="Confirm", dialog="Send this message?", layer="dialog")
    t = table(FIELD, confirm, dict(SEARCH, n=6, layer="window"))
    assert t.lines()[1] == '#5 button "Confirm" (in open dialog) @19,68'
    sixth = t.get(6)
    assert sixth is not None and "layer" not in sixth  # not a known layer
    fifth = t.get(5)
    assert fifth is not None and fifth["dialog"] == "Send this message?"


def test_state_text_skips_elements_without_name_or_value() -> None:
    t = table(FIELD, dict(n=7, role="AXGroup", x=1, y=1, w=2, h=2))
    assert t.state_text() == 'textfield "Search"'


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        (None, None),
        (42, None),
        ("", None),
        ("    ", None),
        ("  Café   検索  ✅  ", "Café 検索 ✅"),
        ("Se\u200b\u200dnd\u00ad", "Send"),
        ("\u2066A\u2069\tB\r\nC\x00D\u00a0E\u2028F", "A B C D E F"),
        ("  " * 200 + "x" * 199 + "   next", "x" * 199 + " "),
        ("\u200b" * 200 + "y" * 201, "y" * 200),
    ],
)
def test_clean_text_normalizes_before_capping(text: object, expected: str | None) -> None:
    assert elements._clean_text(text) == expected


def test_category_lookups_only_for_nonprintable_characters(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    category = unicodedata.category
    checked: list[str] = []

    def record(ch: str) -> str:
        checked.append(ch)
        return str(category(ch))

    monkeypatch.setattr(elements, "unicodedata", SimpleNamespace(category=record))
    control = dict(n=7, role="AXButton", title="  Résumé   画面 ", x=10, y=12, w=20, h=8)
    mixed = dict(control, n=9, title="Se\u200bnd\nnow")
    t = parse_table(dict(table="t1", frame_seq=2, frame=[80, 60], elements=[control, mixed]))
    assert t.lines() == ['#7 button "Résumé 画面" @20,16', '#9 button "Send now" @20,16']
    assert len(checked) <= 2
    assert all(not ch.isprintable() for ch in checked)


def test_element_text_helpers() -> None:
    assert elements.element_name({"title": "  Send  "}) == "Send"
    assert elements.element_name({"title": "", "label": "Label"}) == "Label"
    assert elements.element_name({"placeholder": "Search", "help": "Tip", "id": "s"}) == "Search"
    assert elements.element_name({"help": "Tip", "id": "s"}) == "Tip"
    assert elements.element_name({"id": "search-field"}) == "search-field"
    assert elements.element_name({}) == ""
    assert elements.element_role({"role": "AXButton"}) == "button"
    assert elements.element_role({"role": "AXTextField"}) == "textfield"
    assert elements.element_role({"role": "button"}) == "button"
    assert elements.element_role({}) == "element"
    assert elements.quote("Send") == '"Send"'
    assert elements.quote('say "hi"') == '"say \\"hi\\""'
    assert elements.quote("a\nb\tc\\d") == '"a\\nb\\tc\\\\d"'


def test_store_waits_for_a_table_of_the_frame() -> None:
    async def run() -> None:
        s = ElementStore()
        assert await s.wait_for(5, W, H, timeout=0.05) is None  # nothing received: no wait
        s.put(table(FIELD, seq=4))
        late = asyncio.get_running_loop().call_later(
            0.05, s.put, table(SEARCH, table_id="t2", seq=5)
        )
        got = await s.wait_for(5, W, H, timeout=1)
        assert got is not None and got.table == "t2"
        assert await s.wait_for(9, 999, H, timeout=0.01) is None  # another frame size
        late.cancel()
        # `unchanged`: the same table holds for a newer frame, no re-send.
        s.receive(dict(table="t2", frame_seq=8, frame=[W, H], unchanged=True))
        latest = s.latest
        assert latest is not None
        assert latest.frame_seq == 8 and latest.table == "t2" and 2 in latest.elements
        s.receive(dict(table="t2", frame_seq=7, frame=[W, H], unchanged=True))
        latest = s.latest
        assert latest is not None and latest.frame_seq == 8  # frame_seq never goes backwards
        s.receive(dict(table="old", frame_seq=12, frame=[W, H], unchanged=True))
        latest = s.latest
        assert latest is not None and latest.frame_seq == 8  # not the newest table: ignored
        s.receive(dict(table="t2", frame_seq=12, frame=[W, 999], unchanged=True))
        latest = s.latest
        assert latest is not None and latest.frame_seq == 8  # another frame size: ignored
        assert await s.wait_for(8, W, H, timeout=1) is not None
        s.clear()
        assert s.latest is None and s.for_frame(W, H) is None

    asyncio.run(run())


def test_next_table_waits_for_new_contents() -> None:
    async def run() -> None:
        store = ElementStore()
        initial = table(FIELD, seq=1)
        store.put(initial)
        live = [asyncio.create_task(store.next_table(initial)) for _ in range(2)]
        planner = asyncio.create_task(store.wait_for(2, W, H, timeout=5))
        await asyncio.sleep(0)
        store.receive(dict(table="t1", frame_seq=2, frame=[W, H], unchanged=True))
        assert await asyncio.wait_for(planner, 2) is initial
        assert not any(t.done() for t in live)
        updated = table(FIELD, SEARCH, table_id="t2", seq=3)
        store.put(updated)
        assert await asyncio.wait_for(asyncio.gather(*live), 2) == [updated, updated]

    asyncio.run(run())
