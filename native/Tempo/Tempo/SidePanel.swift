import CoreMedia
import SwiftUI

/// Beside the film: what is selected, or spare clips to put in.
struct SidePanel: View {
    let reviewer: Reviewer
    @AppStorage("panelTab") private var tab = "info"

    var body: some View {
        VStack(spacing: 0) {
            Picker("面板", selection: $tab) {
                Text("資訊").tag("info")
                Text("備用池 \(reviewer.store.catalog.counts[.maybe] ?? 0)").tag("pool")
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(10)
            Divider()
            if tab == "pool" { Pool(reviewer: reviewer) } else { Inspector(reviewer: reviewer) }
        }
        .onChange(of: tab, initial: true) { reviewer.poolShown = tab == "pool" }
        .onDisappear { reviewer.poolShown = false }
    }
}

/// Spare clips, dragged between shots or added behind the selected one.
private struct Pool: View {
    let reviewer: Reviewer

    var body: some View {
        let clips = reviewer.store.catalog.clips.filter { $0.mark == .maybe }
        if clips.isEmpty {
            Text("挑片時按 C 的素材會放在這裡，可以直接拖進故事板。")
                .font(.callout).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                .padding(20).frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(clips) { clip in
                        ClipTile(reviewer: reviewer, clip: clip, film: false, height: nil)
                            .contextMenu {
                                Button("加到選取的片段後面") { reviewer.review(clip: clip.id, as: .keep, at: reviewer.slotAfterSelection) }
                                Button("移回未審") { reviewer.review(clip: clip.id, as: .unreviewed) }
                                Button("排除") { reviewer.review(clip: clip.id, as: .reject) }
                            }
                    }
                }
                .padding(10)
            }
        }
    }
}

private struct Inspector: View {
    let reviewer: Reviewer

    var body: some View {
        let catalog = reviewer.store.catalog
        let cards = reviewer.chosenCards.filter { catalog.shot($0) != nil }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if cards.isEmpty { FilmInfo(reviewer: reviewer) } else { CardInfo(reviewer: reviewer, cards: cards) }
            }
            .font(.callout)
            .controlSize(.small)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

struct InfoRow<Value: View>: View {
    let name: String
    @ViewBuilder let value: Value

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(Theme.secondary)
            Spacer(minLength: 8)
            value.monospacedDigit()
        }
    }
}

/// With nothing selected: the chapter, its music, and settings of the whole film.
private struct FilmInfo: View {
    let reviewer: Reviewer

    private var store: ProjectStore { reviewer.store }

