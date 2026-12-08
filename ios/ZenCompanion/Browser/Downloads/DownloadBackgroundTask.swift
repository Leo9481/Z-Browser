import BackgroundTasks
import Foundation
import UIKit

/// iOS 26 and later: downloads keep going after the reader leaves the app,
/// instead of pausing after the short while iOS otherwise gives. iOS shows
/// their progress itself (Lock Screen and Dynamic Island), where the reader
/// can also stop them; stopped or cut short by iOS, they pause and pick up
/// where they were when the app comes back.
///
/// One task covers the whole queue, from the first download that starts
/// while the app is on screen until nothing is left running.
@available(iOS 26.0, *)
@MainActor
final class DownloadBackgroundTask {
    static let shared = DownloadBackgroundTask()

    /// Listed in Info.plist (`BGTaskSchedulerPermittedIdentifiers`).
    nonisolated static let identifier = "io.github.leo9481.zenbrowser.downloads"

    /// Called when iOS or the reader ends the task while downloads still
    /// run.
    var onExpired: (@MainActor () -> Void)?

    private var task: BGContinuedProcessingTask?
    /// Asked for; iOS hasn't started it yet.
    private var requested = false

    private init() {}

    /// Whether iOS is keeping the downloads going.
    var isRunning: Bool { task != nil }

    /// The handler, at launch: iOS only takes it then.
    nonisolated static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                DownloadBackgroundTask.shared.started(continued)
            }
        }
    }

    /// Asks iOS for the task, once, while the app is on screen (iOS only
    /// starts it for work the reader began there). If iOS says no, the
    /// downloads still have the usual short while.
    func begin(subtitle: String) {
        guard task == nil, !requested, UIApplication.shared.applicationState == .active else { return }
        let request = BGContinuedProcessingTaskRequest(
            identifier: Self.identifier,
            title: String(localized: "Downloads"),
            subtitle: subtitle
        )
        // Now or not at all: a request still waiting when the app leaves
        // would start with nothing to show.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            requested = true
        } catch {
            requested = false
        }
    }

    private func started(_ task: BGContinuedProcessingTask) {
        requested = false
        self.task = task
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = 0
        task.expirationHandler = { [weak self] in
            Task { @MainActor in self?.expired() }
        }
    }

    /// Progress across the running downloads (0...1), and what's arriving.
    func update(fraction: Double, subtitle: String) {
        guard let task else { return }
        let completed = Int64((max(0, min(1, fraction)) * 1000).rounded())
        if task.progress.completedUnitCount != completed { task.progress.completedUnitCount = completed }
        task.updateTitle(String(localized: "Downloads"), subtitle: subtitle)
    }

    /// Nothing left running.
    func end() {
        if let task {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: true)
            self.task = nil
        }
        if requested {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
            requested = false
        }
    }

    private func expired() {
        guard let task else { return }
        self.task = nil
        task.setTaskCompleted(success: false)
        onExpired?()
    }
}
