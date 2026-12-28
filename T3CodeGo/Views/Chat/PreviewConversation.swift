/// 仅供显式打开的界面预览与 XCUITest 使用。没有连接 ID，不能写入真实线程缓存。
enum PreviewConversation: String, CaseIterable {
    case standard, long

    var messages: [PreviewMessage] {
        self == .standard ? Self.example : Self.longExample
    }

    private static let example: [PreviewMessage] = [
        .question("start", "收藏列表里有重复项，怎么查？"),
        .answer("source", "先检查**两页的边界**。如果上一页的末项也是下一页的首项，直接拼接就会重复。"),
        .question("identity", "应该按标题判断吗？"),
        .answer("key", "用每条记录的 `id`。同名记录可以是两份不同的收藏。"),
        .question("order", "我还想保留原来的顺序。"),
        .answer("sequence", "按原始顺序遍历，只把第一次遇到的 ID 加入结果。\n\n> 例如 A、B、A、C 会得到 A、B、C。"),
        .question("updates", "下一页到达时，怎么处理已经显示的项目？"),
        .answer("merge", "- 先收集已显示的 ID。\n- 依次检查新页的记录。\n- 只追加首次出现的条目。"),
        .question("cost", "每次都从头搜索列表吗？"),
        .answer("set", "可以用一个 `Set` 记录已出现的 ID。查找的平均时间复杂度是 **O(1)**。"),
        .question("sample", "给我一个 Swift 数组去重的例子。"),
        .answer("code", """
        按 ID 去重，保留首次出现的顺序。

        ```swift
        let ids = ["A", "B", "A", "C"]
        var seen = Set<String>()
        let unique = ids.filter {
            seen.insert($0).inserted
        }
        ```

        结果是 `["A", "B", "C"]`。
        """, steps: ["比对相邻两页的 ID", "检查重复项和原始顺序"])
    ]

    private static let longExample: [PreviewMessage] = {
        let earlier = (1...104).flatMap { index in
            [
                PreviewMessage.question("input-\(index)", "第 \(index) 组：\(index)、\(index + 1)、\(index)"),
                PreviewMessage.answer("result-\(index)", "依次保留 `\(index)` 和 `\(index + 1)`，跳过末尾的重复值。")
            ]
        }
        return earlier + example
    }()
}

enum PreviewMessage {
    case question(String, String)
    case answer(String, String, steps: [String] = [])

    var id: String {
        switch self {
        case .question(let id, _), .answer(let id, _, _): return id
        }
    }
}