    var body: some View {
        let project = store.project, shots = store.catalog.shots
        let chapter = reviewer.chapter.flatMap(project.chapterIndex).map { project.chapters[$0] }
        if project.showsChapters, let chapter {
            let own = shots.filter { $0.chapter == chapter.id }
            HStack {
                ChapterName(store: store, chapter: chapter).font(.headline)
                Spacer()
                Menu { ChapterMenu(reviewer: reviewer, chapter: chapter) } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.button).fixedSize().accessibilityLabel("章節選單")
            }
            InfoRow(name: "片段") { Text("\(own.count) 段") }
            InfoRow(name: "長度") { Text(length(own)) }
            music(project.groupIndex(ofChapter: chapter.id).map { project.musicGroups[$0] }, chapters: [chapter.id])
            Toggle("僅原音", isOn: bind(chapter, \.originalOnly))
            TitleCardEditor(store: store, chapter: chapter)
            TextField("氣氛，例如 清晨的薄霧", text: Binding(get: { chapter.mood ?? "" }, set: { text in
                edit(chapter, "章節氣氛", gesture: "mood") { $0.mood = text.isEmpty ? nil : text }
            }))
            .textFieldStyle(.roundedBorder)
            .help("寫作曲說明時會用到")
            Divider()
        }
        Text("整部片").font(.headline)
        InfoRow(name: "片段") { Text("\(shots.count) 段") }
        InfoRow(name: "總長") { Text(length(shots)) }
        if let target = project.brief?.target { InfoRow(name: "目標") { Text(target.name) } }
        if !project.showsChapters { music(project.musicGroups.first, chapters: project.chapterOrder) }
        Divider()
        PortraitPicker(title: "直向畫面", value: project.portrait ?? .init()) { next in store.edit("直向畫面", gesture: "portrait") { $0.portrait = next } }
        InfoRow(name: "原音接縫") {
            Picker("原音接縫", selection: Binding(get: { project.soundJoin ?? Project.usualSoundJoin }, set: { value in store.edit("原音接縫") { $0.soundJoin = value } })) {
                Text("直接切換").tag(0)
                ForEach([300, 500, 800, 1200], id: \.self) { Text(String(format: "%.1f 秒", Double($0) / 1000)).tag($0) }
            }
            .labelsHidden().fixedSize()
        }
        Toggle("片尾淡出", isOn: Binding(get: { project.fadesOut == true }, set: { on in store.edit("片尾淡出") { $0.fadesOut = on ? true : nil } }))
        PhotoStylePicker(title: "照片風格", value: project.photoStyle ?? .init()) { next in store.edit("照片風格") { $0.photoStyle = next } }
        FontPicker(title: "文字", value: project.captionFont ?? .sans) { next in store.edit("文字字體") { $0.captionFont = next } }
    }

    private func length(_ shots: [Shot]) -> String { RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +)).clock }

    private func edit(_ chapter: Project.Chapter, _ name: String, gesture: String? = nil, _ change: (inout Project.Chapter) -> Void) {
        store.edit(name, gesture: gesture.map { $0 + chapter.id.uuidString }) { project in
            if let index = project.chapterIndex(chapter.id) { change(&project.chapters[index]) }
        }
    }

    private func bind(_ chapter: Project.Chapter, _ path: WritableKeyPath<Project.Chapter, Bool?>) -> Binding<Bool> {
        Binding(get: { chapter[keyPath: path] == true }, set: { on in edit(chapter, "僅原音") { $0[keyPath: path] = on ? true : nil } })
    }

    @ViewBuilder private func music(_ group: Project.MusicGroup?, chapters: [UUID]) -> some View {
        if let group {
            InfoRow(name: "配樂") {
                Button(group.name) { reviewer.sheet = .music(.group(group.id)) }.lineLimit(1).truncationMode(.middle)
            }
            if let pace = group.pace { InfoRow(name: "節奏") { Text("\(Int(pace.tempo.rounded())) BPM · 每格 \(pace.slot) 拍") } }
            if let total = group.musicLength {
                let used = Int(store.catalog.shots.filter { $0.group == group.id }.map(\.frames).reduce(0, +) * 1000 / 60)
                InfoRow(name: used <= total ? "配樂剩餘" : "超出配樂") {
                    Text(TimeInterval(abs(total - used)) / 1000, format: .clockShort).foregroundStyle(used <= total ? Theme.text : Theme.maybe)
                }
            }
        } else {
            InfoRow(name: "配樂") { Button("加入配樂") { reviewer.sheet = .music(.chapters(chapters, songs: [])) } }
        }
    }
}

extension ClosedRange where Bound == Int {
    /// Seconds as whole minutes.
    var name: String { lowerBound == upperBound ? "\(lowerBound / 60) 分鐘" : "\(lowerBound / 60)～\(upperBound / 60) 分鐘" }
}

