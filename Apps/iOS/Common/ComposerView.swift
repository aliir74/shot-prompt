import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import Vision

private enum Sheet: String, Identifiable {
    case connection, targets, saved, preview
    var id: String { rawValue }
}

private let canvas = Color(red: 0.067, green: 0.071, blue: 0.075)
private let lime = Color(red: 0.8, green: 0.984, blue: 0.376)

struct ComposerView: View {
    @ObservedObject var composer: Composer
    var close: (() -> Void)?
    @Environment(\.openURL) var openURL
    @State private var sheet: Sheet?
    @State private var page = 0
    @State private var typing = false
    @ScaledMetric private var editorHeight: CGFloat

    init(composer: Composer, close: (() -> Void)? = nil) {
        self.composer = composer
        self.close = close
        _editorHeight = ScaledMetric(wrappedValue: 86, relativeTo: .body)
    }

    private var locked: Bool { composer.busy || composer.importing || composer.draft.submittedTo != nil }
    private var images: [Data] { composer.draft.images }

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { space in
                ScrollView {
                    if let receipt = composer.receipt {
                        sent(receipt).padding().frame(minHeight: space.size.height)
                    } else {
                        ComposerLayout(viewport: space.size) {
                            VStack(spacing: 12) {
                                if composer.connection == nil { setup.fixedSize(horizontal: false, vertical: true) }
                                if !images.isEmpty {
                                    // Give the dock and setup their natural heights. Only the image
                                    // shrinks until the controls reach their minimum height.
                                    gallery.layoutPriority(-1)
                                } else if composer.connection != nil && !typing && composer.draft.context.isEmpty {
                                    empty
                                }
                                context.disabled(locked).fixedSize(horizontal: false, vertical: true)
                                if images.isEmpty { Spacer(minLength: 0) }
                                feedback.fixedSize(horizontal: false, vertical: true)
                                dock.fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                        }
                    }
                }
                .defaultScrollAnchor(typing ? .bottom : .top)
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(canvas.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(lime)
        .sheet(item: $sheet) { item in
            Group {
                switch item {
                case .connection: ConnectionSheet(composer: composer)
                case .targets: TargetSheet(composer: composer)
                case .saved: SavedSheet(composer: composer)
                case .preview: preview
                }
            }
            .preferredColorScheme(.dark).tint(lime)
        }
        .task(id: composer.discovery) { await composer.discover() }
        .task(id: composer.receiver) { await composer.refresh() }
        .task(id: composer.modelRevision) { await composer.loadModels() }
        .onChange(of: composer.draft.gallery) { old, gallery in
            page = gallery.page(after: old, current: page)
        }
        .onChange(of: composer.picked) { _, items in composer.importPhotos(items) }
    }

    private var header: some View {
        HStack {
            if let close {
                Button(composer.receipt == nil ? "Cancel" : "Done", action: close)
                    .disabled(composer.busy)
            } else {
                Button("Saved", systemImage: "tray") { sheet = .saved }
                    .circleControl().disabled(composer.busy || composer.importing)
            }
            Spacer()
            if let current = composer.receiver {
                Menu {
                    if composer.environments.count > 1 {
                        Picker(
                            "Environment",
                            selection: Binding(
                                get: { current.url },
                                set: { url in
                                    if let next = composer.environments.first(where: { $0.url == url }) {
                                        composer.choose(next)
                                    }
                                })
                        ) {
                            ForEach(composer.environments, id: \.url) { Text($0.name).tag($0.url) }
                        }.disabled(locked || composer.receipt != nil)
                    }
                    Button("Settings", systemImage: "gearshape") { sheet = .connection }
                } label: {
                    HStack(spacing: 7) {
                        if composer.loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Circle().fill(composer.rows.isEmpty || composer.refreshError != nil ? Color.gray : lime)
                                .frame(width: 7, height: 7)
                        }
                        Text(current.name).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.disabled(composer.busy)
            } else {
                Text("ShotPrompt")
            }
            Spacer()
            Button("Settings", systemImage: "gearshape") { sheet = .connection }
                .circleControl().disabled(composer.busy)
        }
        .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "paperplane.fill").font(.system(size: 42)).foregroundStyle(lime)
            Text("New prompt").font(.title2.bold())
            Text("Type below or add a screenshot or recording.").foregroundStyle(.secondary)
            Spacer()
        }.padding(.vertical, 24).frame(maxWidth: .infinity)
    }

    private var setup: some View {
        VStack(spacing: 14) {
            Image(systemName: "laptopcomputer").font(.largeTitle).foregroundStyle(lime)
            Text("Connect your Mac").font(.title2.bold())
            Text("Send screenshots, recordings, links and notes to a new or existing T3 thread.")
                .foregroundStyle(.secondary)
            Button("Set up connection") { sheet = .connection }
                .buttonStyle(.borderedProminent).foregroundStyle(.black)
        }.multilineTextAlignment(.center).padding(20)
    }

    private var gallery: some View {
        ZStack(alignment: .trailing) {
            RadialGradient(
                colors: [.orange.opacity(0.12), .clear], center: .center,
                startRadius: 0, endRadius: 200
            ).allowsHitTesting(false)
            TabView(selection: $page) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, data in
                    Button {
                        sheet = .preview
                    } label: {
                        PhotoPreview(data: data).padding(.horizontal, 48).padding(.vertical, 8)
                    }
                    .buttonStyle(.plain).tag(index)
                    .accessibilityLabel("Preview image \(index + 1) of \(images.count)")
                }
            }
            .tabViewStyle(.page(indexDisplayMode: images.count > 1 ? .always : .never))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            if images.indices.contains(page) {
                let index = page
                let data = images[index]
                VStack(spacing: 10) {
                    Button("Remove image \(index + 1)", systemImage: "xmark") {
                        composer.draft.removeImage(data, at: index)
                    }.disabled(locked)
                    Spacer(minLength: 0)
                    Button("Expand", systemImage: "arrow.up.left.and.arrow.down.right") { sheet = .preview }
                    Button("Extract text from image \(index + 1)", systemImage: "text.viewfinder") { extract(data) }
                        .disabled(locked)
                    if images.count < PhoneShot.maxImages {
                        // The dock still has Add Photos when the rail runs out of room.
                        ViewThatFits(in: .vertical) {
                            addPhotos(symbol: "plus").disabled(locked)
                            Color.clear.frame(width: 0, height: 0)
                        }.layoutPriority(1)
                    }
                }
                .buttonStyle(CircleControl()).labelStyle(.iconOnly)
            }
        }
    }

    private var preview: some View {
        NavigationStack {
            TabView(selection: $page) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, data in
                    // Only the visible page needs a larger bitmap in the extension.
                    PhotoPreview(data: data, expanded: index == page)
                        .id(index == page).tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: images.count > 1 ? .always : .never))
            .navigationTitle("Image \(page + 1) of \(images.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { sheet = nil } }
        }.presentationDetents([.large])
    }

    private var context: some View {
        ForEach(Array(composer.draft.context.enumerated()), id: \.offset) { index, text in
            HStack {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(text).font(.footnote).lineLimit(3).textSelection(.enabled)
                Spacer()
                Button("Remove shared text \(index + 1)", systemImage: "xmark.circle.fill") {
                    composer.draft.context.remove(text, at: index)
                }.circleControl()
            }.padding(.leading, 12).background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    @ViewBuilder private var feedback: some View {
        if let error = composer.error {
            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                .font(.callout).textSelection(.enabled)
            if (composer.draft.target == nil || composer.refreshError == error) && composer.receiver != nil {
                Button("Reload destinations") {
                    Task {
                        composer.error = nil
                        await composer.refresh()
                    }
                }
            }
        }
        if let clips = composer.draft.clips {
            ForEach(Array(clips.enumerated()), id: \.element.id) { index, clip in
                if let video = clip.original {
                    Toggle(isOn: composer.includeVideo(clip.id)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(clips.count == 1 ? "Include original video" : "Include video \(index + 1)")
                                .font(.subheadline.weight(.medium))
                            Text(
                                clip.include
                                    ? "Includes audio and metadata · \(video.count.formatted(.byteCount(style: .file)))"
                                    : "Still frames only · No audio"
                            )
                            .font(.footnote).foregroundStyle(.secondary)
                        }
                    }.disabled(locked).padding(.horizontal, 8)
                } else {
                    Label(
                        clip.unsupportedFormat
                            ? "Still frames only. Export the video as a compatible MOV or MP4."
                            : "Still frames only. Trim the video to fit the 25 MB limit.", systemImage: "film"
                    )
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        if let notice = composer.notice {
            Label(notice, systemImage: "tray").foregroundStyle(.secondary).font(.callout)
        }
    }

    private var dock: some View {
        VStack(spacing: 6) {
            if composer.receiver != nil {
                destination.disabled(locked)
                Divider()
                if let target = composer.draft.target, target.thread == nil, composer.draft.submittedTo == nil {
                    modelMenus.disabled(locked)
                }
            }
            editor.disabled(locked)
            actions
        }
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 12)
        .background(
            LinearGradient(
                colors: [Color(white: 0.16), Color(white: 0.115)],
                startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 32)
        )
        .overlay(RoundedRectangle(cornerRadius: 32).strokeBorder(.white.opacity(0.1)))
    }

    private var destination: some View {
        Button {
            typing = false
            sheet = .targets
        } label: {
            HStack(spacing: 10) {
                if let target = composer.draft.target {
                    Image(systemName: target.thread == nil ? "folder" : "bubble.left").foregroundStyle(lime)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(target.thread == nil ? "New in \(target.title)" : target.title)
                            .lineLimit(2)
                        if target.thread != nil {
                            Text(target.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                } else if composer.loading {
                    ProgressView("Finding destinations…")
                } else {
                    Text("Choose destination")
                }
                Spacer()
                Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
    }

    private var editor: some View {
        PromptEditor(text: $composer.draft.prompt, typing: $typing)
            .id(composer.draft.id)
            .frame(height: editorHeight)
            .overlay(alignment: .topLeading) {
                if composer.draft.prompt.isEmpty {
                    Text("What should T3 do?").foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 8).allowsHitTesting(false)
                }
            }
            .accessibilityLabel("What should T3 do?")
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if images.count < PhoneShot.maxImages {
                addPhotos(symbol: "photo").circleControl().disabled(locked)
            }
            if composer.importing {
                ProgressView()
            } else if !typing {
                Text("\(images.count) / \(PhoneShot.maxImages)").monospacedDigit()
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if typing {
                Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { typing = false }
                    .circleControl()
            }
            if composer.draft.submittedTo != nil && !composer.busy && close == nil {
                Button("Compose another", systemImage: "square.and.pencil") { composer.reset() }.circleControl()
            } else if !composer.draft.isEmpty && !locked {
                Button("Save for later", systemImage: "bookmark") {
                    if composer.store() {
                        if let close {
                            close()
                        } else {
                            composer.reset()
                            composer.notice = "Draft saved on this iPhone."
                        }
                    }
                }.circleControl()
            }
            Button {
                typing = false
                Task { await composer.send() }
            } label: {
                Group {
                    if composer.busy {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: composer.draft.submittedTo == nil ? "arrow.up" : "arrow.clockwise")
                    }
                }.font(.title3.bold()).foregroundStyle(.black)
                    .frame(width: 48, height: 48).background(lime, in: Circle())
            }
            .accessibilityLabel(
                composer.busy
                    ? "Sending"
                    : composer.draft.submittedTo != nil
                        ? "Check or retry" : composer.draft.target?.thread == nil ? "Start thread" : "Add to thread"
            )
            .buttonStyle(.plain).disabled(!composer.canSend).opacity(composer.canSend || composer.busy ? 1 : 0.4)
        }
    }

    private func addPhotos(symbol: String) -> some View {
        PhotosPicker(
            selection: $composer.picked, maxSelectionCount: max(1, PhoneShot.maxImages - images.count),
            selectionBehavior: .ordered, matching: .any(of: [.images, .videos])
        ) {
            Label("Add photos or recordings", systemImage: symbol)
        }
    }

    private func extract(_ data: Data) {
        composer.extractText {
            try await Task.detached {
                let request = VNRecognizeTextRequest()
                try VNImageRequestHandler(data: data).perform([request])
                guard let lines = request.results else { return "" }
                return lines.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            }.value
        }
    }

    @ViewBuilder private var modelMenus: some View {
        if let catalog = composer.models {
            HStack {
                Menu {
                    Button("Project default") {
                        composer.models?.chooseModel(nil)
                        composer.draft.model = nil
                    }
                    ForEach(catalog.models.indices, id: \.self) { i in
                        let model = catalog.models[i]
                        Button("\(model.provider) · \(model.name)") {
                            composer.models?.chooseModel(model, pin: true)
                            composer.draft.model = composer.models?.selection
                        }
                    }
                } label: {
                    let name = catalog.current?.name ?? "Project default"
                    let saved = composer.cachedModels && catalog.overrideModel == nil
                    Label(
                        composer.missingModel ? "Choose model" : (saved ? "Saved · " + name : name), systemImage: "cpu"
                    )
                    .lineLimit(1)
                }
                Spacer()
                if !composer.missingModel && !catalog.effortStops.isEmpty {
                    EffortControl(
                        stops: catalog.effortStops, standard: catalog.defaultStop,
                        stop: Binding(
                            get: { composer.models?.effortStop ?? 0 },
                            set: { stop in
                                composer.models?.chooseEffort(stop: stop)
                                composer.draft.model = composer.models?.selection
                            }))
                }
            }.font(.subheadline)
        }
        if let modelError = composer.modelError {
            Button(modelError + " Retry") { Task { await composer.loadModels() } }.font(.footnote)
        } else if composer.models == nil {
            HStack {
                Text("Project default").foregroundStyle(.secondary)
                Spacer()
                ProgressView()
            }
        }
    }

    private func sent(_ receipt: PhoneReceipt) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 52)).foregroundStyle(.green)
            Text(receipt.message).font(.title2.bold())
            Text(composer.draft.target?.title ?? "").multilineTextAlignment(.center).foregroundStyle(.secondary)
            if let close {
                Button("Done", action: close).buttonStyle(.borderedProminent).foregroundStyle(.black)
            } else {
                if let link = receipt.appLink, let url = URL(string: link), url.scheme == "t3code" {
                    Button("Open in T3") {
                        openURL(url) { opened in
                            if !opened { composer.error = "Install T3 Code and pair this Mac to open the thread." }
                        }
                    }.buttonStyle(.borderedProminent).foregroundStyle(.black)
                }
                Button("New prompt") { composer.reset() }
            }
            if let error = composer.error { Text(error).font(.caption).foregroundStyle(.red) }
        }.frame(maxWidth: .infinity).padding(.vertical, 32)
    }
}

