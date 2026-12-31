import SwiftUI

// An empty app for PhoneTests. SwiftUI needs a running app to open sheets and menus and to
// describe scrolled content to accessibility. ShotPrompt's own code stays in the test bundle.
@main
struct TestHost: App {
    var body: some Scene {
        WindowGroup { Color.clear }
    }
}