private struct TitleCardEditor: View {
    let store: ProjectStore
    let chapter: Project.Chapter

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("在開頭顯示章節標題", isOn: Binding(get: { chapter.titleCard != nil }, set: { on in
                edit { $0.titleCard = on ? .init(detail: store.titleDetail(of: chapter.id), font: store.project.captionFont ?? .sans) : nil }
            }))
            if let card = chapter.titleCard {
                TextField("日期、地點，可以留空", text: Binding(get: { card.detail ?? "" }, set: { text in
                    edit("titleDetail") { $0.titleCard?.detail = text.isEmpty ? nil : text }
                }))
                .textFieldStyle(.roundedBorder)
                FontPicker(title: "字體", value: card.font) { next in edit { $0.titleCard?.font = next } }
            }
        }
    }

    private func edit(_ gesture: String? = nil, _ change: (inout Project.Chapter) -> Void) {
        store.edit("章節標題", gesture: gesture.map { $0 + chapter.id.uuidString }) { project in
            if let index = project.chapterIndex(chapter.id) { change(&project.chapters[index]) }
        }
    }
}

// MARK: - One or more cards

private struct CardInfo: View {
    let reviewer: Reviewer
    let cards: [UUID]
    @State private var details = false

    private var catalog: Catalog { reviewer.store.catalog }

    /// The value all cards share. Nil when they differ.
    private func common<T: Equatable>(_ value: (Project.Card) -> T) -> T? {
        let all = cards.compactMap(catalog.card).map(value)
        return all.allSatisfy { $0 == all.first } ? all.first : nil
    }

    var body: some View {
        let shots = cards.compactMap(catalog.shot), one = cards.count == 1 ? cards[0] : nil
        let clip = one.flatMap(catalog.clip(ofCard:))
        VStack(alignment: .leading, spacing: 3) {
            Text(one.map(catalog.name(ofCard:)) ?? "已選 \(cards.count) 段").font(.headline).lineLimit(1).truncationMode(.middle)
            if let clip { Text(clip.title).font(.caption).foregroundStyle(Theme.secondary).help(clip.name) }
        }
        lengths(shots)
        if let one, let shot = shots.first, shot.status == .short || catalog.card(one)?.needsAlign == true {
            ShortChoices(reviewer: reviewer, card: one, shot: shot)
        }
        if let one, !shots[0].isStill {
            Button("精修取用範圍　E", systemImage: "crop") { reviewer.refine(one) }
        }
        if shots.contains(where: { !$0.isStill }) {
            Divider()
            sound
        }
        Divider()
        TransitionPicker(reviewer: reviewer, cards: cards)
        if let one, let card = catalog.card(one) {
            if card.photo != nil {
                Divider()
                PhotoEditor(reviewer: reviewer, id: one, card: card)
            }
            if let color = card.color {
                Divider()
                ColorEditor(reviewer: reviewer, id: one, hex: color)
            }
        }
        if cards.allSatisfy({ catalog.clip(ofCard: $0)?.portrait == true }) {
            Divider()
            PortraitPicker(title: "直向畫面", value: (common { $0.portrait } ?? nil) ?? (reviewer.store.project.portrait ?? Project.Portrait())) { next in
                reviewer.change(cards, "直向畫面", gesture: "portrait") { $0.portrait = next }
            }
        }
        if let clip {
            Divider()
            source(clip)
        }
    }

    @ViewBuilder private func lengths(_ shots: [Shot]) -> some View {
        let seconds = Double(shots.map(\.frames).reduce(0, +)) / 60
        let paced = cards.allSatisfy { reviewer.store.project.group(ofCard: $0)?.pace != nil }
        InfoRow(name: cards.count == 1 ? "長度" : "合計") {
            HStack(spacing: 4) {
                if cards.count == 1 || !paced {
                    Button { reviewer.stepChosenSeconds(-1) } label: { Image(systemName: "minus").frame(width: 14) }.accessibilityLabel("縮短")
                }
                Text(String(format: "%.2f 秒", seconds))
                if cards.count == 1 || !paced {
                    Button { reviewer.stepChosenSeconds(1) } label: { Image(systemName: "plus").frame(width: 14) }.accessibilityLabel("加長")
                }
            }
        }
        if paced {
            InfoRow(name: "拍數") {
                Menu {
                    ForEach([1, 2, 4, 6, 8, 12, 16], id: \.self) { count in Button("\(count) 拍") { reviewer.setChosenBeats(count) } }
                } label: { Text(reviewer.chosenBeats.map { "\($0) 拍" } ?? "—") }
                    .menuStyle(.button).fixedSize().accessibilityLabel("拍數")
            }
        }
    }

