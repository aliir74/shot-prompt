import AppIntents
import Network
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest

// Shows a view in the test app and uses it the way VoiceOver does: find a control by
// its label, then activate it.
@MainActor final class Screen {
    let window: UIWindow

    init(_ view: some View) throws {
        // SwiftUI builds its accessibility tree only when an assistive or test tool asks for it.
        let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
        let enable = try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled"))
        unsafeBitCast(enable, to: (@convention(c) (Int32) -> Void).self)(1)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
    }

    func close() {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
    }

    var sheet: UIViewController? { window.rootViewController?.presentedViewController }

    // Every element on screen, the frontmost last.
    var elements: [NSObject] {
        var seen = Set<ObjectIdentifier>()
        var found: [NSObject] = []
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted, (object as? UIView)?.isHidden != true else { return }
            found.append(object)
            for case let child as NSObject in (object.accessibilityElements ?? []) + (object.automationElements ?? []) {
                visit(child)
            }
            if let view = object as? UIView { view.subviews.forEach(visit) }
        }
        for window in window.windowScene?.windows ?? [] where !window.isHidden { visit(window) }
        return found
    }

    var labels: [String] { elements.compactMap(\.accessibilityLabel) }

    func views<T: UIView>(_ type: T.Type) -> [T] { elements.compactMap { $0 as? T } }

    func wait(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, until ready: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        var turns = 0
        while !ready() {
            guard turns < 50 || ContinuousClock.now < deadline else {
                XCTFail("Waited for \(what). On screen: \(labels)", file: file, line: line)
                throw CancellationError()
            }
            turns += 1
            try await Task.sleep(for: .milliseconds(25))
            window.layoutIfNeeded()
        }
    }

    // Opens a menu, then selects one of its items through the list that shows them.
    func choose(
        _ item: String, from menu: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await press(menu, file: file, line: line)
        try await pick(item, file: file, line: line)
    }

    // Selects an item in the menu that is open.
    func pick(_ item: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(item, file: file, line: line) {
            for case let menu as UIContextMenuInteraction in views(UIView.self).flatMap(\.interactions) {
                var action: UIAction?
                @MainActor func find(_ element: UIMenuElement) {
                    if let match = element as? UIAction, match.title == item { action = match }
                    for child in (element as? UIMenu)?.children ?? [] { find(child) }
                }
                menu.updateVisibleMenu {
                    find($0)
                    return $0
                }
                guard let action else { continue }
                action.performWithSender(nil, target: nil)
                menu.dismissMenu()
                return true
            }
            return false
        }
    }

    // Where the frontmost element whose label starts this way comes to rest. During a sheet's
    // animation its frame already reads as final, but touches do not reach it yet.
    func frame(_ label: String, file: StaticString = #filePath, line: UInt = #line) async throws -> CGRect {
        var (last, steady) = (CGRect.null, 0)
        try await wait(label, file: file, line: line) {
            let now = elements.last { $0.accessibilityLabel?.hasPrefix(label) == true }?.accessibilityFrame ?? .null
            let moving = sheet.map { $0.isBeingPresented || $0.transitionCoordinator != nil } ?? false
            steady = now == last && !now.isEmpty && !moving ? steady + 1 : 0
            last = now
            return steady > 8
        }
        return last
    }

    // Presses at the first point, moves through the others, then lifts. SwiftUI cannot be handed
    // a made-up drag, so this queues digitizer events for the test window, as WebKit's tests do.
    func touch(_ points: [CGPoint], held: () async throws -> Void = {}) async throws {
        try finger(at: points[0], .down)
        // Lift even after a failed check, or later tests would start with a finger down.
        defer { XCTAssertNoThrow(try finger(at: points[points.count - 1], .up)) }
        for point in points.dropFirst() {
            try await Task.sleep(for: .milliseconds(50))
            try finger(at: point, .moved)
        }
        try await Task.sleep(for: .milliseconds(50))
        try await held()
    }

    private enum Finger { case down, moved, up }

    private func finger(at point: CGPoint, _ finger: Finger) throws {
        typealias Hand =
            @convention(c) (
                CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32,
                Double, Double, Double, Double, Double, Bool, Bool, UInt32
            ) -> Unmanaged<CFTypeRef>
        typealias Digit =
            @convention(c) (
                CFAllocator?, UInt64, UInt32, UInt32, UInt32,
                Double, Double, Double, Double, Double, Bool, Bool, UInt32
            ) -> Unmanaged<CFTypeRef>
        func call<T>(_ name: String, in library: String, as type: T.Type) throws -> T {
            let path = "/System/Library/\(library).framework/" + library.split(separator: "/")[1]
            return unsafeBitCast(try XCTUnwrap(dlsym(dlopen(path, RTLD_NOW), name)), to: type)
        }
        let kit = "Frameworks/IOKit"
        let (now, down) = (mach_absolute_time(), finger != .up)
        // Range and touch change together when the finger lands or lifts. Otherwise it moved.
        let mask: UInt32 = finger == .moved ? 4 : 3
        let hand = try call("IOHIDEventCreateDigitizerEvent", in: kit, as: Hand.self)(
            nil, now, 3, 0, 0, 2, 0, 0, 0, 0, 0, 0, false, down, 0
        ).takeRetainedValue()
        let digit = try call("IOHIDEventCreateDigitizerFingerEvent", in: kit, as: Digit.self)(
            nil, now, 1, 2, mask, point.x, point.y, 0, 0, 0, down, down, 0
        ).takeRetainedValue()
        try call(
            "IOHIDEventSetIntegerValue", in: kit, as: (@convention(c) (CFTypeRef, UInt32, CLong) -> Void).self)(
                hand, 0xB0019, 1)
        try call(
            "IOHIDEventAppendEvent", in: kit, as: (@convention(c) (CFTypeRef, CFTypeRef, UInt32) -> Void).self)(
                hand, digit, 0)
        try call("IOHIDEventSetSenderID", in: kit, as: (@convention(c) (CFTypeRef, UInt64) -> Void).self)(hand, 1)
        let context = try XCTUnwrap(window.value(forKey: "contextId") as? UInt32)
        try call(
            "BKSHIDEventSetDigitizerInfo", in: "PrivateFrameworks/BackBoardServices",
            as: (@convention(c) (CFTypeRef, UInt32, Bool, Bool, CFString?, Double, Float) -> Void).self)(
                hand, context, false, false, nil, 0, 0)
        UIApplication.shared.perform(NSSelectorFromString("_enqueueHIDEvent:"), with: hand)
    }

    // Activates the frontmost enabled control with this label, once it is on screen.
    func press(_ label: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(label, file: file, line: line) {
            elements.reversed().contains {
                $0.accessibilityLabel == label && !$0.accessibilityTraits.contains(.notEnabled)
                    && $0.accessibilityActivate()
            }
        }
    }
}

