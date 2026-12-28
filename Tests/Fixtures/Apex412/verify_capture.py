"""Verify the checked-in replay projection against the four local 4.12 sources."""
import argparse
from collections import Counter, defaultdict
from datetime import datetime
import hashlib
import json
import os
import re
from pathlib import Path


def check_fields(kept, original, label):
    if isinstance(kept, dict):
        for key, value in kept.items():
            if key not in original:
                raise ValueError(f"{label}.{key} missing in source")
            check_fields(value, original[key], f"{label}.{key}")
    elif kept != original:
        raise ValueError(f"{label} differs from source")



def chronological_projection(journal, lines):
    # Preserve subsecond command markers and historical/bench identity distinctions.
    # Only identities are aliased. The UUID map is ephemeral and cannot be exported.
    aliases = {op["id"].lower(): f"op-{n}" for n, op in enumerate(journal["operations"])}
    aliases[journal["deviceID"].lower()] = "replay"
    uuid = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", re.I)
    def replace(match):
        key = match.group().lower()
        if key not in aliases:
            aliases[key] = f"archived-id-{len(aliases)}"
        return aliases[key]
    archive = json.loads(uuid.sub(replace, json.dumps(journal, ensure_ascii=False)))
    for op in archive["operations"]:
        # Host boot-time fingerprint, unused by the driver.
        op.pop("latestPossibleStartUptime", None)
        op.pop("latestPossibleStartBootSession", None)
    projected = []
    for line, raw in enumerate(lines, 1):
        row = json.loads(raw)
        if "operationID" in row:
            key = row["operationID"].lower()
            if key not in aliases or not aliases[key].startswith("op-"):
                raise ValueError(f"Unknown journal operation at line {line}")
            row["operationID"] = aliases[key]
        projected.append(row)
    return archive, projected


def check_chronology(archive, rows):
    phases = defaultdict(list)
    terminal = {row["rawClockKey"]: row for row in archive["tempBasals"]}
    operations = {op["id"]: op for op in archive["operations"]}
    observed = Counter()
    previous = None
    for line, row in enumerate(rows, 1):
        instant = datetime.fromisoformat(row["at"].replace("Z", "+00:00"))
        if previous is not None and instant < previous:
            raise ValueError(f"Arrival order regressed at line {line}")
        previous = instant
        event = row["event"]
        if "operationID" in row:
            op = operations[row["operationID"]]
            if op["kind"] != row["kind"]:
                raise ValueError(f"Command kind changed at line {line}")
            phases[op["id"]].append((event, row["phase"]))
        elif event == "temp-basal-readback":
            b = row["readback"]
            if "completed" in b and (11 in b["completed"]) != b["finishedRead"]:
                raise ValueError(f"Finished register disposition differs at line {line}")
            if "actualStart" in b:
                t = terminal[b["actualStart"]]
                if not (b["finishedRead"] and b["deliveredSteps"] == t["deliveredSteps"]
                        and b["durationMinutes"] * 60 == t["plannedDuration"]
                        and {1: "completed", 3: "cancelled"}[b["result"]] == t["finality"]):
                    raise ValueError(f"Terminal register differs from journal at line {line}")
                observed[t["rawClockKey"]] += 1
        elif event not in {"started", "read-finished", "read-failed", "read-partial"}:
            raise ValueError(f"Unknown event at line {line}")
    outcomes = Counter(row["event"] for row in rows if row["event"].startswith("read-"))
    missing = Counter(row["event"] for row in rows if row["event"] in {"read-failed", "read-partial"} and "readback" not in row)
    if outcomes != {"read-finished": 523, "read-failed": 629, "read-partial": 44} or missing != {"read-failed": 45, "read-partial": 1}:
        raise ValueError("Incomplete transport outcome sequence")
    for id_, progression in phases.items():
        op = operations[id_]
        expected = [("command-prepared", "prepared")]
        if op.get("sentAt") is None:
            expected.append(("command-failed", "notSent"))
        else:
            expected += [("transmission-started", "transmissionStarted"), ("write-completed", "transmissionStarted")]
            expected.append(("command-failed", "uncertain") if id_ == "op-22" else ("command-finished", "confirmed"))
        if progression != expected:
            raise ValueError(f"Lifecycle differs for {id_}")
    if list(phases) != [op["id"] for op in archive["operations"][22:]] or sorted(observed.values()) != [29, 48, 102, 176]:
        raise ValueError("Incomplete command or terminal coverage")


