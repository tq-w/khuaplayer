import Foundation

let spVersionLabel: String? = {
    guard let label = Bundle.main.object(forInfoDictionaryKey: "SPVersionLabel") as? String,
          !label.isEmpty else { return nil }
    return label
}()

let spDebugEnabled = ProcessInfo.processInfo.environment["SP_DEBUG"] != nil

@inline(__always) func spReleaseSecurityScopedGrant(_ url: URL) {
#if SP_APP_STORE
    url.stopAccessingSecurityScopedResource()
#endif
}
