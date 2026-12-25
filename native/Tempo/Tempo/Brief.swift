import SwiftUI

extension Project.Brief {
    /// Seconds for a newly kept shot without music. Nil is the usual five.
    var slot: Double? {
        let feelings = Set(feelings ?? [])
        if feelings.isSuperset(of: [.calm, .driven]) { return nil }
        return feelings.contains(.calm) ? 6.5 : feelings.contains(.driven) ? 3.5 : nil
    }

    /// The wanted length of the film in seconds.
    var target: ClosedRange<Int>? {
        switch length {
        case .one: 60...60
        case .three: 180...180
        case .long: 300...480
        case .open, nil: nil
        }
    }

    var isEmpty: Bool { length == nil && audience == nil && (feelings ?? []).isEmpty && sentence == nil && moments == nil }

    mutating func toggle(_ feeling: Feeling) {
        var next = feelings ?? []
        if let index = next.firstIndex(of: feeling) { next.remove(at: index) } else {
            next.append(feeling)
            if next.count > 2 { next.removeFirst() }
        }
        feelings = next.isEmpty ? nil : next
    }
}

extension Project.Brief.Length {
    var name: String {
        switch self {
        case .one: "約 1 分鐘"
        case .three: "約 3 分鐘"
        case .long: "5～8 分鐘"
        case .open: "還不知道"
        }
    }
}

extension Project.Brief.Audience {
    var name: String {
        switch self {
        case .us: "自己和同伴"
        case .friends: "親友"
        case .everyone: "公開分享"
        }
    }
}

extension Project.Brief.Feeling {
    var name: String {
        switch self {
        case .calm: "壯闊安靜"
        case .driven: "熱血"
        case .playful: "輕鬆好笑"
        case .warm: "溫暖"
        case .plain: "紀實"
        }
    }
}

/// Three questions, answered with a click or not at all.
struct BriefView: View {
    let store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @State private var brief = Project.Brief()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("影片方向").font(.title3.weight(.semibold))
                Text("都可以略過，之後隨時能改。不會自動幫你挑片。").foregroundStyle(Theme.secondary)
            }
            question("想做多長") {
                ForEach(Project.Brief.Length.allCases, id: \.self) { option in
                    chip(option.name, brief.length == option) { brief.length = brief.length == option ? nil : option }
                }
            }
            question("給誰看") {
                ForEach(Project.Brief.Audience.allCases, id: \.self) { option in
                    chip(option.name, brief.audience == option) { brief.audience = brief.audience == option ? nil : option }
                }
            }
            question("想留下的感覺，最多兩個") {
                ForEach(Project.Brief.Feeling.allCases, id: \.self) { option in
                    chip(option.name, brief.feelings?.contains(option) ?? false) { brief.toggle(option) }
                }
            }
            HStack {
                Spacer()
                Button("略過", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("完成") {
                    store.edit("影片方向") { $0.brief = brief.isEmpty ? nil : brief }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(Theme.panel)
        .foregroundStyle(Theme.text)
        .onAppear { brief = store.project.brief ?? .init() }
    }

    private func question(_ title: String, @ViewBuilder options: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout).foregroundStyle(Theme.secondary)
            HStack(spacing: 8, content: options)
        }
    }

    private func chip(_ name: String, _ chosen: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(chosen ? Theme.highlight : Theme.raised, in: .capsule)
                .foregroundStyle(chosen ? Theme.workspace : Theme.text)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
