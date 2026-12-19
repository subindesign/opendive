"""M0 smoke tests: the package imports and the Rust extension answers."""

import importlib.metadata

import opendive
from opendive import _core


def test_core_extension_answers() -> None:
    assert _core.core_version() == opendive.__version__


def test_distribution_version_matches() -> None:
    assert importlib.metadata.version("opendive") == opendive.__version__
