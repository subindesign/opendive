"""Client-provided accessibility tables (`ax.elements`): store, rows, #N resolution.

Offline: no AX API, no OS input. The client table is the only element source in
these tests; the local `opendive.ax` reader is patched to fail if touched.
"""

from __future__ import annotations

import io
from collections.abc import AsyncIterator
from typing import Any

import pytest
from opendive import _core, ax
from opendive.brain import loop
from opendive.brain.loop import run_task
from opendive.capture import Frame
from opendive.elstore import ElementStore, row_of, table_from_result, table_rows
from opendive.providers.base import Message
from opendive.providers.fake import FakeProvider
from PIL import Image

W, H = 128, 96

FIELD: dict[str, Any] = dict(
    n=1, role="AXTextField", placeholder="Search", id="search-field", x=4, y=10, w=80, h=16
)
SEARCH: dict[str, Any] = dict(
    n=2, role="AXButton", title="Search", id="search-button", x=90, y=10, w=30, h=16
)
SEND: dict[str, Any] = dict(
    n=3, role="AXButton", title="Send", id="send-button", x=4, y=60, w=30, h=16
)
CHECK: dict[str, Any] = dict(
    n=4,
    role="AXCheckBox",
    label="Remember me",
    value="1",
    enabled=False,
    help="Keep me signed in",
    x=4,
    y=34,
    w=20,
    h=10,
    layer="sheet",
)


def payload(
    *els: dict[str, Any],
    table_id: str = "t1",
    seq: int = 17,
    size: tuple[int, int] = (W, H),
    **extra: Any,
) -> dict[str, Any]:
    return {
        "table": table_id,
        "frame_seq": seq,
        "frame": [size[0], size[1]],
        "elements": [dict(e) for e in els],
        **extra,
    }


def _frame(width: int = W, height: int = H) -> Frame:
    image = Image.new("RGB", (width, height), (20, 40, 80))
    for x in range(0, width, 10):
        for y in range(0, min(height, 10)):
            image.putpixel((x, y), (200, 100, 50))
    buffer = io.BytesIO()
    image.save(buffer, format="JPEG", quality=90)
    return Frame(jpeg=buffer.getvalue(), width=width, height=height, captured_at=0.0)


class _FixedCapturer:
    def __init__(self, frame: Frame) -> None:
        self.frame = frame

    def grab(self) -> Frame:
        return self.frame

    def close(self) -> None:
        return None


class _Recorder:
    def __init__(self) -> None:
        self.lines: list[str] = []
        self.seen: list[list[Message]] = []

    def emit(self, line: str) -> None:
        self.lines.append(line)


class _WatchingProvider:
    name = "watching"

    def __init__(self, provider: FakeProvider, recorder: _Recorder) -> None:
        self._provider = provider
        self._recorder = recorder

    def stream(self, messages: list[Message], *, max_tokens: int = 600) -> AsyncIterator[str]:
        self._recorder.seen.append(list(messages))
        return self._provider.stream(messages, max_tokens=max_tokens)


def _no_local_ax(monkeypatch: pytest.MonkeyPatch) -> None:
    def broken(*args: Any, **kwargs: Any) -> Any:
        del args, kwargs
        raise AssertionError("the local AX reader must not be used with a client table")

    monkeypatch.setattr(ax, "element_table", broken)
    monkeypatch.setattr(ax, "resolve_element", broken)
    monkeypatch.setattr(ax, "table_text", broken)


# --- store: receive / replace / unchanged / truncated / rows ------------------


