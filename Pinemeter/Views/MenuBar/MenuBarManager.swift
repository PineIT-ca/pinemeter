//
//  MenuBarManager.swift
//  Pinemeter
//
//  Created by Edd on 2026-01-14.
//

import AppKit
import Observation
import SwiftUI

/// Manages NSStatusItem and NSPopover presentation.
@MainActor
final class MenuBarManager {
    private let appModel: AppModel
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private let iconCache = IconCache()
    private let iconRenderer = MenuBarIconRenderer()
    private var openUsageObserver: NSObjectProtocol?

    init(appModel: AppModel) {
        self.appModel = appModel
    }

    func start() {
        setupStatusItem()
        createPopover()
        observeIconUpdates()
        observeOpenPopoverRequests()

        Task {
            await appModel.bootstrap()
            // A new installation must explain where to start, even though
            // this menu bar utility has no Dock icon or main window.
            if !appModel.hasConfiguredUsageProvider && !appModel.settings.broker.isEnabled {
                showPopover()
            }
        }
    }

    #if DEBUG
    /// Starts the menu bar without calling bootstrap.
    /// Used in demo mode when state is pre-configured.
    func startWithoutBootstrap() {
        setupStatusItem()
        createPopover()
        observeIconUpdates()
        observeOpenPopoverRequests()
    }
    #endif

    deinit {
        if let openUsageObserver {
            NotificationCenter.default.removeObserver(openUsageObserver)
        }
    }

    // MARK: - Setup

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem?.button else { return }

        button.target = self
        button.action = #selector(togglePopover)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel("Pinemeter")

        updateIcon()
    }

    private func createPopover() {
        let popoverView = MenuBarPopoverView(appModel: appModel) { [weak self] in
            self?.closePopover()
        }
        let hostingController = NSHostingController(rootView: popoverView)
        // Follow the SwiftUI frame so the user-resizable popover tracks it.
        hostingController.sizingOptions = .preferredContentSize

        let popover = NSPopover()
        popover.contentViewController = hostingController
        popover.behavior = .transient
        popover.animates = true

        self.popover = popover
    }

    private func observeOpenPopoverRequests() {
        openUsageObserver = NotificationCenter.default.addObserver(
            forName: .openUsagePopover,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.showPopover()
            }
        }
    }

    // MARK: - Observation

    private func observeIconUpdates() {
        withObservationTracking {
            // Reading the icon bars registers every model dependency the bar
            // list is derived from (accounts, per-account usage, ChatGPT,
            // Gemini, and the settings toggles involved).
            _ = appModel.menuBarIconQuotaBars
            _ = appModel.usageData
            _ = appModel.isLoading
            _ = appModel.settings.iconStyle
            _ = appModel.settings.isColoredIcon
            _ = appModel.settings.menuBarColorScheme
            _ = appModel.settings.broker.activeProfileHasUpdatedRules
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateIcon()
                self.observeIconUpdates()
            }
        }
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }

        let hasUpdate = appModel.settings.broker.activeProfileHasUpdatedRules
        button.title = hasUpdate ? " Update" : ""
        button.imagePosition = .imageLeading
        button.toolTip = hasUpdate ? "Routing update available. Open Pinemeter to review and apply." : "Pinemeter"
        button.setAccessibilityLabel(hasUpdate ? "Pinemeter, routing update available" : "Pinemeter")

        let percentage = clamped(appModel.usageData?.primaryUsage.percentage ?? 0)
        let weeklyPercentage = clamped(appModel.usageData?.weeklyUsage.percentage ?? 0)
        let status = appModel.usageData?.primaryStatus ?? .safe
        let isStale = appModel.usageData?.isStale ?? false
        let isLoading = appModel.isLoading
        let style = appModel.settings.iconStyle
        let isColored = appModel.settings.isColoredIcon
        let quotaBars = appModel.menuBarIconQuotaBars
        let quotaSignature = quotaBars
            .map { "\($0.label):\(Int($0.percentage.rounded())):\($0.status.rawValue):\($0.kind):\($0.isNearLimit):\($0.colorScheme.rawValue)" }
            .joined(separator: "|")

        if let cachedImage = iconCache.get(
            percentage: percentage,
            status: status,
            isLoading: isLoading,
            isStale: isStale,
            iconStyle: style,
            weeklyPercentage: weeklyPercentage,
            isColored: isColored,
            quotaSignature: quotaSignature
        ) {
            button.image = cachedImage
            return
        }

        let image = iconRenderer.render(
            percentage: percentage,
            status: status,
            isLoading: isLoading,
            isStale: isStale,
            iconStyle: style,
            weeklyPercentage: weeklyPercentage,
            isColored: isColored,
            quotaBars: quotaBars
        )

        iconCache.set(
            image,
            percentage: percentage,
            status: status,
            isLoading: isLoading,
            isStale: isStale,
            iconStyle: style,
            weeklyPercentage: weeklyPercentage,
            isColored: isColored,
            quotaSignature: quotaSignature
        )

        button.image = image
    }

    private func clamped(_ value: Double) -> Double {
        max(0, min(value, 100))
    }

    // MARK: - Popover Control

    @objc private func togglePopover() {
        guard let popover else { return }
        popover.isShown ? closePopover() : showPopover()
    }

    private func showPopover() {
        guard let button = statusItem?.button, let popover else { return }
        guard !popover.isShown else { return }

        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        // The hosted view persists between opens, so ask for a stale Google
        // AI Pro reading here too. Throttled and single-flight in the model.
        Task { [appModel = self.appModel] in await appModel.refreshAntigravityQuotaIfNeeded(for: .popoverOpened) }
    }

    #if DEBUG
    func showPopoverForAutomation() {
        showPopover()
    }
    #endif

    private func closePopover() {
        popover?.performClose(nil)
    }
}
