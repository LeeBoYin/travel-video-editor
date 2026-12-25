import Foundation
import Observation
import Security
import SwiftUI

/// A key kept in the login keychain, never in the project or in preferences.
struct KeychainKey {
    var service = "Tempo.ElevenLabs"

    private var query: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "api-key"] }

    /// Asks only whether it is there, which never needs the user's permission.
    var exists: Bool { SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess }

    func read() -> String? {
        var result: CFTypeRef?
        guard SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &result) == errSecSuccess else { return nil }
        return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    func save(_ key: String) throws {
        remove()
        let status = SecItemAdd(query.merging([kSecValueData: Data(key.utf8), kSecAttrLabel: "Tempo ElevenLabs API Key"]) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    func remove() { SecItemDelete(query as CFDictionary) }
}

/// Everything that is sent to ElevenLabs for one piece of music, and nothing more.
struct MusicOrder: Encodable, Equatable {
    struct Chunk: Encodable, Equatable {
        var text: String
        var duration_ms: Int
        var positive_styles: [String]
        var negative_styles = ["vocals", "spoken word"]
    }

    struct Plan: Encodable, Equatable { var chunks: [Chunk] }

    var composition_plan: Plan
    /// The service would fall back to a model that is being retired.
    var model_id = "music_v2_5"

    static let shortest = 3_000, longestChunk = 120_000, longest = 600_000, mostChunks = 30
    /// US dollars, checked on 2026-12-25.
    static let pricePerMinute = 0.15

    var length: Int { composition_plan.chunks.map(\.duration_ms).reduce(0, +) }
    var cost: Double { Double(length) / 60_000 * Self.pricePerMinute }

    /// The same words that go out, for reading before agreeing.
    var outline: String {
        var time = 0
        return (["model: \(model_id)"] + composition_plan.chunks.map { chunk in
            defer { time += chunk.duration_ms }
            return """
                \(ScorePlan.clock(time))–\(ScorePlan.clock(time + chunk.duration_ms))  \(chunk.text)
                  + \(chunk.positive_styles.joined(separator: "; "))
                  − \(chunk.negative_styles.joined(separator: "; "))
                """
        }).joined(separator: "\n")
    }
}

extension ScorePlan {
    private func shared(_ style: String) -> [String] {
        let style = style.split(whereSeparator: { ",;，；、\n".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return ["instrumental"] + style + (tempo.map { ["\(Int($0.rounded())) BPM", "4/4", "clear steady beat"] } ?? [])
    }

    /// 30 to 45 seconds of whole bars that can repeat while the film is still being arranged.
    func draftOrder(style: String) -> MusicOrder {
        let bar = 240_000 / (tempo ?? 100)
        let bars = [16.0, 12, 8].first { $0 * bar <= 45_000 } ?? 8
        let length = min(max(Int((bars * bar).rounded()), MusicOrder.shortest), MusicOrder.longestChunk)
        return MusicOrder(composition_plan: .init(chunks: [
            .init(text: "[Loop]", duration_ms: length,
                  positive_styles: shared(style) + ["seamless loop", "even energy from start to end", "polished production"],
                  negative_styles: ["vocals", "spoken word", "intro", "fade out", "ending"])
        ]))
    }

    /// Nil when the film is too short or too long for one piece.
    func order(style: String, _ choices: Choices) -> MusicOrder? {
        guard (MusicOrder.shortest...MusicOrder.longest).contains(length) else { return nil }
        var parts = sections.map { ($0, $0.range.count) }
        // The service takes parts of 3 to 120 seconds, 30 at most.
        while parts.count > 1, let short = parts.indices.min(by: { parts[$0].1 < parts[$1].1 }),
              parts[short].1 < MusicOrder.shortest || parts.count > MusicOrder.mostChunks {
            let into = short == 0 ? 1 : short - 1
            parts[into].1 += parts[short].1
            parts.remove(at: short)
        }
        var chunks: [MusicOrder.Chunk] = []
        for (section, length) in parts {
            var styles = [section.originalOnly ? "very quiet, sparse and thin" : section.energy.text]
            if choices.motion, let motion = section.motion { styles.append(motion) }
            if choices.light, let light = section.light { styles.append(light) }
            if choices.moods, let mood = section.mood { styles.append(mood) }
            let pieces = (length + MusicOrder.longestChunk - 1) / MusicOrder.longestChunk
            for piece in 0..<pieces {
                chunks.append(.init(text: "[\(choices.names ? String(section.name.prefix(90)) : section.energy.rawValue.capitalized)]",
                                    duration_ms: length * (piece + 1) / pieces - length * piece / pieces, positive_styles: styles))
            }
        }
        guard !chunks.isEmpty, chunks.count <= MusicOrder.mostChunks else { return nil }
        // The first part sets the tone of the whole piece.
        chunks[0].positive_styles = shared(style) + ["one main theme throughout", "polished production"] + chunks[0].positive_styles
        if chunks.count > 1 { chunks[chunks.count - 1].positive_styles.append("natural complete ending") }
        return MusicOrder(composition_plan: .init(chunks: chunks))
    }
}

/// Has music made with the user's own ElevenLabs account. Runs only when the user asks, once for each time they agree.
@MainActor @Observable
final class Composer {
    enum State: Equatable {
        case idle
        case working(since: Date)
        case done(URL, loops: Bool)
        case failed(String)
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static let enabledKey = "aiMusic"

    private(set) var state = State.idle
    private(set) var group: UUID?
    private(set) var hasKey: Bool
    let key: KeychainKey
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private let session: URLSession

    init(key: KeychainKey = .init(), session: URLSession? = nil) {
        self.key = key
        hasKey = key.exists
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        self.session = session ?? URLSession(configuration: configuration)
    }

    var isWorking: Bool { if case .working = state { true } else { false } }

    func setKey(_ text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { key.remove() } else { try key.save(text) }
        hasKey = key.exists
    }

    func make(_ order: MusicOrder, for group: UUID, loops: Bool, into folder: URL) {
        guard !isWorking else { return }
        guard let secret = key.read() else {
            state = .failed("讀不到鑰匙圈裡的金鑰，請到設定重新輸入。")
            return
        }
        self.group = group
        state = .working(since: .now)
        let session = session
        work = Task {
            do {
                let data = try await Self.fetch(order, key: secret, session: session)
                // Paid for already, so it is kept even if the window has moved on.
                let stamp = Date.now.formatted(.verbatim("\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: .current))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appending(path: "\(loops ? "AI 草稿" : "AI 配樂") \(stamp).mp3")
                try data.write(to: file, options: .withoutOverwriting)
                state = .done(file, loops: loops)
            } catch is CancellationError {
                state = .idle
            } catch let error as URLError where error.code == .cancelled {
                state = .idle
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() { work?.cancel() }

    func dismiss() {
        guard !isWorking else { return }
        state = .idle
        group = nil
    }

    func finish() async { await work?.value }

    nonisolated static func request(_ order: MusicOrder, key: String) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/music")!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(order)
        return request
    }

    nonisolated private static func fetch(_ order: MusicOrder, key: String, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(for: request(order, key: key))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure(explain(status, data)) }
        guard data.count > 1000 else { throw Failure("ElevenLabs 沒有傳回音檔。") }
        return data
    }

    nonisolated static func explain(_ status: Int, _ data: Data) -> String {
        struct Reply: Decodable {
            struct Detail: Decodable { var status: String?; var code: String?; var message: String? }
            var detail: Detail
        }
        let detail = (try? JSONDecoder().decode(Reply.self, from: data))?.detail
        let extra = detail?.message.map { "\n\($0.prefix(300))" } ?? ""
        return switch (status, detail?.status ?? detail?.code) {
        case (_, "bad_composition_plan"), (_, "bad_prompt"): "ElevenLabs 不接受這份說明，可能提到了歌手、歌名或歌詞。改一下曲風再試。" + extra
        case (401, _): "ElevenLabs 不接受這組金鑰，或金鑰沒有音樂的權限。" + extra
        case (402, _), (403, _): "這個 ElevenLabs 帳號目前不能製作音樂，可能需要付費方案或額度不足。" + extra
        case (429, _): "ElevenLabs 目前太忙，或超過帳號的同時製作數量。請稍後再試。" + extra
        default: "ElevenLabs 沒有做好（\(status)）。" + extra
        }
    }
}

/// The part of the brief sheet that has the music made.
struct ComposeSection: View {
    let reviewer: Reviewer
    let group: Project.MusicGroup
    let plan: ScorePlan
    let style: String
    let choices: ScorePlan.Choices
    let finished: Bool
    @State private var asking = false

    var body: some View {
        let composer = reviewer.composer, order = finished ? plan.order(style: style, choices) : plan.draftOrder(style: style)
        VStack(alignment: .leading, spacing: 10) {
            if let order {
                ScrollView { Text(order.outline).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) }
                    .frame(height: 170)
                    .background(Theme.card, in: .rect(cornerRadius: 7))
                HStack {
                    Text("只會送出上面這些文字。影片、照片、註記、位置與心率都不會送出。")
                    Spacer()
                    Text("\(ScorePlan.clock(order.length)) · 估計約 US$\(order.cost, specifier: "%.2f")").monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(plan.length > MusicOrder.longest ? "一首最長 10 分鐘。請把配樂群組拆成幾個，分別製作。" : "這段配樂底下的片段還不到 3 秒。先留用一些片段，或先做草稿循環。")
                    .foregroundStyle(.orange)
            }
            HStack {
                if composer.isWorking {
                    ProgressView().controlSize(.small)
                    Text("正在製作，可以先關閉這個視窗").foregroundStyle(.secondary)
                } else if case .failed(let message) = composer.state {
                    Text(message).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                }
                Spacer()
                if !composer.hasKey {
                    SettingsLink { Text("設定 ElevenLabs 金鑰…") }
                } else if let order, let folder = reviewer.store.url?.appending(path: "Music") {
                    Button("送到 ElevenLabs 製作…") { asking = true }
                        .disabled(composer.isWorking)
                        .confirmationDialog("把這份說明送到 ElevenLabs？", isPresented: $asking) {
                            Button("送出並製作") { composer.make(order, for: group.id, loops: !finished, into: folder) }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("長度 \(ScorePlan.clock(order.length))，估計約 US$\(order.cost, specifier: "%.2f")，由你的 ElevenLabs 帳號支付，實際金額以對方為準。送出後取消，仍可能計費。")
                        }
                }
            }
        }
    }
}

/// Tells when music is ready without opening anything over the user's work.
struct ComposerStatusView: View {
    let reviewer: Reviewer

    var body: some View {
        let composer = reviewer.composer
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                switch composer.state {
                case .idle: EmptyView()
                case .working(let since):
                    ProgressView().controlSize(.small)
                    Text("ElevenLabs 正在製作配樂")
                    Text(since, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { composer.cancel() }.help("已經送出的製作仍可能計費")
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                    Spacer()
                case .done(let url, let loops):
                    Label("配樂做好了，由 ElevenLabs 製作", systemImage: "checkmark.circle")
                    Spacer()
                    Button("試聽並套用…") {
                        guard let group = composer.group else { return }
                        reviewer.sheet = .music(.score(group, url, loops: loops))
                        composer.dismiss()
                    }
                    .disabled(!reviewer.store.project.musicGroups.contains { $0.id == composer.group })
                }
                if !composer.isWorking {
                    Button("關閉", systemImage: "xmark") { composer.dismiss() }.labelStyle(.iconOnly)
                        .help("做好的音檔留在專案檔裡")
                }
            }
            .padding(.horizontal).padding(.bottom, 8)
        }
        .background(.bar)
    }
}

/// The app's own settings, for now only about AI music.
struct SettingsView: View {
    let composer: Composer
    @AppStorage(Composer.enabledKey) private var enabled = true
    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        Form {
            Toggle("用 ElevenLabs 製作配樂", isOn: $enabled)
            if enabled {
                LabeledContent("API 金鑰") {
                    HStack {
                        SecureField("API 金鑰", text: $text, prompt: Text(composer.hasKey ? "已存在鑰匙圈" : "貼上金鑰")).labelsHidden()
                        Button("儲存") { set(text) }.disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                        if composer.hasKey { Button("移除") { set("") } }
                    }
                }
                if let problem { Text(problem).foregroundStyle(.orange) }
                Text("金鑰只存在這台 Mac 的鑰匙圈。費用由你的 ElevenLabs 帳號支付，需要付費方案，Pro 以下限個人使用。每次送出前都會先給你看內容和估計費用。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("關閉後仍可以複製作曲說明，再匯入做好的音檔。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func set(_ key: String) {
        do {
            try composer.setKey(key)
            text = ""
            problem = nil
        } catch { problem = "無法存入鑰匙圈：\(error.localizedDescription)" }
    }
}
