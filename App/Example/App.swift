import SwiftUI
import LiveUSB

@main struct USBPlayerApp: App {
    var body: some Scene {
        WindowGroup { PlayerScreen().ignoresSafeArea() }
    }
}
struct PlayerScreen: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> LMUSBPlayerViewController {
        LMUSBPlayerViewController()
    }
    func updateUIViewController(_ vc: LMUSBPlayerViewController, context: Context) {}
}
