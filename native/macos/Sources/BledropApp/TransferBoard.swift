import Foundation

/// Live transfer rows for `status.txt`, same shape as Linux `bledropd status`:
/// `xfer=<id>|<phase>|<done>|<total>|<from>|<kind>|<count>|<label>`
@MainActor
final class TransferBoard {
    enum Phase: String {
        case receiving
        case fetching
    }

    struct Row {
        let id: UInt64
        var phase: Phase
        var done: UInt64
        var total: UInt64
        var from: String
        var kind: String
        var count: UInt64
        var label: String
    }

    private var nextId: UInt64 = 1
    private(set) var rows: [Row] = []
    var onChange: (() -> Void)?

    /// Start an HTTP Accept fetch row. Returns the row id (close when done).
    @discardableResult
    func openFetch(
        total: UInt64,
        from: String,
        kind: String,
        count: UInt64,
        label: String
    ) -> UInt64 {
        let id = nextId
        nextId = nextId &+ 1
        rows.append(
            Row(
                id: id,
                phase: .fetching,
                done: 0,
                total: total,
                from: Self.clean(from, 40),
                kind: Self.clean(kind, 16),
                count: count,
                label: Self.clean(label, 80)
            )
        )
        trim()
        onChange?()
        return id
    }

    func update(_ id: UInt64, done: UInt64, total: UInt64? = nil) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].done = min(done, total ?? rows[i].total)
        if let total { rows[i].total = total }
        onChange?()
    }

    func close(_ id: UInt64) {
        rows.removeAll { $0.id == id }
        onChange?()
    }

    var lines: String {
        rows.map { row in
            "xfer=\(row.id)|\(row.phase.rawValue)|\(row.done)|\(row.total)|\(row.from)|\(row.kind)|\(row.count)|\(row.label)"
        }.joined(separator: "\n")
    }

    /// Menu / tray style one-liners (`shot.jpg 42%`).
    var summaries: [String] {
        rows.map { row in
            let title: String
            if row.kind == "secret" {
                title = "Secret"
            } else if row.kind == "files", row.count > 1 {
                title = "\(row.count) files"
            } else if !row.label.isEmpty {
                title = row.label
            } else {
                title = "Transfer"
            }
            let pct: String
            if row.total > 0 {
                let p = Int((Double(row.done) / Double(row.total)) * 100.0)
                pct = "\(min(100, max(0, p)))%"
            } else {
                pct = "…"
            }
            return "\(title) \(pct)"
        }
    }

    private func trim() {
        while rows.count > 8 {
            rows.removeFirst()
        }
    }

    private static func clean(_ s: String, _ max: Int) -> String {
        let trimmed = s.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ")
        if trimmed.count <= max { return trimmed }
        return String(trimmed.prefix(max))
    }
}
