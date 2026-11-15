#!/usr/bin/env python3
"""Keep hook permission lookup from raising KeyError.

Copyparty fills its per-user permission map only for local accounts. The
public and private IdP names are missing from that map until the first
reload, and the lifetime scanner deletes as a reserved user that is never
listed. A before-delete hook asks for those permissions before the script
runs. A KeyError there is HTTP 500, and the file stays.

Run again after upgrading copyparty. Pass the installed authsrv.py path
if it differs from the default venv path.
"""
import pathlib
import sys

DEFAULT = (
    "/opt/web-apps-private/copyparty/venv/lib/python3.13/site-packages/copyparty/authsrv.py"
)
NEEDLE = "        return vn.uaxs[uname]\n"
REPL = (
    "        # Missing names (IdP users before reload, lifetime scanner)\n"
    "        # must not raise. Hooks only use this for the permission text.\n"
    "        got = vn.uaxs.get(uname)\n"
    "        if got is None:\n"
    "            return (False,) * 9\n"
    "        return got\n"
)


def main():
    path = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else DEFAULT)
    text = path.read_text()
    if "got = vn.uaxs.get(uname)" in text:
        print("already patched", path)
        return
    if text.count(NEEDLE) != 1:
        sys.exit(
            "expected one unpatched return in %s, found %d"
            % (path, text.count(NEEDLE))
        )
    path.write_text(text.replace(NEEDLE, REPL, 1))
    print("patched", path)


if __name__ == "__main__":
    main()
