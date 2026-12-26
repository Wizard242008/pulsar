import Foundation
import CoreGraphics

// layouttest — dumps the geometry Layout produces for a battery of cases, as JSON, so the Python
// suite can assert invariants (no overlap, exact span, minimums respected) without a window server.

typealias Case = (String, [CGRect])

func framesH(_ weights: [CGFloat], _ mins: [CGFloat], _ w: CGFloat, _ h: CGFloat,
             _ ox: CGFloat = 0, _ oy: CGFloat = 0) -> [CGRect] {
    Layout.frames(weights: weights, minimums: mins,
                  in: CGRect(x: ox, y: oy, width: w, height: h), orientation: .horizontal)
}
func framesV(_ weights: [CGFloat], _ mins: [CGFloat], _ w: CGFloat, _ h: CGFloat) -> [CGRect] {
    Layout.frames(weights: weights, minimums: mins,
                  in: CGRect(x: 0, y: 0, width: w, height: h), orientation: .vertical)
}
func grid(_ n: Int, _ w: CGFloat, _ h: CGFloat, mins: [CGFloat] = [], columns: Int? = nil) -> [CGRect] {
    Layout.grid(weights: Array(repeating: 1, count: n),
                minWidths: mins.isEmpty ? Array(repeating: 1, count: n) : mins,
                minHeights: Array(repeating: 1, count: n),
                in: CGRect(x: 0, y: 0, width: w, height: h), columns: columns)
}

var cases: [Case] = []

// --- basic splits ---
cases.append(("eq2h", framesH([1, 1], [], 1000, 500)))
cases.append(("eq3h", framesH([1, 1, 1], [], 1000, 500)))
cases.append(("w21h", framesH([2, 1], [], 1000, 500)))
cases.append(("w13v", framesV([1, 3], [], 800, 600)))
cases.append(("eq4h", framesH([1, 1, 1, 1], [], 1000, 500)))
cases.append(("single", framesH([1], [], 1000, 500)))
cases.append(("none", framesH([], [], 1000, 500)))
cases.append(("offset", framesH([1, 1], [], 1000, 500, 120, 40)))
cases.append(("frac", framesH([1, 1, 1], [], 1000.5, 500)))

// --- degenerate weights ---
cases.append(("zeroW", framesH([0, 1], [], 1000, 500)))
cases.append(("negW", framesH([-5, 1], [], 1000, 500)))
cases.append(("hugeW", framesH([1000, 0.01], [], 1000, 500)))
cases.append(("tinyW", framesH([0.001, 0.001, 0.001], [], 1000, 500)))

// --- minimum sizes ---
cases.append(("minFits", framesH([1, 1], [660, 100], 1000, 500)))
cases.append(("minTight", framesH([1, 1], [400, 400], 1000, 500)))
cases.append(("minOverflow", framesH([1, 1], [700, 700], 1000, 500)))
cases.append(("minVertical", framesV([1, 1], [400, 600], 800, 1019)))
cases.append(("minMismatch", framesH([1, 1, 1], [300], 900, 500)))
cases.append(("minZero", framesH([1, 1], [0, 0], 1000, 500)))

// --- grids ---
for n in [2, 3, 4, 5, 6, 7, 8, 9, 10] {
    cases.append(("grid\(n)", grid(n, 1680, 1019)))
}
cases.append(("grid3min", grid(3, 1680, 1019, mins: [660, 400, 400])))
cases.append(("grid4min", grid(4, 1680, 1019, mins: [660, 660, 100, 100])))
cases.append(("gridForced2", grid(6, 1680, 1019, columns: 2)))
cases.append(("gridForced1", grid(5, 1680, 1019, columns: 1)))
cases.append(("gridTiny", grid(4, 320, 240)))
// Minimums that cannot all fit on the screen: the layout must divide evenly rather than push the
// last panes off the bottom edge (the "six windows on one desktop" incident).
cases.append(("gridOverflow", grid(6, 1680, 1019, mins: [620, 660, 600, 400, 320, 200], columns: 1)))

// A window that refuses to grow — System Settings caps itself at 757 pt — must not leave a gap at
// the trailing edge: the surplus goes to the pane that can still grow.
cases.append(("splitCapped",
              Layout.frames(weights: [1, 1],
                            minimums: [44, 757],     // a minimum mis-learned from an earlier clamp
                            maximums: [.greatestFiniteMagnitude, 757],
                            in: CGRect(x: 0, y: 0, width: 1680, height: 1019),
                            orientation: .horizontal)))

// --- neighbour logic: geometry-based, over a 3-pane row and a 2x2 grid ---
let row3 = Layout.frames(weights: [1, 1, 1], minimums: [1, 1, 1],
                         in: CGRect(x: 0, y: 0, width: 900, height: 600), orientation: .horizontal)
