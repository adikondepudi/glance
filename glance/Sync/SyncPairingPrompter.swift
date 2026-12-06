import Foundation
import UserNotifications

/// Tells this Mac's user that another Mac wants to pair, without taking
/// focus: a notification they can click to open Settings. Activating the app
/// instead would let a Return typed in another app land on the request.
@MainActor
final class SyncPairingPrompter {
    nonisolated static let notificationPrefix = "glance.sync.pairing."

    private let post: (_ id: String, _ title: String, _ body: String) -> Void
    private let remove: (_ id: String) -> Void
    /// The notification currently up, if any.
    private(set) var shownID: String?

    init(post: @escaping (_ id: String, _ title: String, _ body: String) -> Void,
         remove: @escaping (_ id: String) -> Void) {
        self.post = post
        self.remove = remove
    }

    /// Posts through the user notification center.
    static func live() -> SyncPairingPrompter {
        SyncPairingPrompter(
            post: { id, title, body in
                // Asks for permission the first time; posts once it's settled.
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
                    let content = UNMutableNotificationContent()
                    content.title = title
                    content.body = body
                    content.sound = .default
                    UNUserNotificationCenter.current().add(
                        UNNotificationRequest(identifier: id, content: content, trigger: nil))
                }
            },
            remove: { id in
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: [id])
                center.removeDeliveredNotifications(withIdentifiers: [id])
            }
        )
    }

    /// Call with every change to `SyncCoordinator.pairing`: one notification
    /// per incoming request, withdrawn once the request is answered or gone.
    func update(_ pairing: SyncPairingState?) {
        let incoming = pairing?.phase == .incomingRequest ? pairing : nil
        let id = incoming.map { Self.notificationPrefix + $0.peer.rawValue }
        guard id != shownID else { return }
        if let shownID { remove(shownID) }
        shownID = id
        guard let incoming, let id else { return }
        post(id,
             String(localized: "“\(incoming.peerName)” wants to sync with this Mac",
                    comment: "Pairing sheet title; argument is the other Mac's name"),
             String(localized: "Click to compare codes in glance, or ignore this if you didn't start pairing on that Mac.",
                    comment: "Notification body for an incoming request to pair with another Mac"))
    }
}
