#!/usr/bin/env python3
"""Times the Swift and the Blood version on copies of the same mail, without windows or network.

Usage: bench/run.py [DIRECTORY] [QUERY|QUERY…]

DIRECTORY holds accounts.json and mail.sqlite, by default those of the Swift app. It is only read:
both sides work on copies in a temporary directory, which is removed afterwards.
"""
import collections
import os
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCE = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/Library/Application Support/Poscar")
QUERIES = sys.argv[2] if len(sys.argv) > 2 else "a|re|mail|github|invoice|ponuda|hvala|meeting 2026|from:ana|to:info račun"
BLOOD = shutil.which("blood") or os.path.expanduser("~/.blood/bin/blood")
ROUNDS = 3
STARTS = 15
TITLES = [
    ("start", "Start: read the inbox and counts"), ("list", "Switch mailbox"), ("counts", "Count unread"), ("search", "Search"),
    ("open", "Prepare a conversation"), ("star", "Star or unstar"), ("index", "Read all metadata again (Blood only)"),
]


def main():
    with tempfile.TemporaryDirectory(prefix="poscar-race-") as work:
        os.chmod(work, 0o700)
        sides = build(work)
        times = {side: collections.defaultdict(list) for side in sides}
        answers = {side: [] for side in sides}
        for number in range(ROUNDS):
            # Whoever goes second would profit from a warmer Mac, so they take turns.
            for side in list(sides)[:: 1 if number % 2 == 0 else -1]:
                directory = copy_mail(os.path.join(work, side))
                for _ in range(STARTS + 1):
                    collect(sides[side](directory, None), times[side], [])
                times[side]["start"].pop(-STARTS - 1)  # The first one after copying reads from the disk.
                collect(sides[side](directory, QUERIES), times[side], answers[side] if number == 0 else [])
        report(times)
        differences = [(a, b) for a, b in zip(answers["Swift"], answers["Blood"]) if a != b]
        print(f"\nAnswers compared: {len(answers['Swift'])}, different: {len(differences)} {differences[:8]}")


def build(work):
    subprocess.run(["swift", "build", "-c", "release", "--package-path", f"{ROOT}/bench", "-q"], check=True)
    swift = subprocess.run(["swift", "build", "-c", "release", "--package-path", f"{ROOT}/bench", "--show-bin-path"], check=True, capture_output=True, text=True).stdout.strip() + "/Race"
    blood = f"{work}/race-blood"
    subprocess.run([BLOOD, "build", "poscar.racing.main", "-o", blood], cwd=f"{ROOT}/blood", check=True, stdout=subprocess.DEVNULL)
    return {
        "Swift": lambda directory, queries: [swift, "start" if queries is None else "all", directory, queries or ""],
        "Blood": lambda directory, queries: [blood, directory] + ([queries] if queries else []),
    }


def copy_mail(directory):
    shutil.rmtree(directory, ignore_errors=True)
    os.makedirs(directory, mode=0o700)
    shutil.copy(f"{SOURCE}/accounts.json", directory)
    source = sqlite3.connect(f"file:{SOURCE}/mail.sqlite?mode=ro", uri=True)
    target = sqlite3.connect(f"{directory}/mail.sqlite")
    source.backup(target)
    source.close()
    target.close()
    return directory


def collect(command, times, answers):
    for line in subprocess.run(command, check=True, capture_output=True, text=True).stdout.splitlines():
        name, value = line.split("\t")
        if name.startswith("="):
            answers.append((name[1:], int(value)))
        else:
            times[name].append(float(value) / 1000)


def report(times):
    print(f"{'milliseconds':40}{'Swift median':>13}{'p95':>9}{'Blood median':>14}{'p95':>9}{'Blood is':>14}")
    for name, title in TITLES:
        cells = [summary(times[side][name]) for side in ("Swift", "Blood")]
        shown = "".join(f"{c[0]:>{w}.3f}{c[1]:>9.3f}" if c else f"{'–':>{w}}{'–':>9}" for c, w in zip(cells, (13, 14)))
        ratio = f"{cells[0][0] / cells[1][0]:.1f}x faster" if all(cells) else ""
        print(f"{title:40}{shown}{ratio:>14}   n={len(times['Blood'][name])}")


def summary(values):
    return (statistics.median(values), statistics.quantiles(values, n=20)[-1]) if values else None


main()
