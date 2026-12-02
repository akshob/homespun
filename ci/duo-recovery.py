#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Select only stuck-only Duo failures for one boundary reboot, preserving other failures."""
import json
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
from urllib.parse import urlparse


STUCK = "Duo simulator stuck:"


def select_failures(bundle):
    database = Path(bundle) / "database.sqlite3"
    if not database.is_file():
        subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(bundle)],
                       stdout=subprocess.DEVNULL, check=True, timeout=120)
        if not database.is_file():
            raise RuntimeError("xcresulttool did not create the result database")
    with sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True) as db:
        cases = db.execute("SELECT rowid, identifierURL FROM TestCases").fetchall()
        selected, other = [], []
        for case, url in cases:
            results = [row[0] for row in db.execute(
                "SELECT result FROM TestCaseResultsByDestinationAndConfiguration WHERE testCase_fk = ?", (case,))]
            if "Failure" not in results:
                continue
            messages = [row[0] or "" for row in db.execute(
                """SELECT i.compactDescription FROM TestIssues i
                   JOIN TestCaseRuns r ON r.rowid = i.testCaseRun_fk WHERE r.testCase_fk = ?""", (case,))]
            path = urlparse(url or "").path.strip("/").split("/")
            selector = "/".join(path[-3:])
            if len(path) < 3 or not re.fullmatch(r"[A-Za-z0-9_/]+", selector):
                raise ValueError(f"invalid failed test identity: {url}")
            (selected if messages and all(STUCK in message for message in messages) else other).append(selector)
        # Unattributed runner/suite failures cannot be erased by rerunning individual tests.
        unattributed = db.execute(
            "SELECT count(*) FROM TestIssues WHERE testCaseRun_fk IS NULL").fetchone()[0]
        return {"tests": sorted(set(selected)), "other_failures": bool(other or unattributed)}


def diagnose(simulator, destination, duoctl):
    prefix = Path(destination)
    commands = {
        "state": [duoctl, "-d", simulator, "state"],
        "system": ["xcrun", "simctl", "spawn", simulator, "log", "show", "--last", "5m", "--predicate",
                   'process IN {"SpringBoard","backboardd","locationd"} OR subsystem CONTAINS "CoreMotion"'],
        "top": ["top", "-l", "1", "-n", "10"],
    }
    for name, command in commands.items():
        with prefix.with_name(prefix.name + "-" + name + ".log").open("w") as log:
            try:
                subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, timeout=30, check=False)
            except (OSError, subprocess.TimeoutExpired) as error:
                log.write(str(error))
    crashes = Path.home() / "Library/Developer/CoreSimulator/Devices" / simulator / "data/Library/Logs/CrashReporter"
    if crashes.is_dir():
        shutil.copytree(crashes, prefix.with_name(prefix.name + "-crashes"), dirs_exist_ok=True)


if __name__ == "__main__":
    if sys.argv[1] == "select":
        print(json.dumps(select_failures(sys.argv[2])))
    elif sys.argv[1] == "diagnose":
        diagnose(*sys.argv[2:])
