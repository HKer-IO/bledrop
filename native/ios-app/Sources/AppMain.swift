import Darwin
import SwiftUI

@main
struct SidepassApp: App {
    init() {
        // Console/devicectl pipes and NWListener can raise SIGPIPE; don't abort the bench.
        signal(SIGPIPE, SIG_IGN)
        // Before any notification answer can arrive: the receiver is their delegate.
        _ = ReceiveCenter.shared
        // Copies of shared photos a closed run left behind.
        removeAllProvided()
        // Downloads a stopped run left half-written.
        FolderSink.removeStale()
        // Keys from before v3, which nothing reads now.
        OldKeys.drop()
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let demo = Demo.requested { DemoView(name: demo) } else { HomeView() }
            #else
            HomeView()
            #endif
        }
    }
}
