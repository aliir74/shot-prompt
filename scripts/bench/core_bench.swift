import Foundation
import QuartzCore
import ShotPromptCore

struct Stat: Encodable {
    let name: String
    let cold_ms: Double
    let median_ms: Double
    let p95_ms: Double
    let min_ms: Double
    let max_ms: Double
    let warm_samples_ms: [Double]
    let detail: String
}

func nowMs() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000.0
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    if sorted.count == 1 { return sorted[0] }
    let idx = p * Double(sorted.count - 1)
    let lo = Int(floor(idx))
    let hi = Int(ceil(idx))
    if lo == hi { return sorted[lo] }
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (idx - Double(lo))
}

func measure(_ name: String, warmRuns: Int = 15, detail: String = "", _ body: () -> Int) -> Stat {
    var sink = 0
    let c0 = nowMs()
    sink &+= body()
    let cold = nowMs() - c0

    var warm: [Double] = []
    warm.reserveCapacity(warmRuns)
    for _ in 0..<warmRuns {
        let t0 = nowMs()
        sink &+= body()
        warm.append(nowMs() - t0)
    }
    let sorted = warm.sorted()
    let info = detail.isEmpty ? "check=\(sink)" : "\(detail) check=\(sink)"
    return Stat(
        name: name,
        cold_ms: cold,
        median_ms: percentile(sorted, 0.5),
        p95_ms: percentile(sorted, 0.95),
        min_ms: sorted.first ?? 0,
        max_ms: sorted.last ?? 0,
        warm_samples_ms: warm,
        detail: info
    )
}

