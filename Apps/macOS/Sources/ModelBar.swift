import AppKit
import ShotPromptCore
import ShotPromptKit

// Scoped to one compose panel. No model preference is written back to T3.
final class ModelBar: NSView {
    private let model = ChipButton(frame: .zero)
    private let effort = ChipButton(frame: .zero)
    private let reset = FirstMouseButton(frame: .zero)
    private var lookup: SearchRequest?
    private var loadError: String?
    private var root: String?
    private(set) var catalog: ThreadModels?
    var present: ((NSMenu, NSButton) -> Void)?
    var enabled = true { didSet { render() } }
    var choice: [String: String]? { catalog?.selection }

    typealias Fetch = @Sendable (String, SearchRequest) -> (ok: Bool, output: String)
    private let fetch: Fetch

    convenience init(width: CGFloat, configuration: Config) {
        let executable = configuration.dispatchBin
        let environment = configuration.environment
        let home = configuration.home
        self.init(width: width) { folder, request in
            runDispatcher(
                executable: executable, arguments: ["--list-models", "--cwd", folder],
                environment: environment, home: home, search: request)
        }
    }

    init(width: CGFloat, fetch: @escaping Fetch) {
        self.fetch = fetch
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
        effort.contentTintColor = .labelColor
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
    }

    func update(for target: SendTarget) {
        guard case .newThread(let folder) = target else {
            hide()
            return
        }
        isHidden = false
        guard folder != root else { return }
        root = folder
        catalog = nil
        load(folder)
    }

    private func load(_ folder: String) {
        lookup?.cancel()
        let request = SearchRequest()
        loadError = nil
        lookup = request
        render()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, fetch] in
            let response = fetch(folder, request)
            let json = response.output.split(separator: "\n").last { $0.hasPrefix("{") } ?? ""
            let parsed = response.ok ? try? JSONDecoder().decode(ThreadModels.self, from: Data(json.utf8)) : nil
            DispatchQueue.main.async {
                guard let self, self.lookup === request else { return }
                self.lookup = nil
                // Preserve the user's override on refresh, even if lookup fails.
                if var refreshed = parsed {
                    refreshed.restore(self.catalog?.selection)
                    self.catalog = refreshed
                } else {
                    self.loadError =
                        response.ok || response.output.isEmpty
                        ? "Check T3 and update t3-dispatch." : String(response.output.suffix(300))
                }
                self.render()
            }
        }
    }

    private func render() {
        let selected = catalog?.current
        let automatic = choice?.isEmpty != false
        let placeholder = catalog != nil ? "Choose a model" : "Retry loading models"
        let title = selected?.name ?? (lookup == nil ? placeholder : "Loading T3 models…")
        let duplicate = catalog?.models.filter { $0.name == title }.count ?? 0
        let provider = selected?.provider ?? ""
        let display = duplicate > 1 && !title.hasPrefix(provider + " ") ? provider + " · " + title : title
        model.title = " " + display + "  ▾"
        model.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)
        model.setAccessibilityLabel("Model, " + display)
        model.toolTip = loadError ?? selected.map { $0.provider + " · " + $0.name } ?? title
        model.isEnabled = enabled && lookup == nil
        effort.isHidden = selected?.efforts.isEmpty != false
        effort.isEnabled = enabled && lookup == nil
        let level = catalog?.effortLabel ?? "Default"
        effort.title = " " + level + "  ▾"
        effort.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: nil)
        effort.setAccessibilityLabel("Reasoning effort, " + level)
        effort.toolTip = "Reasoning effort"
        reset.title = automatic ? (selected == nil ? "" : "T3 default") : " Reset"
        reset.image =
            automatic ? nil : NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: nil)
        reset.font = .systemFont(ofSize: 11)
        reset.contentTintColor = automatic ? .secondaryLabelColor : .controlAccentColor
        reset.isEnabled = enabled && !automatic && lookup == nil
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
        present?(modelMenu(catalog, sectionHeaders: true), model)
    }

    func modelMenu(_ catalog: ThreadModels, sectionHeaders: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(item("Use T3 default", #selector(useDefault), -1, choice?.isEmpty != false))
        menu.addItem(item("Refresh models", #selector(refreshModels), -1, false))
        var provider = ""
        for (i, entry) in catalog.models.enumerated() {
            if provider != entry.instance {
                provider = entry.instance
                menu.addItem(.separator())
                if #available(macOS 14, *), sectionHeaders {
                    menu.addItem(.sectionHeader(title: entry.provider))
                } else {
                    menu.addItem(withTitle: entry.provider, action: nil, keyEquivalent: "")
                }
            }
            let checked =
                !catalog.selection.isEmpty && catalog.current?.instance == entry.instance
                && catalog.current?.id == entry.id
            menu.addItem(item(entry.name, #selector(selectModel(_:)), i, checked))
        }
        return menu
    }

    @objc private func showEfforts() {
        guard let catalog, let selected = catalog.current else { return }
        let menu = NSMenu()
        let level = selected.efforts.first { $0.id == selected.effort }
        menu.addItem(
            item(
                level.map { "Model default · " + $0.label } ?? "Model default", #selector(selectEffort(_:)), -1,
                catalog.overrideEffort == nil))
        menu.addItem(.separator())
        for (i, level) in selected.efforts.enumerated() {
            menu.addItem(item(level.label, #selector(selectEffort(_:)), i, catalog.overrideEffort == level.id))
        }
        present?(menu, effort)
    }

    @objc private func refreshModels() {
        if let root { load(root) }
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
        guard let levels = catalog?.current?.efforts, item.tag == -1 || levels.indices.contains(item.tag) else {
            return
        }
        let value = item.tag < 0 ? nil : levels[item.tag].id
        catalog?.chooseEffort(value)
        render()
    }
}
