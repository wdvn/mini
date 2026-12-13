#!/usr/bin/env python3
"""Fetch 10 easy ('<15 min fix') django/django tasks from SWE-bench_Verified."""

import json
import sys
import time
import urllib.parse
import urllib.request

DATASET = "princeton-nlp%2FSWE-bench_Verified"
TARGET_REPO = "django/django"
TARGET_DIFFICULTY = "<15 min fix"
TARGET_COUNT = 10
OUTPUT_PATH = "testcases/swebench_verified_subset.json"


def fetch_via_filter() -> list[dict]:
    where = urllib.parse.quote(f'"repo"=\'{TARGET_REPO}\' AND "difficulty"=\'{TARGET_DIFFICULTY}\'')
    url = (
        f"https://datasets-server.huggingface.co/filter"
        f"?dataset={DATASET}&config=default&split=test&where={where}&offset=0&length={TARGET_COUNT}"
    )
    req = urllib.request.urlopen(url, timeout=20)
    data = json.loads(req.read().decode("utf-8"))
    return [entry["row"] for entry in data.get("rows", [])]


def fetch_via_rows_scan() -> list[dict]:
    selected: list[dict] = []
    seen_ids: set[str] = set()
    offset = 0
    while len(selected) < TARGET_COUNT:
        url = (
            f"https://datasets-server.huggingface.co/rows"
            f"?dataset={DATASET}&config=default&split=test&offset={offset}&limit=50"
        )
        req = urllib.request.urlopen(url, timeout=20)
        data = json.loads(req.read().decode("utf-8"))
        rows = data.get("rows", [])
        if not rows:
            break
        for entry in rows:
            row = entry["row"]
            iid = row.get("instance_id", "")
            if (
                row.get("repo") == TARGET_REPO
                and row.get("difficulty") == TARGET_DIFFICULTY
                and iid
                and iid not in seen_ids
            ):
                seen_ids.add(iid)
                selected.append(row)
                if len(selected) >= TARGET_COUNT:
                    break
        offset += 50
        time.sleep(0.1)
    return selected


def main() -> int:
    try:
        tasks = fetch_via_filter()
    except Exception as exc:
        print(f"[fetch] /filter failed ({exc}), falling back to /rows scan...", file=sys.stderr)
        tasks = fetch_via_rows_scan()

    tasks = tasks[:TARGET_COUNT]
    if len(tasks) != TARGET_COUNT:
        print(f"Error: expected {TARGET_COUNT} tasks, got {len(tasks)}", file=sys.stderr)
        return 1

    for row in tasks:
        if row.get("repo") != TARGET_REPO or row.get("difficulty") != TARGET_DIFFICULTY:
            print(f"Error: unexpected row metadata for {row.get('instance_id')}", file=sys.stderr)
            return 1

    with open(OUTPUT_PATH, "w", encoding="utf-8") as f:
        json.dump(tasks, f, indent=2)

    print(f"Saved {len(tasks)} easy {TARGET_REPO} tasks to {OUTPUT_PATH}:")
    for idx, row in enumerate(tasks, 1):
        print(f"  {idx:2d}. {row['instance_id']} (version={row.get('version')}, difficulty={row.get('difficulty')})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