    private var isLoud: Bool {
        !cards.isEmpty && cards.allSatisfy { reviewer.catalog.clip(ofCard: $0)?.findings.isLoud == true }
    }

    @ViewBuilder private var sound: some View {
        let muted = common(\.muted), volume = common(\.volume), choice = common(\.sound)
        InfoRow(name: "原音") {
            HStack {
                Slider(value: Binding(get: { volume ?? 0.3 }, set: { next in
                    reviewer.change(cards, "原音音量", gesture: "volume") {
                        $0.volume = (next * 20).rounded() / 20
                        $0.muted = false
                    }
                }), in: 0...1)
                .frame(width: 90).accessibilityLabel("原音音量")
                .opacity(muted == true ? 0.4 : 1)
                Text(muted == true ? "靜音" : volume.map { "\(Int(($0 * 100).rounded()))%" } ?? "—").frame(width: 38, alignment: .trailing)
                Button { reviewer.change(cards, "靜音") { $0.muted = muted != true } } label: {
                    Image(systemName: muted == true ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 18)
                }
                .buttonStyle(.plain).accessibilityLabel(muted == true ? "開啟原音" : "靜音")
            }
        }
        if common(\.quieted) == true {
            HStack {
                Text("這裡很吵，自動只留配樂").foregroundStyle(Theme.secondary)
                Spacer(minLength: 0)
                Button("改回") { reviewer.change(cards, "開啟原音") { $0.muted = false } }.controlSize(.small)
            }
            .font(.caption)
        } else if muted == false, choice == .some(nil), isLoud {
            HStack {
                Text("原音很大聲，可能是吵雜，也可能是水聲或風聲").foregroundStyle(Theme.secondary)
                Spacer(minLength: 0)
                Button("只留配樂") { reviewer.change(cards, "靜音") { $0.muted = true } }.controlSize(.small)
            }
            .font(.caption)
        }
        InfoRow(name: "配樂退讓") {
            Picker("配樂退讓", selection: Binding(get: { choice.map { $0?.rawValue ?? "none" } ?? "mixed" }, set: { next in
                guard next != "mixed" else { return }
                reviewer.change(cards, "配樂退讓") { $0.sound = Project.Card.Sound(rawValue: next) }
            })) {
                if choice == nil { Text("—").tag("mixed") }
                Text("不退讓").tag("none")
                Text("僅原音").tag(Project.Card.Sound.originalOnly.rawValue)
                Text("原音呼吸，配樂 15%").tag(Project.Card.Sound.breathe.rawValue)
                Text("原音呼吸，配樂靜音").tag(Project.Card.Sound.breatheSilent.rawValue)
            }
            .labelsHidden().fixedSize()
        }
        .help("僅原音只讓配樂退到靜音，原音音量不變。原音呼吸另外把原音拉到 100%。")
    }

    private func source(_ clip: Catalog.Clip) -> some View {
        DisclosureGroup("來源", isExpanded: $details) {
            VStack(alignment: .leading, spacing: 8) {
                InfoRow(name: "檔名") { Text(clip.name).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                if let camera = clip.camera { InfoRow(name: "相機") { Text(camera) } }
                if let context = clip.context { InfoRow(name: "拍攝") { Text("\(context.date) \(context.clock)") } }
                if let note = clip.segment.note { Text(note).frame(maxWidth: .infinity, alignment: .leading) }
                HStack {
                    Button("在挑片顯示") { if let card = cards.first { reviewer.revealSource(of: card) } }
                    Button("標題與註記　N") { reviewer.sheet = .note(clip.id) }
                }
            }
            .padding(.top, 8)
        }
    }
}

/// Ways out for a shot that is too short for its beats. Only what is possible is offered, and it says what comes out.
private struct ShortChoices: View {
    let reviewer: Reviewer
    let card: UUID
    let shot: Shot

