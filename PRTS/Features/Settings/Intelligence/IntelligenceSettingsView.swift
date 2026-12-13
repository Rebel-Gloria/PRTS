import SwiftUI

struct IntelligenceSettingsView: View {
    @AppStorage(PhotoUploadPermission.key) private var uploadAllowed = false
    @AppStorage(PhotoChatProvider.selectionKey) private var provider = PhotoChatProvider.onDevice
    @AppStorage(IntelligenceFeature.description.selectionKey) private var descriptionProvider = ""
    @AppStorage(IntelligenceFeature.question.selectionKey) private var questionProvider = ""
    @AppStorage(TextReadingService.selectionKey) private var readingService = TextReadingService.vlm
    @AppStorage(PhotoImagePurpose.highResolutionKey) private var highResolution = false
    @AppStorage(LiveCaptionPolicy.selectionKey) private var captions = PhotoChatProvider.qwen
    @State private var configuredProviders: Set<PhotoChatProvider> = []
    @State private var message = ""
    @State private var requestingPermissions = false
    @State private var speechAuthorized = PhotoSpeechRecognizer.authorized
    @EnvironmentObject private var speech: SpeechManager

    var body: some View {
        Form {
            Section {
                Toggle("photo.settings.allowUpload", isOn: $uploadAllowed)
                    .accessibilityHint("photo.settings.allowUpload.hint")
                    .accessibilityIdentifier("photoUploadAllowed")
            } header: {
                Text("intelligence.allServices")
            } footer: {
                Text("photo.settings.privacy")
            }
            Section {
                Picker("intelligence.defaultProvider", selection: $provider) {
                    ForEach(PhotoChatProvider.allCases) { provider in
                        Text(LocalizedStringKey(provider.localizationKey)).tag(provider)
                    }
                }
                .accessibilityIdentifier("photoProviderPicker")
            }
            Section("intelligence.providerSettings") {
                ForEach(PhotoChatProvider.allCases) { provider in
                    NavigationLink {
                        if provider == .chatGPT {
                            ChatGPTSettingsView()
                        } else {
                            ProviderSettingsView(provider: provider)
                        }
                    } label: {
                        LabeledContent {
                            if provider == .chatGPT && configuredProviders.contains(provider) {
                                Text(verbatim: ChatGPTModel.current(.standard).rawValue.capitalized)
                            } else if provider == .chatGPT {
                                Text("chatGPT.signedOut")
                            } else if provider != .onDevice {
                                Text(
                                    configuredProviders.contains(provider)
                                        ? "intelligence.configured" : "intelligence.notConfigured"
                                )
                            }
                        } label: {
                            Text(LocalizedStringKey(provider.localizationKey))
                        }
                    }
                    .accessibilityIdentifier("providerSettings.\(provider.rawValue)")
                }
                if !message.isEmpty { Text(message) }
            }
            Section {
                providerPicker(
                    "intelligence.description",
                    selection: $descriptionProvider,
                    feature: .description
                )
                providerPicker(
                    "intelligence.question",
                    selection: $questionProvider,
                    feature: .question
                )
                Picker("settings.ocr.section", selection: $readingService) {
                    ForEach(TextReadingService.allCases) {
                        Text(LocalizedStringKey($0.localizationKey)).tag($0)
                    }
                }
                .accessibilityHint("settings.ocr.service.hint")
                .accessibilityIdentifier("ocrServicePicker")
                Picker("intelligence.liveCaptions", selection: $captions) {
                    Text("photo.settings.provider.qwen").tag(PhotoChatProvider.qwen)
                    Text("photo.settings.provider.chatGPT").tag(PhotoChatProvider.chatGPT)
                }
                .accessibilityIdentifier("liveCaptionProvider")
            } header: {
                Text("intelligence.servicesByFeature")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("settings.ocr.service.footer")
                    Text(
                        captions == .chatGPT
                            ? "chatGPT.captionInterval" : "intelligence.qwenInterval"
                    )
                }
            }
            Section {
                Toggle("photo.settings.highResolution", isOn: $highResolution)
                    .accessibilityHint("photo.settings.highResolution.footer")
                    .accessibilityIdentifier("highResolutionToggle")
            } footer: {
                Text("photo.settings.highResolution.footer")
            }
            Section {
                // Once granted it is a status, not a dimmed button VoiceOver would offer to press.
                if speechAuthorized {
                    Label("photo.settings.permissionsGranted", systemImage: "checkmark")
                } else {
                    Button("photo.settings.permissionsRequest") {
                        requestingPermissions = true
                        Task {
                            speechAuthorized = await PhotoSpeechRecognizer.requestPermissions()
                            requestingPermissions = false
                            report(
                                speech.interfaceString(
                                    speechAuthorized
                                        ? "photo.settings.ready" : "photo.settings.denied"
                                )
                            )
                        }
                    }
                    .disabled(requestingPermissions)
                    .accessibilityIdentifier("photoSpeechPermissions")
                }
            }
        }
        .pickerStyle(.navigationLink)
        .navigationTitle("photo.settings.title")
        .onAppear { loadProviderStates() }
    }

    private func providerPicker(
        _ title: LocalizedStringKey,
        selection: Binding<String>,
        feature: IntelligenceFeature
    ) -> some View {
        Picker(
            title,
            selection: Binding(
                get: { selection.wrappedValue },
                set: { value in
                    selection.wrappedValue = value
                    if value.isEmpty {
                        UserDefaults.standard.removeObject(forKey: feature.selectionKey)
                    }
                }
            )
        ) {
            Text("intelligence.provider.default").tag("")
            ForEach(PhotoChatProvider.allCases) { provider in
                Text(LocalizedStringKey(provider.localizationKey)).tag(provider.rawValue)
            }
        }
        .accessibilityIdentifier(feature.selectionKey)
    }

    private func loadProviderStates() {
        configuredProviders = []
        message = ""
        do {
            for provider in PhotoChatProvider.allCases where provider != .onDevice {
                if let service = provider.service(),
                    try PhotoCredentialStore.requestKey(account: service.keyAccount) != nil
                {
                    configuredProviders.insert(provider)
                }
            }
        } catch { report(error.localizedDescription) }
    }

    private func report(_ text: String) {
        message = text
        SpeechManager.postQueuedAnnouncement(text)
    }
}
