import Foundation

/// Keep the failing ExtensionKit stage and its complete NSError chain when crossing panel XPC.
struct ProviderDiagnostics {
    let host: URL
    let point: String
    let provider: String

    private var context: String { "Host \(host.path) · point \(point) · driver \(provider)" }

    func observation(_ error: Error) -> NSError {
        let causes = Self.causes(error)
        let denied = causes.contains { e in
            let descriptions = [e.localizedDescription, e.localizedFailureReason, e.userInfo[NSDebugDescriptionErrorKey] as? String]
            return descriptions.compactMap { $0 }.contains {
                $0.localizedCaseInsensitiveContains("entitled") && $0.localizedCaseInsensitiveContains("observ")
            }
        }
        let directory = host.appendingPathComponent("Contents/Extensions", isDirectory: true)
        let definitions = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let declaresPoint = definitions.filter { $0.pathExtension == "appexpt" }.contains { file in
            guard let data = try? Data(contentsOf: file),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
            return plist[point] != nil
        }
        let title = denied ? "ExtensionKit denied this host permission to observe its extension point."
            : "ExtensionKit could not start observing the driver's extension point."
        let check = declaresPoint
            ? "The running host declares this point. Check that the registered background service belongs to this signed build."
            : "The running host has no readable .appexpt declaring this point. Check the embedded ServiceAgent build and its registration."
        return failure(title + " " + check, cause: error)
    }

    func indexed(enabled: Int, disabled: Int, unapproved: Int, registration: Int32, indexer: String,
                 installed: Bool = false) -> NSError {
        let hint = unapproved > 0 ? " Review pending extensions in System Settings." : ""
        let disabledHint = disabled > 0 ? " Review disabled extensions in System Settings." : ""
        let carrierHint = installed ? " Keep the signed model driver app in Applications and enable its extension in System Settings." : ""
        return failure("The driver has no enabled ExtensionKit identity. This point reports \(enabled) enabled, \(disabled) disabled, \(unapproved) awaiting approval.\(carrierHint)\(hint)\(disabledHint) Host registration status \(registration), indexer \(indexer).")
    }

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
