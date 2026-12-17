"""Delete a stopped run's files (teardown.sh --purge and --archive). A board or a tools folder
whose location was given in config.json or by a variable is kept: it is meant to outlive the
run or to be shared. A kept board keeps its archive (the rows moved off it), beside it. Everything
else the run made goes, the pin of its locations included."""
import os
import shutil
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import conf  # noqa: E402

R, P = conf.R, conf.paths()
keep_board, keep_tools = conf.explicit("board"), conf.explicit("tools")
board = conf.board_files(P["board"])      # the board's files and its archive's
archive = conf.archive_of(P["board"])


def rm(p):
    if os.path.islink(p) or os.path.isfile(p):
        os.unlink(p)
    elif os.path.isdir(p):
        shutil.rmtree(p, ignore_errors=True)


for p in (P["workspaces"], P["central"], P["records"], R + "/harness/settings", R + "/report.html",
          R + "/harness/__pycache__"):
    rm(p)
if keep_board and conf.inside(P["board"], P["state"]) and os.path.isdir(P["state"]):
    for n in os.listdir(P["state"]):        # the state folder holds the board: delete the rest of it
        if os.path.join(P["state"], n) not in board:
            rm(os.path.join(P["state"], n))
else:
    rm(P["state"])
if keep_board:
    rm(P["board"] + ".lock")
    rm(archive + ".lock")
    if os.path.exists(P["board"]):
        print("kept: the board %s (its location was given, so it outlives the run)" % P["board"])
    if os.path.exists(archive):
        print("kept: the board's archive %s, with the board" % archive)
else:
    for p in board:
        rm(p)
if keep_tools:
    if os.path.islink(R + "/tools"):
        os.unlink(R + "/tools")
    print("kept: the tools folder %s (its location was given, so it may be shared)" % P["tools"])
else:
    rm(P["tools"])
    rm(R + "/tools")
rm(conf.PIN)
print("runtime files deleted")
