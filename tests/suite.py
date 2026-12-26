#!/usr/bin/env python3
"""Pulsar failure-mode suite: 100 tests, run against the live app plus the pure layout code.

Design notes
------------
* Layout tests read geometry from build/layouttest (no window server involved), so they are exact.
* Live tests run on an empty workspace ("z") and only assert about windows the suite created
  (Finder windows pointed at /tmp/wmtest*, and the Wintest app), so the user's own windows can be
  present without making results meaningless.
* Every test is independent: cleanup closes the suite's windows and returns to the test workspace.
* The user's workspace map is snapshotted before the run and restored afterwards.
"""
import json
import os
import re
import subprocess
import sys
import time

PULSAR = os.path.expanduser("~/pulsar")
BIN = f"{PULSAR}/build"
LOG = os.path.expanduser("~/Library/Logs/Pulsar.log")
CMD = os.path.expanduser("~/Library/Logs/Pulsar.cmd")
WCMD = os.path.expanduser("~/Library/Logs/Wintest.cmd")
WS = "z"

results = []
STATE = {"vr": None}


# ----------------------------------------------------------------------------- plumbing

def sh(cmd, timeout=30):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=timeout)


def pulsar(command, wait=0.9, retries=3):
    """Send a command and wait until the app has consumed it.

    The app deletes the command file after reading it, so a second write that lands before the
    first is consumed is lost. Waiting for the file to disappear makes the channel reliable.
    """
    for _attempt in range(retries):
        with open(CMD, "w") as f:
            f.write(command)
        sh("notifyutil -p com.devansh.pulsar.cmd")
        deadline = time.time() + max(wait, 1.2)
        while time.time() < deadline:
            if not os.path.exists(CMD):
                break
            time.sleep(0.05)
        if not os.path.exists(CMD):
            time.sleep(min(wait, 0.4))
            return
        time.sleep(0.2)
    time.sleep(wait)


def wintest(command, wait=0.8):
    with open(WCMD, "a") as f:
        f.write(command + "\n")
    time.sleep(wait)


def peek():
    out = sh(f"{BIN}/wmpeek --json").stdout.strip()
    return json.loads(out) if out.startswith("[") else []


def check_summary():
    out = sh(f"{BIN}/wmpeek --check").stdout
    m = re.search(r"overlaps among tiled panes: (\d+)", out)
    return int(m.group(1)) if m else -1


def dump():
    """Parse the last DUMP block: {app: [(title, x, y, w, h, tracked, focused)]}."""
    pulsar("dump", wait=1.1)
    text = open(LOG, errors="ignore").read()
    idx = text.rfind("=== DUMP")
    if idx < 0:
        return {}, {}
    block = text[idx:]
    block = re.sub(r"(?m)^[\d-]+ [\d:.]+ (?=pulsar:)", "", block)   # log timestamps
    apps, flat = {}, []
    current = None
    head = re.search(r"=== DUMP ws=(\S+) orientation=(\S+) tracked=(\d+)", block)
    meta = {"ws": head.group(1), "orientation": head.group(2), "tracked": int(head.group(3))} if head else {}
    for line in block.splitlines():
        m = re.match(r"pulsar:\s+app (.+?) pid=(\d+) axWindows=(\d+)", line)
        if m:
            current = m.group(1)
            apps[current] = []
            continue
        m = re.match(r'pulsar:\s+\[AX\w+\] "(.*)" (-?\d+),(-?\d+) (\d+)x(\d+) tracked=(true|false)(.*)', line)
        if m and current:
            tail = m.group(7)
            ws = re.search(r"ws=(\S+)", tail)
            rec = dict(app=current, title=m.group(1), x=int(m.group(2)), y=int(m.group(3)),
                       w=int(m.group(4)), h=int(m.group(5)), tracked=m.group(6) == "true",
                       ws=ws.group(1) if ws else None,
                       focused="FOCUSED" in tail)
            apps[current].append(rec)
            flat.append(rec)
    return apps, {"meta": meta, "flat": flat}


def visible_rect():
    """The usable screen area, straight from AppKit — never inferred from a window that may be
    sharing the workspace with others."""
    out = sh(f"{BIN}/wmpeek --visible").stdout.strip()
    data = json.loads(out)
    return (int(data["x"]), int(data["y"]), int(data["w"]), int(data["h"]))


