import Foundation

public struct ThreadModels: Decodable {
    public struct Model: Decodable {
        public struct Effort: Decodable {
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

    public mutating func chooseModel(_ model: Model?) {
        overrideModel = model?.instance == instance && model?.id == self.model ? nil : model
        overrideEffort = nil
    }

    public mutating func restore(_ choice: [String: String]?) {
        guard let choice, let model = models.first(where: {
            $0.instance == choice["instance"] && $0.id == choice["model"]
        }) else { return }
        chooseModel(model)
        chooseEffort(choice["effort"])
    }

    public mutating func chooseEffort(_ id: String?) {
        overrideEffort = current?.efforts.first { $0.id == id }?.id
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

public func modelArguments(_ choice: [String: String]?, thread: String?, executable: String) -> [String] {
    guard thread == nil, let choice, listsLinkedThreads(dispatchBin: executable) else { return [] }
    let data = try! JSONEncoder().encode(choice)
    return ["--shot-model=" + String(decoding: data, as: UTF8.self)]
}
