import SwiftUI
import UniformTypeIdentifiers

/// Settings › 运行日志: read the run log, copy it, export it to a file, or clear it.
struct RunLogView: View {
    @StateObject private var model = RunLogModel()
    @State private var category: RunLog.Category?
    @State private var problemsOnly = false
    @State private var exportDocument: RunLogDocument?
    @State private var confirmsClear = false

    /// Rows shown at once; the copy and the exported file always hold the whole log.
    private static let shownLimit = 1500

    var body: some View {
        let matching = model.entries.filter { entry in
            (category == nil || entry.category == category?.rawValue) && (!problemsOnly || entry.isProblem)
        }
        Form {
            Group {
                Section {
                    Button {
                        Task { await copy() }
                    } label: {
                        Label("复制到剪贴板", systemImage: "doc.on.doc")
                    }
                    Button {
                        Task { await export() }
                    } label: {
                        Label("导出到文件…", systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) {
                        confirmsClear = true
                    } label: {
                        Label("清空日志", systemImage: "trash")
                            .foregroundStyle(.red)
                    }
                    .disabled(model.entries.isEmpty)
                } footer: {
                    Text("记录启动、账号、播放与音源、下载、缓存清理、设置更改、同步、更新和界面提示等操作，不记录 Cookie、登录令牌或搜索词。日志保存在本机，反馈问题时可附上。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Picker("分类", selection: $category) {
                        Text("全部").tag(RunLog.Category?.none)
                        ForEach(RunLog.Category.allCases) { value in
                            Text(value.rawValue).tag(Optional(value))
                        }
                    }
                    Toggle("仅显示警告与错误", isOn: $problemsOnly)
                }

                Section {
                    if model.isLoading && model.entries.isEmpty {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if matching.isEmpty {
                        Text("暂无记录")
                            .foregroundStyle(.secondary)
                    } else {
                        // Newest first.
                        let shown = Array(matching.suffix(Self.shownLimit).reversed())
                        #if os(macOS)
                        // The Mac page form builds every row of a section at once, which froze the
                        // app on a full log. One form row holds the log and builds lines on scroll.
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(shown) { entry in
                                VStack(alignment: .leading, spacing: 8) {
                                    if entry.id != shown.first?.id { Divider() }
                                    RunLogRow(entry: entry)
                                }
                            }
                        }
                        #else
                        ForEach(shown) { entry in
                            RunLogRow(entry: entry)
                        }
                        #endif
                    }
                } header: {
                    HStack {
                        Text(matching.count > Self.shownLimit
                             ? "最近 \(Self.shownLimit) 条（共 \(matching.count) 条）"
                             : "共 \(matching.count) 条")
                        Spacer()
                        Button {
                            Task { await model.reload() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("刷新")
                    }
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
        .navigationTitle("运行日志")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await model.reload() }
        .refreshable { await model.reload() }
        .confirmationDialog("清空运行日志？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                Task { await model.clear() }
            }
        } message: {
            Text("已记录的内容将被删除，无法恢复。")
        }
        .fileExporter(isPresented: Binding(get: { exportDocument != nil },
                                           set: { if !$0 { exportDocument = nil } }),
                      document: exportDocument, contentType: .plainText,
                      defaultFilename: RunLog.exportFileName) { result in
            switch result {
            case .success(let url):
                RunLog.info(.app, "已导出运行日志：\(url.lastPathComponent)")
                ToastCenter.shared.show(String(localized: "运行日志已导出"))
            case .failure(let error):
                if (error as NSError).code == NSUserCancelledError { return }
                RunLog.error(.app, "导出运行日志失败：\(RunLog.describe(error))")
                ToastCenter.shared.show(String(localized: "导出失败：\(error.localizedDescription)"))
            }
        }
    }

    private func copy() async {
        let text = RunLog.exportText(await RunLog.read())
        Platform.copyToPasteboard(string: text)
        RunLog.info(.app, "已复制运行日志到剪贴板（\(ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file))）")
        ToastCenter.shared.show(String(localized: "运行日志已复制到剪贴板"))
    }

    private func export() async {
        exportDocument = RunLogDocument(text: RunLog.exportText(await RunLog.read()))
    }
}

private struct RunLogRow: View {
    let entry: RunLogEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(entry.time)
                    .monospacedDigit()
                Text(entry.category)
                    .padding(.horizontal, 5)
                    .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                if let level = entry.level {
                    Text(level)
                        .foregroundStyle(entry.level == RunLog.Level.error.rawValue ? Color.red : Color.orange)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            Text(entry.message)
                .font(.system(.caption, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
        }
        .textSelection(.enabled)
        .padding(.vertical, 1)
    }
}

struct RunLogEntry: Identifiable {
    let id: Int
    let time: String
    let category: String
    let level: String?
    let message: String

    var isProblem: Bool { level != nil }

    /// `MM-dd HH:mm:ss.SSS [分类][级别] 内容`; anything else is kept whole.
    init(id: Int, line: Substring) {
        self.id = id
        var rest = line
        func bracketed() -> String? {
            guard rest.first == "[", let close = rest.firstIndex(of: "]") else { return nil }
            let value = String(rest[rest.index(after: rest.startIndex)..<close])
            rest = rest[rest.index(after: close)...]
            return value
        }
        if let space = rest.firstIndex(of: " "), rest.distance(from: rest.startIndex, to: space) == 5,
           rest.count > 19 {
            time = String(rest.prefix(18))
            rest = rest.dropFirst(19)
            category = bracketed() ?? ""
            level = bracketed()
            message = String(rest.drop(while: { $0 == " " }))
        } else {
            time = ""
            category = ""
            level = nil
            message = String(line)
        }
    }
}

@MainActor
final class RunLogModel: ObservableObject {
    @Published private(set) var entries: [RunLogEntry] = []
    @Published private(set) var isLoading = false

    func reload() async {
        isLoading = true
        defer { isLoading = false }
        let text = await RunLog.read()
        entries = await Task.detached(priority: .userInitiated) {
            text.split(separator: "\n", omittingEmptySubsequences: true)
                .enumerated()
                .map { RunLogEntry(id: $0.offset, line: $0.element) }
        }.value
    }

    func clear() async {
        await RunLog.clear()
        await reload()
    }
}

struct RunLogDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
