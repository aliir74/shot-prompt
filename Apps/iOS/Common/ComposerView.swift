import SwiftUI
import PhotosUI
import Vision

private enum Sheet: String, Identifiable {
    case connection, targets, saved
    var id: String { rawValue }
}

struct ComposerView: View {
    @ObservedObject var composer: Composer
    var close: (() -> Void)?
    @Environment(\.openURL) var openURL
    @State private var sheet: Sheet?
    @State private var photos: [PhotosPickerItem] = []
    @FocusState private var typing: Bool
    @ScaledMetric(relativeTo: .body) private var editorHeight = 130

    private var locked: Bool { composer.busy || composer.importing || composer.draft.submittedTo != nil }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let receipt = composer.receipt {
                        sent(receipt)
                    } else {
                        if composer.connection == nil { setup }
                        editor.disabled(locked)
                        if composer.receiver != nil {
                            destination.disabled(locked)
                        }
                        if !typing && !locked && composer.receiver != nil { recent }
                        if let error = composer.error {
                            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                                .font(.callout).textSelection(.enabled)
                            if composer.draft.target == nil && composer.receiver != nil {
                                Button("Reload destinations") { Task { composer.error = nil; await composer.refresh() } }
                            }
                        }
                        if let notice = composer.notice {
                            Label(notice, systemImage: "tray").foregroundStyle(.secondary).font(.callout)
                        }
                        if !composer.draft.isEmpty && !locked {
                            Button("Save for later", systemImage: "tray.and.arrow.down") {
                                if composer.store() {
                                    if let close { close() }
                                    else { composer.reset(); composer.notice = "Draft saved on this iPhone." }
                                }
                            }.font(.subheadline.weight(.medium))
                        }
                    }
                }
                .padding(18)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("ShotPrompt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let close { Button(composer.receipt == nil ? "Cancel" : "Done") { close() }.disabled(composer.busy) }
                    else { Button("Saved", systemImage: "tray") { sheet = .saved }.disabled(composer.busy || composer.importing) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { sheet = .connection }.disabled(composer.busy)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if composer.receipt == nil { sendBar }
            }
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .connection: ConnectionSheet(composer: composer)
                case .targets: TargetSheet(composer: composer)
                case .saved: SavedSheet(composer: composer)
                }
            }
            .task(id: composer.discovery) { await composer.discover() }
            .task(id: composer.receiver) { await composer.refresh() }
            .task(id: composer.modelRevision) { await composer.loadModels() }
        }
    }

    @ViewBuilder private var recent: some View {
        let options = composer.rows.filter { $0.thread != nil && $0.id != composer.draft.target?.id }.prefix(3)
        if !options.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Recent threads").foregroundStyle(.secondary)
                    Spacer()
                    Button("Search", systemImage: "magnifyingglass") { sheet = .targets }
                }.font(.subheadline.weight(.medium))
                VStack(spacing: 12) {
                    ForEach(options) { target in
                        if target.id != options.first?.id { Divider() }
                        Button { composer.select(target) } label: { TargetLabel(target: target) }
                            .buttonStyle(.plain)
                    }
                }.card()
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "text.viewfinder").font(.largeTitle).foregroundStyle(.indigo)
            Text("Connect your Mac").font(.title2.bold())
            Text("Send screenshots, links and notes to a new or existing T3 thread.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Set up connection") { sheet = .connection }.buttonStyle(.borderedProminent)
        }.card()
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !composer.draft.images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Array(composer.draft.images.enumerated()), id: \.offset) { i, data in
                            PhotoThumbnail(data: data)
                                .id(data)
                                .frame(width: 90, height: 116).clipShape(RoundedRectangle(cornerRadius: 12))
                                // The scaled image can extend over the adjacent photo's controls.
                                .allowsHitTesting(false)
                                .overlay(alignment: .topTrailing) {
                                    Button { composer.draft.images.remove(data, at: i) } label: {
                                        Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, .black.opacity(0.65))
                                            .frame(width: 32, height: 32)
                                            .padding([.leading, .bottom], 12).contentShape(Rectangle())
                                    }.accessibilityLabel("Remove image \(i+1)")
                                }
                                .overlay(alignment: .bottomTrailing) {
                                    Button { extract(data) } label: {
                                        Image(systemName: "text.viewfinder").padding(6)
                                            .background(.regularMaterial, in: Circle()).padding(5)
                                    }.accessibilityLabel("Extract text from image \(i+1)")
                                }
                        }
                    }
                }
            }
            ForEach(Array(composer.draft.context.enumerated()), id: \.offset) { index, text in
                HStack {
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                    Text(text).font(.footnote).lineLimit(3)
                        .textSelection(.enabled)
                    Spacer()
                    Button { composer.draft.context.remove(text, at: index) } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Remove shared text \(index + 1)")
                }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            }
            // Give the text view its own stable scrolling area. Resizing a
            // vertical field inside this ScrollView can clip the text layer.
            TextEditor(text: $composer.draft.prompt)
                .id(composer.draft.id)
                .focused($typing)
                .font(.body).foregroundStyle(.primary)
                .scrollContentBackground(.hidden)
                .frame(height: editorHeight)
                .overlay(alignment: .topLeading) {
                    if composer.draft.prompt.isEmpty {
                        Text("What should T3 do?").foregroundStyle(.tertiary)
                            .padding(.horizontal, 5).padding(.vertical, 8).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("What should T3 do?")
            Divider()
            HStack(spacing: 16) {
                if composer.draft.images.count < PhoneShot.maxImages {
                    PhotosPicker(selection: $photos, maxSelectionCount: PhoneShot.maxImages - composer.draft.images.count,
                                 selectionBehavior: .ordered, matching: .images) {
                        Label("Add photos", systemImage: "photo.badge.plus")
                    }
                }
                Spacer()
                if composer.importing { ProgressView() }
                else { Text("\(composer.draft.images.count) / 4").foregroundStyle(.secondary).monospacedDigit() }
            }
            .font(.subheadline.weight(.medium))
        }
        .card()
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            let draftID = composer.draft.id
            composer.importing = true
            Task {
                defer { photos = []; composer.importing = false }
                do {
                    for item in items {
                        guard let data = try await item.loadTransferable(type: Data.self) else { throw Problem("Could not load photo.") }
                        guard draftID == composer.draft.id else { return }
                        try composer.draft.addImage(data)
                    }
                } catch { composer.error = error.localizedDescription }
            }
        }
    }

    private func extract(_ data: Data) {
        let draftID = composer.draft.id
        composer.importing = true
        Task {
            defer { composer.importing = false }
            do {
                let text = try await Task.detached {
                    let request = VNRecognizeTextRequest()
                    try VNImageRequestHandler(data: data).perform([request])
                    return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
                }.value
                guard draftID == composer.draft.id else { return }
                if text.isEmpty { throw Problem("No text found in this image.") }
                composer.draft.context.append(text)
            } catch { composer.error = error.localizedDescription }
        }
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(composer.draft.target?.thread != nil ? "Continue thread" : "New thread in")
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            VStack(spacing: 14) {
                if let current = composer.receiver, composer.environments.count > 1 {
                    HStack {
                        Label(composer.draft.target?.environment == nil ? "Environment" : "Receiver", systemImage: "desktopcomputer")
                        Spacer()
                        Picker("Environment", selection: Binding(get: { current.url }, set: { url in
                            if let next = composer.environments.first(where: { $0.url == url }) { composer.choose(next) }
                        })) {
                            ForEach(composer.environments, id: \.url) { Text($0.name).tag($0.url) }
                        }.labelsHidden().pickerStyle(.menu)
                    }.font(.subheadline)
                    Divider()
                }
                Button { sheet = .targets } label: {
                    HStack {
                        if let target = composer.draft.target { TargetLabel(target: target) }
                        else if composer.loading { ProgressView("Finding destinations…"); Spacer() }
                        else { Text("Choose destination"); Spacer() }
                        Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if let target = composer.draft.target, target.thread == nil, composer.draft.submittedTo == nil {
                    Divider()
                    modelMenus
                }
            }.card()
        }
    }

    @ViewBuilder private var modelMenus: some View {
        if let catalog = composer.models {
            HStack {
                Menu {
                    Button("Project default") { composer.models?.chooseModel(nil); composer.draft.model = nil }
                    ForEach(catalog.models.indices, id: \.self) { i in
                        let model = catalog.models[i]
                        Button("\(model.provider) · \(model.name)") {
                            composer.models?.chooseModel(model)
                            composer.draft.model = composer.models?.selection
                        }
                    }
                } label: { Label(catalog.current?.name ?? "Project default", systemImage: "cpu").lineLimit(1) }
                Spacer()
                if let current = catalog.current, !current.efforts.isEmpty {
                    Menu {
                        Button("Default") {
                            composer.models?.chooseEffort(nil)
                            composer.draft.model = composer.models?.selection
                        }
                        ForEach(current.efforts, id: \.id) { effort in
                            Button(effort.label) {
                                composer.models?.chooseEffort(effort.id)
                                composer.draft.model = composer.models?.selection
                            }
                        }
                    } label: { Label(catalog.effortLabel, systemImage: "gauge.with.dots.needle.50percent") }
                }
            }.font(.subheadline)
        } else if let modelError = composer.modelError {
            Button(modelError + " Retry") { Task { await composer.loadModels() } }.font(.footnote)
        } else { HStack { Text("Project default").foregroundStyle(.secondary); Spacer(); ProgressView() } }
    }

    private var sendBar: some View {
        VStack(spacing: 6) {
            if typing {
                HStack {
                    if let target = composer.draft.target {
                        Button { typing = false; sheet = .targets } label: {
                            let mac = target.environment == nil ? composer.receiver?.name : nil
                            Label([mac, target.title].compactMap { $0 }.joined(separator: " · "),
                                  systemImage: target.thread == nil ? "folder" : "bubble.left")
                                .lineLimit(1).font(.subheadline.weight(.medium))
                        }
                    }
                    Spacer()
                    Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { typing = false }
                        .labelStyle(.iconOnly).frame(minWidth: 42, minHeight: 36)
                }
            }
            Button {
                typing = false
                Task { await composer.send() }
            } label: {
                HStack {
                    if composer.busy { ProgressView().tint(.white); Text("Sending…") }
                    else if composer.draft.submittedTo != nil { Label("Check or retry", systemImage: "arrow.clockwise") }
                    else {
                        Label(composer.draft.target?.thread == nil ? "Start thread" : "Add to thread", systemImage: "arrow.up.circle.fill")
                    }
                }.frame(maxWidth: .infinity).font(.headline).padding(.vertical, 2)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(!composer.canSend)
            if composer.draft.submittedTo != nil && !composer.busy && close == nil {
                Button("Compose another") { composer.reset() }.padding(.top, 5)
            }
        }.padding(.horizontal, 18).padding(.vertical, 10).background(.bar)
    }

    private func sent(_ receipt: PhoneReceipt) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 52)).foregroundStyle(.green)
            Text(receipt.message).font(.title2.bold())
            Text(composer.draft.target?.title ?? "").multilineTextAlignment(.center).foregroundStyle(.secondary)
            if let close {
                Button("Done", action: close).buttonStyle(.borderedProminent)
            } else {
                if let link = receipt.appLink, let url = URL(string: link), url.scheme == "t3code" {
                    Button("Open in T3") {
                        openURL(url) { opened in
                            if !opened { composer.error = "Install T3 Code and pair this Mac to open the thread." }
                        }
                    }.buttonStyle(.borderedProminent)
                }
                Button("New prompt") { composer.reset() }
            }
            if let error = composer.error { Text(error).font(.caption).foregroundStyle(.red) }
        }.frame(maxWidth: .infinity).padding(.vertical, 32).card()
    }
}

private struct PhotoThumbnail: View {
    let data: Data
    @State private var thumbnail: UIImage?

    var body: some View {
        Color.secondary.opacity(0.08).overlay {
            if let thumbnail { Image(uiImage: thumbnail).resizable().scaledToFill() }
        }.task {
            let preview = await UIImage(data: data)?.byPreparingThumbnail(ofSize: CGSize(width: 480, height: 480))
            if !Task.isCancelled { thumbnail = preview }
        }
    }
}

private extension View {
    func card() -> some View {
        padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }
}
