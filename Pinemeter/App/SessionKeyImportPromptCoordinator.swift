import AppKit
import SweetCookieKit

/// Shows the sign-in message, and Pinemeter's own context for the browser Safe
/// Storage prompts macOS raises. Neither one waits for an answer.
@MainActor
enum SessionKeyImportPromptCoordinator {
    static let keychainPanelID = "browser-keychain"

    static func loginPanelID(for provider: CredentialProvider) -> String { "browser-login.\(provider.rawValue)" }

    /// Not on the main actor: the handler it installs runs on whichever thread
    /// reads the cookies.
    nonisolated static func install() {
        // SweetCookieKit calls this from the thread that reads the cookies, and
        // reads the Keychain once it returns. Holding that thread holds the scan.
        BrowserCookieKeychainPromptHandler.handler = { context in
            let label = context.label
            Task { @MainActor in presentKeychainContext(label: label) }
        }
    }

    /// The sign-in message for one provider (D-03), with a button that opens
    /// its site. It closes when the user answers it or the provider recovers.
    ///
    /// While it is open, another failure of the same provider changes nothing:
    /// the message already asks for that sign-in.
    static func presentBrowserLoginRequired(
        provider: CredentialProvider,
        refusedAt: Date? = nil,
        presenter: MessagePanelPresenter? = nil,
        openSite: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        let presenter = presenter ?? .shared
        let id = loginPanelID(for: provider)
        if let open = presenter.panel(id: id) {
            open.window.orderFrontRegardless()
            return
        }
        guard let copy = BrowserLoginPromptCopy(provider: provider, refusedAt: refusedAt) else { return }
        let signIn = MessagePanelContent.Choice(title: copy.signInButton.title) {
            openSite(copy.signInButton.url)
            NotificationCenter.default.post(name: .browserSignInOpened, object: provider)
        }
        presenter.show(id: id, content: MessagePanelContent(
            title: copy.title, message: copy.message, choices: [signIn], dismissTitle: copy.dismissButtonTitle
        ))
    }

    /// Closes the sign-in message of a provider that no longer needs one.
    static func withdrawBrowserLoginRequired(provider: CredentialProvider, presenter: MessagePanelPresenter? = nil) {
        (presenter ?? .shared).panel(id: loginPanelID(for: provider))?.dismiss()
    }

    /// Says why macOS is about to ask for a browser's key. Access is granted or
    /// refused only in the macOS prompt; this message grants nothing.
    static func presentKeychainContext(label: String, presenter: MessagePanelPresenter? = nil) {
        let presenter = presenter ?? .shared
        guard presenter.panel(id: keychainPanelID) == nil else { return }
        presenter.show(id: keychainPanelID, content: MessagePanelContent(
            title: "Keychain Access Required",
            message: "macOS Keychain asks for \"\(label)\" so Pinemeter can decrypt your AI browser session cookie. "
                + "Allow or deny it in the macOS Keychain prompt.",
            dismissTitle: "OK"
        ))
    }

    /// Closes the Keychain message once the scan that needed it has ended.
    static func withdrawKeychainContext(presenter: MessagePanelPresenter? = nil) {
        (presenter ?? .shared).panel(id: keychainPanelID)?.dismiss()
    }
}

extension Notification.Name {
    /// The user opened a provider's sign-in page from the sign-in message. The
    /// object is the `CredentialProvider`.
    static let browserSignInOpened = Notification.Name("browserSignInOpened")
}
