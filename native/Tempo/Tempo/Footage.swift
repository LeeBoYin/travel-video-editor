import SwiftUI

/// Where the footage comes from, whether its clocks are right, and which recordings cover it.
struct FootageView: View {
    let store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @State private var choosing: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("素材、時間與活動記錄").font(.title3.weight(.semibold))
                Spacer()
                if store.scanning { ProgressView().controlSize(.small) }
            }
            .padding(20)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    folders
                    cameras
                    activities
                }
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Text("素材只會被讀取，不會更動。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("重新建議章節") { if !store.suggestChapters() { store.problem = "目前的素材看不出可以分成幾章。" } }
                    .disabled(store.project.sources.isEmpty)
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 720, height: 620)
        .controlSize(.small)
    }

    // MARK: Folders

    private var folders: some View {
        section("素材資料夾") {
            Button("加入資料夾…", systemImage: "plus") { ProjectPanels.addFolders(to: store) }.disabled(store.scanning)
        } content: {
            ForEach(store.project.folders) { folder in
                let count = store.project.sources.filter { $0.location.folder == folder.id }.count
                let all = store.files.filter { $0.location.folder == folder.id }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: store.links[folder.id] == nil ? "folder.badge.questionmark" : "folder")
                        Text(folder.name).fontWeight(.medium)
                        Text(folder.only == nil ? "\(count) 支影片" : "使用 \(count)／\(all.count) 支").foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                        if store.links[folder.id] == nil { Button("重新指定…") { ProjectPanels.relink(folder, in: store) } }
                        else if all.count > 1 { Button(choosing == folder.id ? "收合" : "只用部分影片…") { choosing = choosing == folder.id ? nil : folder.id } }
                        Button("移除") { store.remove(folder) }.help("從專案移除，資料夾裡的檔案不受影響。可以復原")
                    }
                    if choosing == folder.id { FolderChoice(store: store, folder: folder, files: all) { choosing = nil } }
                }
                .padding(10).background(Theme.card, in: .rect(cornerRadius: 7))
            }
        }
    }

    // MARK: Cameras

    private var cameras: some View {
        let project = store.project, clock = store.clock
        let groups = Dictionary(grouping: project.sources.filter { $0.captured != nil }, by: project.camera(of:))
        let order = groups.keys.sorted { groups[$0]!.compactMap(\.time).min()! < groups[$1]!.compactMap(\.time).min()! }
        let untimed = project.sources.count { $0.captured == nil }
        return section("相機時間") {
            Picker("時區", selection: Binding(get: { project.zone }, set: { zone in
                store.edit("時區") { $0.zone = zone }
            })) {
                Text("自動（\(Self.zone(project.zoneOffset))）").tag(Int?.none)
                ForEach(Array(stride(from: -12 * 3600, through: 14 * 3600, by: 1800)), id: \.self) { Text(Self.zone($0)).tag(Int?.some($0)) }
            }
            .fixedSize()
        } content: {
            ForEach(order, id: \.self) { camera in
                let sources = groups[camera]!, times = sources.compactMap(\.time)
                let shift = sources[0].shift ?? 0, local = sources[0].info?.localClock == true
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(camera.model ?? "未知相機").fontWeight(.medium)
                        Text(project.folders.first { $0.id == camera.folder }?.name ?? "").foregroundStyle(.secondary)
                        Text("\(sources.count) 支").foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                        Text("\(clock.shortDate(times.min()!)) \(clock.clock(times.min()!)) ～ \(clock.shortDate(times.max()!)) \(clock.clock(times.max()!))").monospacedDigit()
                    }
                    HStack {
                        if local {
                            Label("這台相機沒有記錄時區。已自動校正，請確認時間對不對。", systemImage: "clock.badge.questionmark").foregroundStyle(.orange)
                        }
                        Spacer()
                        Text(shift == 0 ? "未調整" : "調整 \(Self.shift(shift))").monospacedDigit().foregroundStyle(.secondary)
                        step("−1 時", camera, shift - 3600)
                        step("−1 分", camera, shift - 60)
                        step("+1 分", camera, shift + 60)
                        step("+1 時", camera, shift + 3600)
                        if shift != 0 { Button("歸零") { set(camera, 0) } }
                    }
                }
                .padding(10).background(Theme.card, in: .rect(cornerRadius: 7))
            }
            if untimed > 0 { Text("\(untimed) 支影片沒有拍攝時間，排在素材庫最後。").foregroundStyle(.secondary) }
        }
    }

    private func step(_ name: String, _ camera: Project.Camera, _ seconds: Int) -> some View { Button(name) { set(camera, seconds) } }

    private func set(_ camera: Project.Camera, _ seconds: Int) {
        store.edit("校正相機時間", gesture: "shift \(camera)") { $0.shift(camera, by: seconds) }
    }

    private static func zone(_ seconds: Int) -> String {
        String(format: "GMT%@%d:%02d", seconds < 0 ? "−" : "+", abs(seconds) / 3600, abs(seconds) / 60 % 60)
    }

    private static func shift(_ seconds: Int) -> String {
        String(format: "%@%d:%02d:%02d", seconds < 0 ? "−" : "+", abs(seconds) / 3600, abs(seconds) / 60 % 60, abs(seconds) % 60)
    }

    // MARK: Activities

    private var activities: some View {
        let clock = store.clock, times = store.project.sources.compactMap(\.time)
        return section("活動記錄") {
            Button("加入 FIT、GPX、TCX…", systemImage: "plus") { ProjectPanels.addActivities(to: store) }.disabled(store.scanning)
        } content: {
            if store.project.activities.isEmpty {
                Text("沒有活動記錄也能剪片。加入後會用來寫出里程、海拔，並分出上山、山頂、下山。").foregroundStyle(.secondary)
            }
            ForEach(store.project.activities) { activity in
                let covered = times.count { activity.start <= $0 && $0 <= activity.end }
                HStack {
                    Image(systemName: activity.sport == "cycling" ? "bicycle" : "figure.hiking")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(clock.date(activity.start)) \(clock.clock(activity.start))～\(clock.clock(activity.end))").monospacedDigit()
                        Text(activity.name).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    if store.tracks[activity.id] == nil { Label("找不到檔案", systemImage: "questionmark.circle").foregroundStyle(.orange) }
                    Text(covered == 0 ? "沒有對到影片" : "對到 \(covered) 支影片").monospacedDigit().foregroundStyle(covered == 0 ? .orange : .secondary)
                    Toggle("使用", isOn: Binding(get: { activity.ignored != true }, set: { on in
                        store.edit("活動記錄") { project in
                            if let index = project.activities.firstIndex(where: { $0.id == activity.id }) { project.activities[index].ignored = on ? nil : true }
                        }
                    }))
                    Button("移除") { store.removeActivity(activity.id) }
                }
                .padding(10).background(Theme.card, in: .rect(cornerRadius: 7))
            }
        }
    }

    private func section(_ name: String, @ViewBuilder action: () -> some View, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(name).font(.headline)
                Spacer()
                action()
            }
            content()
        }
    }
}