// A vertical ScrollView proposes an unbounded height. Fill the viewport when
// possible, but let the stack scroll if even its smallest layout is taller.
private struct ComposerLayout: Layout {
    let viewport: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let minimum = subviews[0].sizeThatFits(ProposedViewSize(width: viewport.width, height: 0))
        return CGSize(width: viewport.width, height: max(minimum.height, viewport.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

// Press and drag up or down to change the effort in one move. A tap leaves the
// slider open. The popover keeps it clear of the finger and the keyboard.
private struct EffortControl: View {
    let stops: [String]
    let standard: Int
    @Binding var stop: Int
    @Environment(\.isEnabled) private var isEnabled
    @State private var open = false
    @State private var start: Int?
    @State private var dragged = false
    @GestureState private var pressing: Bool?

    init(stops: [String], standard: Int, stop: Binding<Int>) {
        self.stops = stops
        self.standard = standard
        _stop = stop
    }

    var body: some View {
        Label(stops.indices.contains(stop) ? stops[stop] : "Default", systemImage: "gauge.with.dots.needle.50percent")
            .lineLimit(1).foregroundStyle(.tint).opacity(isEnabled ? 1 : 0.4)
            .frame(minHeight: 44).contentShape(Rectangle())
            .highPriorityGesture(drag)
            // Keep the 44-point target without making the dock taller.
            .padding(.vertical, -12)
            // A cancelled touch gets no onEnded, but it does reset the gesture state.
            .onChange(of: pressing) { _, down in if down == nil { finish() } }
            .popover(isPresented: $open, arrowEdge: .bottom) {
                EffortSlider(stops: stops, standard: standard, stop: $stop)
                    .presentationCompactAdaptation(.popover)
                    // The Share Extension otherwise follows the source app's appearance.
                    .preferredColorScheme(.dark)
            }
            .sensoryFeedback(.selection, trigger: stop)
            .accessibilityElement(children: .ignore)
            .effortAccessibility(stops: stops, stop: $stop)
            .accessibilityAction { open = true }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($pressing) { _, down, _ in down = true }
            .onChanged { value in
                let from = start ?? stop
                if start == nil {
                    start = from
                    open = true
                }
                if abs(value.translation.height) > 10 { dragged = true }
                guard dragged else { return }
                let next = min(max(from - Int((value.translation.height / 30).rounded()), 0), stops.count - 1)
                if next != stop { stop = next }
            }
    }

    private func finish() {
        if dragged { open = false }
        start = nil
        dragged = false
    }
}

private struct EffortSlider: View {
    let stops: [String]
    let standard: Int
    @Binding var stop: Int

    var body: some View {
        GeometryReader { space in
            let row = space.size.height / CGFloat(stops.count)
            ZStack(alignment: .bottomLeading) {
                Capsule().fill(.white.opacity(0.12)).frame(width: 34)
                Capsule().fill(.tint).frame(width: 34, height: max(34, row * CGFloat(stop + 1)))
                VStack(spacing: 0) {
                    ForEach(stops.indices.reversed(), id: \.self) { index in
                        HStack(spacing: 14) {
                            Circle().fill(index <= stop ? .black.opacity(0.45) : .white.opacity(0.35))
                                .frame(width: 5, height: 5).frame(width: 34)
                            Text(stops[index]).fontWeight(index == stop ? .semibold : .regular)
                                .foregroundStyle(index == stop ? .primary : .secondary)
                            if index == standard && stops[index] != "Default" {
                                Text("Default").font(.caption2).foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 0)
                        }.lineLimit(1).frame(height: row)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
                    let next = min(max(Int((space.size.height - value.location.y) / row), 0), stops.count - 1)
                    if next != stop { stop = next }
                })
        }
        .font(.subheadline).dynamicTypeSize(...DynamicTypeSize.xLarge)
        .animation(.snappy(duration: 0.15), value: stop)
        // Shrink the rows when the keyboard leaves little room.
        .frame(minHeight: CGFloat(stops.count) * 22, idealHeight: CGFloat(stops.count) * 40)
        .frame(width: 190).padding(16)
        .accessibilityElement(children: .ignore)
        .effortAccessibility(stops: stops, stop: $stop)
    }
}

extension View {
    fileprivate func effortAccessibility(stops: [String], stop: Binding<Int>) -> some View {
        accessibilityLabel("Reasoning effort")
            .accessibilityValue(stops.indices.contains(stop.wrappedValue) ? stops[stop.wrappedValue] : "Default")
            .accessibilityAdjustableAction { direction in
                let next = stop.wrappedValue + (direction == .increment ? 1 : -1)
                if stops.indices.contains(next) { stop.wrappedValue = next }
            }
    }
}

private struct CircleControl: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.medium))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(.white.opacity(configuration.isPressed ? 0.22 : 0.09), in: Circle())
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

extension View {
    fileprivate func circleControl() -> some View {
        labelStyle(.iconOnly).buttonStyle(CircleControl())
    }
}

private struct PhotoPreview: View {
    let data: Data
    var expanded = false
    @State private var thumbnail: UIImage?

    var body: some View {
        Group {
            if let thumbnail {
                let shape = RoundedRectangle(cornerRadius: expanded ? 0 : 20)
                Image(uiImage: thumbnail).resizable().scaledToFit()
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(.white.opacity(0.15)))
                    .shadow(color: .black.opacity(0.38), radius: 18, y: 8)
            } else {
                ProgressView()
            }
        }.task(id: data) {
            thumbnail = nil
            let size: CGFloat = expanded ? 2048 : 1024
            let preview = await UIImage(data: data)?.byPreparingThumbnail(ofSize: CGSize(width: size, height: size))
            if !Task.isCancelled { thumbnail = preview }
        }
    }
}

// What the importer needs from a picked photo or recording.
protocol PickedMedia {
    var supportedContentTypes: [UTType] { get }
    func loadTransferable<T: Transferable>(type: T.Type) async throws -> T?
}

extension PhotosPickerItem: PickedMedia {}

struct MediaSelection {
    let types: [UTType]
    let photo: @MainActor () async throws -> Data?
    let movie: @MainActor () async throws -> Recording?
}

extension Composer {
    // The picker and text recognition share one lock, including while a draft is replaced.
    private func runImport(finished: (() -> Void)? = nil, _ operation: @escaping @MainActor (UUID) async throws -> Void)
        -> Task<Void, Never>
    {
        guard !importing else {
            finished?()
            error = "An import is in progress. Try again when it finishes."
            return Task {}
        }
        let draftID = draft.id
        importing = true
        return Task {
            defer {
                finished?()
                importing = false
            }
            do { try await operation(draftID) } catch {
                if draftID == draft.id { self.error = error.localizedDescription }
            }
        }
    }

