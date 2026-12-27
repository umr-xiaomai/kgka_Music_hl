#!/usr/bin/env bash
set -uo pipefail

# Minimal, on-demand coverage collection and baseline report.
# This script is intentionally independent from CI and PR checks.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
LCOV_FILE="$ROOT_DIR/coverage/lcov.info"
RUN_TESTS=0
MIN_TOTAL=""
MIN_CORE=""

print_usage() {
  cat <<'USAGE'
Usage: bash tool/check_coverage.sh [--run] [--lcov <path>] [--min-total <pct>] [--min-core <pct>]

  --run              run `flutter test --no-pub --coverage` before parsing
  --lcov <path>      parse a specific lcov.info instead of coverage/lcov.info
  --min-total <pct>  fail when whole-repository line coverage is below pct
  --min-core <pct>   fail when any tracked core directory is below pct
USAGE
}

is_valid_percentage() {
  python3 - "$1" <<'PY'
import sys
try:
    value = float(sys.argv[1])
except ValueError:
    raise SystemExit(1)
raise SystemExit(0 if 0 <= value <= 100 else 1)
PY
}

while (($# > 0)); do
  case "$1" in
    --run)
      RUN_TESTS=1
      shift
      ;;
    --lcov)
      if (($# < 2)); then
        echo "ERROR --lcov requires a file path" >&2
        print_usage >&2
        exit 2
      fi
      LCOV_FILE="$2"
      shift 2
      ;;
    --min-total)
      if (($# < 2)); then
        echo "ERROR --min-total requires a percentage" >&2
        print_usage >&2
        exit 2
      fi
      MIN_TOTAL="$2"
      if ! is_valid_percentage "$MIN_TOTAL"; then
        echo "ERROR --min-total must be between 0 and 100" >&2
        exit 2
      fi
      shift 2
      ;;
    --min-core)
      if (($# < 2)); then
        echo "ERROR --min-core requires a percentage" >&2
        print_usage >&2
        exit 2
      fi
      MIN_CORE="$2"
      if ! is_valid_percentage "$MIN_CORE"; then
        echo "ERROR --min-core must be between 0 and 100" >&2
        exit 2
      fi
      shift 2
      ;;
    -h|--help)
      print_usage
      exit 0
      ;;
    *)
      echo "ERROR unknown option: $1" >&2
      print_usage >&2
      exit 2
      ;;
  esac
done

if ((RUN_TESTS)); then
  flutter_bin="${FLUTTER_BIN:-flutter}"
  if [[ "$flutter_bin" == */* ]]; then
    if [[ ! -x "$flutter_bin" ]]; then
      echo "ERROR Flutter executable not found at $flutter_bin. Install Flutter or set FLUTTER_BIN to an executable." >&2
      exit 1
    fi
  elif ! command -v "$flutter_bin" >/dev/null 2>&1; then
    echo "ERROR Flutter executable '$flutter_bin' was not found in PATH. Install Flutter or set FLUTTER_BIN to an executable." >&2
    exit 1
  fi
  echo "Running $flutter_bin test --no-pub --coverage"
  if ! (cd -- "$ROOT_DIR" && "$flutter_bin" test --no-pub --coverage); then
    echo "ERROR Flutter coverage run failed" >&2
    exit 1
  fi
fi

if [[ ! -f "$LCOV_FILE" ]]; then
  echo "ERROR coverage report not found: $LCOV_FILE" >&2
  echo "Run with --run or create coverage/lcov.info first." >&2
  exit 1
fi

python3 - "$LCOV_FILE" "$ROOT_DIR" "$MIN_TOTAL" "$MIN_CORE" <<'PY'
from __future__ import annotations

import os
import sys
from dataclasses import dataclass

lcov_path, root_dir, min_total_raw, min_core_raw = sys.argv[1:]


@dataclass
class Record:
    source_file: str
    hit_lines: int = 0
    found_lines: int = 0


def parse_int(value: str, field: str, line_number: int) -> int:
    try:
        parsed = int(value)
    except ValueError as error:
        raise SystemExit(
            f"ERROR invalid {field} value on lcov line {line_number}: {value}"
        ) from error
    if parsed < 0:
        raise SystemExit(
            f"ERROR negative {field} value on lcov line {line_number}: {value}"
        )
    return parsed


records: list[Record] = []
current: Record | None = None

try:
    with open(lcov_path, encoding="utf-8") as report:
        for line_number, raw_line in enumerate(report, start=1):
            line = raw_line.rstrip("\n")
            if line.startswith("SF:"):
                if current is not None:
                    records.append(current)
                current = Record(source_file=line[3:])
            elif line.startswith("LH:") and current is not None:
                current.hit_lines = parse_int(line[3:], "LH", line_number)
            elif line.startswith("LF:") and current is not None:
                current.found_lines = parse_int(line[3:], "LF", line_number)
            elif line == "end_of_record" and current is not None:
                records.append(current)
                current = None
except OSError as error:
    raise SystemExit(f"ERROR cannot read coverage report: {error}") from error

if current is not None:
    records.append(current)

if not records:
    raise SystemExit("ERROR coverage report contains no SF records")


def normalized_path(source_file: str) -> str:
    source = source_file.replace("\\", "/")
    root = os.path.abspath(root_dir).replace("\\", "/")
    absolute_source = os.path.abspath(
        source_file if os.path.isabs(source_file) else os.path.join(root_dir, source_file)
    ).replace("\\", "/")
    if absolute_source == root or absolute_source.startswith(root + "/"):
        return os.path.relpath(absolute_source, root).replace("\\", "/")
    return source.lstrip("./")


def percentage(hit_lines: int, found_lines: int) -> float:
    return 100.0 * hit_lines / found_lines if found_lines else 0.0


def format_percentage(hit_lines: int, found_lines: int) -> str:
    if found_lines == 0:
        return "n/a"
    return f"{percentage(hit_lines, found_lines):.2f}%"


def summarize(items: list[Record]) -> tuple[int, int]:
    return sum(item.hit_lines for item in items), sum(item.found_lines for item in items)


total_hit, total_found = summarize(records)
print(f"Total line coverage: {format_percentage(total_hit, total_found)} "
      f"(LH={total_hit}, LF={total_found})")

core_prefixes = (
    "lib/core/",
    "lib/services/",
    "lib/controllers/",
    "lib/models/",
    "lib/ui/",
)
core_records: dict[str, list[Record]] = {prefix: [] for prefix in core_prefixes}
for record in records:
    relative = normalized_path(record.source_file)
    for prefix in core_prefixes:
        if relative.startswith(prefix):
            core_records[prefix].append(record)

print("Core directory coverage:")
for prefix in core_prefixes:
    hit, found = summarize(core_records[prefix])
    print(f"  {prefix[:-1]}: {format_percentage(hit, found)} "
          f"(LH={hit}, LF={found}, files={len(core_records[prefix])})")

key_records = [record for record in records if normalized_path(record.source_file).startswith("lib/")]
if not key_records:
    key_records = records
key_records.sort(
    key=lambda record: (
        percentage(record.hit_lines, record.found_lines),
        normalized_path(record.source_file),
    )
)
print("Lowest-coverage Top 10 files:")
for record in key_records[:10]:
    print(f"  {format_percentage(record.hit_lines, record.found_lines):>7} "
          f"(LH={record.hit_lines}, LF={record.found_lines}) "
          f"{normalized_path(record.source_file)}")

failures: list[str] = []
if min_total_raw:
    minimum = float(min_total_raw)
    actual = percentage(total_hit, total_found)
    if total_found == 0 or actual < minimum:
        failures.append(
            f"total coverage {actual:.2f}% is below --min-total {minimum:.2f}%"
        )

if min_core_raw:
    minimum = float(min_core_raw)
    for prefix, items in core_records.items():
        hit, found = summarize(items)
        actual = percentage(hit, found)
        if found == 0 or actual < minimum:
            failures.append(
                f"{prefix[:-1]} coverage {actual:.2f}% is below "
                f"--min-core {minimum:.2f}%"
            )

if failures:
    print("Coverage threshold failures:")
    for failure in failures:
        print(f"  - {failure}")
    raise SystemExit(1)

if min_total_raw or min_core_raw:
    print("Coverage thresholds: PASS")
else:
    print("Coverage thresholds: report-only")
PY