    var body: some View {
        let project = reviewer.store.project
        let framing = Framing(card, in: project)
        let options = [8, 4, 2, 1].compactMap { beats -> (beats: Int, next: Framing)? in
            guard var next = framing, next.setBeats(beats) else { return nil }
            return (beats, next)
        }
        VStack(alignment: .leading, spacing: 8) {
            Label(shot.status == .short ? "只有 \(seconds(shot.frames)) 秒，對不到拍子" : "換過配樂，還沒對拍",
                  systemImage: shot.status == .short ? "exclamationmark.triangle" : "metronome")
                .foregroundStyle(shot.status == .short ? .orange : Theme.secondary)
            ForEach(options.prefix(3), id: \.beats) { option in
                let longer = option.next.trim.frameCount > shot.frames
                Button("\(longer ? "前後延長到" : "取") \(option.beats) 拍，\(seconds(option.next.trim.frameCount)) 秒") {
                    reviewer.store.edit("調整長度") { $0.apply(option.next) }
                }
            }
            Button("維持 \(seconds(shot.frames)) 秒，不對拍") {
                guard var next = framing else { return }
                if !next.isFree { next.toggleFree() }
                reviewer.store.edit("自由長度") { $0.apply(next) }
            }
            if !shot.isStill { Button("改為備用") { reviewer.review(.maybe, .card(card)) } }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: .rect(cornerRadius: 7))
    }

    private func seconds(_ frames: Int64) -> String { String(format: "%.2f", Double(frames) / 60) }
}

extension Reviewer {
    /// One step for every chosen card: a beat step where there is a rhythm, or a second without one.
    func stepChosenSeconds(_ direction: Int) {
        endReframing()
        let fine = NSEvent.sentModifiers.contains(.shift)
        store.edit("調整長度") { project in
            for card in chosenCards {
                guard var framing = Framing(card, in: project) else { continue }
                if framing.step(direction, fine: fine) { project.apply(framing) }
            }
        }
    }
}

struct PortraitPicker: View {
    let title: String
    let value: Project.Portrait
    let set: (Project.Portrait) -> Void

    var body: some View {
        InfoRow(name: title) {
            Picker(title, selection: Binding(get: { value.fill }, set: { set(.init(fill: $0, offset: value.offset)) })) {
                Text("模糊背景").tag(Project.Portrait.Fill.blur)
                Text("裁切滿版").tag(Project.Portrait.Fill.crop)
                Text("保留黑邊").tag(Project.Portrait.Fill.black)
            }
            .labelsHidden().fixedSize()
        }
        if value.fill == .crop {
            InfoRow(name: "上下位置") {
                Slider(value: Binding(get: { value.offset }, set: { set(.init(fill: .crop, offset: ($0 * 50).rounded() / 50)) }), in: 0...1)
                    .frame(width: 130).accessibilityLabel("裁切的上下位置")
            }
        }
    }
}

struct FontPicker: View {
    let title: String
    let value: Project.CaptionFont
    let set: (Project.CaptionFont) -> Void

    var body: some View {
        InfoRow(name: title) {
            Picker(title, selection: Binding(get: { value }, set: set)) {
                Text("無襯線").tag(Project.CaptionFont.sans)
                Text("打字機").tag(Project.CaptionFont.mono)
                Text("明體").tag(Project.CaptionFont.serif)
            }
            .labelsHidden().fixedSize()
        }
    }
}

struct PhotoStylePicker: View {
    let title: String
    let value: Project.PhotoStyle
    let set: (Project.PhotoStyle) -> Void

