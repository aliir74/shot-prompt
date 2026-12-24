import ImageIO
import SwiftUI
import PhotosUI
import Vision

private enum Sheet: String, Identifiable {
    case connection, targets, saved, preview
    var id: String { rawValue }
}

struct ComposerView: View {
    @ObservedObject var composer: Composer
    var close: (() -> Void)?
    @Environment(\.openURL) var openURL
    @State private var sheet: Sheet?
    @State private var photos: [PhotosPickerItem] = []
    @State private var page = 0
    @State private var typing = false
    @ScaledMetric(relativeTo: .body) private var editorHeight = 86

    private var locked: Bool { composer.busy || composer.importing || composer.draft.submittedTo != nil }
    private var images: [Data] { composer.draft.images }
    private let canvas = Color(red: 0.067, green: 0.071, blue: 0.075)
    private let lime = Color(red: 0.8, green: 0.984, blue: 0.376)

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
        .onChange(of: photos) { _, items in importPhotos(items) }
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
                        Picker("Environment", selection: Binding(get: { current.url }, set: { url in
                            if let next = composer.environments.first(where: { $0.url == url }) { composer.choose(next) }
                        })) {
                            ForEach(composer.environments, id: \.url) { Text($0.name).tag($0.url) }
                        }.disabled(locked || composer.receipt != nil)
                    }
                    Button("Settings", systemImage: "gearshape") { sheet = .connection }
                } label: {
                    HStack(spacing: 7) {
                        if composer.loading && composer.rows.isEmpty { ProgressView().controlSize(.small) }
                        else { Circle().fill(composer.rows.isEmpty ? Color.gray : lime).frame(width: 7, height: 7) }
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
            Text("Send screenshots, recording frames, links and notes to a new or existing T3 thread.")
                .foregroundStyle(.secondary)
            Button("Set up connection") { sheet = .connection }
                .buttonStyle(.borderedProminent).foregroundStyle(.black)
        }.multilineTextAlignment(.center).padding(20)
    }

    private var gallery: some View {
        ZStack(alignment: .trailing) {
            RadialGradient(colors: [.orange.opacity(0.12), .clear], center: .center,
                           startRadius: 0, endRadius: 200).allowsHitTesting(false)
            TabView(selection: $page) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, data in
                    Button { sheet = .preview } label: {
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
                        composer.draft.images.remove(data, at: index)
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
            if composer.draft.target == nil && composer.receiver != nil {
                Button("Reload destinations") { Task { composer.error = nil; await composer.refresh() } }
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
        .background(LinearGradient(colors: [Color(white: 0.16), Color(white: 0.115)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 32))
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
                } else { Text("Choose destination") }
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
            if composer.importing { ProgressView() }
            else if !typing {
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
                        if let close { close() }
                        else { composer.reset(); composer.notice = "Draft saved on this iPhone." }
                    }
                }.circleControl()
            }
            Button {
                typing = false
                Task { await composer.send() }
            } label: {
                Group {
                    if composer.busy { ProgressView().tint(.black) }
                    else { Image(systemName: composer.draft.submittedTo == nil ? "arrow.up" : "arrow.clockwise") }
                }.font(.title3.bold()).foregroundStyle(.black)
                    .frame(width: 48, height: 48).background(lime, in: Circle())
            }
            .accessibilityLabel(composer.busy ? "Sending" : composer.draft.submittedTo != nil
                                ? "Check or retry" : composer.draft.target?.thread == nil ? "Start thread" : "Add to thread")
            .buttonStyle(.plain).disabled(!composer.canSend).opacity(composer.canSend || composer.busy ? 1 : 0.4)
        }
    }

    private func addPhotos(symbol: String) -> some View {
        PhotosPicker(selection: $photos, maxSelectionCount: max(1, PhoneShot.maxImages - images.count),
                     selectionBehavior: .ordered, matching: .any(of: [.images, .videos])) {
            Label("Add photos or recordings", systemImage: symbol)
        }
    }

    private func importPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let draftID = composer.draft.id
        composer.importing = true
        Task {
            defer { photos = []; composer.importing = false }
            do {
                let hasMovie = items.contains {
                    !$0.supportedContentTypes.contains(.livePhoto) &&
                    $0.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                }
                if !hasMovie && items.count > 1 {
                    var jpegs = Array<Data?>(repeating: nil, count: items.count)
                    try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                        for (index, item) in items.enumerated() {
                            group.addTask(priority: .userInitiated) {
                                guard let data = try await item.loadTransferable(type: Data.self) else {
                                    throw Problem("Could not load photo.")
                                }
                                return (index, try Draft.jpeg(data))
                            }
                        }
                        for try await (index, data) in group { jpegs[index] = data }
                    }
                    guard draftID == composer.draft.id else { return }
                    for jpeg in jpegs.compactMap({ $0 }) {
                        try composer.draft.appendPreparedImage(jpeg)
                    }
                    return
                }
                for (index, item) in items.enumerated() {
                    if !item.supportedContentTypes.contains(.livePhoto),
                       item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                        let slots = Recording.slots(used: images.count, reserving: items.count - index - 1)
                        guard let recording = try await item.loadTransferable(type: Recording.self)
                        else { throw Problem("Could not load recording.") }
                        let frames = try await recording.consume(limit: slots)
                        guard draftID == composer.draft.id else { return }
                        composer.draft.images += frames
                        composer.notice = "Only still frames will be sent. No video or audio."
                        continue
                    }
                    guard let data = try await item.loadTransferable(type: Data.self) else { throw Problem("Could not load photo.") }
                    let jpeg = try await Draft.prepareJPEG(data)
                    guard draftID == composer.draft.id else { return }
                    try composer.draft.appendPreparedImage(jpeg)
                }
            } catch { composer.error = error.localizedDescription }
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

