//
//  MessagePanelPresenter.swift
//  Pinemeter
//

import AppKit
import SwiftUI

/// One message with its choices.
struct MessagePanelContent {
    struct Choice {
        let title: String
        let action: @MainActor () -> Void
    }

    let title: String
    let message: String
    /// The choices beside the dismiss button, in reading order.
    var choices: [Choice] = []
    let dismissTitle: String
}

/// Shows messages in floating panels instead of modal alerts.
///
/// `NSAlert.runModal` holds the main actor until somebody clicks, and every
/// usage refresh and broker pick needs the main actor. One unanswered alert on
/// an unattended Mac therefore stopped routing for every caller (#497). A
/// panel returns at once and waits on screen by itself.
///
/// A panel never takes the focus and gives no choice the Return key, so typing
/// in another app cannot answer it. Closing it runs no choice.
@MainActor
final class MessagePanelPresenter {
    /// Shows nothing under XCTest, where no test wants panels it did not ask for.
    static let shared = MessagePanelPresenter(isEnabled: NSClassFromString("XCTestCase") == nil)

    private let isEnabled: Bool
    private var panels: [String: MessagePanel] = [:]

    init(isEnabled: Bool = true) {
        self.isEnabled = isEnabled
    }

    /// Shows `content`, replacing the message already open under `id`.
    /// `onClose` runs once, when the user closes the panel or takes a choice;
    /// a replaced message does not count as closed.
    func show(id: String, content: MessagePanelContent, onClose: @escaping @MainActor () -> Void = {}) {
        guard isEnabled else {
            onClose()
            return
        }
        let origin = panels[id]?.discard()
        let panel = MessagePanel(content: content) { [weak self] in
            self?.panels[id] = nil
            onClose()
        }
        panel.place(at: origin, offsetBy: panels.keys.filter { $0 != id }.count)
        panels[id] = panel
        panel.window.orderFrontRegardless()
    }

    func panel(id: String) -> MessagePanel? { panels[id] }
}

/// One open message and its window.
@MainActor
final class MessagePanel: NSObject, NSWindowDelegate {
    static let width: CGFloat = 460
    /// No message is smaller than this. The modal alert behind #497 was laid
    /// out at 6 by 6 points, where nobody could see or dismiss it.
    static let minimumHeight: CGFloat = 110

    let content: MessagePanelContent
    let window: NSPanel
    private var onClose: (@MainActor () -> Void)?

    init(content: MessagePanelContent, onClose: @escaping @MainActor () -> Void) {
        self.content = content
        self.onClose = onClose
        window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.minimumHeight),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        window.title = "Pinemeter"
        window.isReleasedWhenClosed = false
        window.level = .floating
        // A panel hides with its app by default, and this app is rarely active.
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.delegate = self

        let controller = NSHostingController(rootView: MessagePanelView(
            content: content,
            choose: { [weak self] in self?.choose($0) },
            dismiss: { [weak self] in self?.dismiss() }
        ))
        // The size is measured once and set here. SwiftUI must not resize the
        // window: a layout loop is what collapsed the old alert.
        controller.sizingOptions = []
        let fitted = controller.sizeThatFits(
            in: NSSize(width: Self.width, height: .greatestFiniteMagnitude)
        )
        window.contentViewController = controller
        window.setContentSize(NSSize(width: Self.width, height: Self.height(fitting: fitted.height)))
    }

    /// The content height for a measured one, never too small to use.
    static func height(fitting measured: CGFloat) -> CGFloat {
        guard measured.isFinite else { return minimumHeight }
        return max(minimumHeight, ceil(measured))
    }

    func choose(_ index: Int) {
        guard content.choices.indices.contains(index), onClose != nil else { return }
        window.close()
        content.choices[index].action()
    }

    func dismiss() {
        window.close()
    }

    /// Takes the panel down without reporting a close. Returns where it was.
    func discard() -> NSPoint {
        onClose = nil
        window.close()
        return NSPoint(x: window.frame.minX, y: window.frame.maxY)
    }

    /// Keeps a replaced panel's place, or centers a new one clear of the others.
    func place(at topLeft: NSPoint?, offsetBy openPanels: Int) {
        if let topLeft {
            window.setFrameTopLeftPoint(topLeft)
            return
        }
        window.center()
        let step = CGFloat(openPanels) * 28
        window.setFrameOrigin(NSPoint(x: window.frame.minX + step, y: window.frame.minY - step))
    }

    func windowWillClose(_ notification: Notification) {
        let report = onClose
        onClose = nil
        report?()
    }
}

private struct MessagePanelView: View {
    let content: MessagePanelContent
    let choose: (Int) -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(content.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(content.message)
                .textSelection(.enabled)
            HStack {
                Spacer()
                Button(content.dismissTitle, action: dismiss)
                    .keyboardShortcut(.cancelAction)
                ForEach(content.choices.indices, id: \.self) { index in
                    Button(content.choices[index].title) { choose(index) }
                }
            }
            .padding(.top, 6)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: MessagePanel.width, alignment: .leading)
    }
}
