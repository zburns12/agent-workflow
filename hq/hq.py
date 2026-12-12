"""hq.py — Lysten HQ command line (LYS-805). Run it through bin/hq.sh.

    hq.sh open [--adopt]   create what is missing of the HQ layout (idempotent)
    hq.sh monitor [--once] the live fleet monitor (keys: go to worker, r, q)
    hq.sh pick             one read, choose a worker, focus its session
    hq.sh goto <task>      focus the existing session of client/slug
                           (pick --json, goto --json --no-app and home --json --no-app
                           serve hq/init.lua's native actions: one JSON line each,
                           the same reads and checks; --no-app leaves the app's
                           session switch to the action that asked)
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

USAGE = "usage: hq.sh open [--adopt] | monitor [--once] | pick [--json] | goto [--json] [--no-app] <client/slug> | home [--open] [--monitor] [--json] [--no-app] | status [--json] | doctor"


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


def emit(kind, obj):
    """One JSON line for hq/init.lua; it starts with {"hq": so a login shell's noise can be skipped."""
    d = {"hq": kind}
    d.update(obj)
    sys.stdout.write(json.dumps(d) + "\n")


def cmd_pick_json():
    snap = hq_status.snapshot()
    emit("pick", {"ok": bool(snap["ledger_ok"]), "error": "" if snap["ledger_ok"] else snap["ledger_error"],
                  "note": snap["ledger_error"] if snap["ledger_ok"] else "",
                  # the palette shows only the title and the items, so a warning (rows cut at the
                  # display limit, lines with an unexpected shape) has to be IN the title
                  "title": hq_view.picker_title(snap) + (" [%s]" % snap["ledger_error"] if snap["ledger_ok"] and snap["ledger_error"] else ""),
                  "items": hq_view.picker_items(snap)})
    return 0 if snap["ledger_ok"] else 1


def cmd_goto(args):
    flags = [a for a in args if a.startswith("--")]
    rest = [a for a in args if not a.startswith("--")]
    as_json, app = "--json" in flags, "--no-app" not in flags
    if set(flags) - {"--json", "--no-app"}:
        return usage()

    def fail(code, msg):
        if as_json:
            emit("goto", {"ok": False, "error": msg})
        else:
            sys.stderr.write("error: %s\n" % msg)
        return code

    if len(rest) != 1:
        return usage()
    if not hq_status.TASK_RE.fullmatch(rest[0]):
        return fail(2, "that is not a task name (client/slug), or its ledger line is unreadable. Nothing was started.") if as_json else usage()
    # From a shell the name was typed, so messages may repeat it. The JSON form serves the
    # native picker, whose list masks restricted slugs: its messages use the same label.
    label = rest[0]
    if as_json:
        fields, _ = hq_status.read_ledger_show(hq_status.kit_root(), rest[0])
        label = hq_status.clean(hq_view.task_label({"task": rest[0], "client": rest[0].split("/")[0],
                                                     "class": fields.get("class", "?")}), 80)
    try:
        row = hq_view.resolve(rest[0], label)
        went = hq_rex.goto_worker(row["handle"], row["task"], app=app, label=label)
    except hq_rex.RexError as e:
        return fail(e.code, str(e))
    if as_json:
        del went["task"]
        emit("goto", dict(went, ok=True))
    else:
        print(hq_rex.describe(went))
    return 0


def cmd_home(args):
    try:
        went = hq_rex.go_home(app="--no-app" not in args, monitor="--monitor" in args,
                              open_kit=hq_status.kit_root() if "--open" in args else None)
    except hq_rex.RexError as e:
        if "--json" not in args:
            raise
        emit("home", {"ok": False, "error": str(e)})
        return e.code
    if "--json" in args:
        emit("home", dict(went, ok=True))
    else:
        print("HQ %s%s: %s" % (went["session_id"], " (opened: it was not open)" if went["opened"] else "", went["how"]))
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
        if cmd == "pick" and args == ["--json"]:
            return cmd_pick_json()
        if cmd == "goto":
            return cmd_goto(args)
        if cmd == "home" and not set(args) - {"--json", "--no-app", "--monitor", "--open"}:
            return cmd_home(args)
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
