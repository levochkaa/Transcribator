import AppKit

// Writing to the CLI's stdin after it exited must fail the write, not kill the app.
signal(SIGPIPE, SIG_IGN)

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
