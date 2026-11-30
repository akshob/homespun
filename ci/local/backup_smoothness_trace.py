# SPDX-License-Identifier: Apache-2.0
"""LLDB callback for the opt-in local UI harness, not app code."""
from datetime import datetime, timezone

import lldb


def trace(frame, location, _):
    output = lldb.SBCommandReturnObject()
    lldb.debugger.GetCommandInterpreter().HandleCommand("frame variable error", output)
    text = output.GetOutput() or ""
    # Launch/setup can legitimately ask for pairing before there is a binding.
    # Capture the workspace failure, not that unrelated first invocation.
    if "BackupSpaceFailure" not in text:
        return False
    print("SMOOTH QUEUE ERROR " + datetime.now(timezone.utc).isoformat())
    print(text)
    stack = lldb.SBCommandReturnObject()
    lldb.debugger.GetCommandInterpreter().HandleCommand("thread backtrace", stack)
    print(stack.GetOutput() or stack.GetError())
    location.GetBreakpoint().SetEnabled(False)
    return False
