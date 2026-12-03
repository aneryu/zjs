"""Isolate TDZ elisions in a Debug build using a deterministic reproducer.

python3 tools/tdz_bisect.py -- ./check-reproducer

The command must exit 0 on success, 1 for the specific regression, and
another status on infrastructure errors. Forward the engine's stderr.
"""

import argparse
import os
import re
import subprocess


def candidate_subsets(sites, width):
    starts = range(0, len(sites), width)
    for i in starts:
        yield sites[i:i + width]
    if len(starts) > 2:
        # Complements can each be nearly as large as the entire site list.
        for i in starts:
            yield sites[:i] + sites[i + width:]


def minimize(sites, fails):
    groups = 2
    while len(sites) > 1:
        width = (len(sites) + groups - 1) // groups
        for subset in candidate_subsets(sites, width):
            if fails(subset):
                sites = subset
                groups = max(2, groups - 1)
                break
        else:
            if groups >= len(sites):
                break
            groups = min(len(sites), 2 * groups)
    return sites


def selector(universe, selected):
    wanted = set(selected)
    ranges = []
    start = None
    for i, site in enumerate(universe):
        if site in wanted and start is None:
            start = site
        if start is not None and (i + 1 == len(universe) or universe[i + 1] not in wanted):
            ranges.append(f"{start}-{site}")
            start = None
    return ",".join(ranges)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    command = parser.parse_args().command
    if command[:1] == ["--"]:
        command = command[1:]
    if not command:
        parser.error("a reproducer command is required")

    def run(selection):
        result = subprocess.run(command, stderr=subprocess.PIPE,
                                env=dict(os.environ, ZJS_TDZ_BISECT=selection))
        if result.returncode not in (0, 1):
            raise SystemExit(f"reproducer exited {result.returncode}: {result.stderr[-1000:]!r}")
        return result

    discovery = run("list")
    locations = {}
    for key, location in re.findall(rb"^\[tdz ([0-9a-f]{16})\] (.*)$", discovery.stderr, re.M):
        if locations.setdefault(key, location) != location:
            raise SystemExit(f"site hash collision at {key!r}")
    sites = sorted(key.decode() for key in locations)
    if not sites or discovery.returncode != 1 or run("").returncode != 0:
        raise SystemExit("need reported Debug sites, failure with all enabled and success with none")

    def fails(subset):
        return run(selector(sites, subset)).returncode == 1

    isolated = minimize(sites, fails)
    if not fails(isolated) or any(fails([s for s in isolated if s != removed]) for removed in isolated):
        raise SystemExit("replay failed to confirm a minimal failing set")
    for site in isolated:
        print(site, locations[site.encode()].decode(errors="replace"))
    print(f"ZJS_TDZ_BISECT={selector(sites, isolated)}")


if __name__ == "__main__":
    main()
