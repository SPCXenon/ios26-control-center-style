#!/usr/bin/env python3
"""Write the Metal source embedded in the renderer to a file, so CI can compile it."""
import pathlib
import sys

src = pathlib.Path(__file__).resolve().parent.parent / "backboardd" / "IOS26CCBackboardd.mm"
body = src.read_text().split('R"MSL(', 1)[1].split(')MSL"', 1)[0]
pathlib.Path(sys.argv[1]).write_text(body)
