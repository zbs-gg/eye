import AppKit
import SwiftUI

/// Observes the owning window without changing focus or window ordering.
/// SwiftUI onDisappear alone does not fire when a window is hidden, minimized,
/// or occluded by a fullscreen game on another Space.
struct WindowVisibilityObserver: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> VisibilityView {
        let view = VisibilityView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: VisibilityView, context: Context) {
        view.onChange = onChange
        view.reportVisibility()
    }

    static func dismantleNSView(_ view: VisibilityView, coordinator: ()) {
        view.stopObserving()
    }

    final class VisibilityView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var lastScheduledVisibility: Bool?
        private var deliveryGeneration = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            let center = NotificationCenter.default
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification,
                             NSWindow.didMiniaturizeNotification,
                             NSWindow.didDeminiaturizeNotification] {
                    center.addObserver(self, selector: #selector(visibilityChanged),
                                       name: name, object: window)
                }
                for name in [NSApplication.didHideNotification,
                             NSApplication.didUnhideNotification] {
                    center.addObserver(self, selector: #selector(visibilityChanged),
                                       name: name, object: NSApp)
                }
            }
            reportVisibility()
        }

        @objc private func visibilityChanged(_ notification: Notification) {
            reportVisibility()
        }

        func reportVisibility() {
            let visible = window.map {
                $0.isVisible && !$0.isMiniaturized
                    && $0.occlusionState.contains(.visible) && !NSApp.isHidden
            } ?? false
            guard lastScheduledVisibility != visible else { return }
            lastScheduledVisibility = visible
            deliveryGeneration &+= 1
            let generation = deliveryGeneration
            // Do not mutate an observable store during SwiftUI's view update.
            Task { @MainActor [weak self] in
                guard let self, self.deliveryGeneration == generation else { return }
                self.onChange?(visible)
            }
        }

        func stopObserving() {
            NotificationCenter.default.removeObserver(self)
            deliveryGeneration &+= 1
            lastScheduledVisibility = nil
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }
}
