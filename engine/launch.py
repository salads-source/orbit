"""Local checkout entry point for python -I, independent of editable .pth handling."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "src"))

from orbit.main import main  # noqa: E402

if __name__ == "__main__":
    main()
