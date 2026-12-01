import ExtensionFoundation

extension AppExtensionPoint {
    @Definition
    static var remoteProvider: AppExtensionPoint {
        Name("remote-provider")
        Scope(restriction: .application)
        UserInterface(false)
    }
}
