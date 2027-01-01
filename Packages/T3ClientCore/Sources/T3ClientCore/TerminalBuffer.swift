import Foundation

public struct TerminalGrid: Equatable, Sendable {
    public let cols: Int
    public let rows: Int

    public init(cols: Int, rows: Int) {
        self.cols = min(max(1, cols), 1000)
        self.rows = min(max(1, rows), 500)
    }
}

/// 单色文字和基础 ANSI 前景色。范围按 UIKit 使用的 UTF-16 计数。
public struct TerminalText: Sendable {
    public let id = UUID()
    public struct ColorRun: Sendable {
        public let range: NSRange
        public let index: Int
    }
    public let string: String
    public let colors: [ColorRun]
    public let truncated: Bool
    public let simplified: Bool
    public let discardedLines: Int
}

/// 有界的行缓冲区。控制串可能跨多个 Chunk，忽略 OSC、DCS 等的内容，不执行其中的指令。
struct TerminalBuffer {
    private enum Mode { case text, escape, charset, csi, control, controlEscape }
    private struct Cell {
        var text = " "
        var color: Int?
        var wide = false
    }
    private var lines = [[Cell]()]
    private var row = 0
    private var column = 0
    private var mode = Mode.text
    private var params = ""
    private var color: Int?
    private var simplified = false
    private var discarded = 0
    private var cells = 0
    var grid: TerminalGrid?

    init(grid: TerminalGrid? = nil) { self.grid = grid }

    mutating func append(_ chunk: String) {
        for scalar in chunk.unicodeScalars {
            switch mode {
            case .control: if scalar == "\u{7}" { mode = .text } else if scalar == "\u{1b}" { mode = .controlEscape }
            case .controlEscape: mode = scalar == "\\" ? .text : .control
            case .charset: mode = .text
            case .escape:
                switch scalar {
                case "[": params = ""; mode = .csi
                case "]", "P", "_", "^", "X": mode = .control
                case "(", ")", "*", "+": mode = .charset
                case "c": self = TerminalBuffer(grid: grid)
                default: mode = .text
                }
            case .csi:
                if (64...126).contains(scalar.value) {
                    apply(scalar)
                    mode = .text
                } else if scalar == "\u{1b}" {
                    mode = .escape
                } else if params.utf8.count < 96 {
                    params.unicodeScalars.append(scalar)
                }
            case .text:
                switch scalar.value {
                case 27: mode = .escape
                case 8: column = max(0, column - 1)
                case 9: column = min(4096, (column / 8 + 1) * 8)
                case 10, 11, 12: advance()
                case 13: column = 0
                case 0...31, 127...159: break
                default: write(scalar)
                }
            }
        }
    }

    private mutating func advance() {
        column = 0
        row += 1
        if row == lines.count { lines.append([]) }
        trim()
    }

    private mutating func trim() {
        while (lines.count > 1200 || cells > 96 * 1024) && lines.count > 1 {
            cells -= lines.removeFirst().count
            row = max(0, row - 1)
            discarded += 1
        }
    }

    private mutating func write(_ scalar: Unicode.Scalar) {
        let code = scalar.value
        if scalar.properties.generalCategory == .nonspacingMark || code == 0x200d {
            var index = column - 1
            if lines[row].indices.contains(index), lines[row][index].text.isEmpty { index -= 1 }
            if lines[row].indices.contains(index), lines[row][index].text.utf8.count < 32 {
                lines[row][index].text.unicodeScalars.append(scalar)
            }
            return
        }
        let wide = (0x2e80...0xa4cf).contains(code) || (0xac00...0xd7a3).contains(code) ||
            (0xf900...0xfaff).contains(code) || (0xff01...0xff60).contains(code) || (0x1f300...0x1faff).contains(code) ||
            (0x20000...0x3ffff).contains(code)
        let width = wide ? 2 : 1
        if column + width > (grid?.cols ?? 4096) { advance() }
        let end = column + width
        if end > lines[row].count {
            let count = end - lines[row].count
            lines[row].append(contentsOf: repeatElement(Cell(), count: count))
            cells += count
        }
        if column > 0 && lines[row][column].text.isEmpty { lines[row][column - 1] = Cell() }
        if lines[row][end - 1].wide, end < lines[row].count { lines[row][end] = Cell() }
        lines[row][column] = Cell(text: String(scalar), color: color, wide: wide)
        if wide { lines[row][column + 1] = Cell(text: "") }
        column = end
        if cells > 96 * 1024 { trim() }
    }

    private mutating func apply(_ final: Unicode.Scalar) {
        let values = params.split(separator: ";", omittingEmptySubsequences: false).map { min(4096, max(0, Int($0) ?? 0)) }
        let first = values.first ?? 0
        let count = max(1, first)
        let top = max(0, lines.count - (grid?.rows ?? 500))
        switch final {
        case "m":
            var index = 0
            if values.isEmpty { color = nil }
            while index < values.count {
                switch values[index] {
                case 0, 39: color = nil
                case 30...37: color = values[index] - 30
                case 90...97: color = values[index] - 82
                case 38, 48:
                    if index + 1 < values.count { index += values[index + 1] == 2 ? 4 : 2 }
                default: break
                }
                index += 1
            }
        case "K": eraseLine(first)
        case "J":
            if first == 2 || first == 3 {
                lines = [[]]
                cells = 0
                row = 0
                column = 0
            } else if first == 0 {
                eraseLine(0)
                while lines.count > row + 1 { cells -= lines.removeLast().count }
            }
        case "A": row = max(top, row - count)
        case "B": move(to: min(top + (grid?.rows ?? 500) - 1, row + count))
        case "C": column = min(4096, column + count)
        case "D": column = max(0, column - count)
        case "G": column = count - 1
        case "H", "f":
            move(to: top + min(count, grid?.rows ?? 500) - 1)
            column = max(0, (values.dropFirst().first ?? 1) - 1)
        case "h", "l": if params == "?1049" || params == "?47" { simplified = true }
        case "n", "c", "t", "q": break
        default: simplified = true
        }
    }

    private mutating func move(to index: Int) {
        while lines.count <= index { lines.append([]) }
        row = index
        trim()
    }

    private mutating func eraseLine(_ kind: Int) {
        if kind == 1 {
            for index in 0..<min(column + 1, lines[row].count) { lines[row][index] = Cell() }
        } else {
            let count = kind == 2 ? lines[row].count : max(0, lines[row].count - column)
            lines[row].removeLast(count)
            cells -= count
        }
    }

    var text: TerminalText {
        var string = ""
        var colors: [TerminalText.ColorRun] = []
        var offset = 0
        var runStart = 0
        var current: Int?
        func flush() {
            if let current, offset > runStart, colors.count < 4096 {
                colors.append(.init(range: NSRange(location: runStart, length: offset - runStart), index: current))
            }
            runStart = offset
        }
        for (index, line) in lines.enumerated() {
            if index > 0 { string.append("\n"); offset += 1 }
            for cell in line where !cell.text.isEmpty {
                if current != cell.color { flush(); current = cell.color }
                string += cell.text
                offset += cell.text.utf16.count
            }
        }
        flush()
        return TerminalText(string: string, colors: colors, truncated: discarded > 0,
                            simplified: simplified || colors.count >= 4096, discardedLines: discarded)
    }
}
