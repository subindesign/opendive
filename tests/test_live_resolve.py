"""Vision grounding fallback: the model reads the screenshot, we parse X Y."""

from __future__ import annotations

import pytest
from opendive.live.resolve import ProviderGrounder, parse_point
from opendive.providers.fake import FakeProvider


def test_parse_point_takes_an_in_frame_pair() -> None:
    assert parse_point("123, 45", 1280, 720) == (123, 45)
    assert parse_point("the button is at 500 400", 1280, 720) == (500, 400)
    assert parse_point("none", 1280, 720) is None
    assert parse_point("9999 10", 1280, 720) is None  # outside the frame


@pytest.mark.asyncio
async def test_grounder_asks_with_the_image_and_parses_the_answer() -> None:
    provider = FakeProvider("fake:ground", ["512 256\n"])
    grounder = ProviderGrounder(provider)
    point = await grounder.locate('the "Send" button', b"\xff\xd8jpeg", (1280, 720))
    assert point == (512, 256)


@pytest.mark.asyncio
async def test_grounder_gives_up_when_the_answer_is_not_a_point() -> None:
    grounder = ProviderGrounder(FakeProvider("fake:none", ["no idea\n"]))
    assert await grounder.locate("Send", b"\xff\xd8", (1280, 720)) is None
