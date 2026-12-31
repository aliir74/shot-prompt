import Foundation
import ShotPromptKit
import XCTest

@testable import ShotPromptCore

final class PhoneRoutingTests: XCTestCase {
    func testPhoneRoutingWithLocalDispatcher() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let executable = home.appendingPathComponent("t3-dispatch")
        let stub = """
            #!/bin/sh
            case "$1" in
              --list-threads)
                [ "$2" = "--search-threads=Old" ] || [ "$#" = 1 ] || exit 1
                echo '[{"environmentId":"work","environment":"Work","id":"a","title":"New","project":"Demo","updatedAt":""},{"environmentId":"work","environment":"Work","id":"b","title":"Old","project":"Demo","updatedAt":"","state":"settled"}]'
                ;;
              --search-threads=Old) echo '[]' ;;
              --list-models)
                [ "$3" = /demo ] || exit 1
                echo 'log'
                echo '{"models":[]}'
                ;;
              --thread) printf '%s\\n' "$@" ;;
              *) exit 1 ;;
            esac
            """
        try stub.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        func receiver(_ path: String) -> PhoneReceiver? {
            makePhoneReceiver(Config(environment: ["SHOT_PROMPT_DISPATCH": path], home: home))
        }
        XCTAssertNil(receiver(home.appendingPathComponent("other").path))
        let phone = try XCTUnwrap(receiver(executable.path))
        XCTAssertEqual(phone.threads("").map(\.title), ["New"])
        XCTAssertEqual(phone.threads("N").map(\.title), ["New"])
        XCTAssertEqual(phone.threads("Old").map(\.title), ["Old", "New"])
        XCTAssertEqual(phone.threads("absent").count, 0)
        XCTAssertEqual(phone.models("/demo"), #"{"models":[]}"#)
        XCTAssertEqual(phone.models("/unknown"), "")

        let target = Destination(id: "fixture", title: "New", detail: "Work", thread: "a", environment: "work")
        let shot = PhoneShot(id: UUID(), target: target, prompt: "-example", images: [], model: nil)
        let image = home.appendingPathComponent("image.png")
        let movie = home.appendingPathComponent("clip.mov")
        let result = phone.send(shot, [image, movie], "/demo")
        XCTAssertTrue(result.ok)
        XCTAssertEqual(
            result.output.components(separatedBy: "\n"),
            [
                "--thread", "a", "--environment", "work", "--cwd", "/demo", "--image", image.path, "--media",
                movie.path, "--", "-example",
            ])
    }
}
