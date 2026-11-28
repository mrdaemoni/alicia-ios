#!/usr/bin/env python3
"""Exercise the real response delegate with fake envelopes and isolated defaults.

The async-to-completion default below models the Objective-C async witness in
the captured build57 stack. It intentionally completes on its caller executor;
the explicit callback implementation must take ownership of the main-thread hop.
No device, backend, notification permission or production defaults are used.
"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
delegate = (root / 'Alicia/Core/ProactiveNotifier.swift').read_text().split('final class ForegroundBanner:', 1)[1]
delegate = 'final class ForegroundBanner:' + delegate
delegate = delegate.replace('UserDefaults.standard', 'fixtureDefaults')
route = (root / 'Alicia/Core/Collaboration.swift').read_text().split('struct CollaborationRoute:', 1)[1].split('\nstruct WorkReviewProgress:', 1)[0]
route = 'struct CollaborationRoute:' + route
program = r'''
import Foundation
import Dispatch

let suite = "alicia-notification-regression-" + UUID().uuidString
let fixtureDefaults = UserDefaults(suiteName: suite)!
struct UNNotificationPresentationOptions: OptionSet {
    let rawValue: Int
    static let banner = Self(rawValue: 1), sound = Self(rawValue: 2)
}
final class UNUserNotificationCenter { static let shared = UNUserNotificationCenter() }
struct UNNotificationContent { var userInfo: [AnyHashable: Any] }
struct UNNotificationRequest { var content: UNNotificationContent }
struct UNNotification { var request: UNNotificationRequest }
struct UNNotificationResponse { var notification: UNNotification }
protocol UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void)
}
extension UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        fatalError("The explicit callback is the entry point")
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        Task {
            await self.userNotificationCenter(center, didReceive: response)
            completionHandler()
        }
    }
}
''' + route + '\n' + delegate + r'''

final class Observation {
    private let lock = NSLock()
    private var completions = 0
    func complete() { lock.lock(); completions += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return completions }
}
@main struct Checks {
    static func main() throws {
        defer { fixtureDefaults.removePersistentDomain(forName: suite) }
        let cases: [(String, [AnyHashable: Any], String?)] = [
            ("exact collaboration", ["collaborationCandidate":"candidate", "goalID":"goal", "connectionID":"connection", "agreementID":"agreement"], "alicia.openCollaboration"),
            ("minimal legacy collaboration", ["collaborationCandidate":"legacy"], "alicia.openCollaboration"),
            ("thought return", ["thoughtReturn":true], "alicia.openThoughtReturn"),
            ("unrecognized payload", [:], nil)
        ]
        for (name, info, expectedName) in cases {
            fixtureDefaults.removeObject(forKey: "alicia.collaboration.openTarget")
            let observation = Observation()
            var events: [String] = []
            let tokens = ["alicia.openCollaboration", "alicia.openThoughtReturn"].map { event in
                NotificationCenter.default.addObserver(forName: Notification.Name(event), object: nil, queue: nil) { note in
                    precondition(Thread.isMainThread, "Navigation must be delivered on main")
                    precondition(observation.count == 0, "Route must arrive before completion")
                    events.append(event)
                    if event == "alicia.openCollaboration" {
                        let data = fixtureDefaults.data(forKey: "alicia.collaboration.openTarget")!
                        let saved = try! JSONDecoder().decode(CollaborationRoute.self, from: data)
                        precondition(saved.candidateID == info["collaborationCandidate"] as? String)
                        for (field, actual) in [("goalID",saved.goalID), ("connectionID",saved.connectionID), ("agreementID",saved.agreementID)] {
                            precondition(actual == (info[field] as? String ?? ""))
                            precondition(note.userInfo?[field] as? String == actual)
                        }
                    }
                }
            }
            let response = UNNotificationResponse(notification: .init(request: .init(content: .init(userInfo: info))))
            DispatchQueue.global(qos: .userInitiated).async {
                precondition(!Thread.isMainThread, "Fixture must start off main")
                let delegate: any UNUserNotificationCenterDelegate = ForegroundBanner.shared
                delegate.userNotificationCenter(.shared, didReceive: response) {
                    precondition(Thread.isMainThread, "System completion must finish on main")
                    precondition(events == expectedName.map { [$0] } ?? [], "Routing must finish before completion")
                    observation.complete()
                }
            }
            let deadline = Date().addingTimeInterval(5)
            while observation.count == 0 && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            precondition(observation.count == 1, "Complete exactly once: " + name)
            if expectedName != "alicia.openCollaboration" {
                precondition(fixtureDefaults.data(forKey: "alicia.collaboration.openTarget") == nil)
            }
            tokens.forEach(NotificationCenter.default.removeObserver)
            print("PASS: " + name)
        }
        print("4 response paths: background entry, main-thread routing/completion, exact persistence, ordering and exactly-once completion")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='alicia-notification-regression-') as temp:
    source, binary = Path(temp) / 'Checks.swift', Path(temp) / 'checks'
    source.write_text(program)
    env = dict(os.environ, DEVELOPER_DIR='/Applications/Xcode.app/Contents/Developer')
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library', str(source), '-o', str(binary)], check=True, env=env)
    result = subprocess.run([str(binary)], env=env)
    raise SystemExit(0 if result.returncode == 0 else 1)
