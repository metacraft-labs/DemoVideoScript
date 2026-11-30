"""Trace the child of a process that is about to become an orphan.

What rr leaves when it moves a replay on: it kills the process it was
replaying in (an earlier checkpoint, already reparented to the subreaper and
no longer traced once it dies) and goes on in that process's fork, which it
traces. Here an intermediate starts, in a new session of its own, a parent
(`bash`, untraced) whose child is `sleep 600`. This process seizes the child
with PTRACE_SEIZE while the intermediate still makes it a descendant (the
Yama ptrace scope), writes the parent's pid to argv[1] and the child's to
argv[2], lets the intermediate exit, and stays the child's tracer until the
child ends.
"""
import ctypes
import os
import sys

PTRACE_SEIZE = 0x4206
WALL = 0x40000000

libc = ctypes.CDLL(None, use_errno=True)
parent_file, child_file = sys.argv[1], sys.argv[2]
report_r, report_w = os.pipe()
go_r, go_w = os.pipe()
intermediate = os.fork()
if intermediate == 0:
    os.close(report_r)
    os.close(go_w)
    parent = os.fork()
    if parent == 0:
        os.setsid()
        child = os.fork()
        if child == 0:
            os.execvp("sleep", ["sleep", "600"])
        os.write(report_w, f"{os.getpid()} {child}\n".encode())
        # The parent stays, untraced, until it is stopped.
        os.execvp("sleep", ["sleep", "600"])
    os.read(go_r, 1)
    os._exit(0)
os.close(report_w)
os.close(go_r)
parent, child = (int(x) for x in os.read(report_r, 64).decode().split())
if libc.ptrace(PTRACE_SEIZE, child, None, None) != 0:
    sys.exit(f"trace_orphan_child: PTRACE_SEIZE {child} failed: errno {ctypes.get_errno()}")
with open(parent_file, "w") as f:
    f.write(f"{parent}\n")
with open(child_file, "w") as f:
    f.write(f"{child}\n")
os.write(go_w, b"x")
os.waitpid(intermediate, 0)
while True:
    try:
        _, status = os.waitpid(child, WALL)
    except ChildProcessError:
        break
    if os.WIFEXITED(status) or os.WIFSIGNALED(status):
        break
    sig = os.WSTOPSIG(status) if os.WIFSTOPPED(status) else 0
    libc.ptrace(7, child, None, sig)  # PTRACE_CONT
