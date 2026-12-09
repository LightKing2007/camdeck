"""Module entrypoint for `python -m camdeck`."""

from __future__ import annotations

from camdeck.cli import main

if __name__ == "__main__":
    raise SystemExit(main())
