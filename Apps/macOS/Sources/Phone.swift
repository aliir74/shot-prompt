import Foundation
import ShotPromptCore
import ShotPromptKit

func makePhoneReceiver(_ config: Config) -> PhoneReceiver? {
    // Other custom commands might take a lookup flag as a prompt.
    guard listsLinkedThreads(dispatchBin: config.dispatchBin) else { return nil }
    func lookup(_ arguments: [String]) -> String {
        let result = runDispatcher(
            executable: config.dispatchBin, arguments: arguments,
            environment: config.environment, home: config.home, search: SearchRequest())
        return result.ok ? result.output : ""
    }
    let storage = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ShotPrompt/Receipts")
    return PhoneReceiver(
        directory: storage,
        threads: { query in
            let search = query.unicodeScalars.count >= 2
            let args = search ? ["--search-threads=" + query] : []
            let linked = linkedThreads(dispatchOutput: lookup(listThreadsArguments + args))
            let local = loadThreads(
                databasePath: config.t3Database, limit: search ? -1 : maxLoadedThreads,
                includeSettled: search)
            if query.isEmpty { return mergedThreads(local: local, linked: linked).filter { $0.state == .active } }
            let ids = search ? (try? JSONDecoder().decode([String].self, from: Data(lookup(args).utf8))) ?? [] : []
            return combinedSearchResults(
                local: localSearchResults(query: query, catalog: local, ids: ids),
                remote: search ? linked : localSearchResults(query: query, catalog: linked, ids: []),
                query: query)
        },
        models: { folder in
            let output = lookup(["--list-models", "--cwd", folder])
            return String(output.split(separator: "\n").last { $0.hasPrefix("{") } ?? "")
        },
        send: { shot, files, folder in
            dispatch(
                executable: config.dispatchBin, prompt: shot.prompt, images: files, cwd: folder,
                environment: config.environment, home: config.home, thread: shot.target.thread,
                threadEnvironment: shot.target.environment, modelChoice: shot.model)
        })
}
