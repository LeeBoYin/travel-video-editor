import CoreGraphics
import Foundation
import FoundationModels

/// The language model that comes with the Mac. Nothing leaves this computer.
/// Everything it writes is a draft, and the app works the same without it.
enum LocalModel {
    enum State: Equatable {
        case ready
        /// Still downloading. It becomes ready by itself.
        case preparing
        case missing

        var note: String? {
            switch self {
            case .ready: nil
            case .preparing: "Mac 內建 AI 還在準備，標題草稿會晚一點補上。"
            case .missing: "這台 Mac 目前不能用內建 AI，標題改用時間、地點與海拔。可以到系統設定檢查儲存空間，以及系統與 Siri 的語言。"
            }
        }
    }

    static var state: State {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available: return model.supportsLocale(Locale(identifier: "zh-Hant-TW")) ? .ready : .missing
        case .unavailable(.modelNotReady): return .preparing
        case .unavailable: return .missing
        }
    }

    // MARK: Shots

    @Generable struct Shot {
        @Guide(description: "畫面主要內容，繁體中文，12 個字以內，只寫看得到的東西") var title: String
        @Guide(description: "一句話說明畫面裡有什麼、正在發生什麼，繁體中文，30 個字以內") var summary: String
    }

    /// Words that say more about a person than the film needs.
    private static let personal = /男|女|老人|老年|年輕|小孩|孩童|兒童|少年|夫妻|情侶|父|母/

    /// Nil when the model has nothing usable to say.
    static func describe(_ picture: CGImage, sport: String?) async throws -> (title: String, summary: String)? {
        let person = switch sport {
        case "cycling": "騎士"
        case "hiking", "climbing": "登山者"
        case "running": "跑者"
        default: "旅人"
        }
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: """
            你替旅行影片的單格畫面寫簡短的台灣繁體中文標題。只描述看得到的東西，不要猜地名。\
            人物一律寫「\(person)」，不要寫性別、年齡、身分或衣著。
            """)
        let shot = try await session.respond(generating: Shot.self) {
            "這是旅行途中拍的影片畫面。"
            Attachment(picture)
        }.content
        guard let title = clean(shot.title, 16) else { return nil }
        return (title, clean(shot.summary, 48) ?? title)
    }

    private static func clean(_ text: String, _ limit: Int) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "。.「」\"")))
        guard !text.isEmpty, text.count <= limit, text.firstMatch(of: personal) == nil else { return nil }
        return text
    }

    // MARK: Moments

    // Choosing one kind told views apart far better than a yes or no for each.
    @Generable struct Seen {
        @Guide(description: "山坡或山壁是否被夕陽或朝陽照成明顯的紅色、橘紅色") var redLight: Bool
        @Guide(description: "這張像不像從高處往下俯瞰整片高原或平原的大景，0 完全不像，10 非常像", .range(0...10)) var below: Int
        @Guide(description: "是否看得到山屋、旅館或其他建築") var lodge: Bool
        @Guide(description: "主要內容", .anyOf(["俯瞰低處", "遠山與天空", "稜線步道", "近處岩石", "道路", "水邊", "人物", "建築", "其他"])) var kind: String
    }

    static func check(_ picture: CGImage) async throws -> Sight {
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions:
            "你檢查旅行影片的單格畫面，只依看得到的內容回答，不確定就回答否。")
        let seen = try await session.respond(generating: Seen.self) {
            "檢查這張畫面。"
            Attachment(picture)
        }.content
        return Sight(redLight: seen.redLight, lodge: seen.lodge, below: Double(seen.below) / 10, kind: Sight.Kind(rawValue: seen.kind))
    }

    // MARK: Chapters

    @Generable struct Names {
        @Guide(description: "章節名稱，台灣繁體中文，每個 2 到 10 個字，彼此不同", .count(3)) var names: [String]
    }

    /// Three names to choose from.
    static func names(forChapter facts: String, shots: [String]) async throws -> [String] {
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: """
            你替旅行影片的章節取名。名稱要短、自然、像旅行者自己會寫的話，不誇張，不用標點。\
            只用提供的事實，不要編造地名或事件。
            """)
        // The smallest model holds about four thousand tokens.
        let room = SystemLanguageModel.default.contextSize > 4096 ? 24 : 10
        let step = max(1, shots.count / room)
        let list = stride(from: 0, to: shots.count, by: step).prefix(room).map { "- " + shots[$0] }.joined(separator: "\n")
        let names = try await session.respond(to: "事實：\(facts)\n畫面：\n\(list)", generating: Names.self).content.names
        var seen: Set<String> = []
        return names.compactMap { clean($0, 14) }.filter { seen.insert($0).inserted }
    }

    // MARK: Music

    @Generable struct Style {
        @Guide(description: "English music style for an instrumental film score: genre, mood and two or three instruments, under 20 words, no artist names")
        var style: String
    }

    static func style(feelings: [String], shots: [String]) async throws -> String? {
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions:
            "You write short style directions for instrumental travel film music. No vocals, no artist or song names, no places, no people.")
        let list = shots.prefix(12).joined(separator: "；")
        let style = try await session.respond(to: "想要的感覺：\(feelings.isEmpty ? "未指定" : feelings.joined(separator: "、"))\n畫面：\(list)",
                                              generating: Style.self).content.style
        let text = style.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text.count > 200 ? nil : text
    }
}
