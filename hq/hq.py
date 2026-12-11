"""hq.py — Lysten HQ command line (LYS-805). Run it through bin/hq.sh.

    hq.sh open [--adopt]   create what is missing of the HQ layout (idempotent)
    hq.sh monitor [--once] the live fleet monitor (keys: go to worker, r, q)
    hq.sh pick             one read, choose a worker, focus its session
    hq.sh goto <task>      focus the existing session of client/slug
    hq.sh home             show the HQ session in the Rex app
    hq.sh status [--json]  one read-only snapshot (the adapter's output)
    hq.sh doctor           read-only check of what HQ depends on

HQ is a presentation and navigation layer. It never dispatches, prompts,
retries, kills, takes over, merges or approves, and it writes nothing to the
ledger. Exit codes: 0 ok, 1 failed, 2 usage, 3 unsupported for that backend.
"""

import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import hq_rex      # noqa: E402
import hq_status   # noqa: E402
import hq_view     # noqa: E402

USAGE = "usage: hq.sh open [--adopt] | monitor [--once] | pick | goto <client/slug> | home | status [--json] | doctor"


def cmd_status(args):
    snap = hq_status.snapshot()
    if args == ["--json"]:
        json.dump(snap, sys.stdout, indent=1, sort_keys=True)
        sys.stdout.write("\n")
    elif not args:
        lines, _ = hq_view.render(snap, hq_view.term_size()[0], sys.stdout.isatty() and not os.environ.get("NO_COLOR"), keys=False)
        sys.stdout.write("\n".join(lines) + "\n")
    else:
        return usage()
    return 0 if snap["ledger_ok"] else 1


def cmd_goto(args):
    if len(args) != 1 or not hq_status.TASK_RE.fullmatch(args[0]):
        return usage()
    rows, _, err, _ = hq_status.read_ledger_list(hq_status.kit_root())
    hit = [r for r in rows if r["task"] == args[0]]
    if not hit:
        sys.stderr.write("error: %s is not an open task in the ledger%s. Nothing was started.\n"
                         % (args[0], " (%s)" % err if err else ""))
        return 1
    print(hq_rex.goto_worker(hit[0]["handle"], hit[0]["task"]))
    return 0


def cmd_doctor(args):
    if args:
        return usage()
    kit = hq_status.kit_root()
    bad = 0

    def report(ok, text):
        print("%s %s" % ("ok:  " if ok else "FAIL:", text))
        return 0 if ok else 1

    for rel in ("bin/fleet-task.sh", "bin/fleet-ctl.sh"):
        p = os.path.join(kit, rel)
        bad += report(os.path.isfile(p) and os.access(p, os.X_OK), "%s is present and executable" % rel)
    rows, _, err, ledger_ok = hq_status.read_ledger_list(kit)
    bad += report(ledger_ok, "ledger list reads (%d open task(s))%s" % (len(rows), ": " + err if err else ""))
    try:
        rex = hq_rex.Rex()
        who = rex.whoami()
        report(True, "rex CLI %s answers; server build %s, API revision %s"
               % (rex.bin, hq_status.clean(who.get("rex_version"), 40), hq_status.clean(who.get("api_revision"), 8)))
        apps = rex.app_clients()
        report(True, "%d Rex app client(s) connected%s" % (len(apps), ": " + ", ".join(a["label"] for a in apps) if apps else
                                                            " (goto/home can only set server-side focus)"))
        found = hq_rex.find_hq(rex)
        bad += report(len(found) <= 1, "HQ sessions on this server: %d" % len(found))
    except hq_rex.RexError as e:
        bad += report(False, "rex: %s" % e)
    return 1 if bad else 0


def usage():
    sys.stderr.write(USAGE + "\n")
    return 2


def main(argv):
    if not argv:
        return usage()
    cmd, args = argv[0], argv[1:]
    try:
        if cmd == "status":
            return cmd_status(args)
        if cmd == "monitor" and args in ([], ["--once"]):
            return hq_view.monitor(once=bool(args))
        if cmd == "pick" and not args:
            return hq_view.pick()
        if cmd == "goto":
            return cmd_goto(args)
        if cmd == "home" and not args:
            print(hq_rex.go_home())
            return 0
        if cmd == "open" and args in ([], ["--adopt"]):
            for line in hq_rex.open_hq(hq_status.kit_root(), adopt=bool(args)):
                print(line)
            return 0
        if cmd == "doctor":
            return cmd_doctor(args)
    except hq_rex.RexError as e:
        sys.stderr.write("error: %s\n" % e)
        return e.code
    return usage()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
