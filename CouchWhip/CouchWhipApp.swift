import ServiceManagement
import SwiftUI

@main
struct CouchWhipApp: App {
    @StateObject private var setup = ServiceSetup()
    @StateObject private var hal = HALManagement()

    var body: some Scene {
        Window("CouchWhip", id: "control-panel") {
            ContentView(setup: setup, hal: hal)
                .onOpenURL { setup.inspectModelDriver(at: $0) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 900, height: 610)
        .commands {
            CommandGroup(after: .appInfo) {
                Menu("Audio Driver") {
                    Button(hal.isInstalled ? "Update HAL Audio Driver…" : "Install HAL Audio Driver…") {
                        hal.install()
                    }
                    .disabled(!hal.canInstall || setup.working)
                    Button("Uninstall HAL Audio Driver…") { hal.uninstall() }
                        .disabled(!hal.canUninstall || setup.working)
                }
                Menu("Background Services") {
                    Button("Register & Enable Both…") { setup.enable() }
                        .disabled(setup.working || hal.working || setup.servicesReady)
                    Button("Unregister Both") { Task { await setup.unregister() } }
                        .disabled(setup.working || hal.working || !setup.installed)
                    Divider()
                    serviceMenu(.agent)
                    serviceMenu(.daemon)
                    if setup.canCancel {
                        Divider()
                        Button("Cancel Current Operation") { setup.cancel() }
                    }
                }
                Menu("Diagnostics") {
                    Button("Run Simulation") { setup.runDiagnostic(dummy: false) }
                    if setup.hasDummyFixture {
                        Button("Test Dummy Remote") { setup.runDiagnostic(dummy: true) }
                    }
                }
                .disabled(setup.agentStatus != .enabled || setup.working)
            }
            CommandGroup(after: .newItem) {
                Button("Import Model Driver…") { setup.chooseModelDriver() }
                    .disabled(setup.working)
                Button("Launch Action Adapter…") { setup.chooseAdapter() }
                    .disabled(setup.agentStatus != .enabled || setup.working)
            }
        }
    }

    private func serviceMenu(_ service: ServiceSetup.BackgroundService) -> some View {
        let state = setup.status(of: service)
        let registered = state == .enabled || state == .requiresApproval
        return Menu(service.rawValue) {
            Button("Register") { setup.changeRegistration(for: service, register: true) }
                .disabled(registered)
            Button("Unregister") { setup.changeRegistration(for: service, register: false) }
                .disabled(!registered)
        }
        .disabled(setup.working || hal.working)
    }
}
