// Times the app's own work behind the slow steps, without its windows. app.py
// builds it into each commit's export, so it calls only what both commits have.
// Usage: CoreBench state.sqlite capture.png
import Foundation
import ShotPromptCore

let db = CommandLine.arguments[1], picture = URL(fileURLWithPath: CommandLine.arguments[2])
var samples: [String: [Double]] = [:]

// Up to 10 samples, or as many as 3 seconds allow.
func time(_ step: String, _ work: () -> Void) {
    let began = DispatchTime.now().uptimeNanoseconds
    var ms: [Double] = []
    while ms.isEmpty || ms.count < 10 && DispatchTime.now().uptimeNanoseconds - began < 3_000_000_000 {
        let start = DispatchTime.now().uptimeNanoseconds
        work()
        ms.append(Double((DispatchTime.now().uptimeNanoseconds - start) / 1000) / 1000)
    }
    samples[step] = ms
}

let projects = loadProjects(databasePath: db)
let entries = pickerEntries(projects: projects, defaultRoot: projects[0].root)
let open = loadThreads(databasePath: db)
var all: [OpenThread] = []
time("load_threads") { all = loadThreads(databasePath: db, limit: -1, includeSettled: true) }
time("popup_rows") {
    _ = popupRows(threads: open, entries: entries, detectedRoot: nil, current: .newThread(root: projects[0].root),
                  query: "marigold", now: Date())
}
time("search_names") { _ = localSearchResults(query: "lavender", catalog: all, ids: []) }
let picked = open.last!
let others = open.dropLast().map { ChipName(title: $0.title, project: $0.project) }
time("fit_label") { _ = fitThreadChipLabel(title: picked.title, project: picked.project, others: others) { $0.count < 24 } }
time("picture") { _ = captureThumbnail(of: picture) }
print(String(decoding: try! JSONSerialization.data(withJSONObject: samples), as: UTF8.self))
