"""Scoped browser automation."""

from .hub import BrowserHub, ChromeBackend
from .isolated import PlaywrightBackend

__all__ = ["BrowserHub", "ChromeBackend", "PlaywrightBackend"]
