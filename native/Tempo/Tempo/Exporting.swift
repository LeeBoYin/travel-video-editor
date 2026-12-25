import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class ExportController {
    typealias Operation = @Sendable (ExportSnapshot, URL, @escaping @Sendable (Double) -> Void) async throws -> Void

    enum Status: Equatable {
        case idle, exporting, cancelling, cancelled
        case failed(String)
        case completed(URL)
    }

    private(set) var status = Status.idle
    private(set) var progress = 0.0
    private(set) var startedAt: Date?
    var isRunning: Bool { status == .exporting || status == .cancelling }

    private let operation: Operation
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var requestID: UUID?

    init(operation: @escaping Operation = { snapshot, destination, progress in
        try await MP4Exporter.export(snapshot, to: destination, progress: progress)
    }) {
        self.operation = operation
    }

    deinit { task?.cancel() }

    @discardableResult
    func start(_ snapshot: ExportSnapshot, to destination: URL) -> Bool {
        guard !isRunning else { return false }
        let id = UUID()
        requestID = id
        status = .exporting
        startedAt = .now
        progress = 0
        task = Task { [weak self, operation] in
            let result: Status
            do {
                try await operation(snapshot, destination) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.requestID == id, self.status == .exporting, fraction.isFinite else { return }
                        self.progress = min(1, max(self.progress, fraction))
                    }
                }
                result = .completed(destination)
            } catch is CancellationError {
                result = .cancelled
            } catch {
                result = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
            }
            // A successful exporter has already published the file, even if cancellation arrived at the end.
            guard let self, self.requestID == id else { return }
            self.requestID = nil
            self.task = nil
            self.status = result
            if case .completed = result { self.progress = 1 }
        }
        return true
    }

    func cancel() {
        guard status == .exporting else { return }
        status = .cancelling
        task?.cancel()
    }

    func dismiss() {
        guard !isRunning else { return }
        status = .idle
    }
}

struct ExportStatusView: View {
    let export: ExportController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                switch export.status {
                case .idle:
                    EmptyView()
                case .exporting, .cancelling:
                    ProgressView(value: export.progress) {
                        Text(export.status == .cancelling ? "正在取消匯出…" : "正在匯出 MP4")
                    }
                    Text(export.progress, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                    if let startedAt = export.startedAt {
                        Text(startedAt, style: .timer)
                            .monospacedDigit()
                            .accessibilityLabel("匯出耗時")
                    }
                    Button("取消") { export.cancel() }
                        .disabled(export.status == .cancelling)
                case .cancelled:
                    Label("已取消匯出", systemImage: "xmark.circle")
                case .failed(let message):
                    Label("匯出失敗。\(message)", systemImage: "exclamationmark.triangle")
                        .textSelection(.enabled)
                case .completed(let url):
                    Label("已匯出 \(url.lastPathComponent)", systemImage: "checkmark.circle")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(url.path)
                    Spacer()
                    Button("開啟") { NSWorkspace.shared.open(url) }
                    Button("在 Finder 顯示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                if !export.isRunning {
                    Button("關閉匯出狀態", systemImage: "xmark") { export.dismiss() }
                        .labelStyle(.iconOnly)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .background(.bar)
    }
}
