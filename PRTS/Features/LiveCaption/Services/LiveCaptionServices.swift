import Foundation

@MainActor
struct LiveCaptionServices {
    var errors = ErrorReporter(source: .liveCaption)
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var uploadAllowed: () -> Bool
    var service: () -> PhotoChatService?

    init(defaults: UserDefaults = .standard) {
        uploadAllowed = { PhotoUploadPermission.isAllowed(in: defaults) }
        service = { LiveCaptionPolicy.provider(defaults).service(defaults) }
    }
}