let grid4 = Layout.grid(weights: [1, 1, 1, 1], minWidths: [1, 1, 1, 1], minHeights: [1, 1, 1, 1],
                        in: CGRect(x: 0, y: 0, width: 1000, height: 800), columns: 2)
var neighbours: [String: [String: Int?]] = [:]
var gridNeighbours: [String: [String: Int?]] = [:]
for dir in [Direction.left, .right, .up, .down] {
    var row: [String: Int?] = [:]
    var grid: [String: Int?] = [:]
    for i in 0..<3 { row["\(i)"] = Layout.neighbour(from: i, frames: row3, direction: dir) }
    for i in 0..<4 { grid["\(i)"] = Layout.neighbour(from: i, frames: grid4, direction: dir) }
    neighbours["\(dir)"] = row
    gridNeighbours["\(dir)"] = grid
}

// The same space between panes and around them.
for (name, count) in [("gapOne", 1), ("gapTwo", 2)] {
    let area = CGRect(x: 0, y: 0, width: 1000, height: 500).insetBy(dx: 6, dy: 6)
    let cells = Layout.frames(weights: Array(repeating: 1, count: count), minimums: [], in: area, orientation: .horizontal)
    cases.append((name, Layout.padded(cells, gap: 12)))
}
cases.append(("gapHuge", Layout.padded([CGRect(x: 0, y: 0, width: 10, height: 10)], gap: 60)))

// A capped window inside a grid row must not leave a gap either.
cases.append(("gridCapped",
              Layout.grid(weights: [1, 1, 1, 1], minWidths: [44, 44, 44, 44], minHeights: [44, 44, 44, 44],
                          maxWidths: [.greatestFiniteMagnitude, 500, .greatestFiniteMagnitude, .greatestFiniteMagnitude],
                          in: CGRect(x: 0, y: 0, width: 1680, height: 1019), columns: 2)))

// --- a divider drag, folded into weights and laid out again ---
func drag(_ before: [CGFloat], _ after: [CGFloat], _ resized: [Bool], _ total: CGFloat) -> [CGRect] {
    guard let w = Layout.weights(resizedFrom: before, to: after, resized: resized, total: total) else { return [] }
    return framesH(w, [], total, 500)
}
cases.append(("dragTwo", drag([840, 840], [1000, 840], [true, false], 1680)))
cases.append(("dragSecond", drag([840, 840], [840, 500], [false, true], 1680)))
cases.append(("dragThree", drag([400, 800, 480], [600, 800, 480], [true, false, false], 1680)))
cases.append(("dragTooFar", drag([840, 840], [1900, 840], [true, false], 1680)))
cases.append(("dragNone", drag([840, 840], [840, 840], [false, false], 1680)))

// --- limits apps impose on themselves ---
var limits: [String: Double] = [:]
do {
    let store = Store()
    func offer(_ id: CFHashCode, _ cell: CGFloat, _ got: CGFloat) -> Double {
        store.learnLimits(id, cell: CGSize(width: cell, height: 500), got: CGSize(width: got, height: 500)) ? 1 : 0
    }
    limits["min.first"] = offer(1, 400, 660)
    limits["min.afterOne"] = Double(store.minWidth[1] ?? -1)
    _ = offer(1, 400, 660)
    limits["min.afterTwo"] = Double(store.minWidth[1] ?? -1)
    limits["min.knownIsNotNews"] = offer(1, 400, 660)
    limits["min.stillLearning"] = store.isLearning(1) ? 1 : 0
    store.correctLimits(1, seen: CGSize(width: 500, height: 500))
    limits["min.corrected"] = Double(store.minWidth[1] ?? -1)

    _ = offer(2, 840, 757); _ = offer(2, 840, 757)
    limits["max.afterTwo"] = Double(store.maxWidth[2] ?? -1)
    limits["max.knownIsNotNews"] = offer(2, 840, 757)
    store.correctLimits(2, seen: CGSize(width: 900, height: 500))
    limits["max.disproved"] = Double(store.maxWidth[2] ?? -1)

    _ = offer(3, 840, 600); _ = offer(3, 840, 700)      // an animation: two different readings
    limits["max.animation"] = Double(store.maxWidth[3] ?? -1)
}
let names = ["1", "9", "a", "z", "h", "0", "zz", "", "A"]
let workspaceNames = Dictionary(uniqueKeysWithValues: names.map { ($0, Store.isWorkspaceName($0)) })

var out: [String: Any] = [:]
for (name, rects) in cases {
    out[name] = rects.map { ["x": Double($0.minX), "y": Double($0.minY),
                             "w": Double($0.width), "h": Double($0.height)] }
}
var columns: [String: Int] = [:]
for n in 1...12 { columns["\(n)"] = Layout.preferredColumns(for: n) }

let payload: [String: Any] = ["cases": out, "neighbours": neighbours, "gridNeighbours": gridNeighbours, "columns": columns,
                              "limits": limits, "workspaceNames": workspaceNames]
let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
print(String(data: data, encoding: .utf8)!)