def test_store_receive_replace_unchanged_and_rows_lookup() -> None:
    store = ElementStore()
    assert store.rows(W, H) == []
    assert store.row(1, W, H) is None and store.lookup(1, W, H) is None

    store.receive(payload(FIELD, SEARCH))
    assert store.latest is not None and store.latest.table == "t1"
    assert store.received == 1
    rows = store.rows(W, H)
    assert [row.n for row in rows] == [1, 2]
    assert [row.index for row in rows] == [1, 2]
    second = store.row(2, W, H)
    assert second is not None
    assert second.role == "AXButton"
    assert second.title == "Search"
    assert second.id == "search-button"
    assert (second.x, second.y, second.width, second.height) == (90, 10, 30, 16)
    assert (second.w, second.h) == (30, 16)
    assert second.centre() == (105.0, 18.0)
    assert store.lookup(1, W, H) == store.row(1, W, H)
    # Another frame size does not use the table (the rects would be wrong).
    assert store.rows(W, H + 1) == []
    assert store.row(2, W, H + 1) is None

    # A full table replaces the newest one; old element numbers are gone.
    store.receive(payload(SEND, table_id="t2", seq=18))
    assert store.latest is not None and store.latest.table == "t2"
    assert store.received == 2
    assert [row.n for row in store.rows(W, H)] == [3]
    assert store.row(1, W, H) is None
    third = store.row(3, W, H)
    assert third is not None and third.title == "Send"

    # `unchanged` advances frame_seq for the same table and frame only.
    store.receive({"table": "t2", "frame_seq": 25, "frame": [W, H], "unchanged": True})
    assert store.latest is not None and store.latest.frame_seq == 25
    assert store.received == 3
    store.receive({"table": "t2", "frame_seq": 20, "frame": [W, H], "unchanged": True})
    assert store.latest.frame_seq == 25, "frame_seq never goes backwards"
    store.receive({"table": "other", "frame_seq": 99, "frame": [W, H], "unchanged": True})
    assert store.latest.frame_seq == 25, "unchanged for another table is ignored"
    store.receive({"table": "t2", "frame_seq": 99, "frame": [W, H + 1], "unchanged": True})
    assert store.latest.frame_seq == 25, "unchanged for another frame size is ignored"
    assert [row.n for row in store.rows(W, H)] == [3], "unchanged keeps the elements"

    store.clear()
    assert store.latest is None and store.rows(W, H) == []


def test_store_unchanged_without_a_table_is_ignored_and_bad_tables_raise() -> None:
    store = ElementStore()
    store.receive({"table": "t1", "frame_seq": 3, "frame": [W, H], "unchanged": True})
    assert store.latest is None and store.received == 0
    with pytest.raises(ValueError):
        store.receive({"table": "t1", "frame_seq": 3, "frame": [W, H], "elements": "nope"})
    with pytest.raises(ValueError):
        store.receive({"table": "", "frame_seq": 3, "frame": [W, H], "elements": []})
    store.receive(payload(FIELD))
    with pytest.raises(ValueError):
        store.receive(payload(dict(FIELD, x="left")))


def test_store_truncated_flag_and_cap() -> None:
    store = ElementStore()
    store.receive(payload(FIELD, truncated=True))
    assert store.latest is not None and store.latest.truncated is True
    many = [dict(FIELD, n=i) for i in range(1, 200)]
    store.receive(payload(*many))
    assert store.latest is not None
    assert len(store.rows(W, H)) == 150
    assert store.latest.truncated is True


def test_rows_expose_protocol_fields() -> None:
    store = ElementStore()
    store.receive(payload(FIELD, CHECK))
    rows = {row.n: row for row in store.rows(W, H)}
    assert rows[1].title == "Search", "title falls back to the placeholder"
    assert rows[1].placeholder == "Search"
    assert rows[1].enabled is True and rows[1].value == "" and rows[1].layer == ""
    check = rows[4]
    assert check.title == "Remember me" and check.label == "Remember me"
    assert check.value == "1" and check.enabled is False
    assert check.help == "Keep me signed in" and check.layer == "sheet"
    assert table_rows(store.latest) == store.rows(W, H)
    assert row_of(store.latest, 4) == check
    assert row_of(store.latest, 99) is None
    assert row_of(None, 1) is None


