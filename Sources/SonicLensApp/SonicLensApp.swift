import SwiftUI

@main
struct SonicLensApp: App {
    @State private var model = StudioModel()

    var body: some Scene {
        WindowGroup {
            StudioView(model: model)
                .preferredColorScheme(.dark)
                .tint(.cyan)
                .task { await model.start() }
        }
        #if os(macOS)
        .defaultSize(width: 1240, height: 800)
        #endif
    }
}
