import Foundation

/// Loads a model-driver bundle into the calling process and releases it when the caller is finished.
/// One loader is shared by ServiceAgent and the tests. `Bundle` is the only image loader.
public enum ModelDriverRuntime {
    private struct Image {
        let bundle: Bundle
        var count: Int
    }

    private static let lock = NSLock()
    private static var images: [URL: Image] = [:]

    public static func load(_ entry: ProviderCatalog.Entry) throws -> NSObject {
        if entry.isInstalled { try ModelDriverStore.validateSignature(of: entry) }
        let url = entry.url.standardizedFileURL
        let bundle = try retainImage(at: url)
        do { return try instantiate(bundle, role: entry.manifest.role) }
        catch {
            _ = releaseImage(at: url, unmap: false)
            throw error
        }
    }

    /// Reads the reply an in-process driver makes before returning.
    /// Capture runs on an actor. Waiting for that reply with a continuation deadlocks there,
    /// and the old extension timeout then reports "Provider timed out."
    public static func answer<T>(_ send: (@escaping (Result<T, Error>) -> Void) -> Void) throws -> T {
        var result: Result<T, Error>?
        send { result = $0 }
        guard let result else {
            throw loadingError("The model driver returned without replying.")
        }
        return try result.get()
    }

    /// Loads and releases one instance so a missing executable or principal class fails before capture.
    /// The image stays mapped. Unmapping it from the device list races with capture.
    public static func preflight(_ entry: ProviderCatalog.Entry) throws {
        var object: NSObject? = try load(entry)
        object = nil
        _ = unload(entry)
    }

    public static func activeLoads(of entry: ProviderCatalog.Entry) -> Int {
        lock.withLock { images[entry.url.standardizedFileURL]?.count ?? 0 }
    }

    /// Decrements the load count. The Mach-O image stays mapped unless `unmap` is set.
    /// A long-running agent must not unmap a driver the device list also loads.
    @discardableResult
    public static func unload(_ entry: ProviderCatalog.Entry, unmap: Bool = false) -> Bool {
        releaseImage(at: entry.url.standardizedFileURL, unmap: unmap)
    }

    private static func retainImage(at url: URL) throws -> Bundle {
        try lock.withLock {
            if var image = images[url] {
                image.count += 1
                images[url] = image
                return image.bundle
            }
            guard let bundle = Bundle(url: url) else {
                throw loadingError("Could not open the model driver bundle at \(url.path).")
            }
            guard bundle.object(forInfoDictionaryKey: "NSPrincipalClass") is String else {
                throw loadingError("\(url.lastPathComponent) is missing NSPrincipalClass.")
            }
            do { try bundle.loadAndReturnError() }
            catch { throw loadingError("Could not load \(url.lastPathComponent).", cause: error) }
            images[url] = Image(bundle: bundle, count: 1)
            return bundle
        }
    }

    private static func releaseImage(at url: URL, unmap: Bool) -> Bool {
        let bundle: Bundle? = lock.withLock {
            guard var image = images[url] else { return nil }
            image.count -= 1
            if image.count > 0 {
                images[url] = image
                return nil
            }
            images[url] = nil
            return unmap ? image.bundle : nil
        }
        guard let bundle else { return false }
        return bundle.unload()
    }

    private static func instantiate(_ bundle: Bundle, role: ProviderManifest.Role) throws -> NSObject {
        guard let principal = bundle.principalClass as? NSObject.Type else {
            let name = bundle.object(forInfoDictionaryKey: "NSPrincipalClass") as? String ?? "missing"
            throw loadingError("Could not find principal class \(name) in \(bundle.bundleURL.lastPathComponent).")
        }
        let object = principal.init()
        switch role {
        case .hidDecoder:
            guard object is HIDRemoteDecoderProtocol else {
                throw loadingError("\(label(bundle)) does not provide a HID decoder.")
            }
        case .voiceFixture:
            guard object is RemoteProviderProtocol else {
                throw loadingError("\(label(bundle)) does not provide a voice fixture.")
            }
        }
        return object
    }

    private static func label(_ bundle: Bundle) -> String {
        bundle.bundleIdentifier ?? bundle.bundleURL.lastPathComponent
    }

    public static func loadingError(_ detail: String, cause: Error? = nil) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: detail]
        if let cause { info[NSUnderlyingErrorKey] = cause }
        return NSError(domain: "CouchWhip.ModelDriver", code: 1, userInfo: info)
    }
}
