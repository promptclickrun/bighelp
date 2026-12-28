import SwiftUI

@MainActor
struct OpenClawLogsView: View {
    let service: OpenClawAdministration
    let host: String
    @State private var files: [OpenClawAdministration.LogFile] = []
    @State private var selected = ""
    @State private var rows: [String] = []
    @State private var offsets: [Int] = [0]
    @State private var cursor: Int?
    @State private var complete = false
    @State private var truncated = false
    @State private var busy = false
    @State private var failed = false
    @State private var search = ""
    @State private var level = ""
    @State private var work: Task<Void, Never>?

    private var filtered: [String] {
        rows.filter { (search.isEmpty || $0.localizedCaseInsensitiveContains(search))
            && (level.isEmpty || $0.contains(" " + level + " ")) }
    }

    var body: some View {
        List {
            if service.active {
                Section {
                    Picker("Source", selection: $selected) {
                        Text("Live Gateway").tag("")
                        ForEach(files) { item in Text(item.name).tag(item.id) }
                    }
                    .disabled(busy)
                    Picker("Level", selection: $level) {
                        Text("All").tag("")
                        ForEach(["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"], id: \.self) { Text($0).tag($0) }
                    }
                    if !selected.isEmpty {
                        HStack {
                            Button("Previous") { offsets.removeLast(); refresh() }.disabled(offsets.count == 1 || busy)
                            Spacer()
                            Text("Page \(offsets.count)")
                            Spacer()
                            Button("Next") {
                                if let cursor { offsets.append(cursor); refresh() }
                            }.disabled(cursor == nil || complete || busy)
                        }.buttonStyle(.borderless)
                    }
                    if busy { ProgressView() }
                    if failed { Text("Couldn’t read this log. Reopen Logs if the file rotated.") }
                    if truncated { Text("Earlier lines are outside the Gateway’s live window.") }
                } header: { Text(host) } footer: {
                    Text("Search filters the current page on this device. Only redacted, structured log messages appear. Rotated files require the Bighelp plugin and administrator access.")
                }
                Section {
                    let entries = filtered
                    if !busy && entries.isEmpty { Text("No matching entries on this page.") }
                    ForEach(entries.indices, id: \.self) { i in
                        Text(verbatim: entries[i]).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    }
                }
            } else { Text("Reconnect to the selected Gateway to read its logs.") }
        }
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search this page")
        .privacySensitive()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                    .disabled(!service.active || busy)
            }
        }
        .task {
            files = (try? await service.archives()) ?? []
            await load()
        }
        .onChange(of: selected) { _, _ in
            offsets = [0]
            rows = []
            cursor = nil
            refresh()
        }
        .onDisappear { work?.cancel(); rows = []; cursor = nil }
    }

    private func refresh() {
        work?.cancel()
        work = Task { await load() }
    }

    private func load() async {
        guard !busy, service.active else { return }
        busy = true
        failed = false
        defer { busy = false }
        let file = files.first { $0.id == selected }
        guard selected.isEmpty || file != nil else { failed = true; return }
        do {
            let page = try await service.logs(archive: file, cursor: selected.isEmpty ? cursor : offsets.last)
            if file == nil, !page.truncated, cursor != nil {
                rows = Array((rows + page.lines).suffix(5_000))
            } else { rows = page.lines }
            cursor = page.cursor
            complete = page.end
            truncated = page.truncated
        } catch {
            if !Task.isCancelled { failed = true }
            if file != nil { rows = []; cursor = nil }
        }
    }
}
