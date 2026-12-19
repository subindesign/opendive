"""OpenDive — a voice + screen agent for macOS.

The Rust core (``opendive._core``) owns the command grammar, the safety gate
and the event plan; everything impure lives in Python.
"""

from . import _core

__all__ = ["__version__", "_core"]

__version__ = "0.1.0"