    @discardableResult
    func importPhotos(_ items: [some PickedMedia]) -> Task<Void, Never>? {
        guard !items.isEmpty else { return nil }
        return importMedia(
            items.map { item in
                MediaSelection(
                    types: item.supportedContentTypes,
                    photo: { try await item.loadTransferable(type: Data.self) },
                    movie: { try await item.loadTransferable(type: Recording.self) })
            }
        ) { self.picked = [] }
    }

    @discardableResult
    func importMedia(_ items: [MediaSelection], finished: @escaping () -> Void) -> Task<Void, Never> {
        runImport(finished: finished) { [self] draftID in
            for (index, item) in items.enumerated() {
                if !item.types.contains(.livePhoto), item.types.contains(where: { $0.conforms(to: .movie) }) {
                    let slots = Recording.slots(used: draft.images.count, reserving: items.count - index - 1)
                    guard let recording = try await item.movie() else { throw Problem("Could not load recording.") }
                    let capture = try await recording.consume(limit: slots)
                    guard draftID == draft.id else { return }
                    draft.append(capture)
                } else {
                    guard let data = try await item.photo() else { throw Problem("Could not load photo.") }
                    guard draftID == draft.id else { return }
                    try draft.addImage(data)
                }
            }
        }
    }

    @discardableResult
    func extractText(_ recognize: @escaping @MainActor () async throws -> String) -> Task<Void, Never> {
        runImport { [self] draftID in
            let text = try await recognize()
            guard draftID == draft.id else { return }
            if text.isEmpty { throw Problem("No text found in this image.") }
            draft.context.append(text)
        }
    }
}