final class ControlTests: XCTestCase {
    private static let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 40)).pngData { _ in }
    private let project = Destination(id: "p", title: "Project", detail: "Work")
    private let thread = Destination(id: "t", title: "Review", detail: "Project", thread: "t")

    @MainActor private func composer(
        connected: Bool = true, peers: [String] = [], failing: Set<PhoneRoute> = [],
        called: @escaping (PhoneRoute) -> Void = { _ in }
    ) throws -> (Composer, URL) {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        var receiver = try Receiver(address: "work-mac.fixture.ts.net", token: "fixture")
        receiver.peers = peers
        let rows = [thread, project]
        let result = Composer(defaults: defaults, connection: connected ? receiver : nil, draftFolder: folder) {
            request in
            let url = try XCTUnwrap(request.url)
            let route = try XCTUnwrap(PhoneRoute(rawValue: url.path))
            called(route)
            if failing.contains(route) { throw URLError(.badServerResponse) }
            let data: Data
            switch route {
            case .projects, .destinations:
                let query = try JSONDecoder().decode(String.self, from: XCTUnwrap(request.httpBody))
                data = try JSONEncoder().encode(rows.filter { query.isEmpty || $0.title == query })
            case .models:
                data = Data(
                    """
                    {"instance":"local","model":"one","models":[
                      {"instance":"local","provider":"Stub","id":"one","name":"First",
                       "efforts":[{"id":"high","label":"High"},{"id":"low","label":"Low"}],"effort":"high"},
                      {"instance":"local","provider":"Stub","id":"two","name":"Second","efforts":[],"effort":null}]}
                    """.utf8)
            default: data = try JSONEncoder().encode(PhoneReceipt(.sent, "Delivered", appLink: "t3code://fixture"))
            }
            return (
                data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        return (result, folder)
    }

    @MainActor private func show(_ view: some View) throws -> Screen {
        let screen = try Screen(view)
        addTeardownBlock { @MainActor in screen.close() }
        return screen
    }

    @MainActor func testSetupHeaderAndSavedButtonsOpenTheirSheets() async throws {
        let (composer, _) = try composer(connected: false)
        let screen = try show(ComposerView(composer: composer))
        for (button, title) in [("Set up connection", "Mac receiver"), ("Settings", "Mac receiver")] {
            try await screen.press(button)
            try await screen.wait(title) { screen.labels.contains { $0.caseInsensitiveCompare(title) == .orderedSame } }
            try await screen.press("Done")
            try await screen.wait("closed sheet") { screen.sheet == nil }
        }
        try await screen.press("Saved")
        try await screen.wait("empty list") { screen.labels.contains("No saved prompts") }
        try await screen.press("Done")
        try await screen.wait("closed sheet") { screen.sheet == nil }
    }

    @MainActor func testVideoChoicesPresentAudioAndUnavailableStates() async throws {
        let (composer, _) = try composer(connected: false)
        composer.draft.append(.init(frames: [Self.image], original: Data([1])))
        let screen = try show(ComposerView(composer: composer))
        try await screen.wait("video switch") { screen.labels.contains { $0.contains("Include original video") } }
        composer.includeVideo(try XCTUnwrap(composer.draft.clips?.first?.id)).wrappedValue = true
        try await screen.wait("audio warning") { screen.labels.contains { $0.contains("Includes audio") } }
        composer.draft.append(.init(frames: [Self.image], original: nil))
        try await screen.wait("size hint") { screen.labels.contains { $0.contains("Trim the video") } }
        composer.draft = Draft()
        composer.draft.append(.init(frames: [Self.image], original: nil, unsupportedFormat: true))
        try await screen.wait("format hint") { screen.labels.contains { $0.contains("compatible MOV") } }
    }

    @MainActor func testGalleryPreviewsAndRemovesTheVisibleImage() async throws {
        let (composer, _) = try composer(connected: false)
        composer.draft.images = [Self.image, Self.image]
        let screen = try show(ComposerView(composer: composer))
        for button in ["Preview image 1 of 2", "Expand"] {
            try await screen.press(button)
            try await screen.wait("preview") { screen.labels.contains("Image 1 of 2") }
            try await screen.press("Done")
            try await screen.wait("closed preview") { screen.sheet == nil }
        }
        try await screen.press("Remove image 1")
        XCTAssertEqual(composer.draft.images.count, 1)
    }

    @MainActor func testExtractsTextFromTheVisibleImage() async throws {
        let (composer, _) = try composer(connected: false)
        composer.draft.images = [
            UIGraphicsImageRenderer(size: CGSize(width: 900, height: 300)).pngData { drawing in
                UIColor.white.setFill()
                drawing.fill(CGRect(x: 0, y: 0, width: 900, height: 300))
                ("ORCHID" as NSString).draw(
                    at: CGPoint(x: 120, y: 60), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 140)])
            }
        ]
        let screen = try show(ComposerView(composer: composer))
        try await screen.press("Extract text from image 1")
        try await screen.wait("recognized text") { !composer.importing && !composer.draft.context.isEmpty }
        XCTAssertEqual(composer.draft.context, ["ORCHID"])
        try await screen.press("Remove shared text 1")
        XCTAssertTrue(composer.draft.context.isEmpty)
    }

    @MainActor func testDestinationSheetSearchesAndSelects() async throws {
        let (composer, _) = try composer()
        let screen = try show(ComposerView(composer: composer))
        try await screen.wait("project") { composer.draft.target == project && composer.models != nil }
        try await screen.press("New in Project")
        try await screen.press("Cancel")
        try await screen.wait("closed sheet") { screen.sheet == nil }
        try await screen.press("New in Project")
        try await screen.wait("search field") { !screen.views(UISearchTextField.self).isEmpty }
        let field = try XCTUnwrap(screen.views(UISearchTextField.self).last)
        field.becomeFirstResponder()
        field.insertText("Review")
        func row() -> NSObject? {
            screen.elements.last {
                $0.accessibilityLabel?.contains("Review") == true && $0.accessibilityTraits.contains(.button)
            }
        }
        try await screen.wait("search result") {
            row() != nil && !screen.labels.contains { $0.contains("Project, Work") }
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(row()?.accessibilityActivate(), true)
        try await screen.wait("selected thread") { composer.draft.target == thread && screen.sheet == nil }
    }

    @MainActor func testSearchShowsAReceiverError() async throws {
        let (composer, _) = try composer(failing: [.destinations])
        composer.receiver = composer.connection
        let screen = try show(TargetSheet(composer: composer))
        try await screen.wait("search field") { !screen.views(UISearchTextField.self).isEmpty }
        let field = try XCTUnwrap(screen.views(UISearchTextField.self).last)
        field.becomeFirstResponder()
        field.insertText("Review")
        let message = URLError(.badServerResponse).localizedDescription
        try await screen.wait("error") { screen.labels.contains(message) }
    }

    @MainActor func testReloadsDestinationsAndModelsAfterFailures() async throws {
        var calls: [PhoneRoute: Int] = [:]
        let (composer, _) = try composer(failing: [.projects, .models]) { calls[$0, default: 0] += 1 }
        let screen = try show(ComposerView(composer: composer))
        try await screen.wait("error") { composer.error != nil && !composer.loading }
        let listed = calls[.projects, default: 0]
        try await screen.press("Reload destinations")
        try await screen.wait("second listing") { calls[.projects, default: 0] > listed && !composer.loading }
        XCTAssertNotNil(composer.error)
        composer.select(project)
        try await screen.wait("model error") { composer.modelError != nil }
        let asked = calls[.models, default: 0]
        try await screen.press(try XCTUnwrap(composer.modelError) + " Retry")
        try await screen.wait("second model request") {
            calls[.models, default: 0] > asked && composer.modelError != nil
        }
    }

    @MainActor func testMenusChooseEnvironmentModelAndEffort() async throws {
        let (composer, _) = try composer(peers: ["https://home-mac.fixture.ts.net"])
        let screen = try show(ComposerView(composer: composer))
        try await screen.wait("models") { composer.models != nil && composer.environments.count == 2 }
        try await screen.choose("Stub · First", from: "First")
        try await screen.wait("explicit default model") { composer.draft.model?["model"] == "one" }
        await composer.loadModels()
        XCTAssertEqual(composer.draft.model?["model"], "one")
        try await screen.choose("Stub · Second", from: "First")
        try await screen.wait("second model") { composer.draft.model?["model"] == "two" }
        try await screen.choose("Project default", from: "Second")
        try await screen.wait("project default") { composer.draft.model == nil }
        composer.models = try JSONDecoder().decode(
            ThreadModels.self, from: Data(#"{"instance":"local","model":"gone","models":[]}"#.utf8))
        try await screen.wait("unknown model") { screen.labels.contains("Project default") }
        try await screen.choose("Home Mac", from: "Work Mac")
        try await screen.wait("environment") { composer.receiver?.name == "Home Mac" }
        try await screen.choose("Settings", from: "Home Mac")
        try await screen.wait("settings") { screen.sheet != nil }
    }

    @MainActor func testEffortFollowsADragTheOpenSliderAndVoiceOver() async throws {
        let (composer, _) = try composer()
        let screen = try show(ComposerView(composer: composer))
        func efforts() -> [NSObject] { screen.elements.filter { $0.accessibilityLabel == "Reasoning effort" } }
        func effort() -> String? { composer.draft.model?["effort"] }
        try await screen.wait("effort") { efforts().count == 1 && composer.draft.target == project }
        let control = try XCTUnwrap(efforts().first)
        XCTAssertEqual(control.accessibilityValue, "High")
        let frame = control.accessibilityFrame
        let center = CGPoint(x: frame.midX, y: frame.midY)

        // One press and drag opens the slider, moves a level and closes it again.
        try await screen.touch([center, CGPoint(x: center.x, y: center.y - 35)]) {
            try await screen.wait("dragged level") { effort() == "low" && screen.sheet != nil }
        }
        try await screen.wait("closed slider") { screen.sheet == nil }
        await composer.loadModels()
        XCTAssertNil(composer.models?.overrideModel)
        XCTAssertEqual(effort(), "low")

        // A tap leaves the slider open, and a press on a level selects it.
        try await screen.touch([center])
        try await screen.wait("open slider") { screen.sheet != nil && efforts().count == 2 }
        try await Task.sleep(for: .milliseconds(500))
        let slider = try XCTUnwrap(efforts().last).accessibilityFrame
        try await screen.touch([CGPoint(x: slider.midX, y: slider.maxY - 8)])
        try await screen.wait("default level") { composer.draft.model == [:] }

        // VoiceOver swipes stop at both ends.
        for _ in 0..<2 { efforts().last?.accessibilityIncrement() }
        try await screen.wait("raised level") { effort() == "low" }
        for _ in 0..<2 { efforts().last?.accessibilityDecrement() }
        try await screen.wait("lowered level") { composer.draft.model == [:] }
        screen.window.rootViewController?.dismiss(animated: false)
        try await screen.wait("closed slider") { screen.sheet == nil && efforts().count == 1 }
        try await screen.press("Reasoning effort")
        try await screen.wait("open slider") { screen.sheet != nil }
    }

    @MainActor func testTypingSavingAndSendingFromTheApp() async throws {
        let (composer, folder) = try composer()
        let screen = try show(ComposerView(composer: composer))
        try await screen.wait("project") { composer.draft.target == project && composer.models != nil }
        let editor = try XCTUnwrap(screen.views(UITextView.self).first)
        XCTAssertTrue(editor.becomeFirstResponder())
        editor.insertText("Hello")
        try await screen.press("Hide keyboard")
        try await screen.wait("hidden keyboard") { !editor.isFirstResponder }
        try await screen.press("Save for later")
        XCTAssertEqual(composer.notice, "Draft saved on this iPhone.")
        XCTAssertEqual(try Draft.saved(in: folder).count, 1)
        composer.draft.prompt = "Second"
        try await screen.wait("project") { composer.draft.target == project }
        try await screen.press("Start thread")
        try await screen.wait("receipt") { composer.receipt?.state == .sent }
        try await screen.press("New prompt")
        XCTAssertNil(composer.receipt)
        composer.draft.prompt = "Third"
        composer.draft.submittedTo = composer.receiver?.url
        try await screen.press("Compose another")
        XCTAssertTrue(composer.draft.prompt.isEmpty)
    }

    @MainActor func testReceiptOpensT3OrExplainsWhatIsMissing() async throws {
        let (composer, _) = try composer(connected: false)
        composer.receipt = PhoneReceipt(.sent, "Delivered", appLink: "t3code://fixture")
        var opened: [URL] = []
        let screen = try show(
            ComposerView(composer: composer).environment(
                \.openURL,
                OpenURLAction { url in
                    opened.append(url)
                    return .discarded
                }))
        try await screen.press("Open in T3")
        XCTAssertEqual(opened.map(\.absoluteString), ["t3code://fixture"])
        try await screen.wait("explanation") { composer.error?.hasPrefix("Install T3 Code") == true }
    }

    @MainActor func testShareSheetSavesAndCloses() async throws {
        let (composer, folder) = try composer(connected: false)
        composer.draft.prompt = "Later"
        var closed = 0
        let screen = try show(ComposerView(composer: composer) { closed += 1 })
        try await screen.press("Save for later")
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(try Draft.saved(in: folder).count, 1)
        composer.receipt = PhoneReceipt(.sent, "Delivered")
        try await screen.press("Done")
        XCTAssertEqual(closed, 2)
    }

    @MainActor func testSavedSheetOpensAndDeletesDrafts() async throws {
        let (composer, folder) = try composer(connected: false)
        var first = Draft()
        first.prompt = "Keep"
        try first.save(in: folder)
        var second = Draft()
        second.prompt = "Discard"
        try second.save(in: folder)
        let screen = try show(ComposerView(composer: composer))
        try await screen.press("Saved")
        func row(_ title: String) -> NSObject? {
            screen.elements.last {
                $0.accessibilityLabel?.hasPrefix(title) == true && $0.accessibilityTraits.contains(.button)
            }
        }
        try await screen.wait("rows") { row("Keep") != nil && row("Discard") != nil }
        // iOS versions describe the Delete action differently, so swipe and tap as a person does.
        let (discard, right) = (try await screen.frame("Discard"), screen.window.bounds.width - 40)
        try await screen.touch(stride(from: right, to: right - 200, by: -20).map { CGPoint(x: $0, y: discard.midY) })
        let delete = try await screen.frame("Delete")
        try await screen.touch([CGPoint(x: delete.midX, y: delete.midY)])
        try await screen.wait("deleted row") { composer.files.count == 1 }
        XCTAssertEqual(row("Keep")?.accessibilityActivate(), true)
        try await screen.wait("loaded draft") { composer.draft.id == first.id && screen.sheet == nil }
    }

    @MainActor func testConnectionSheetConnectsSwitchesDefaultAndDisconnects() async throws {
        try Receiver.forget()
        addTeardownBlock { try? Receiver.forget() }
        let (composer, _) = try composer(peers: ["https://home-mac.fixture.ts.net"])
        await composer.discover()
        let screen = try show(ComposerView(composer: composer))
        try await screen.press("Settings")
        try await screen.wait("address") { screen.views(UITextField.self).count == 2 }
        // On iOS 18 only a real tap opens this row's menu.
        let picker = try await screen.frame("Default environment, Work Mac")
        try await screen.touch([CGPoint(x: picker.midX, y: picker.midY)])
        try await screen.pick("Home Mac")
        try await screen.wait("default environment") { composer.defaultReceiver?.name == "Home Mac" }
        try await screen.press("Test and connect")
        try await screen.wait("saved connection") { screen.sheet == nil }
        XCTAssertEqual(Receiver.load()?.url, composer.connection?.url)
        try await screen.press("Settings")
        try await screen.press("Disconnect")
        try await screen.wait("disconnected") { composer.connection == nil && screen.sheet == nil }
        XCTAssertNil(Receiver.load())
    }

    @MainActor func testConnectionSheetExplainsAFailedCheck() async throws {
        let (composer, _) = try composer(failing: [.projects])
        let connection = composer.connection
        let screen = try show(ConnectionSheet(composer: composer))
        try await screen.press("Test and connect")
        let message = URLError(.badServerResponse).localizedDescription
        try await screen.wait("problem") { screen.labels.contains(message) }
        XCTAssertEqual(composer.connection, connection)
    }

    private struct Picked: PickedMedia {
        let supportedContentTypes: [UTType]
        let media: Any
        func loadTransferable<T: Transferable>(type: T.Type) async throws -> T? { media as? T }
    }

    @MainActor func testPickedPhotosAndRecordingsBecomeImages() async throws {
        let (composer, _) = try composer(connected: false)
        XCTAssertNil(composer.importPhotos([Picked]()))
        let movie = try XCTUnwrap(Bundle(for: ControlTests.self).url(forResource: "levels", withExtension: "mp4"))
        await composer.importPhotos([
            Picked(supportedContentTypes: [.png], media: Self.image),
            Picked(supportedContentTypes: [.mpeg4Movie], media: try Recording.copy(movie)),
        ])?.value
        XCTAssertNil(composer.error)
        XCTAssertEqual(composer.draft.images.count, PhoneShot.maxImages)

        let screen = try show(ComposerView(composer: composer))
        // SwiftUI reports a change only after it has recorded a first value, so keep changing it.
        try await screen.wait("import") {
            composer.picked = [PhotosPickerItem(itemIdentifier: UUID().uuidString)]
            return composer.importing || composer.error != nil
        }
    }

    @MainActor func testAppUsesTheSharedDraftsAndOpensOnlyWhileActive() async throws {
        let app = ShotPromptApp()
        _ = app.body
        let scene = app.content()
        XCTAssertNil(scene.connection())
        let pending = Draft.defaults.string(forKey: "capture")
        defer { Draft.defaults.set(pending, forKey: "capture") }
        Draft.defaults.set(UUID().uuidString, forKey: "capture")
        scene.consume()
        try await waitUntilActive()
        let opened = await scene.open(try XCTUnwrap(URL(string: "shot-prompt-missing://x")))
        XCTAssertFalse(opened)
        _ = Composer(connection: nil).store()
        // The test app may have no shared folder. Then both must fail the same way.
        XCTAssertEqual(
            String(describing: Result { try CaptureIntent.folder() }), String(describing: Result { try Draft.folder }))
        #if compiler(>=6.2)
            if #available(iOS 26, *) { XCTAssertTrue(CaptureIntent.supportedModes.contains(.background)) }
        #endif
        let intent = CaptureIntent()
        intent.screenshot = IntentFile(data: Self.image, filename: "shot.png", type: .png)
        do {
            _ = try await intent.perform()
            XCTFail("Only Shortcuts can bring the app forward")
        } catch { XCTAssertNil(CaptureIntent.source) }
    }

    @MainActor func testConfirmedCaptureIsSavedForTheApp() async throws {
        let (confirm, shared) = (CaptureIntent.confirm, CaptureIntent.folder)
        let pending = Draft.defaults.string(forKey: "capture")
        defer {
            (CaptureIntent.confirm, CaptureIntent.folder) = (confirm, shared)
            Draft.defaults.set(pending, forKey: "capture")
        }
        let (_, folder) = try composer(connected: false)
        CaptureIntent.confirm = { _, _ in }
        CaptureIntent.folder = { folder }
        let intent = CaptureIntent()
        intent.screenshot = IntentFile(data: Self.image, filename: "shot.png", type: .png)
        _ = try await intent.perform()
        let saved = try Draft.saved(in: folder)
        XCTAssertEqual(saved.map(\.lastPathComponent), [Draft.defaults.string(forKey: "capture")])
        intent.screenshot = IntentFile(data: Data("movie".utf8), filename: "clip.mov")
        do {
            _ = try await intent.perform()
            XCTFail("Accepted an invalid recording")
        } catch { XCTAssertEqual(try Draft.saved(in: folder), saved) }
    }

    @MainActor private func waitUntilActive() async throws {
        for _ in 0..<200 where UIApplication.shared.applicationState != .active {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(UIApplication.shared.applicationState, .active)
    }

    @MainActor func testShareControllerWithoutItemsStaysEmpty() async throws {
        let controller = ShareController()
        controller.loadViewIfNeeded()
        for _ in 0..<200 where controller.composer.importing { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(controller.composer.importing)
        XCTAssertTrue(controller.composer.draft.isEmpty)
        XCTAssertThrowsError(try ShareController.copy(nil, URLError(.cancelled))) {
            XCTAssertEqual(($0 as? URLError)?.code, .cancelled)
        }
        XCTAssertThrowsError(try ShareController.copy(nil, nil)) {
            XCTAssertEqual($0.localizedDescription, "Could not load recording.")
        }
    }

    // A real loopback server, because only URLSession can report a redirect.
    func testLiveTransportNeverFollowsRedirects() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                let reply = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .global())
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 20)
        let port = try XCTUnwrap(listener.port).rawValue
        let receiver = try Receiver(address: "http://127.0.0.1:\(port)", token: "fixture")
        do {
            let _: [Destination] = try await receiver.call(.destinations, "")
            XCTFail("Followed a redirect")
        } catch { XCTAssertEqual(error.localizedDescription, "Receiver error (302).") }
        let message = await { @MainActor in
            let composer = Composer(connection: nil)
            composer.receiver = receiver
            await composer.refresh()
            return composer.error
        }()
        XCTAssertEqual(message, "Receiver error (302).")
    }

    func testReceiverWithoutAHostHasNoNameOrPeers() throws {
        let data = Data(#"{"url":"file:///nowhere","token":"fixture"}"#.utf8)
        let receiver = try JSONDecoder().decode(Receiver.self, from: data)
        XCTAssertEqual(receiver.name, "")
        XCTAssertEqual(receiver.environments(["https://work-mac.fixture.ts.net"]), [receiver])
    }

    @MainActor func testDiscoverySavesPeersWithTheStoredConnection() async throws {
        try Receiver.forget()
        addTeardownBlock { try? Receiver.forget() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let receiver = try Receiver(address: "work-mac.fixture.ts.net", token: "fixture")
        try receiver.save()
        let peers = ["https://home-mac.fixture.ts.net"]
        let composer = Composer(defaults: defaults, connection: receiver) { request in
            let url = try XCTUnwrap(request.url)
            return (
                try JSONEncoder().encode(peers),
                try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        await composer.discover()
        XCTAssertEqual(composer.environments.count, 2)
        XCTAssertEqual(Receiver.load()?.peers, peers)
    }
}