def materialize(handoff, output):
    fixture = json.loads(Path(__file__).with_name("trio-28.json").read_bytes())
    journal = handoff / "trio-28-apex-journal.json"
    timeline = handoff / "trio-28-apex-readbacks.jsonl"
    for source in (journal, timeline):
        if hashlib.sha256(source.read_bytes()).hexdigest() != fixture["sourceSHA256"][source.name]:
            raise ValueError(f"Different source file {source.name}")
    original = json.loads(journal.read_bytes())
    lines = timeline.read_bytes().splitlines()
    archive, projected = chronological_projection(original, lines)
    check_chronology(archive, projected)
    if output is not None:
        os.umask(0o077)
        output.mkdir(mode=0o700, parents=True, exist_ok=True)
        output.chmod(0o700)
        (output / "archive.json").write_text(json.dumps(archive, ensure_ascii=False))
        with (output / "timeline.jsonl").open("w") as stream:
            for row in projected:
                stream.write(json.dumps(row, separators=(",", ":"), ensure_ascii=False) + "\n")
    print(f"Verified {len(projected)} ordered rows, 17 command lifecycles, 355 terminal observations and the journal "
          f"({len(archive['operations'])} operations, {len(archive['events'])} events).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("handoff", type=Path)
    parser.add_argument("open_switch_journal", type=Path, nargs="?")
    parser.add_argument("before_journal", type=Path, nargs="?")
    parser.add_argument("--project-into", type=Path, help="Local scratch directory for the two-source XCTest replay")
    parser.add_argument("--verify-projected", type=Path, help="Verify the checked-in sanitized projected archive and timeline")
    args = parser.parse_args()
    if args.verify_projected:
        fixture = json.loads(Path(__file__).with_name("trio-28.json").read_bytes())
        archive = json.loads((args.verify_projected / "archive.json").read_bytes())
        rows = [json.loads(line) for line in (args.verify_projected / "timeline.jsonl").read_bytes().splitlines()]
        check_chronology(archive, rows)
        for name, key, group in [("operations", "historyKey", archive["operations"]),
                                 ("history", "rawClockKey", archive["tempBasals"]),
                                 ("boluses", "rawClockKey", archive["boluses"])]:
            for index, row in enumerate(fixture[name]):
                matches = [item for item in group if item.get(key) == row[key]]
                if len(matches) != 1:
                    raise ValueError(f"{name}[{index}] has {len(matches)} matches")
                check_fields(row, matches[0], f"{name}[{index}]")
        for row in fixture["readbacks"]:
            line = row["sourceLine"]
            check_fields({k: v for k, v in row.items() if k != "sourceLine"},
                         rows[line - 1], f"readbacks line {line}")
        print(f"Verified sanitized projection: {len(rows)} rows, {len(archive['operations'])} ops, {len(archive['events'])} events.")
        return
    materialize(args.handoff, args.project_into)
    if args.project_into and not args.open_switch_journal and not args.before_journal:
        return
    if not args.open_switch_journal or not args.before_journal:
        parser.error("Provide both supplementary counter journals, or --project-into for the two-source timeline")
    fixture = json.loads(Path(__file__).with_name("trio-28.json").read_bytes())
    journal = args.handoff / "trio-28-apex-journal.json"
    readbacks = args.handoff / "trio-28-apex-readbacks.jsonl"
    for source in [journal, readbacks, args.open_switch_journal, args.before_journal]:
        if hashlib.sha256(source.read_bytes()).hexdigest() != fixture["sourceSHA256"][source.name]:
            raise ValueError(f"Different source file {source.name}")
    original = json.loads(journal.read_bytes())
    for name, key, rows in [("operations", "historyKey", original["operations"]),
                            ("history", "rawClockKey", original["tempBasals"]),
                            ("boluses", "rawClockKey", original["boluses"])]:
        for index, row in enumerate(fixture[name]):
            matches = [item for item in rows if item.get(key) == row[key]]
            if len(matches) != 1:
                raise ValueError(f"{name}[{index}] has {len(matches)} matches")
            check_fields(row, matches[0], f"{name}[{index}]")
    lines = readbacks.read_bytes().splitlines()
    for row in fixture["readbacks"]:
        line = row["sourceLine"]
        check_fields({k: v for k, v in row.items() if k != "sourceLine"},
                     json.loads(lines[line - 1]), f"readbacks line {line}")
    anchors = [json.loads(source.read_bytes())["dailyCounterAnchor"]
               for source in (args.open_switch_journal, args.before_journal, journal)]
    check_fields(fixture["counterAnchors"], anchors, "counter anchors")
    print("Matched 4 SHA-256 digests, 12 readbacks, 3 commands, 3 temp basals, 7 boluses and 3 counter anchors.")


if __name__ == "__main__":
    main()
