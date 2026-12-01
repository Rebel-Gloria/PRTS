/// Application composition root. Creates shared speech/haptic services and hosts the home screen.

import SwiftUI

@main
struct PRTSApp: App {
    #if PRTS_DEV
    @State private var runtimeID = UUID()
    @State private var resumeCamera = false
    @State private var resetError: String?
    #endif
    @StateObject private var speechManager = SpeechManager()
    @StateObject private var hapticManager = HapticManager()

    init() {
        // Initializes product retention/migration before any feature can report an error.
        _ = ErrorLog.application
        do {
            try RecordingArchive.removePreviousExports()
        } catch {
            ErrorLog.application.record(error, source: .storage)
        }
    }

    @ViewBuilder
    private var home: some View {
        #if PRTS_DEV
        ContentView(
            startAutomatically: resumeCamera,
            initialError: resetError,
            restartApplication: { resume, error in
                resumeCamera = resume
                resetError = error
                runtimeID = UUID()
            }
        )
        .id(runtimeID)
        #else
        ContentView()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            home
                .environmentObject(speechManager)
                .environmentObject(hapticManager)
                .environment(\.locale, speechManager.interfaceLocale)
        }
    }
}