def wmtest_count():
    return len([r for r in peek() if "wmtest" in (r["title"] or "")])


def running():
    return bool(sh("pgrep -x Pulsar").stdout.strip())


def shutdown(timeout=12.0):
    """Ask the app to quit and wait until it is really gone.

    A clean quit saves the workspace map on the way out. Writing defaults while that is still in
    flight means the app's own save lands on top of the import and the next launch starts from the
    *old* map — windows then appear on the user's desktops instead of the test workspace.
    """
    sh("pkill -TERM -x Pulsar")
    deadline = time.time() + timeout
    while time.time() < deadline and running():
        time.sleep(0.2)


def restart(wait=4.0):
    """Restart the app, falling back to `open -a` when the LaunchAgent refuses to spawn it.

    After a rebuild the job's launch constraint no longer matches the freshly signed binary, so
    `kickstart` dies with OS_REASON_CODESIGNING and nothing comes back — every test then fails on
    "no windows" and reads like a product bug. `open -a` starts the same bundle outside the job,
    which is all the tests need; the agent takes the bundle back at the next login.
    """
    shutdown()
    sh("launchctl kickstart -k gui/$(id -u)/com.devansh.pulsar")
    deadline = time.time() + wait
    while time.time() < deadline:
        if running():
            time.sleep(0.5)
            return
        time.sleep(0.25)
    sh("open -a /Applications/Pulsar.app")
    time.sleep(wait * 0.75 if wait > 2 else 2.0)


def finder_close(timeout=8):
    """Close only the suite's Finder windows, then wait until they are really gone."""
    script = ('tell application "Finder"\n'
              '  set targets to (every window whose name contains "wmtest")\n'
              '  repeat with w in targets\n'
              '    try\n'
              '      close w\n'
              '    end try\n'
              '  end repeat\n'
              'end tell')
    deadline = time.time() + timeout
    while time.time() < deadline:
        if wmtest_count() == 0:
            return
        sh(f"osascript -e '{script}'")
        time.sleep(0.5)


def finder_open(n, timeout=12):
    """Ensure exactly n suite-owned Finder windows exist and are visible."""
    # Unique titles per opening: placement is remembered per "app|title", so reusing a name would
    # drag the window back to wherever that name last lived instead of the current workspace.
    stamp = str(int(time.time() * 1000) % 1000000)
    names = [f"wmtest{stamp}{i}" for i in range(n)]
    for name in names:
        sh(f"mkdir -p /tmp/{name}")
    for _attempt in range(3):
        finder_close()
        if wmtest_count() == 0:
            break
    for name in names:
        sh(f"osascript -e 'tell application \"Finder\" to make new Finder window to (POSIX file \"/tmp/{name}\")'")
        time.sleep(0.3)
    deadline = time.time() + timeout
    while time.time() < deadline:
        if wmtest_count() >= n:
            visible = [r for r in peek() if "wmtest" in (r["title"] or "") and not r["parked"]]
            if len(visible) >= n:
                return
        time.sleep(0.3)
    visible = [r for r in peek() if "wmtest" in (r["title"] or "") and not r["parked"]]
    raise Fail(f"only {len(visible)} of {n} Finder windows are visible on the workspace")


def current_workspace():
    return sh("defaults read com.devansh.pulsar currentWorkspace").stdout.strip()


def ensure_workspace(timeout=8):
    """Every test starts on the test workspace; a leftover from the previous test parks new windows."""
    if current_workspace() == WS:
        return
    deadline = time.time() + timeout
    while time.time() < deadline:
        pulsar(f"ws-{WS}", wait=0.7)
        if current_workspace() == WS:
            return
    raise Fail(f"could not switch to workspace {WS} (at {current_workspace()})")


def cleanup():
    finder_close()
    wintest("closeall", wait=0.5)
    pulsar(f"ws-{WS}", wait=0.5)


# ----------------------------------------------------------------------------- assertions

class Fail(Exception):
    pass


def ok(cond, msg):
    if not cond:
        raise Fail(msg)


def eq(got, want, msg):
    if got != want:
        raise Fail(f"{msg}: got {got!r}, wanted {want!r}")


def close(a, b, msg, tol=1.0):
    if abs(a - b) > tol:
        raise Fail(f"{msg}: {a} vs {b} (tol {tol})")


