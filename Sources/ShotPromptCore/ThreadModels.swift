import Foundation

public func modelArguments(_ choice: [String: String]?, thread: String?, executable: String) -> [String] {
    guard thread == nil, let choice, listsLinkedThreads(dispatchBin: executable) else { return [] }
    let data = try! JSONEncoder().encode(choice)
    return ["--shot-model=" + String(decoding: data, as: UTF8.self)]
}