def test_table_from_result_numbers_missing_elements_and_uses_its_frame() -> None:
    result = {
        "query_id": "ax_1",
        "app": "com.example.App",
        "elements": [
            {"role": "AXButton", "title": "Send", "x": 10, "y": 10, "w": 20, "h": 10},
            {
                "n": 5,
                "role": "AXTextField",
                "placeholder": "Search",
                "x": 2,
                "y": 2,
                "w": 20,
                "h": 8,
            },
            {"role": "AXButton", "label": "Cancel", "x": 0, "y": 0, "width": 8, "height": 8},
        ],
        "frame": [64, 48],
    }
    table = table_from_result(result)
    assert table is not None
    rows = table_rows(table)
    assert [row.n for row in rows] == [1, 5, 6]
    assert rows[0].title == "Send" and rows[0].width == 20 and rows[0].w == 20
    assert rows[1].title == "Search" and rows[1].placeholder == "Search"
    assert rows[2].title == "Cancel" and rows[2].height == 8 and rows[2].h == 8

    fallback = table_from_result(
        {"elements": [{"n": 2, "role": "AXButton", "title": "Go", "x": 0, "y": 0, "w": 4, "h": 4}]},
        frame=(32, 24),
    )
    assert fallback is not None and fallback.fits(32, 24)
    assert table_from_result({"elements": "nope"}, frame=(32, 24)) is None
    assert table_from_result({"elements": []}) is None, "no frame size at all"
    assert (
        table_from_result(
            {"elements": [{"role": "AXButton", "title": "x", "x": 0, "y": 0, "w": 1, "h": 1}]}
        )
        is None
    )
    assert (
        table_from_result(
            {
                "elements": [
                    {"n": "1", "role": "AXButton", "title": "x", "x": 0, "y": 0, "w": 1, "h": 1}
                ]
            },
            frame=(8, 8),
        )
        is None
    )


# --- the loop's resolve helpers read the client table -------------------------


