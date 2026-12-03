#!/usr/bin/env python3
"""Regenerate the ordered build execution files from an unsplit git revision."""

import argparse
from pathlib import Path
import re
import subprocess

SOURCE = Path("sml/build_exec.sml")
OUTPUT = SOURCE.parent / "exec" / SOURCE.name
HEADER = b"structure HolbuildBuildExec =\nstruct\n"
FOOTER = b"end\n"

# Each marker starts a piece. Resolve it in the chosen revision so edits
# elsewhere in the source do not shift the cuts.
CUTS = (
    ("Base", None),
    ("CheckpointStorage", b"fun stage_root_at root input_key ="),
    ("TheoryCache", b"datatype hol_context = HolState of string"),
    ("ProofSetup", b"fun clean_theory_node project plan node ="),
    ("TheoryActions", b"(* The directory `node`'s script runs from in its action's stage,"),
    ("LocalBuild", b"(* The saved HOL state `run --from` starts from, or why there is none."),
    ("Scheduling", b"fun prepare_ahead_child "),
    ("RemoteClient", b"(* Where the proof units are in theory `node`'s script, as read now:"),
    ("WorkerInputs", b"datatype action_failure ="),
    ("WorkerSupport", b"(* The OOM killer's count for this process's cgroup (v2),"),
    ("SharedCheckpoints", b"(* A blob a shared entry names that the remote cache no longer holds."),
    ("WorkerRun", b'(* Early cutoff for an action (DESIGN.md, "Early cutoff on remote'),
    ("WorkerModules", b"(* The theory part `<theory>-<.dat SHA-1>.pmo` of a module file name:"),
    ("WorkerAction", b"(* Runs one ActionSpec, writes its result record and returns the exit code."),
)


def default_ranges(lines):
    starts = [3]
    for name, marker in CUTS[1:]:
        matches = [number for number, line in enumerate(lines, 1) if line.startswith(marker)]
        if len(matches) != 1:
            raise ValueError(f"{name} needs one cut marker, found {len(matches)}")
        starts.append(matches[0])
    ends = [start - 1 for start in starts[1:]] + [len(lines) - 1]
    return [(name, start, end) for (name, _), start, end in zip(CUTS, starts, ends)]


def explicit_range(value):
    match = re.fullmatch(r"([A-Z][A-Za-z0-9]*):([0-9]+)-([0-9]+)", value)
    if not match:
        raise argparse.ArgumentTypeError("expected Name:START-END")
    name, start, end = match.groups()
    return name, int(start), int(end)


def generate(lines, ranges):
    structures = []
    pieces = {}
    next_line = 3
    for name, start, end in ranges:
        if start != next_line or not start <= end < len(lines):
            raise ValueError(f"{name} must start at line {next_line} and stay inside the body")
        next_line = end + 1
        suffix = re.sub(r"(?<!^)(?=[A-Z])", "_", name).lower()
        path = OUTPUT.with_stem(f"{OUTPUT.stem}_{suffix}")
        if path in pieces:
            raise ValueError(f"duplicate piece {name}")
        structure = f"HolbuildBuildExec{name}"
        prefix = f"structure {structure} =\nstruct\n"
        footer = FOOTER
        if structures:
            prefix += "local\n  open " + "\n       ".join(structures) + "\nin\n"
            footer += FOOTER
        pieces[path] = prefix.encode() + b"".join(lines[start - 1 : end]) + footer
        structures.append(structure)
    if next_line != len(lines):
        raise ValueError("the cut list must cover the whole structure body")
    facade = HEADER + ("  open " + "\n       ".join(structures) + "\n").encode() + FOOTER
    return pieces, facade


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True, help="unsplit source revision")
    parser.add_argument("ranges", nargs="*", type=explicit_range,
                        help="optional inclusive Name:START-END cuts, in source order")
    args = parser.parse_args()
    source = subprocess.check_output(["git", "show", f"{args.base}:{SOURCE}"])
    if not source.startswith(HEADER) or not source.endswith(FOOTER):
        parser.error(f"{args.base}:{SOURCE} is not the unsplit structure")
    lines = source.splitlines(keepends=True)
    try:
        pieces, facade = generate(lines, args.ranges or default_ranges(lines))
    except ValueError as error:
        parser.error(str(error))
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    for path, content in {**pieces, OUTPUT: facade}.items():
        path.write_bytes(content)
        print(f'use "{path}";')


if __name__ == "__main__":
    main()
