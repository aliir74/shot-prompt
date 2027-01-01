import SwiftUI

struct ConnectionFields {
    private let saved: Receiver?
    var token: String
    var address: String {
        didSet {
            if let saved, saved.url.absoluteString != address, token == saved.token {
                token = ""
            }
        }
    }

    init(_ saved: Receiver?) {
        self.saved = saved
        address = saved?.url.absoluteString ?? ""
        token = saved?.token ?? ""
    }
}

struct ConnectionSheet: View {
    @ObservedObject var composer: Composer
    @Environment(\.dismiss) var dismiss
    @State private var fields = ConnectionFields(nil)
    @State private var checking = false
    @State private var problem: String?

    init(composer: Composer) { self.composer = composer }

    var body: some View {
        NavigationStack {
            Form {
                if let current = composer.defaultReceiver, composer.environments.count > 1 {
                    Section("New prompts") {
                        Picker(
                            "Default environment",
                            selection: Binding(
                                get: { current.url },
                                set: { url in
                                    if let next = composer.environments.first(where: { $0.url == url }) {
                                        composer.setDefault(next)
                                    }
                                })
                        ) {
                            ForEach(composer.environments, id: \.url) { Text($0.name).tag($0.url) }
                        }
                    }
                }
                Section {
                    TextField("https://your-mac.ts.net:8444", text: $fields.address)
                        .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().accessibilityLabel("Receiver URL")
                    SecureField("Receiver token", text: $fields.token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("Mac receiver")
                } footer: {
                    Text(
                        "Use the HTTPS address and token from ShotPrompt on your Mac. Keep Tailscale connected on both devices."
                    )
                }
                if let problem { Text(problem).foregroundStyle(.red) }
                Button {
                    checking = true
                    problem = nil
                    Task {
                        defer { checking = false }
                        do {
                            let client = try Receiver(address: fields.address, token: fields.token)
                            _ = try await composer.projects(on: client)
                            try client.save()
                            composer.connect(client)
                            dismiss()
                        } catch { problem = error.localizedDescription }
                    }
                } label: {
                    if checking { ProgressView("Checking connection…") } else { Text("Test and connect").bold() }
                }
                .disabled(fields.address.isEmpty || fields.token.isEmpty || checking)
                if composer.connection != nil {
                    Button("Disconnect", role: .destructive) {
                        do {
                            try Receiver.forget()
                            composer.connect(nil)
                            dismiss()
                        } catch { problem = error.localizedDescription }
                    }
                }
                Link(
                    "Mac setup guide", destination: URL(string: "https://github.com/aliir74/shot-prompt/tree/main/ios")!
                )
            }
            .disabled(checking)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(checking) }
            .interactiveDismissDisabled(checking)
            .onAppear { fields = ConnectionFields(composer.connection) }
        }
    }
}

struct TargetLabel: View {
    let target: Destination
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: target.thread == nil ? "folder" : "bubble.left.and.bubble.right")
                .frame(width: 24).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(target.title).font(.body.weight(.medium)).lineLimit(2)
                Text(target.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .multilineTextAlignment(.leading)
    }
}

struct DestinationGroups {
    let recent: [Destination]
    let projects: [Destination]
    let more: [Destination]

    init(_ rows: [Destination]) {
        let threads = rows.filter { $0.thread != nil }
        recent = Array(threads.prefix(5))
        projects = rows.filter { $0.thread == nil }
        more = Array(threads.dropFirst(5))
    }
}

struct TargetSheet: View {
    @ObservedObject var composer: Composer
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var results: [Destination] = []
    @State private var fetching = false
    @State private var problem: String?

    init(composer: Composer) { self.composer = composer }

    var body: some View {
        NavigationStack {
            List {
                if fetching { ProgressView("Searching…") }
                if let problem { Text(problem).foregroundStyle(.red) }
                let rows =
                    results.isEmpty && (query.isEmpty || fetching || problem != nil)
                    ? localResults : results
                if rows.isEmpty && !fetching && problem == nil {
                    ContentUnavailableView.search(text: query)
                }
                let groups = DestinationGroups(rows)
                section("Continue a thread", groups.recent)
                section("New thread in", groups.projects)
                section("More threads", groups.more)
            }
            .navigationTitle("Send to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
            .searchable(text: $query, prompt: "Threads and projects")
            .task(id: query) {
                problem = nil
                results = []
                guard let receiver = composer.receiver else {
                    fetching = false
                    return
                }
                fetching = true
                defer { if !Task.isCancelled { fetching = false } }
                do {
                    if !query.isEmpty { try await Task.sleep(for: .milliseconds(300)) }
                    let matches = try await composer.destinations(on: receiver, query: query)
                    if !Task.isCancelled { results = matches }
                } catch { if !Task.isCancelled { problem = error.localizedDescription } }
            }
        }
    }

    private var localResults: [Destination] {
        composer.rows.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
    }

    @ViewBuilder func section(_ title: String, _ targets: [Destination]) -> some View {
        if !targets.isEmpty {
            Section(title) {
                ForEach(targets) { target in
                    Button {
                        composer.select(target)
                        dismiss()
                    } label: {
                        HStack {
                            TargetLabel(target: target)
                            if composer.draft.target?.id == target.id {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}

struct SavedSheet: View {
    @ObservedObject var composer: Composer
    @Environment(\.dismiss) var dismiss
    @State private var problem: String?

    static func open(_ url: URL, in composer: Composer, problem: Binding<String?>, dismiss: () -> Void) {
        do {
            try composer.load(url)
            dismiss()
        } catch { problem.wrappedValue = error.localizedDescription }
    }

    static func delete(_ url: URL, in composer: Composer, problem: Binding<String?>) {
        do {
            try Draft.removeFile(url)
            composer.loadFiles()
            problem.wrappedValue = nil
        } catch { problem.wrappedValue = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            List {
                if let problem { Text(problem).foregroundStyle(.red) }
                if composer.files.isEmpty { ContentUnavailableView("No saved prompts", systemImage: "tray") }
                ForEach(composer.files, id: \.self) { url in
                    Button {
                        Self.open(url, in: composer, problem: $problem) { dismiss() }
                    } label: {
                        SavedRow(file: url)
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            Self.delete(url, in: composer, problem: $problem)
                        }
                    }
                }
            }
            .onAppear { composer.loadFiles() }
            .navigationTitle("Saved")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct SavedRow: View {
    // Visible rows load concurrently. Don't decode full movies just to show a title.
    private struct Summary: Decodable {
        let prompt: String
        let context: [String]
        let submittedTo: URL?
        let target: Destination?
    }

    nonisolated static func summary(_ file: URL) -> (title: String, detail: String) {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
            let draft = try? PropertyListDecoder().decode(Summary.self, from: data)
        else { return ("Unreadable draft", "") }
        let title = draft.prompt.isEmpty ? draft.context.first ?? "Shared images" : draft.prompt
        let detail = [
            draft.submittedTo == nil ? "Draft" : "Check send", draft.target?.title,
            file.modified.formatted(date: .abbreviated, time: .shortened),
        ]
        .compactMap { $0 }.joined(separator: " · ")
        return (title, detail)
    }

    let file: URL
    @State private var title = ""
    @State private var detail = ""

    init(file: URL) { self.file = file }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).lineLimit(2)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }.task {
            let summary = await Task.detached(priority: .utility) { [file] in
                SavedRow.summary(file)
            }.value
            if !Task.isCancelled { (title, detail) = summary }
        }
    }
}
