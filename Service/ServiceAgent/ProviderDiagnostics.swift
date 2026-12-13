import Foundation

/// Keep the failing bundle-load stage and its complete NSError chain when crossing panel XPC.
struct ProviderDiagnostics {
    let host: URL
    let driver: URL
    let provider: String

    private var context: String { "Host \(host.path) · driver \(driver.path) · \(provider)" }

    func failure(_ message: String, cause: Error? = nil) -> NSError {
        var text = message + "\n" + context
        var info: [String: Any] = [:]
        if let cause {
            let chain = Self.causes(cause).map { "\($0.domain) (\($0.code)): \($0.localizedDescription)" }
            text += "\n" + chain.joined(separator: " → ")
            info[NSUnderlyingErrorKey] = cause as NSError
        }
        info[NSLocalizedDescriptionKey] = text
        return NSError(domain: "CouchWhip.ProviderHost", code: 1, userInfo: info)
    }

    private static func causes(_ error: Error) -> [NSError] {
        var result: [NSError] = []
        var next: NSError? = error as NSError
        while let current = next, result.count < 8, !result.contains(where: { $0 === current }) {
            result.append(current)
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result
    }
}