def overlaps(rects, tol=2):
    bad = []
    for i in range(len(rects)):
        for j in range(i + 1, len(rects)):
            a, b = rects[i], rects[j]
            sx = min(a["x"] + a["w"], b["x"] + b["w"]) - max(a["x"], b["x"])
            sy = min(a["y"] + a["h"], b["y"] + b["h"]) - max(a["y"], b["y"])
            if sx > tol and sy > tol:
                bad.append((a.get("title", "?"), b.get("title", "?"), sx, sy))
    return bad


def no_overlap(rects, label):
    bad = overlaps(rects)
    if bad:
        raise Fail(f"{label}: {len(bad)} overlapping pairs, e.g. {bad[0]}")


def within(rects, vr, label, tol=2):
    x, y, w, h = vr
    for r in rects:
        if r["x"] < x - tol or r["y"] < y - tol or r["x"] + r["w"] > x + w + tol or r["y"] + r["h"] > y + h + tol:
            raise Fail(f"{label}: {r['title'][:24]} at ({r['x']},{r['y']},{r['w']},{r['h']}) outside {vr}")


def tiles_span(rects, vr, label, tol=2):
    """The panes together must cover the visible frame edge to edge on the axis they tile."""
    x, y, w, h = vr
    if not rects:
        raise Fail(f"{label}: no panes")
    left = min(r["x"] for r in rects)
    right = max(r["x"] + r["w"] for r in rects)
    top = min(r["y"] for r in rects)
    bottom = max(r["y"] + r["h"] for r in rects)
    ok(abs(left - x) <= tol, f"{label}: left edge {left} != {x}")
    ok(abs(right - (x + w)) <= tol, f"{label}: right edge {right} != {x + w}")
    ok(abs(top - y) <= tol, f"{label}: top edge {top} != {y}")
    ok(abs(bottom - (y + h)) <= tol, f"{label}: bottom edge {bottom} != {y + h}")


# ----------------------------------------------------------------------------- layout tier

def build_layouttest():
    """Always test the sources as they are, never a stale binary from an earlier build."""
    src = f"{PULSAR}/Sources/Pulsar"
    r = sh(f"mkdir -p '{BIN}' && swiftc -swift-version 5 '{PULSAR}/Tools/layouttest/main.swift' "
           f"{src}/Layout.swift {src}/Model.swift {src}/AX.swift -o '{BIN}/layouttest'", timeout=180)
    if r.returncode:
        raise SystemExit("layouttest did not compile:\n" + r.stderr)


build_layouttest()
LAYOUT = json.loads(sh(f"{BIN}/layouttest").stdout)


def case(name):
    return LAYOUT["cases"][name]


def check_frames(name, expect_count, w, h, mins=None, vertical=False):
    frames = [dict(x=round(f["x"], 2), y=round(f["y"], 2), w=round(f["w"], 2), h=round(f["h"], 2))
              for f in case(name)]
    eq(len(frames), expect_count, f"{name}: frame count")
    no_overlap(frames, f"{name}: overlap")
    for f in frames:
        ok(f["w"] > 0 and f["h"] > 0, f"{name}: non-positive size {f}")
    total = sum(f["w"] for f in frames) if not vertical else sum(f["h"] for f in frames)
    span = w if not vertical else h
    ok(total <= span + 1.5, f"{name}: panes exceed the frame ({total} > {span})")
    ok(total >= span - 1.5, f"{name}: panes do not fill the frame ({total} < {span})")
    if mins:
        for f, m in zip(frames, mins):
            length = f["w"] if not vertical else f["h"]
            ok(length >= m - 1.5, f"{name}: pane {length} below minimum {m}")
    return frames


TESTS = []


def test(name, tier="live"):
    def register(fn):
        TESTS.append((name, tier, fn))
        return fn
    return register


# ---- layout: splits
@test("layout_equal_split_two", "layout")
def _():
    f = check_frames("eq2h", 2, 1000, 500)
    close(f[0]["w"], 500, "first half")
    close(f[1]["x"], 500, "second origin")


@test("layout_equal_split_three", "layout")
def _():
    f = check_frames("eq3h", 3, 1000, 500)
    for r in f:
        close(r["w"], 333.33, "third", tol=1.5)


