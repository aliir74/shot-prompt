import ShotPromptKit
import XCTest

@testable import ShotPromptCore

final class ThreadModelsTests: XCTestCase {
    func testSelection() throws {
        let json = """
            {"instance":"a","model":"x","models":[
              {"instance":"a","provider":"Alpha","id":"x","name":"Chat","efforts":[{"id":"hi","label":"High"}],"effort":"hi"},
              {"instance":"b","provider":"Beta","id":"x","name":"Chat","efforts":[]},
              {"instance":"b","provider":"Beta","id":"y","name":"Think","efforts":[{"id":"lo","label":"Low"}]}]}
            """
        var menu = try JSONDecoder().decode(ThreadModels.self, from: Data(json.utf8))
        XCTAssertEqual(menu.current?.instance, "a")
        XCTAssertEqual(menu.effortLabel, "High")
        XCTAssertEqual(menu.selection, [:])
        menu.chooseEffort("hi")
        XCTAssertEqual(menu.selection, ["model": "x", "instance": "a", "effort": "hi"])
        menu.chooseModel(menu.models[1])
        menu.chooseEffort("hi")
        XCTAssertEqual(menu.selection, ["model": "x", "instance": "b"])
        XCTAssertEqual(menu.effortLabel, "Default")
        menu.chooseModel(menu.models[2])
        menu.chooseEffort("lo")
        XCTAssertEqual(menu.effortLabel, "Low")
        let saved = menu.selection
        menu.chooseModel(menu.models[0])
        XCTAssertEqual(menu.selection, [:])
        menu.restore(["instance": "gone", "model": "x"])
        XCTAssertEqual(menu.selection, [:])
        menu.restore(saved)
        XCTAssertEqual(menu.selection, saved)
        menu.chooseModel(nil)
        XCTAssertEqual(menu.selection, [:])
        menu.chooseModel(menu.models[0], pin: true)
        let pinned = menu.selection
        XCTAssertEqual(pinned, ["model": "x", "instance": "a"])
        menu.chooseModel(nil)
        menu.restore(pinned, pin: true)
        XCTAssertEqual(menu.selection, pinned)
        let empty = try JSONDecoder().decode(
            ThreadModels.self, from: Data(#"{"instance":"","model":"","models":[]}"#.utf8))
        XCTAssertEqual(empty.effortLabel, "Default")
    }

    func testEffortStops() throws {
        let json = """
            {"instance":"a","model":"x","models":[
              {"instance":"a","provider":"A","id":"x","name":"X","efforts":[{"id":"lo","label":"Low"},{"id":"mid","label":"Medium"},{"id":"hi","label":"High"}],"effort":"mid"},
              {"instance":"a","provider":"A","id":"y","name":"Y","efforts":[{"id":"lo","label":"Low"},{"id":"hi","label":"High"}]},
              {"instance":"a","provider":"A","id":"z","name":"Z","efforts":[]}]}
            """
        var menu = try JSONDecoder().decode(ThreadModels.self, from: Data(json.utf8))
        XCTAssertEqual(menu.effortStops, ["Low", "Medium", "High"])
        XCTAssertEqual(menu.effortStop, 1)
        menu.chooseEffort(stop: 2)
        XCTAssertEqual(menu.effortStop, 2)
        XCTAssertEqual(menu.selection["effort"], "hi")
        let effortOnly = menu.selection
        menu.chooseModel(nil)
        menu.restore(effortOnly)
        XCTAssertNil(menu.overrideModel, "Restoring effort alone must not pin the default model")
        for stop in [-1, 3] { menu.chooseEffort(stop: stop) }
        XCTAssertEqual(menu.effortStop, 2)
        menu.chooseEffort(stop: 1)
        XCTAssertEqual(menu.selection, [:], "The default stop follows T3 again")

        menu.chooseModel(menu.models[1])
        XCTAssertEqual(menu.effortStops, ["Default", "Low", "High"])
        XCTAssertEqual(menu.effortStop, 0)
        menu.chooseEffort(stop: 1)
        XCTAssertEqual(menu.effortStop, 1)
        XCTAssertEqual(menu.selection["effort"], "lo")
        menu.chooseEffort(stop: 0)
        XCTAssertNil(menu.selection["effort"])

        menu.chooseModel(menu.models[2])
        XCTAssertEqual(menu.effortStops, [])
        menu.chooseEffort(stop: 0)
        XCTAssertEqual(menu.selection, ["model": "z", "instance": "a"])
    }

    func testOnlyNewT3ThreadsCarryModelArguments() throws {
        let bin = "/bin/t3-dispatch"
        XCTAssertEqual(modelArguments([:], thread: nil, executable: bin), ["--shot-model={}"])
        XCTAssertEqual(modelArguments([:], thread: "123", executable: bin), [])
        XCTAssertEqual(modelArguments([:], thread: nil, executable: "custom"), [])
        XCTAssertEqual(modelArguments(nil, thread: nil, executable: bin), [])
        let choice = ["model": "x", "instance": "a", "effort": "high"]
        let arg = try XCTUnwrap(modelArguments(choice, thread: nil, executable: bin).first)
        XCTAssertEqual(
            try JSONDecoder().decode([String: String].self, from: Data(arg.dropFirst("--shot-model=".count).utf8)),
            choice)
    }
}