    var body: some View {
        InfoRow(name: title) {
            Picker(title, selection: Binding(get: { value.look }, set: { look in
                var next = value
                next.look = look
                // Framed pictures hold still until the user wants otherwise.
                next.motion = look == .full ? .zoomIn : .still
                set(next)
            })) {
                Text("滿版").tag(Project.PhotoStyle.Look.full)
                Text("黑底畫廊").tag(Project.PhotoStyle.Look.gallery)
                Text("白邊相紙").tag(Project.PhotoStyle.Look.print)
                Text("拍立得").tag(Project.PhotoStyle.Look.polaroid)
            }
            .labelsHidden().fixedSize()
        }
        InfoRow(name: "動態") {
            Picker("動態", selection: Binding(get: { value.motion }, set: { motion in
                var next = value
                next.motion = motion
                set(next)
            })) {
                Text("緩慢拉近").tag(Project.PhotoStyle.Motion.zoomIn)
                Text("緩慢拉遠").tag(Project.PhotoStyle.Motion.zoomOut)
                Text("微幅橫移").tag(Project.PhotoStyle.Motion.pan)
                Text("靜止").tag(Project.PhotoStyle.Motion.still)
            }
            .labelsHidden().fixedSize()
        }
        if value.look == .gallery {
            Toggle("象牙白細框", isOn: Binding(get: { value.line }, set: { on in
                var next = value
                next.line = on
                set(next)
            }))
        }
    }
}

private struct PhotoEditor: View {
    let reviewer: Reviewer
    let id: UUID
    let card: Project.Card

    var body: some View {
        let project = reviewer.store.project, photo = card.photo!
        let style = photo.style ?? project.photoStyle ?? .init()
        PhotoStylePicker(title: "風格", value: style) { next in change("照片風格") { $0.style = next } }
        if photo.style != nil { Button("改回專案預設") { change("照片風格") { $0.style = nil } } }
        if style.look == .full {
            Text("滿版不放文字。換成畫廊、相紙或拍立得就能加一句話。").font(.caption).foregroundStyle(Theme.secondary)
        } else {
            TextField("一句話", text: Binding(get: { photo.caption ?? "" }, set: { text in
                change("照片說明", gesture: "caption") { $0.caption = text.isEmpty ? nil : text }
            }), axis: .vertical)
            .textFieldStyle(.roundedBorder).lineLimit(1...3)
            Button("帶入日期、地點與海拔", systemImage: "wand.and.stars") {
                Task {
                    guard let text = await reviewer.store.captionDraft(for: photo) else { return reviewer.say("這張照片沒有拍攝時間或位置") }
                    change("照片說明") { $0.caption = text }
                }
            }
            FontPicker(title: "字體", value: photo.font ?? project.captionFont ?? .sans) { next in change("照片字體") { $0.font = next } }
        }
        if style.look == .full {
            PortraitPicker(title: "直向照片", value: card.portrait ?? project.portrait ?? .init()) { next in
                reviewer.change([id], "直向畫面", gesture: "portrait") { $0.portrait = next }
            }
        }
    }

    private func change(_ name: String, gesture: String? = nil, _ change: (inout Project.Photo) -> Void) {
        reviewer.change([id], name, gesture: gesture) { card in
            guard var photo = card.photo else { return }
            change(&photo)
            card.photo = photo
        }
    }
}

private struct ColorEditor: View {
    let reviewer: Reviewer
    let id: UUID
    let hex: String

    var body: some View {
        InfoRow(name: "顏色") {
            HStack {
                Button("黑") { set("000000") }
                Button("白") { set("ffffff") }
                ColorPicker("顏色", selection: Binding(get: { Color(nsColor: NSColor(hex: hex)) }, set: { set(NSColor($0).hex) }), supportsOpacity: false)
                    .labelsHidden()
            }
        }
    }

    private func set(_ next: String) { reviewer.change([id], "顏色", gesture: "color") { $0.color = next } }
}