@test("layout_weighted_two_to_one", "layout")
def _():
    f = check_frames("w21h", 2, 1000, 500)
    close(f[0]["w"], 666.67, "weight 2 of 3", tol=1.5)
    close(f[1]["w"], 333.33, "weight 1 of 3", tol=1.5)


@test("layout_weighted_vertical", "layout")
def _():
    f = check_frames("w13v", 2, 800, 600, vertical=True)
    close(f[0]["h"], 150, "quarter")
    close(f[1]["h"], 450, "three quarters")


@test("layout_four_equal", "layout")
def _():
    check_frames("eq4h", 4, 1000, 500)


@test("layout_single_fills_frame", "layout")
def _():
    f = check_frames("single", 1, 1000, 500)
    close(f[0]["w"], 1000, "fills width")
    close(f[0]["h"], 500, "fills height")


@test("layout_zero_windows_empty", "layout")
def _():
    eq(len(case("none")), 0, "no windows means no frames")


@test("layout_respects_rect_origin", "layout")
def _():
    f = check_frames("offset", 2, 1000, 500)
    close(f[0]["x"], 120, "origin x honoured")
    close(f[0]["y"], 40, "origin y honoured")


@test("layout_fractional_total_closes", "layout")
def _():
    check_frames("frac", 3, 1000.5, 500)


# ---- layout: degenerate weights
@test("layout_zero_weight_no_crash", "layout")
def _():
    check_frames("zeroW", 2, 1000, 500)


@test("layout_negative_weight_sanitised", "layout")
def _():
    f = check_frames("negW", 2, 1000, 500)
    ok(f[0]["w"] > 0, "negative weight must not produce a zero-width pane")


@test("layout_huge_weight_ratio", "layout")
def _():
    f = check_frames("hugeW", 2, 1000, 500)
    ok(f[0]["w"] > f[1]["w"], "the heavy pane should be wider")


@test("layout_tiny_weights_still_fill", "layout")
def _():
    check_frames("tinyW", 3, 1000, 500)


# ---- layout: minimum sizes
@test("layout_minimum_respected", "layout")
def _():
    f = check_frames("minFits", 2, 1000, 500, mins=[660, 100])
    ok(f[0]["w"] >= 659, f"first pane {f[0]['w']} below the 660 minimum")


@test("layout_minimums_equal_split", "layout")
def _():
    check_frames("minTight", 2, 1000, 500, mins=[400, 400])


@test("layout_minimums_overflow_stays_on_screen", "layout")
def _():
    # Two minimums that cannot both fit (900 + 320 on a 1000 pt screen). This used to be asserted
    # as "overflow is expected", which is the behaviour 2.0.10 removed: running panes past the edge
    # put the last window where it could not be reached. Now the split goes even and stays inside.
    f = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case("minOverflow")]
    eq(len(f), 2, "two panes")
    no_overlap(f, "overflow")
    ok(f[1]["x"] >= f[0]["x"] + f[0]["w"] - 1, "second pane must start after the first")
    close(max(r["x"] + r["w"] for r in f), 1000, "the split must end at the screen edge", tol=1)


@test("layout_vertical_minimum_respected", "layout")
def _():
    # 400 + 600 fits inside 1019, so both minimums are honoured exactly. (It used to be 620, which
    # sums to 1020 — one point over the screen, so the even-split fallback took over and the test
    # was really asserting the fallback, not the minimum.)
    check_frames("minVertical", 2, 800, 1019, mins=[400, 600], vertical=True)


@test("layout_partial_minimum_list_padded", "layout")
def _():
    check_frames("minMismatch", 3, 900, 500)


@test("layout_zero_minimums", "layout")
def _():
    check_frames("minZero", 2, 1000, 500)


# ---- layout: grids
def grid_check(n, w=1680, h=1019):
    frames = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case(f"grid{n}")]
    eq(len(frames), n, f"grid{n}: frame count")
    no_overlap(frames, f"grid{n}")
    for f in frames:
        ok(f["w"] > 1 and f["h"] > 1, f"grid{n}: degenerate pane {f}")
    return frames


@test("grid_two_windows", "layout")
def _(): grid_check(2)


@test("grid_three_windows", "layout")
def _(): grid_check(3)


@test("grid_four_windows", "layout")
def _(): grid_check(4)


@test("grid_five_windows", "layout")
def _(): grid_check(5)


@test("grid_six_windows", "layout")
def _(): grid_check(6)


