"""Keep the installer time series and its self-contained README chart together."""
import argparse
import csv
from datetime import datetime, timedelta, timezone
import json
from math import ceil, floor, log10
from pathlib import Path
import subprocess

from scripts.installer_downloads import count


UTC = timezone.utc
LOCAL = timezone(timedelta(hours=8))
COLUMNS = ("timestamp_utc", "total")
# Verified snapshot of the same four public installers before scheduled tracking.
FIRST = (datetime(2026, 12, 18, 6, 41, 31, tzinfo=UTC), 60)


def observe(points, when, total):
    """Keep changes and one observation on each otherwise flat calendar day."""
    count(total)
    if when.tzinfo is None:
        raise ValueError("Missing time zone")
    if points:
        last, previous = points[-1]
        if when < last or total < previous:
            raise ValueError("Installer history must move forward")
        if total == previous and when.astimezone(LOCAL).date() == last.astimezone(LOCAL).date():
            return
        if when == last:
            points.pop()
    points.append((when, total))


def history(path, backfill):
    points = []
    if path.exists():
        with path.open(encoding="utf-8", newline="") as source:
            rows = csv.reader(source)
            if next(rows, None) != list(COLUMNS):
                raise ValueError("Invalid history header")
            for stamp, total in rows:
                observe(points, datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC), int(total))
        if not points or points[0] != FIRST:
            raise ValueError("Missing initial observation")
    else:
        points.append(FIRST)
        if backfill:
            revisions = subprocess.check_output(
                ["git", "log", "--reverse", "--format=%ct %H", backfill, "--", "downloads.json"],
                text=True,
            )
            for line in revisions.splitlines():
                stamp, revision = line.split()
                raw = subprocess.check_output(["git", "show", revision + ":downloads.json"])
                observe(points, datetime.fromtimestamp(int(stamp), UTC), json.loads(raw)["total"])
    return points


def render(points):
    """Use elapsed time on the x-axis. Do not extrapolate before the first sample."""
    start, low = points[0]
    end, high = points[-1]
    duration = (end - start).total_seconds()
    first = start.astimezone(LOCAL)
    last = end.astimezone(LOCAL)
    span = max(high - low, 4)
    unit = 10 ** max(0, floor(log10(span / 4)))
    step = next(k * unit for k in (1, 2, 5, 10) if k * unit >= span / 4)
    bottom = max(0, floor((low - .08 * span) / step) * step)
    top = ceil((high + .08 * span) / step) * step

    def y(n):
        return 245 - (n - bottom) / (top - bottom) * 154

    title = f"ESPA · GitHub installer downloads · {high:,} total"
    description = (f"{low:,} on {first:%Y-%m-%d %H:%M} to {high:,} on "
                   f"{last:%Y-%m-%d %H:%M} (UTC+8).")
    svg = [f"""<svg xmlns="http://www.w3.org/2000/svg" width="860" height="304" viewBox="0 0 860 304" role="img" aria-labelledby="title desc">
<title id="title">{title}</title>
<desc id="desc">{description}</desc>
<style>
svg {{ font-family:system-ui,sans-serif; font-variant-numeric:tabular-nums }}
text {{ fill:#182839; font-size:15px }}
.panel {{ fill:#f8fafc; stroke:#d5dfe8 }}
.note {{ fill:#516679 }}
.grid {{ stroke:#dce5ec }}
.line {{ stroke:#087c80 }}
.dot {{ fill:#087c80 }}
@media (prefers-color-scheme:dark) {{
  .panel {{ fill:#101923; stroke:#303f4d }}
  text {{ fill:#eef4fa }}
  .note {{ fill:#aec1d0 }}
  .grid {{ stroke:#293a49 }}
  .line {{ stroke:#56d4c5 }}
  .dot {{ fill:#56d4c5 }}
}}
</style>
<rect class="panel" x="1" y="1" width="858" height="302" rx="14"/>
<text x="25" y="38" style="font-size:22px;font-weight:650">GitHub installer downloads</text>
<text x="25" y="64" class="note">ESPA · Cumulative total · {last:%d %b %Y} · UTC+8</text>
<text x="832" y="56" text-anchor="end" style="font-size:38px;font-weight:650">{high:,}</text>"""]
    left, right = max(66, 24 + len(f"{top:,}") * 10), 823
    for n in range(bottom, top + 1, step):
        svg.append(f'<path class="grid" d="M{left} {y(n):.1f}H{right}"/>')
        svg.append(f'<text x="{left-13}" y="{y(n)+5:.1f}" text-anchor="end" class="note">{n:,}</text>')

    # Keep the first and last reading in each pixel column for long histories.
    coords = []
    for when, n in points:
        x = left + (right - left) * (when - start).total_seconds() / max(duration, 1)
        if len(coords) >= 2 and int(coords[-2][0]) == int(x):
            coords.pop()
        coords.append((x, y(n)))
    line = " ".join(f"{x:.1f},{v:.1f}" for x, v in coords)
    svg.append(f'<polyline class="line" points="{line}" fill="none" stroke-width="3.5" stroke-linejoin="round"/>')
    for idx, (x, v) in enumerate(coords):
        if idx in (0, len(coords) - 1) or len(coords) <= 12:
            svg.append(f'<circle class="dot" cx="{x:.1f}" cy="{v:.1f}" r="5"/>')

    intervals = 4 if duration >= 240 else 1
    if first.date() == last.date():
        pattern = "%H:%M:%S" if duration < 240 else "%H:%M"
    elif duration < 5 * 86400:
        pattern = "%d %b %H:%M"
    else:
        pattern = "%d %b %Y"
    for i in range(intervals + 1 if duration else 1):
        x = left + (right - left) * i / intervals
        stamp = first + (last - first) * (i / intervals)
        anchor = "start" if not i else "end" if i == intervals else "middle"
        svg.append(f'<text x="{x:.1f}" y="279" text-anchor="{anchor}" class="note">{stamp:{pattern}}</text>')
    return "\n".join(svg + ["</svg>", ""])


def write_chart(directory, when, backfill=None):
    total = json.loads((directory / "downloads.json").read_text(encoding="utf-8"))["total"]
    path = directory / "history.csv"
    points = history(path, backfill)
    observe(points, when.replace(microsecond=0), total)
    with path.open("w", encoding="utf-8", newline="") as output:
        writer = csv.writer(output, lineterminator="\n")
        writer.writerow(COLUMNS)
        for time, n in points:
            writer.writerow((time.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"), n))
    (directory / "downloads.svg").write_text(render(points), encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--backfill", help="Import earlier downloads.json commits from this Git ref")
    args = parser.parse_args()
    write_chart(args.directory, datetime.now(UTC), args.backfill)
