import Foundation
import UniformTypeIdentifiers

// A syntactically valid Info.plist can still hide the extension from Photos.
let plist = try Data(contentsOf: URL(fileURLWithPath: "Apps/iOS/Share/Info.plist"))
let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as! NSDictionary
let key = "NSExtension.NSExtensionAttributes.NSExtensionActivationRule"
let rule = info.value(forKeyPath: key) as! String
// The longer form with an outer count check and BETWEEN evaluated here
// but did not register in a fresh Photos sheet on iOS 27.
guard rule.hasPrefix("SUBQUERY("), !rule.contains("BETWEEN") else {
    print("Use the simple SUBQUERY form verified in Photos.")
    exit(1)
}
let predicate = NSPredicate(format: rule)

func offered(_ types: [UTType]) -> Bool {
    let attachments = types.map { ["registeredTypeIdentifiers": [$0.identifier]] }
    return predicate.evaluate(with: ["extensionItems": [["attachments": attachments]]])
}

precondition(offered([.quickTimeMovie]) && offered([.mpeg4Movie, .png]))
precondition(offered([.jpeg]) && offered([.png, .heic, .jpeg, .png]))
precondition(offered([.pdf]) && offered([.utf8PlainText]) && offered([.url]))
precondition(!offered([.zip]) && !offered([.fileURL]) && !offered(Array(repeating: .png, count: 5)))
print("Share sheet allows photos, recordings, text, web URLs and PDFs.")