@test("grid_seven_windows", "layout")
def _():
    f = grid_check(7)
    rows = {}
    for r in f:
        rows.setdefault(r["y"], []).append(r)
    ok(len(rows) >= 2, "seven windows should wrap onto at least two rows")


@test("grid_eight_windows", "layout")
def _(): grid_check(8)


@test("grid_nine_windows", "layout")
def _(): grid_check(9)


@test("grid_ten_windows", "layout")
def _(): grid_check(10)


@test("grid_forced_single_column", "layout")
def _():
    frames = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case("gridForced1")]
    eq(len(frames), 5, "five rows")
    eq(len({round(r["x"]) for r in frames}), 1, "all panes share one column")
    no_overlap(frames, "single column")


@test("grid_forced_two_columns", "layout")
def _():
    frames = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case("gridForced2")]
    eq(len({round(r["x"]) for r in frames}), 2, "two columns")
    no_overlap(frames, "two columns")


@test("grid_minimums_respected", "layout")
def _():
    frames = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case("grid3min")]
    no_overlap(frames, "grid with minimums")
    widest_min = 660
    ok(any(r["w"] >= widest_min - 1 for r in frames), "the 660-wide pane must get its minimum")


@test("grid_mixed_minimums", "layout")
def _():
    frames = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case("grid4min")]
    no_overlap(frames, "grid with mixed minimums")


@test("grid_tiny_screen", "layout")
def _():
    frames = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case("gridTiny")]
    no_overlap(frames, "tiny screen grid")
    for r in frames:
        ok(r["w"] > 0 and r["h"] > 0, "tiny panes must stay positive")


@test("grid_minimums_larger_than_screen", "layout")
def _():
    # Six windows whose minimums add up to 2800 pt on a 1019 pt screen. The layout must divide
    # evenly: an earlier version let the panes run past the bottom edge, which is how six windows
    # ended up on one desktop with the last two unreachable and one squashed to a sliver.
    frames = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case("gridOverflow")]
    eq(len(frames), 6, "six panes")
    no_overlap(frames, "over-subscribed column")
    bottom = max(r["y"] + r["h"] for r in frames)
    ok(bottom <= 1019 + 1, f"panes run past the visible frame (bottom={bottom})")
    smallest = min(r["h"] for r in frames)
    ok(smallest >= 100, f"a pane was squashed to {smallest} pt")


@test("split_with_a_capped_app_fills_the_screen", "layout")
def _():
    # System Settings refuses to be wider than 757 pt. Before minimums *and* maximums were fed to
    # the slice, the second pane kept its 757 and the 83 pt the layout had given it were simply
    # lost — a gap at the trailing edge of workspace b.
    frames = [dict(x=c["x"], y=c["y"], w=c["w"], h=c["h"]) for c in case("splitCapped")]
    eq(len(frames), 2, "two panes")
    no_overlap(frames, "capped split")
    right = max(r["x"] + r["w"] for r in frames)
    close(right, 1680, "the split must reach the right edge", tol=1)
    eq(round(frames[1]["w"]), 757, "the capped window keeps its own width")
    eq(round(frames[0]["w"]), 923, "the free pane absorbs the surplus")


@test("layout_column_preference", "layout")
def _():
    cols = LAYOUT["columns"]
    eq(cols["2"], 2, "two windows side by side")
    ok(cols["7"] >= 3, "seven windows need at least three columns")
    ok(cols["12"] <= 4, "twelve windows should not exceed four columns")


@test("layout_neighbour_bounds", "layout")
def _():
    nb = LAYOUT["neighbours"]
    eq(nb["left"]["0"], None, "no neighbour to the left of the first")
    eq(nb["right"]["2"], None, "no neighbour to the right of the last")
    eq(nb["right"]["0"], 1, "right of the first is the second")


@test("layout_neighbour_row_has_no_vertical_neighbour", "layout")
def _():
    # Regression: the old index-based neighbour sent `j`/`k` sideways in a side-by-side split.
    nb = LAYOUT["neighbours"]
    for i in ("0", "1", "2"):
        eq(nb["down"][i], None, f"no pane below pane {i} in a single row")
        eq(nb["up"][i], None, f"no pane above pane {i} in a single row")