/// Which videos of a folder the film uses.
private struct FolderChoice: View {
    let store: ProjectStore
    let folder: Project.Folder
    let files: [MediaFile]
    let done: () -> Void
    @State private var chosen: Set<String> = []

    var body: some View {
        let clock = store.clock
        let days = Dictionary(grouping: files) { file in file.captured.map(clock.date) ?? "沒有拍攝時間" }
        let kept = Set(store.project.segments.filter { $0.mark == .keep }.compactMap { part in store.project.sources.first { $0.id == part.source }?.location })
        let lost = files.count { kept.contains($0.location) && !chosen.contains($0.location.path) }
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(days.keys.sorted(), id: \.self) { day in
                        let paths = Set(days[day]!.map(\.location.path))
                        Toggle(isOn: Binding(get: { paths.isSubset(of: chosen) }, set: { if $0 { chosen.formUnion(paths) } else { chosen.subtract(paths) } })) {
                            Text("\(day)　\(paths.count) 支").fontWeight(.medium)
                        }
                        ForEach(days[day]!, id: \.location) { file in
                            Toggle(isOn: Binding(get: { chosen.contains(file.location.path) }, set: { if $0 { chosen.insert(file.location.path) } else { chosen.remove(file.location.path) } })) {
                                Text("\(file.captured.map(clock.clock) ?? "")　\(file.location.path)").lineLimit(1).truncationMode(.middle).monospacedDigit()
                            }
                            .padding(.leading, 18)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 200)
            if lost > 0 { Label("其中 \(lost) 支已在故事板，套用後會移出。可以復原。", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            HStack {
                Text("已選 \(chosen.count)／\(files.count)").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if folder.only != nil {
                    Button("改回使用整個資料夾") {
                        store.use(only: nil, of: folder)
                        done()
                    }
                }
                Button("套用") {
                    store.use(only: chosen, of: folder)
                    done()
                }
                .disabled(chosen.isEmpty)
            }
        }
        .onAppear { chosen = folder.only.map(Set.init) ?? Set(files.map(\.location.path)) }
    }
}

/// Name, tags and a note for one part of the footage.
struct NoteView: View {
    let store: ProjectStore
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var tags = ""
    @State private var note = ""
    @FocusState private var typing: Bool

    var body: some View {
        let clip = store.catalog.clip(id)
        VStack(alignment: .leading, spacing: 12) {
            Text("#\(clip?.number ?? "")　標題與註記").font(.title3.weight(.semibold))
            if let clip { Text(clip.name).font(.caption).foregroundStyle(.secondary) }
            TextField("標題", text: $title, prompt: Text(clip?.context?.name ?? clip?.name ?? ""))
            TextField("標籤，用逗號或空格分開", text: $tags)
            Text("註記").foregroundStyle(.secondary)
            TextEditor(text: $note).font(.body).focused($typing).frame(height: 90)
                .scrollContentBackground(.hidden).padding(6).background(Theme.card, in: .rect(cornerRadius: 6))
            Text("註記只留在專案檔裡，不會送到任何服務。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("完成", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 440)
        .onAppear {
            title = clip?.segment.title ?? ""
            tags = clip?.tags.joined(separator: "、") ?? ""
            note = clip?.segment.note ?? ""
            typing = true
        }
    }

    private func save() {
        var list: [String] = []
        for tag in tags.components(separatedBy: CharacterSet(charactersIn: ",，、 \n")) where !tag.isEmpty && !list.contains(tag) { list.append(tag) }
        let shown = store.catalog.clip(id)?.tags ?? []
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines), note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        store.edit("標題與註記") { project in
            guard let index = project.segments.firstIndex(where: { $0.id == id }) else { return }
            project.segments[index].title = title.isEmpty ? nil : title
            // Tags found by analysis stay its own until the user changes them.
            if list != shown { project.segments[index].tags = list }
            project.segments[index].note = note.isEmpty ? nil : note
        }
        dismiss()
    }
}

/// The keys that work where the user is now.
struct HelpView: View {
    let reviewer: Reviewer

    private var groups: [(String, [(String, String)])] {
        if reviewer.framing != nil {
            return [("取景", [("← →", "移動 0.5 秒，加 Shift 移 0.1 秒"), ("− +", "少兩拍、多兩拍"), ("拖曳中間", "移動取用範圍"), ("拖曳兩端", "改長度，吸附拍子"), ("Option", "拖曳時不吸附"), ("兩指滑動", "移動取景")]),
                    ("試看", [("Space", "播放這段與配樂"), ("⇧ Space", "試看前後接縫"), ("⌥ Space", "只播原片")]),
                    ("其他", [("[　]", "上一段、下一段"), ("Esc", "完成"), ("⌘ Z", "復原")])]
        }
        let play = ("試看", [("Space", "播放、暫停"), ("⇧ Space", "試看接縫")])
        switch reviewer.workspace {
        case .pick:
            return [("挑片", [("V", "留用"), ("C", "備用"), ("X", "排除"), ("Z", "移回未審，或撤回上一支"), ("S", "在目前位置切開"), ("N", "標題與註記")]),
                    ("選取", [("方向鍵", "移動"), ("⌘ 點按", "逐個加選"), ("⇧ 點按", "連選"), ("⌘ A", "全選"), ("Esc", "取消選取")]),
                    ("膠捲框選", [("拖曳", "選一段"), ("Enter", "留用選段"), ("⌥ V", "不吸附拍子留用")]), play]
        case .board:
            return [("片段", [("E 或點兩下", "精修取用範圍"), ("C　X　Z", "改備用、排除、移回未審"), ("Delete", "移除照片與純色片段"), ("N", "標題與註記"), ("拖曳", "調整順序，也可以拖到左邊的章節")]),
                    ("選取", [("方向鍵", "移動"), ("⌘ 點按", "逐個加選"), ("⇧ 點按", "連選"), ("從空白處拖曳", "框選"), ("⌘ A", "全選")]),
                    ("畫面", [("⌘ I", "資訊面板"), ("Esc", "取消選取"), ("⌘ Z", "復原")]), play]
        case .overview:
            return [("章節與配樂", [("拖曳把手", "調整順序、移入或移出配樂群組"), ("點兩下名稱", "改名"), ("⌘ 或 ⇧ 點按", "選取多章"), ("從 Finder 拖音樂", "替章節加入配樂")]),
                    ("其他", [("Space", "播放、暫停"), ("⌘ Z", "復原")])]
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).onTapGesture { reviewer.help = false }
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("\(reviewer.framing != nil ? "精修" : reviewer.workspace.name)快捷鍵").font(.title3.weight(.semibold))
                    Spacer()
                    Button("關閉", systemImage: "xmark") { reviewer.help = false }.labelStyle(.iconOnly).buttonStyle(.plain)
                }
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading)], alignment: .leading, spacing: 20) {
                    ForEach(groups, id: \.0) { group in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(group.0).font(.headline)
                            ForEach(group.1, id: \.0) { key, text in
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text(key).font(.callout.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(Theme.raised, in: .rect(cornerRadius: 5))
                                    Text(text).foregroundStyle(Theme.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
            .frame(width: 680)
            .background(Theme.panel, in: .rect(cornerRadius: 12))
        }
        .accessibilityAddTraits(.isModal)
    }
}
