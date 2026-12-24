import Foundation
import ShotPromptCore
import ShotPromptKit

func makePhoneReceiver(_ config: Config) -> PhoneReceiver? {
    // Other custom commands might take a lookup flag as a prompt.
    guard listsLinkedThreads(dispatchBin: config.dispatchBin) else { return nil }
    func lookup(_ arguments: [String], timeout: TimeInterval = 6) -> String {
        let result = runDispatcher(executable: config.dispatchBin, arguments: arguments,
                                   environment: config.environment, home: config.home,
                                   search: SearchRequest(timeout: timeout))
        return result.ok ? result.output : ""
    }
    let linkedCache = ExpiringCache<String, [OpenThread]>(freshTTL: 15, staleTTL: 600)
    let localActiveCache = ExpiringCache<String, [OpenThread]>(freshTTL: 3, staleTTL: 120)
    let allThreadsCache = ExpiringCache<String, [OpenThread]>(freshTTL: 10, staleTTL: 120)
    let searchCache = ExpiringCache<String, [OpenThread]>(freshTTL: 15, staleTTL: 60)
    let modelsCache = ExpiringCache<String, String>(freshTTL: 30, staleTTL: 600)

    func loadLinkedActive() -> [OpenThread]? {
        let result = runDispatcher(executable: config.dispatchBin, arguments: listThreadsArguments,
                                   environment: config.environment, home: config.home, search: SearchRequest())
        return result.ok ? linkedThreads(dispatchOutput: result.output) : nil
    }
    func loadLocalActive() -> [OpenThread]? {
        loadThreads(databasePath: config.t3Database, limit: 50, includeSettled: false)
    }
    func loadAllLocal() -> [OpenThread]? {
        loadThreads(databasePath: config.t3Database, limit: -1, includeSettled: true)
    }
    func loadModels(for folder: String) -> String? {
        let output = lookup(["--list-models", "--cwd", folder])
        let line = String(output.split(separator: "\n").last { $0.hasPrefix("{") } ?? "")
        return line.isEmpty ? nil : line
    }

    // Pre-warm caches at startup so the first iPhone open answers in milliseconds.
    localActiveCache.triggerRefresh("", load: loadLocalActive)
    linkedCache.triggerRefresh("", load: loadLinkedActive)
    modelsCache.triggerRefresh(config.threadCwd) { loadModels(for: config.threadCwd) }

    let storage = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ShotPrompt/Receipts")
    return PhoneReceiver(directory: storage, threads: { query in
        if query.isEmpty {
            let local = localActiveCache.get("", load: loadLocalActive) ?? []
            // Never block an open on slow/asleep peer Macs; refresh linked threads in background.
            let linked = linkedCache.peekAndRefresh("", load: loadLinkedActive) ?? []
            return mergedThreads(local: local, linked: linked).filter { $0.state == .active }
        }
        let search = query.unicodeScalars.count >= 2
        if !search {
            let local = allThreadsCache.get("all", load: loadAllLocal) ?? []
            let linked = linkedCache.peekAndRefresh("", load: loadLinkedActive) ?? []
            return combinedSearchResults(local: localSearchResults(query: query, catalog: local, ids: []),
                                         remote: localSearchResults(query: query, catalog: linked, ids: []),
                                         query: query)
        }
        let cacheKey = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return searchCache.get(cacheKey) {
            // Run remote peer search, local message search and SQLite catalog lookup in parallel.
            // Cap remote peer search at 2s so an asleep/slow peer never stalls the phone.
            let args = ["--search-threads=" + query]
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var linked: [OpenThread] = []
            var ids: [String] = []
            var local: [OpenThread] = []
            group.enter()
            queue.async {
                linked = linkedThreads(dispatchOutput: lookup(listThreadsArguments + args, timeout: 2))
                group.leave()
            }
            group.enter()
            queue.async {
                ids = (try? JSONDecoder().decode([String].self, from: Data(lookup(args, timeout: 3).utf8))) ?? []
                group.leave()
            }
            group.enter()
            queue.async {
                local = allThreadsCache.get("all", load: loadAllLocal) ?? []
                group.leave()
            }
            group.wait()
            if linked.isEmpty, let cachedLinked = linkedCache.peekAndRefresh("", load: loadLinkedActive) {
                linked = localSearchResults(query: query, catalog: cachedLinked, ids: [])
            }
            return combinedSearchResults(local: localSearchResults(query: query, catalog: local, ids: ids),
                                         remote: linked, query: query)
        } ?? []
    }, models: { folder in
        modelsCache.get(folder) { loadModels(for: folder) } ?? ""
    }, send: { shot, files, folder in
        let result = dispatch(executable: config.dispatchBin, prompt: shot.prompt, images: files, cwd: folder,
                              environment: config.environment, home: config.home, thread: shot.target.thread,
                              threadEnvironment: shot.target.environment, modelChoice: shot.model)
        if result.ok {
            localActiveCache.triggerRefresh("", load: loadLocalActive)
            allThreadsCache.triggerRefresh("all", load: loadAllLocal)
        }
        return result
    }, sendWait: 10)
}