func main() {
    let args = CommandLine.arguments
    guard args.count >= 2 else {
        fputs("usage: core_bench <fixture_root> [warm_runs]\n", stderr)
        exit(2)
    }
    let root = URL(fileURLWithPath: args[1])
    let warmRuns = args.count >= 3 ? (Int(args[2]) ?? 15) : 15
    let pngURL = root.appendingPathComponent("capture_2560x1440.png")
    let dbPath = root.appendingPathComponent("statev2.sqlite").path
    let fakeDispatch = root.appendingPathComponent("bin/t3-dispatch").path
    let defaultCwd = root.appendingPathComponent("projects/alpha/checkout-web").path
    let now = Date(timeIntervalSince1970: 1_798_052_400) // ~2026-12-23T19:00:00Z
    let linked = [
        OpenThread(id: "peer-1", title: "Audit payment webhook retries", project: "billing-api",
                   updatedAt: now.addingTimeInterval(-300),
                   environment: LinkedEnvironment(id: "demo-studio", label: "Demo Studio")),
        OpenThread(id: "peer-2", title: "Checkout shipping estimator rounding", project: "checkout-web",
                   updatedAt: now.addingTimeInterval(-900),
                   environment: LinkedEnvironment(id: "demo-studio", label: "Demo Studio")),
    ]

    var stats: [Stat] = []

    // 1. Screenshot capture decode / inspection on 2560x1440 PNG
    stats.append(measure("thumbnail_2560x1440", warmRuns: warmRuns) {
        captureThumbnail(of: pngURL)?.width ?? 0
    })
    stats.append(measure("pixel_size_2560x1440", warmRuns: warmRuns) {
        Int(pixelSize(of: pngURL)?.width ?? 0)
    })
    stats.append(measure("png_data_2560x1440", warmRuns: warmRuns) {
        pngData(of: pngURL)?.count ?? 0
    })

    // 2. Database loads (120 projects, 2,000 threads, 2,200 full catalog)
    var projects: [Project] = []
    stats.append(measure("load_projects_120", warmRuns: warmRuns) {
        projects = loadProjects(databasePath: dbPath)
        return projects.count
    })

    var threads: [OpenThread] = []
    stats.append(measure("load_threads_2000", warmRuns: warmRuns) {
        threads = loadThreads(databasePath: dbPath, limit: maxLoadedThreads, includeSettled: false)
        return threads.count
    })

    var fullCatalog: [OpenThread] = []
    stats.append(measure("load_threads_full_with_settled", warmRuns: warmRuns) {
        fullCatalog = loadThreads(databasePath: dbPath, limit: -1, includeSettled: true)
        return fullCatalog.count
    })

    var entries: [PickerEntry] = []
    stats.append(measure("picker_entries_120", warmRuns: warmRuns) {
        entries = pickerEntries(projects: projects, defaultRoot: defaultCwd)
        return entries.count
    })

    var merged: [OpenThread] = []
    stats.append(measure("merged_threads_2000", warmRuns: warmRuns) {
        merged = mergedThreads(local: threads, linked: linked)
        return merged.count
    })

    // 3. Picker open (blank query) and thread chip formatting (2,000 threads)
    let clashingThread = threads.first { $0.id == "thread-0001" } ?? threads[0]
    let currentThreadTarget = SendTarget.thread(id: clashingThread.id)

    stats.append(measure("popup_rows_open_blank", warmRuns: warmRuns) {
        popupRows(threads: merged, entries: entries, detectedRoot: defaultCwd,
                  current: currentThreadTarget, query: "", now: now).count
    })

    stats.append(measure("target_chip_thread_2000", warmRuns: warmRuns) {
        targetChip(currentThreadTarget, threads: merged, entries: entries).label.count
    })

    let others = merged.filter { $0.id != clashingThread.id }.map { ChipName(title: $0.title, project: $0.project) }
    stats.append(measure("fit_thread_chip_2000", warmRuns: warmRuns) {
        fitThreadChipLabel(title: clashingThread.title, project: clashingThread.project, others: others) {
            $0.count <= 26
        }.count
    })

    stats.append(measure("send_outcome_thread_2000", warmRuns: warmRuns) {
        if case .notice(let s) = sendOutcome(ok: true, output: "", target: currentThreadTarget, threads: merged) {
            return s.count
        }
        return 0
    })

    // 4. Picker queries -> matching results (120 projects, 2,000 threads)
    stats.append(measure("query_prefix_checkout", warmRuns: warmRuns) {
        popupRows(threads: merged, entries: entries, detectedRoot: defaultCwd,
                  current: currentThreadTarget, query: "checkout", now: now).count
    })

    stats.append(measure("query_typo_chcekout", warmRuns: warmRuns) {
        popupRows(threads: merged, entries: entries, detectedRoot: defaultCwd,
                  current: currentThreadTarget, query: "chcekout", now: now).count
    })

    stats.append(measure("query_multiword_wholesale_billing", warmRuns: warmRuns) {
        popupRows(threads: merged, entries: entries, detectedRoot: defaultCwd,
                  current: currentThreadTarget, query: "wholesale billing", now: now).count
    })

    stats.append(measure("query_nomatch_zzzzq", warmRuns: warmRuns) {
        popupRows(threads: merged, entries: entries, detectedRoot: defaultCwd,
                  current: currentThreadTarget, query: "zzzzq", now: now).count
    })

    let msgIds = ["thread-0001", "thread-0002", "thread-settled-0001"]
    stats.append(measure("local_search_results_typo_2200", warmRuns: warmRuns) {
        localSearchResults(query: "chcekout", catalog: fullCatalog, ids: msgIds).count
    })

    // 5. Local dispatch handoff (fake t3-dispatch)
    let logFile = root.appendingPathComponent("core_dispatch.jsonl")
    try? FileManager.default.removeItem(at: logFile)
    let env = ["SHOT_PROMPT_BENCH_DISPATCH_LOG": logFile.path]

    var handoffSamples: [Double] = []
    var coldHandoff = 0.0
    var dispatchWallSamples: [Double] = []
    var coldDispatchWall = 0.0
    for i in 0..<(warmRuns + 1) {
        let t0 = nowMs()
        let res = dispatch(executable: fakeDispatch, prompt: "Fix checkout button \(i)",
                           images: [pngURL], cwd: defaultCwd, environment: env, home: root,
                           thread: "thread-0001")
        let wall = nowMs() - t0
        guard res.ok else {
            fputs("fake dispatch failed: \(res.output)\n", stderr)
            exit(1)
        }
        if i == 0 { coldDispatchWall = wall } else { dispatchWallSamples.append(wall) }
        if let text = try? String(contentsOf: logFile, encoding: .utf8),
           let last = text.split(separator: "\n").last,
           let obj = try? JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any],
           let arrival = obj["arrival_ms"] as? Double {
            let h = max(0, arrival - t0)
            if i == 0 { coldHandoff = h } else { handoffSamples.append(h) }
        }
    }
    let hs = handoffSamples.sorted()
    stats.append(Stat(name: "dispatch_handoff_to_exec", cold_ms: coldHandoff,
                      median_ms: percentile(hs, 0.5), p95_ms: percentile(hs, 0.95),
                      min_ms: hs.first ?? 0, max_ms: hs.last ?? 0,
                      warm_samples_ms: handoffSamples, detail: "spawn->main()"))
    let ws = dispatchWallSamples.sorted()
    stats.append(Stat(name: "dispatch_fake_wall_total", cold_ms: coldDispatchWall,
                      median_ms: percentile(ws, 0.5), p95_ms: percentile(ws, 0.95),
                      min_ms: ws.first ?? 0, max_ms: ws.last ?? 0,
                      warm_samples_ms: dispatchWallSamples, detail: "fake exit"))

    // 6. Reply mirror DB read
    stats.append(measure("load_reply_snapshot", warmRuns: warmRuns) {
        loadReply(databasePath: dbPath, threadID: "thread-0001",
                  since: "2026-12-23T18:00:00.000Z", prompt: "Fix checkout total")?.items.count ?? 0
    })

    // 7. CaptureWatcher writeCheck + fileTail on 2560x1440 PNG
    stats.append(measure("watcher_complete_check", warmRuns: warmRuns) {
        (endsImage(fileTail(pngURL)) && fileSize(pngURL) > 0) ? 1 : 0
    })

    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try! enc.encode(stats)
    print(String(decoding: data, as: UTF8.self))
}

main()
