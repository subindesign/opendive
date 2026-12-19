"""Screenshot pixels → screen points."""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class Mapping:
    """Maps a screenshot pixel (frame space) to a global display point."""

    frame_width: int
    frame_height: int
    screen_width: float = 0.0
    screen_height: float = 0.0
    origin_x: float = 0.0
    origin_y: float = 0.0

    def to_point(self, x: int, y: int) -> tuple[float, float]:
        if self.frame_width <= 0 or self.frame_height <= 0 or self.screen_width <= 0:
            return float(x), float(y)
        px = self.origin_x + (x + 0.5) * self.screen_width / self.frame_width
        py = self.origin_y + (y + 0.5) * self.screen_height / self.frame_height
        return px, py
