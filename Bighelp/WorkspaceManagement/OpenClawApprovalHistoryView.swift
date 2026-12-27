import SwiftUI

struct OpenClawApprovalHistoryView: View {
    let service: OpenClawAdministration
    @State private var items: [OpenClawAdministration.Decision] = []
    @State private var cursor: String?
    @State private var seen = Set<String>()
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        List {
            if service.active {
                Section("All agents on this Gateway") {
                    ForEach(items) { item in
                        DisclosureGroup {
                            Text(verbatim: item.detail).font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.title).lineLimit(3)
                                Text(item.status + " · " + item.date.formatted()).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if busy { ProgressView() }
                    else if failed { Button("Couldn’t load history. Retry") { Task { await load() } } }
                    else if cursor != nil { Button("Load older decisions") { Task { await load() } } }
                    else if items.isEmpty { Text("No decisions recorded.") }
                }
            } else { Text("This computer has disconnected.") }
        }
        .navigationTitle("Approval history")
        .task { if items.isEmpty { await load() } }
        .refreshable { await load(refresh: true) }
    }

    private func load(refresh: Bool = false) async {
        guard !busy else { return }
        busy = true
        failed = false
        defer { busy = false }
        do {
            let page = try await service.approvalHistory(cursor: refresh ? nil : cursor)
            if refresh { items.removeAll(); seen.removeAll() }
            for item in page.items where seen.insert(item.id).inserted { items.append(item) }
            cursor = page.next
        } catch { failed = true }
    }
}
