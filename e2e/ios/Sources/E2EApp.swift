import SwiftUI
import VigilSDK

/// Which kind of a failure an operation of the app ends with.
private enum Failure: String, Vigil.Word { case offline }

/// Starts the SDK with the server and key the test launches it with, logs an error inside an operation that fails, and ends
/// another well. Launched with `VIGIL_LINES=yes`, it sends the lines on the device.
@main struct E2EApp: App {
  init() {
    let environment = ProcessInfo.processInfo.environment
    guard let url = environment["VIGIL_URL"].flatMap(URL.init(string:)),
      let key = environment["VIGIL_KEY"]
    else {
      fatalError("launch the e2e app with VIGIL_URL and VIGIL_KEY")
    }
    Vigil.start(url: url, key: key)
    Vigil.log(.info, "e2e launched install=\(Vigil.installID)")
    let saving = Vigil.operation("e2e.save")
    Vigil.log(.error, "e2e cart.save_fail reason=offline")
    saving.end(.failed(Failure.offline))
    Vigil.operation("e2e.open").end()
    if environment["VIGIL_LINES"] == "yes" { Vigil.sendLines() }
  }

  var body: some Scene {
    WindowGroup { Text("vigil e2e") }
  }
}