private extension View {
    func circleControl() -> some View {
        labelStyle(.iconOnly).buttonStyle(CircleControl())
    }
}

// Bounded in-memory cache of hardware-subsampled thumbnails so swiping,
// expanding or typing never re-decodes full screenshots on the main thread.
private final class ThumbnailCache {
    static let shared: ThumbnailCache = {
        let cache = ThumbnailCache()
        cache.storage.countLimit = 24
        cache.storage.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private let storage = NSCache<NSString, UIImage>()

    static func key(for data: Data, expanded: Bool) -> String {
        // Sample start, middle and end bytes in O(1) so SwiftUI never diffs megabytes.
        var hash: UInt64 = 14695981039346656037
        func mix(_ slice: Data.SubSequence) {
            for byte in slice {
                hash ^= UInt64(byte)
                hash &*= 1099511628211
            }
        }
        let n = data.count
        mix(data.prefix(64))
        if n > 128 { mix(data[(data.startIndex + n / 2 - 32)..<(data.startIndex + n / 2 + 32)]) }
        if n > 64 { mix(data.suffix(64)) }
        return "\(n)-\(hash)-\(expanded ? 1 : 0)"
    }

    func image(for key: String) -> UIImage? {
        storage.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, for key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        storage.setObject(image, forKey: key as NSString, cost: cost)
    }

    static func decode(_ data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

private struct PhotoPreview: View {
    let data: Data
    var expanded = false
    @State private var thumbnail: UIImage?

    private var cacheKey: String { ThumbnailCache.key(for: data, expanded: expanded) }

    var body: some View {
        let image = thumbnail ?? ThumbnailCache.shared.image(for: cacheKey)
        Group {
            if let image {
                let shape = RoundedRectangle(cornerRadius: expanded ? 0 : 20)
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(.white.opacity(0.15)))
                    .shadow(color: .black.opacity(0.38), radius: 18, y: 8)
            } else { ProgressView() }
        }.task(id: cacheKey) {
            let key = cacheKey
            if let cached = ThumbnailCache.shared.image(for: key) {
                thumbnail = cached
                return
            }
            thumbnail = nil
            let maxPixels = expanded ? 2048 : 1024
            let payload = data
            let preview = await Task.detached(priority: .userInitiated) {
                ThumbnailCache.decode(payload, maxPixelSize: maxPixels)
            }.value
            if !Task.isCancelled, let preview {
                ThumbnailCache.shared.store(preview, for: key)
                thumbnail = preview
            }
        }
    }
}
