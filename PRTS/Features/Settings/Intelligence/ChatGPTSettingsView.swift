import SafariServices
import SwiftUI

struct ChatGPTSettingsView: View {
    @AppStorage(ChatGPTModel.selectionKey) private var model = ChatGPTModel.sol
    @State private var models: [String]?
    @State private var browser: URL?
    @State private var message = ""
    @State private var work: Task<Void, Never>?
    @EnvironmentObject private var speech: SpeechManager

    var body: some View {
        Form {
            Section {
                if models != nil {
                    Label("chatGPT.connected", systemImage: "checkmark.circle")
                    Button("chatGPT.signOut", role: .destructive) {
                        perform {
                            do {
                                try await ChatGPTAccount.shared.signOut()
                                models = nil
                            } catch {
                                models = try ChatGPTAccount.saved()?.models
                                if models != nil { throw error }
                                report("chatGPT.localOnly")
                            }
                        }
                    }
                } else {
                    Button("chatGPT.signIn") { perform { try await signIn() } }
                        .accessibilityIdentifier("chatGPTSignIn")
                }
            } footer: {
                Text("chatGPT.usage")
            }
            .disabled(work != nil)
            Section {
                Picker("photo.settings.model", selection: $model) {
                    ForEach(ChatGPTModel.allCases, id: \.self) { family in
                        let slug = family.latest(.standard)
                        let available = models?.contains(slug) ?? true
                        HStack {
                            Text(verbatim: family.rawValue.capitalized)
                            if !available { Text("chatGPT.notAvailable") }
                        }
                        .tag(family)
                        .disabled(!available)
                    }
                }
                .pickerStyle(.inline)
                .accessibilityIdentifier("chatGPTModel")
            } footer: {
                Text("chatGPT.models")
            }
            if work != nil {
                ProgressView("chatGPT.wait")
            }
            if let models, !models.contains(model.latest(.standard)) {
                Text("chatGPT.unavailable")
            }
            if !message.isEmpty { Text(message) }
        }
        .navigationTitle("photo.settings.provider.chatGPT")
        .onAppear {
            perform {
                if let saved = try ChatGPTAccount.saved() {
                    models = saved.models
                    models = try await ChatGPTAccount.shared.loadModels(saved).models
                }
            }
        }
        .sheet(
            isPresented: Binding(
                get: { browser != nil },
                set: { shown in
                    if !shown { cancelLogin() }
                }
            )
        ) {
            if let browser {
                SignInBrowser(url: browser, cancel: cancelLogin).ignoresSafeArea()
            }
        }
        .onDisappear { if browser == nil { work?.cancel() } }
    }

    private func cancelLogin() {
        guard browser != nil else { return }
        work?.cancel()
        browser = nil
    }

    private func report(_ key: String) {
        message = speech.interfaceString(key)
        SpeechManager.postQueuedAnnouncement(message)
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        message = ""
        work = Task {
            defer {
                browser = nil
                work = nil
            }
            do {
                try await action()
                if let models, !models.contains(model.latest(.standard)) {
                    SpeechManager.postQueuedAnnouncement(
                        speech.interfaceString("chatGPT.unavailable")
                    )
                }
            } catch {
                if !Task.isCancelled { report("chatGPT.failed") }
            }
        }
    }

    private func signIn() async throws {
        let client = UserDefaults.standard.string(forKey: ChatGPTAccount.clientKey)
        let (attempt, target) = try await ChatGPTCallback.authorize(client: client) { browser = $0 }
        browser = nil
        models = try await attempt.exchange(target).models
        SpeechManager.postQueuedAnnouncement(speech.interfaceString("chatGPT.connected"))
    }

}

private struct SignInBrowser: UIViewControllerRepresentable {
    let url: URL
    let cancel: () -> Void

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let cancel: () -> Void
        init(cancel: @escaping () -> Void) { self.cancel = cancel }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { cancel() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(cancel: cancel) }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
