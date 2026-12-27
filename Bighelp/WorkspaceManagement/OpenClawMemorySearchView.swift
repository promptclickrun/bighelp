import SwiftUI

@MainActor
struct OpenClawMemorySearchView: View {
    let service: OpenClawAdministration
    let host: String
    @State private var query = ""
    @State private var results: OpenClawAdministration.MemorySearch?
    @State private var busy = false
    @State private var failed = false
    @State private var search: Task<Void, Never>?

    var body: some View {
        List {
            if service.active {
                Section {
                    TextField("Search this bot’s memory", text: $query)
                        .submitLabel(.search).onSubmit(start)
                        .autocorrectionDisabled().disabled(busy)
                    Button("Search", action: start)
                        .disabled(busy || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if busy { ProgressView() }
                    if failed { Text("Memory search failed. Check your Gateway’s memory provider.") }
                } header: {
                    Text("\(host) · \(service.profile)")
                } footer: {
                    Text("The Gateway may send your search to its embedding provider and incur charges. Results show up to 20 matching passages.")
                }
                if let results {
                    Section {
                        if results.partial { Text("Some results may be missing or out of date.") }
                        if results.results.isEmpty { Text("No matching passages.") }
                        ForEach(results.results) { hit in
                            if hit.canRead {
                                NavigationLink {
                                    OpenClawMemoryPreview(service: service, hit: hit)
                                } label: { row(hit) }
                            } else { row(hit) }
                        }
                    }
                }
            } else { Text("Reopen memory on the selected computer.") }
        }
        .privacySensitive()
        .navigationTitle("Search memory")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { search?.cancel() }
    }

    private func row(_ hit: OpenClawAdministration.MemoryHit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(hit.title).font(.headline)
            Text(verbatim: hit.excerpt).lineLimit(hit.canRead ? 6 : nil)
        }
    }

    private func start() {
        guard !busy, service.active else { return }
        busy = true
        results = nil
        failed = false
        search = Task {
            defer { busy = false }
            do { results = try await service.searchMemory(query) }
            catch { failed = !Task.isCancelled }
        }
    }
}

@MainActor
private struct OpenClawMemoryPreview: View {
    let service: OpenClawAdministration
    let hit: OpenClawAdministration.MemoryHit
    @State private var text: String?
    @State private var failed = false

    var body: some View {
        Group {
            if !service.active || failed {
                Text("This passage is no longer available. Search again on the selected computer.")
            } else if let text {
                ScrollView { Text(verbatim: text).textSelection(.enabled).padding() }
            } else { ProgressView() }
        }
        .navigationTitle(hit.title)
        .privacySensitive()
        .task(id: hit.id) {
            do { text = try await service.previewMemory(hit) }
            catch { failed = !Task.isCancelled }
        }
    }
}
