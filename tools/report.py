"""Summarize anonymous device events without uploading or retaining reports."""
import re
import sys
from pathlib import Path


def summarize(text):
    events = re.findall(r"^\+([\d.]+)\s+([^\r\n]+)", text, re.M)
    if not events:
        raise ValueError("Expected the timeline from Copy crossfade report")
    lines = []
    start = sample = None
    activated = False
    off = False
    for stamp, event in events:
        if event.startswith("Outgoing in background"):
            if start and not activated:
                lines.append(f"+{start} No activation recorded before next handoff")
            start, activated, off = stamp, False, False
            lines.append(f"+{stamp} Mixer handoff")
        if event.startswith("Off, refresh queue"):
            off = True
        if event.startswith(("Track activation", "Post-fade activation")):
            activated, off = True, False
        if event.startswith(("Track activation", "Post-fade activation", "Sequence finished",
                             "Recover", "Off,", "Snapshot mixer", "Display ", "Handoff refused",
                             "Rejected", "Missed events")) or (off and event.startswith(
                                 ("Armed", "Playable data", "Deferred", "Request next", "No player promoted"))):
            lines.append(f"+{stamp} {event}")
        tag = re.search(r"#\d+", event)
        if event.startswith(("After overlap", "Report snapshot")):
            sample = tag.group() if tag else None
            lines.append(f"+{stamp} {event}")
        if tag and tag.group() == sample and event.startswith(
                ("Queue / index", "Player / transition", "Title watch / label")):
            lines.append(f"  {event}")
    if start and not activated:
        lines.append(f"+{start} No activation recorded after last handoff")
    if off:
        lines.append("No activation recorded since disabling crossfade")
    return "\n".join(lines)


if __name__ == "__main__":
    report = Path(sys.argv[1]).read_text(encoding="utf-8-sig") if sys.argv[1:] else sys.stdin.read()
    print(summarize(report))