@test("layout_neighbour_grid_follows_geometry", "layout")
def _():
    # Regression: in a 2x2 grid, "right" of the last pane in a row used to wrap into the next row,
    # and "down" stepped one index instead of one row. Panes are row-major: 0 1 / 2 3.
    g = LAYOUT["gridNeighbours"]
    eq(g["down"]["0"], 2, "down from top-left is bottom-left")
    eq(g["down"]["1"], 3, "down from top-right is bottom-right")
    eq(g["right"]["0"], 1, "right from top-left is top-right")
    eq(g["right"]["1"], None, "right of the top-right pane is nothing (no wrap)")
    eq(g["right"]["2"], 3, "right from bottom-left is bottom-right")
    eq(g["left"]["3"], 2, "left from bottom-right is bottom-left")
    eq(g["left"]["2"], None, "left of the bottom-left pane is nothing (no wrap)")
    eq(g["up"]["2"], 0, "up from bottom-left is top-left")
    eq(g["up"]["3"], 1, "up from bottom-right is top-right")


# ---- layout: capped panes in a grid
@test("grid_with_a_capped_app_fills_the_row", "layout")
def _():
    f = check_frames("gridCapped", 4, 1680 * 2, 1019)
    eq(round(f[1]["w"]), 500, "the capped window keeps its ceiling")
    close(f[0]["w"], 1180, "its neighbour takes the surplus")
    close(f[2]["w"], 840, "the other row is untouched")


# ---- a size set by hand
@test("drag_keeps_the_exact_width", "layout")
def _():
    # Regression: weighing both panes by their raw widths put the divider at 913, not at 1000.
    f = check_frames("dragTwo", 2, 1680, 500)
    close(f[0]["w"], 1000, "dragged pane")
    f = check_frames("dragSecond", 2, 1680, 500)
    close(f[1]["w"], 500, "dragged second pane")


@test("drag_shares_the_rest_in_proportion", "layout")
def _():
    f = check_frames("dragThree", 3, 1680, 500)
    close(f[0]["w"], 600, "dragged pane")
    close(f[1]["w"] / f[2]["w"], 800 / 480, "untouched panes keep their ratio", tol=0.02)


@test("drag_past_the_edge_leaves_the_other_pane", "layout")
def _():
    f = check_frames("dragTooFar", 2, 1680, 500)
    ok(f[1]["w"] >= 44, f"the other pane was squeezed to {f[1]['w']}")


@test("no_drag_changes_nothing", "layout")
def _(): eq(case("dragNone"), [], "weights without a drag")


# ---- limits learned from apps
@test("limits_need_two_sightings", "layout")
def _():
    l = LAYOUT["limits"]
    eq(l["min.afterOne"], -1, "one sighting is not enough")
    eq(l["min.afterTwo"], 660, "two agreeing sightings are")
    eq(l["max.afterTwo"], 757, "same for a maximum")
    eq(l["max.animation"], -1, "two different readings are an animation")


@test("known_limits_do_not_trigger_another_pass", "layout")
def _():
    l = LAYOUT["limits"]
    eq((l["min.first"], l["min.knownIsNotNews"], l["max.knownIsNotNews"]), (1, 0, 0), "news flags")
    eq(l["min.stillLearning"], 0, "nothing pending once known")


@test("wrong_limits_are_unlearned", "layout")
def _():
    l = LAYOUT["limits"]
    eq(l["min.corrected"], 500, "a smaller sighting lowers the minimum")
    eq(l["max.disproved"], -1, "a wider sighting removes the maximum")


@test("workspace_names_are_validated", "layout")
def _():
    good = {k for k, v in LAYOUT["workspaceNames"].items() if v}
    eq(good, {"1", "9", "a", "z"}, "reachable workspaces")


# ---- gaps
@test("gaps_are_even_between_and_around_panes", "layout")
def _():
    a, b = case("gapTwo")
    eq((a["x"], a["y"]), (12, 12), "outer margin")
    close(b["x"] - (a["x"] + a["w"]), 12, "space between the panes")
    close(1000 - (b["x"] + b["w"]), 12, "right margin")
    close(500 - (a["y"] + a["h"]), 12, "bottom margin")
    eq(case("gapOne")[0]["w"], 976, "a single window keeps the margin too")


@test("gap_never_swallows_a_pane", "layout")
def _(): ok(case("gapHuge")[0]["w"] >= 1, "pane vanished")
