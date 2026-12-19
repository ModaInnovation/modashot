import AppKit
import ModaDesign

ModaTheme.registerBrandFont()

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
MainActor.assumeIsolated { application.delegate = Studio.shared }
application.run()