def test_client_table_resolves_element_helpers_without_local_ax(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _no_local_ax(monkeypatch)
    store = ElementStore()
    store.receive(payload(FIELD, SEARCH, SEND))
    frame = _frame()
    app = "com.example.App"

    assert loop._element_centre(2, frame, app, store) == (105, 18)
    assert loop._element_centre(9, frame, app, store) is None
    assert loop._element_frame(2, frame, app, store) == (90, 10, 30, 16)
    assert loop._element_frame(9, frame, app, store) is None
    row = loop._element_row(2, app, frame=frame, elements_store=store)
    assert row is not None and row.title == "Search"

    click = _core.parse_line("click #2", width=W, height=H).command
    assert click is not None
    resolved = loop._resolve_element_click(click, frame, app=app, elements_store=store)
    assert resolved is not None
    assert resolved[0].line == "click 105 18"
    assert resolved[1] == "Search"

    draw = _core.parse_line('box #2 "Save"', width=W, height=H).command
    assert draw is not None
    resolved_draw = loop._resolve_element_draw(draw, frame, app, store)
    assert resolved_draw is not None and resolved_draw.line == 'box 90 10 30 16 "Save"'

    point = _core.parse_line("point #3", width=W, height=H).command
    assert point is not None
    resolved_point = loop._resolve_element_point(point, frame, app, store)
    assert resolved_point is not None and resolved_point.line == 'label 19 68 "Send"'


def test_loop_helpers_fall_back_to_local_ax_without_a_matching_table(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from opendive import capture

    monkeypatch.setattr(
        ax, "element_table", lambda *a, **k: [ax.Element(1, "AXButton", "Local", 0, 0, 10, 10)]
    )
    monkeypatch.setattr(ax, "resolve_element", lambda *a, **k: (5, 5))
    monkeypatch.setattr(capture, "display_size", lambda: (64, 48))
    store = ElementStore()
    store.receive(payload(FIELD, SEARCH))  # read for 128x96
    frame = _frame(W, H)  # the store's table fits
    other = _frame(64, 48)  # another size: the table must not be used

    assert loop._element_centre(2, frame, None, store) == (105, 18)
    assert loop._element_centre(2, other, None, store) == (5, 5)
    assert loop._element_centre(2, other, None) == (5, 5)
    assert loop._element_frame(1, other, None, store) == (0, 0, 10, 10)
    row = loop._element_row(1, None, frame=other, elements_store=store)
    assert row is not None and row.title == "Local"


# --- the loop itself: prompt table, #N commands, inspect ---------------------


@pytest.mark.asyncio
async def test_run_task_resolves_element_references_from_the_client_table(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _no_local_ax(monkeypatch)
    store = ElementStore()
    store.receive(payload(FIELD, SEARCH, SEND))
    recorder = _Recorder()
    provider = _WatchingProvider(
        FakeProvider(
            "fake:clienttable",
            ['click #2\ntype #1 "hi"\nbox #2 "Save"\npoint #3\n', 'done "ok"\n'],
        ),
        recorder,
    )
    result = await run_task(
        "t",
        provider=provider,
        emit=recorder.emit,
        capturer=_FixedCapturer(_frame()),
        privacy_app="com.example.App",
        elements=True,
        elements_store=store,
    )
    assert result.stop == "done"
    lines = [item.line for item in result.dispatched if item.kind == "command"]
    assert "click 105 18" in lines
    assert 'type "hi"' in lines
    assert "click 44 18" in lines, "type #1 clicks the field's centre"
    assert 'box 90 10 30 16 "Save"' in lines
    assert 'label 19 68 "Send"' in lines
    assert not [item for item in result.dispatched if item.code == "unknown_element"]
    first_prompt = recorder.seen[0][-1].content
    assert "Accessibility elements of the front window" in first_prompt
    assert '#2 button "Search" @105,18' in first_prompt
    assert '#3 button "Send" @19,68' in first_prompt


@pytest.mark.asyncio
async def test_run_task_inspect_chain_uses_the_client_table(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _no_local_ax(monkeypatch)
    store = ElementStore()
    store.receive(payload(FIELD, SEARCH, SEND))
    provider = FakeProvider("fake:clientinspect", ["inspect 90 10 30 16\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        capturer=_FixedCapturer(_frame()),
        privacy_app="com.example.App",
        elements_store=store,
    )
    assert result.stop == "done"
    first = result.dispatched[0]
    assert first.kind == "command" and first.verb == "inspect"
    assert "crop" in first.note
    assert "AX at inspect (90, 10, 120, 26) center: Button 'Search'" in first.note


@pytest.mark.asyncio
async def test_run_task_without_elements_store_keeps_using_local_ax(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from opendive import capture

    monkeypatch.setattr(
        ax,
        "element_table",
        lambda *a, **k: [ax.Element(2, "AXButton", "Local", 30, 20, 80, 30)],
    )
    monkeypatch.setattr(ax, "resolve_element", lambda *a, **k: (70, 35))
    monkeypatch.setattr(ax, "table_text", lambda *a, **k: "#2 AXButton 'Local' @70,35")
    monkeypatch.setattr(capture, "display_size", lambda: (W, H))
    provider = FakeProvider("fake:localax", ["click #2\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        capturer=_FixedCapturer(_frame()),
        elements=True,
    )
    assert result.stop == "done"
    lines = [item.line for item in result.dispatched if item.kind == "command"]
    assert "click 70 35" in lines


@pytest.mark.asyncio
async def test_run_task_unknown_element_in_client_table_is_rejected(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    _no_local_ax(monkeypatch)
    store = ElementStore()
    store.receive(payload(FIELD, SEARCH))
    provider = FakeProvider("fake:missingel", ["click #9\n", 'done "ok"\n'])
    result = await run_task(
        "t",
        provider=provider,
        emit=lambda _: None,
        capturer=_FixedCapturer(_frame()),
        privacy_app="com.example.App",
        elements_store=store,
    )
    first = result.dispatched[0]
    assert first.kind == "rejected"
    assert first.code == "unknown_element"
