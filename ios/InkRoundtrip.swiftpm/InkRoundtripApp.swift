import SwiftUI

@main
struct InkRoundtripApp: App {
    @StateObject private var model = BoardModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .preferredColorScheme(.light)
        }
    }
}
