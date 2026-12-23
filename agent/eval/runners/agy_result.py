#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""agy PostToolUse hook of the runner `agy`. agy saves an MCP result over its inline limit to a file under its app
data directory and gives the model only the path. This hook puts the content of that file in place of the path
(`overwriteResult`). agy does not send that to a file again, but cuts it after 48 KiB with a note to the model (not
documented; measured on the version in ../agy.version). ../agy-check.sh measures that anew: 46,000 bytes have to arrive
whole and 60,000 have to lose their end; it does not measure the exact figure. The hook reads that one file and no other: the output file of this very step of this very conversation, reached through no symlink.

Each MCP result is one line of LOG, without any content: the step, the characters, the characters of the hook's
`error`, and `delivered`: `inline` (agy says nothing about a file), `restored` (put back whole by this hook), `cut` (put
back, over 48 KiB, so agy gives the start of it only) or `withheld` (not given whole and not put back). `restored` is
what the hook asked agy to do, not what agy did.

usage: agy_result.py LOG   (the hook's JSON on stdin)"""

import json
import os
import re
import stat
import sys

# how agy words a result that it did not give the model whole; the first one is the form of MCP results (seen),
# the second is in the binary of 1.6.3 (not seen)
SAVED = "The output was large and was saved to:"
CUT = "The tool's output was truncated"
LIMIT = 48 * 1024  # bytes of a replaced result that agy gives the model
CONVERSATION = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")


def saved_file(data, brain):
    """The one file this call's pointer may name, or None when the call's own fields do not give one."""
    conversation, step = data.get("conversationId"), data.get("stepIdx")
    if not isinstance(conversation, str) or not CONVERSATION.fullmatch(conversation) or type(step) is not int:
        return None
    return os.path.join(brain, conversation, ".system_generated", "steps", str(step), "output.txt")


def read_saved(path):
    """The text of the regular file `path`; raises when any part of the path is a symlink."""
    if os.path.realpath(path) != path:
        raise OSError("not the real path")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, encoding="utf-8", newline="") as f:  # newline="": the content as it is, \\r\\n too
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise OSError("not a regular file")
        return f.read()


def restore(data, brain):
    """(delivered, text to put in place of the result or None) of the hook's JSON."""
    result, error = data.get("result"), data.get("error")
    if not isinstance(result, str) or not isinstance(error, (str, type(None))):
        return "withheld", None  # not the shape this hook knows
    if error and (SAVED in error or CUT in error):
        return "withheld", None
    if not result.startswith((SAVED, CUT)):
        return "inline", None
    path = saved_file(data, brain)
    # the whole result must be the pointer to that file: a tool result that only quotes such a line reads nothing
    if path is None or result.strip() != f"{SAVED} file://{path}":
        return "withheld", None
    try:
        text = read_saved(path)
        return ("cut" if len(text.encode()) > LIMIT else "restored"), text
    except (OSError, UnicodeError):
        return "withheld", None


def main():
    log, out, line = sys.argv[1], {}, {"step": None, "delivered": "withheld", "chars": None}
    try:
        data = json.load(sys.stdin)
        line["step"] = data.get("stepIdx")
        brain = os.path.join(os.path.expanduser("~"), ".gemini", "antigravity-cli", "brain")
        line["delivered"], text = restore(data, brain)
        if text is not None:
            out = {"overwriteResult": text}
        shown = text if text is not None else data.get("result")
        line["chars"] = len(shown) if isinstance(shown, str) else None
        line["error_chars"] = len(str(data.get("error") or ""))
    except Exception as e:  # the model keeps what agy gave it, and the run shows it
        line = {**line, "delivered": "withheld", "error": type(e).__name__}
        out = {}
    try:
        with open(log, "a", encoding="utf-8") as f:
            f.write(json.dumps(line) + "\n")
    except OSError:
        out = {}
    print(json.dumps(out))


if __name__ == "__main__":
    main()
