import SwiftUI
import UIKit

@main
struct Uygulama: App {
    @UIApplicationDelegateAdaptor(Temsilci.self) var temsilci
    var body: some Scene {
        WindowGroup { AnaEkran() }
    }
}

final class Temsilci: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = Aktarim.shared // arka planda süren aktarımlara yeniden bağlan
        return true
    }

    /// Uygulama kapalıyken aktarım bitti: iOS uygulamayı arka planda uyandırır, sonuç işlenir.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Aktarim.shared.arkaPlanBitti = completionHandler
    }
}
