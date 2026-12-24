import ShotPromptKit
import AppKit
import ShotPromptCore

// Scoped to one compose panel. No model preference is written back to T3.
final class ModelBar: NSView {
    private static var cache: [String: (catalog: ThreadModels, at: Date)] = [:]
    private static let cacheTTL: TimeInterval = 60
    private static let cpuIcon = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)
    private static let effortIcon = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: nil)
    private static let resetIcon = NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: nil)

    private let model = ChipButton(frame: .zero)
    private let effort = ChipButton(frame: .zero)
    private let reset = FirstMouseButton(frame: .zero)
    private var lookup: SearchRequest?
    private var loadError: String?
    private var root: String?
    private(set) var catalog: ThreadModels?
    var present: ((NSMenu, NSButton) -> Void)?
    var enabled = true { didSet { if !isHidden && enabled != oldValue { render() } } }
    var choice: [String: String]? { catalog?.selection }

    static func warmCache(for folder: String) {
        guard cache[folder] == nil else { return }
        let request = SearchRequest()
        DispatchQueue.global(qos: .utility).async {
            let response = runDispatcher(executable: config.dispatchBin, arguments: ["--list-models", "--cwd", folder],
                                         environment: config.environment, home: config.home, search: request)
            let json = response.output.split(separator: "\n").last { $0.hasPrefix("{") } ?? ""
            let parsed = response.ok ? try? JSONDecoder().decode(ThreadModels.self, from: Data(json.utf8)) : nil
            guard let parsed else { return }
            DispatchQueue.main.async {
                if cache[folder] == nil { cache[folder] = (parsed, Date()) }
            }
        }
    }

    init(width: CGFloat) {
        super.init(frame: NSRect(x: 14, y: PanelMetrics.footerHeight, width: width - 28, height: 38))
        for button in [model, effort, reset] {
            button.isBordered = false
            button.refusesFirstResponder = true
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.target = self
            button.lineBreakMode = .byTruncatingMiddle
            button.imagePosition = .imageLeading
            addSubview(button)
        }
        model.contentTintColor = .labelColor
        model.image = Self.cpuIcon
        effort.contentTintColor = .labelColor
        effort.image = Self.effortIcon
        model.action = #selector(showModels)
        effort.action = #selector(showEfforts)
        reset.action = #selector(useDefault)
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }
    deinit { lookup?.cancel() }

    func hide() {
        isHidden = true
        lookup?.cancel()
        lookup = nil
        catalog = nil
        root = nil
        loadError = nil
        enabled = true
    }

    func update(for target: SendTarget) {
        guard case .newThread(let folder) = target else {
            hide()
            return
        }
        isHidden = false
        guard folder != root else { return }
        root = folder
        loadError = nil
        if let cached = Self.cache[folder] {
            catalog = cached.catalog
            lookup?.cancel()
            lookup = nil
            render()
            if Date().timeIntervalSince(cached.at) >= Self.cacheTTL {
                load(folder, background: true)
            }
            return
        }
        catalog = nil
        load(folder, background: false)
    }

    private func load(_ folder: String, background: Bool = false) {
        lookup?.cancel()
        let request = SearchRequest()
        loadError = nil
        lookup = request
        if !background { render() }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response = runDispatcher(executable: config.dispatchBin, arguments: ["--list-models", "--cwd", folder],
                                         environment: config.environment, home: config.home, search: request)
            let json = response.output.split(separator: "\n").last { $0.hasPrefix("{") } ?? ""
            let parsed = response.ok ? try? JSONDecoder().decode(ThreadModels.self, from: Data(json.utf8)) : nil
            DispatchQueue.main.async {
                if let parsed { Self.cache[folder] = (parsed, Date()) }
                guard let self, self.lookup === request else { return }
                self.lookup = nil
                // Preserve the user's override on refresh, even if lookup fails.
                if var refreshed = parsed {
                    refreshed.restore(self.catalog?.selection)
                    self.catalog = refreshed
                } else if self.catalog == nil {
                    self.loadError = response.ok || response.output.isEmpty ? "Check T3 and update t3-dispatch." : String(response.output.suffix(300))
                }
                self.render()
            }
        }
    }

    private func render() {
        let selected = catalog?.current
        let automatic = choice?.isEmpty != false
        let loading = lookup != nil && catalog == nil
        let placeholder = catalog != nil ? "Choose a model" : "Retry loading models"
        let title = selected?.name ?? (loading ? "Loading T3 models…" : placeholder)
        let duplicate = catalog?.models.filter { $0.name == title }.count ?? 0
        let provider = selected?.provider ?? ""
        let display = duplicate > 1 && !title.hasPrefix(provider + " ") ? provider + " · " + title : title
        model.title = " " + display + "  ▾"
        model.setAccessibilityLabel("Model, " + display)
        model.toolTip = loadError ?? selected.map { $0.provider + " · " + $0.name } ?? title
        model.isEnabled = enabled && !loading
        effort.isHidden = selected?.efforts.isEmpty != false
        effort.isEnabled = enabled && !loading
        let level = catalog?.effortLabel ?? "Default"
        effort.title = " " + level + "  ▾"
        effort.setAccessibilityLabel("Reasoning effort, " + level)
        effort.toolTip = "Reasoning effort"
        reset.title = automatic ? (selected == nil ? "" : "T3 default") : " Reset"
        reset.image = automatic ? nil : Self.resetIcon
        reset.font = .systemFont(ofSize: 11)
        reset.contentTintColor = automatic ? .secondaryLabelColor : .controlAccentColor
        reset.isEnabled = enabled && !automatic && !loading
        reset.toolTip = "Use T3’s default model and effort for this project"
        reset.frame = NSRect(x: bounds.width - 78, y: 6, width: 78, height: 26)
        let ew = effort.isHidden ? 0 : min(145, ceil(effort.chipWidth) + 6)
        let mw = min(ceil(model.chipWidth) + 6, reset.frame.minX - ew - 14)
        model.frame = NSRect(x: 0, y: 6, width: mw, height: 26)
        effort.frame = NSRect(x: mw + 7, y: 6, width: ew, height: 26)
    }

    private func item(_ title: String, _ action: Selector, _ tag: Int, _ checked: Bool) -> NSMenuItem {
        let option = NSMenuItem(title: title, action: action, keyEquivalent: "")
        option.tag = tag
        option.target = self
        option.state = checked ? .on : .off
        return option
    }

    @objc private func showModels() {
        guard let catalog else {
            if let root { load(root) }
            return
        }
        let menu = NSMenu()
        menu.addItem(item("Use T3 default", #selector(useDefault), -1, choice?.isEmpty != false))
        menu.addItem(item("Refresh models", #selector(refreshModels), -1, false))
        var provider = ""
        for (i, entry) in catalog.models.enumerated() {
            if provider != entry.instance {
                provider = entry.instance
                menu.addItem(.separator())
                if #available(macOS 14, *) {
                    menu.addItem(.sectionHeader(title: entry.provider))
                } else {
                    menu.addItem(withTitle: entry.provider, action: nil, keyEquivalent: "")
                }
            }
            let checked = !catalog.selection.isEmpty && catalog.current?.instance == entry.instance && catalog.current?.id == entry.id
            menu.addItem(item(entry.name, #selector(selectModel(_:)), i, checked))
        }
        present?(menu, model)
    }

    @objc private func showEfforts() {
        guard let catalog, let selected = catalog.current else { return }
        let menu = NSMenu()
        let level = selected.efforts.first { $0.id == selected.effort }
        menu.addItem(item(level.map { "Model default · " + $0.label } ?? "Model default", #selector(selectEffort(_:)), -1, catalog.overrideEffort == nil))
        menu.addItem(.separator())
        for (i, level) in selected.efforts.enumerated() {
            menu.addItem(item(level.label, #selector(selectEffort(_:)), i, catalog.overrideEffort == level.id))
        }
        present?(menu, effort)
    }

    @objc private func refreshModels() {
        if let root { load(root, background: false) }
    }

    @objc private func useDefault() {
        catalog?.chooseModel(nil)
        render()
    }

    @objc private func selectModel(_ item: NSMenuItem) {
        guard let items = catalog?.models, items.indices.contains(item.tag) else { return }
        let entry = items[item.tag]
        catalog?.chooseModel(entry)
        render()
    }

    @objc private func selectEffort(_ item: NSMenuItem) {
        guard let levels = catalog?.current?.efforts, item.tag == -1 || levels.indices.contains(item.tag) else { return }
        let value = item.tag < 0 ? nil : levels[item.tag].id
        catalog?.chooseEffort(value)
        render()
    }
}
