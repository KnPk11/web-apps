#!/usr/bin/env python3
# Reapply the up2k scanner guard after a copyparty upgrade.
# A missing file used to raise out of the lifetime scan, which killed the
# up2k-rescan thread. The next login then set "busy with fs-reload" and,
# with e2d on, only that dead thread could clear it, so every upload got 503.
import pathlib
import sys

TARGET = pathlib.Path(
    "/opt/web-apps-private/copyparty/venv/lib/python3.13/site-packages/copyparty/up2k.py"
)

RELOAD_OLD = """            if not self.have_e2d and not self.reloading:
                self.reloading = True
                Daemon(self._reload_thr)
                return
"""
RELOAD_NEW = """            # Do not wait for up2k-rescan. That thread is the only one that
            # used to finish this when e2d is on, and a crash there left
            # reload_flag set so every upload returned 503.
            if not self.reloading:
                self.reloading = True
                Daemon(self._reload_thr, "up2k-reload")
                return
"""

LIFE_CALL_OLD = """                # important; not deferred by db_act
                timeout = self._check_lifetimes()
"""
LIFE_CALL_NEW = """                # important; not deferred by db_act
                try:
                    timeout = self._check_lifetimes()
                except Exception as ex:
                    self.log("lifetime check failed, scanner continues: %r" % (ex,), 1)
                    timeout = now + 60
"""

RM_OLD = """                    self._handle_rm(LEELOO_DALLAS, "", fvp, [], True, False)
                    nrm += 1
"""
RM_NEW = """                    try:
                        self._handle_rm(LEELOO_DALLAS, "", fvp, [], True, False)
                    except Exception as ex:
                        gone = (
                            "already deleted" in str(ex)
                            or "file not found" in str(ex).lower()
                        )
                        self.log("lifetime skip %r: %r" % (fvp, ex), 1)
                        if not gone:
                            break
                        with self.mutex:
                            cur.execute(
                                "delete from up where rd=? and fn=?",
                                (rd, fn),
                            )
                            cur.connection.commit()
                        continue
                    nrm += 1
"""


def main():
    if not TARGET.is_file():
        print("copyparty up2k.py not found, leaving it unchanged", file=sys.stderr)
        return 0
    text = TARGET.read_text(encoding="utf-8")
    orig = text
    pairs = (
        (RELOAD_OLD, RELOAD_NEW, "reload()"),
        (LIFE_CALL_OLD, LIFE_CALL_NEW, "lifetime call"),
        (RM_OLD, RM_NEW, "missing-file skip"),
    )
    missed = []
    for old, new, name in pairs:
        if new in text:
            continue
        if old not in text:
            missed.append(name)
            continue
        text = text.replace(old, new, 1)
    if missed:
        print(
            "copyparty upgrade changed %s; scanner guard was not reapplied" % ", ".join(missed),
            file=sys.stderr,
        )
    if text != orig:
        TARGET.write_text(text, encoding="utf-8")
        print("patched %s" % TARGET)
    else:
        print("already patched")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
