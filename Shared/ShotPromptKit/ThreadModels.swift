import Foundation

public struct ThreadModels: Codable {
    public struct Model: Codable {
        public struct Effort: Codable {
            public let id, label: String
        }
        public let instance, provider, id, name: String
        public let efforts: [Effort]
        public let effort: String?
    }

    public let models: [Model]
    private let instance, model: String
    public private(set) var overrideModel: Model?
    public private(set) var overrideEffort: String?

    public var current: Model? {
        overrideModel ?? models.first { $0.instance == instance && $0.id == model }
    }

    public var effortLabel: String {
        guard let current else { return "Default" }
        return current.efforts.first { $0.id == (overrideEffort ?? current.effort) }?.label ?? "Default"
    }

    public mutating func chooseModel(_ model: Model?, pin: Bool = false) {
        // A named choice on the phone can refer to yesterday's project default.
        overrideModel = !pin && model?.instance == instance && model?.id == self.model ? nil : model
        overrideEffort = nil
    }

    public mutating func restore(_ choice: [String: String]?, pin: Bool = false) {
        guard let choice,
            let model = models.first(where: {
                $0.instance == choice["instance"] && $0.id == choice["model"]
            })
        else { return }
        chooseModel(model, pin: pin)
        chooseEffort(choice["effort"])
    }

    public mutating func chooseEffort(_ id: String?) {
        overrideEffort = current?.efforts.first { $0.id == id }?.id
    }

    // Slider positions, lowest first. The model's own default is one of its
    // levels. If T3 does not name one, "Default" is an extra stop at the bottom.
    public var effortStops: [String] {
        guard let current, !current.efforts.isEmpty else { return [] }
        return (defaultLevel == nil ? ["Default"] : []) + current.efforts.map(\.label)
    }

    public var defaultStop: Int { defaultLevel ?? 0 }

    public var effortStop: Int {
        guard let level = current?.efforts.firstIndex(where: { $0.id == overrideEffort }) else { return defaultStop }
        return defaultLevel == nil ? level + 1 : level
    }

    private var defaultLevel: Int? {
        current?.efforts.firstIndex { $0.id == current?.effort }
    }

    // Returning to the default stop removes the override, so T3 decides again.
    public mutating func chooseEffort(stop: Int) {
        guard let current, effortStops.indices.contains(stop) else { return }
        let level = defaultLevel == nil ? stop - 1 : stop
        chooseEffort(stop == defaultStop ? nil : current.efforts[level].id)
    }

    // An untouched picker follows T3 at launch, even if its settings changed
    // while composing. An effort override pins the displayed provider/model.
    public var selection: [String: String] {
        guard let current, overrideModel != nil || overrideEffort != nil else { return [:] }
        var choice = ["instance": current.instance, "model": current.id]
        choice["effort"] = overrideEffort
        return choice
    }
}
