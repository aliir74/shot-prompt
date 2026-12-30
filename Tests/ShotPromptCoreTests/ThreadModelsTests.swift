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
        let empty = try JSONDecoder().decode(
            ThreadModels.self, from: Data(#"{"instance":"","model":"","models":[]}"#.utf8))
        XCTAssertEqual(empty.effortLabel, "Default")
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
