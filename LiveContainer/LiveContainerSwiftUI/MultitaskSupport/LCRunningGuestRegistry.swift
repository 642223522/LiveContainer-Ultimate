//
//  LCRunningGuestRegistry.swift
//  LiveContainer
//
//  Custom v12: single source of truth for "guest is alive" so the
//  container-home running indicator (green dot) shows persistently in
//  BOTH virtual-window and native-window multitask modes. Previously the
//  indicator read LCAppModel.isAppRunning, which is only a
//  launch-in-progress flag reset right after launch — hence the dot
//  vanished while the guest kept running (device finding 2026-12-15).
//

import Foundation
import UIKit

@objc final class LCRunningGuestRegistry: NSObject, ObservableObject {
    @objc static let shared = LCRunningGuestRegistry()

    /// dataUUIDs of guests currently alive (either multitask mode).
    @Published private(set) var runningDataUUIDs: Set<String> = []
    private var pids: [String: Int32] = [:]
    private let lock = NSLock()

    private override init() { super.init() }

    @objc func registerGuest(dataUUID: String, pid: Int32) {
        lock.lock()
        pids[dataUUID] = pid
        lock.unlock()
        DispatchQueue.main.async {
            self.runningDataUUIDs.insert(dataUUID)
        }
    }

    @objc func unregisterGuest(dataUUID: String) {
        lock.lock()
        pids.removeValue(forKey: dataUUID)
        lock.unlock()
        DispatchQueue.main.async {
            self.runningDataUUIDs.remove(dataUUID)
        }
    }

    /// True if any of the given container folder names has a live guest.
    /// Dead pids are pruned lazily so a killed guest never keeps its dot.
    func isRunning(dataUUIDs: [String]) -> Bool {
        var alive = false
        var dead: [String] = []
        lock.lock()
        for uuid in dataUUIDs {
            guard let pid = pids[uuid] else { continue }
            if pid > 0 && getpgid(pid) <= 0 {
                dead.append(uuid)
            } else {
                alive = true
            }
        }
        for uuid in dead { pids.removeValue(forKey: uuid) }
        lock.unlock()
        if !dead.isEmpty {
            DispatchQueue.main.async {
                for uuid in dead { self.runningDataUUIDs.remove(uuid) }
            }
        }
        return alive
    }
}

/// ObjC-facing helpers for the decorated window title bar / menu.
@objc final class LCWindowMenuFacade: NSObject {

    /// Guest app icon for the title bar, looked up by relative bundle path.
    @objc static func icon(forBundlePath bundlePath: String) -> UIImage? {
        let model = DataManager.shared.model
        let dark = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        if let app = model.apps.first(where: { $0.appInfo.relativeBundlePath == bundlePath }) {
            return app.appInfo.iconIsDarkIcon(dark)
        }
        if let app = model.hiddenApps.first(where: { $0.appInfo.relativeBundlePath == bundlePath }) {
            return app.appInfo.iconIsDarkIcon(dark)
        }
        return nil
    }

    /// StikDebug one-tap JIT for an already-running guest, using the same
    /// verified stikjit:// route as the app-list JIT flow.
    @objc static func openJIT(pid: Int32) {
        guard pid > 0,
              let bundleId = Bundle.main.bundleIdentifier,
              let url = URL(string: "stikjit://enable-jit?bundle-id=\(bundleId)&pid=\(pid)") else { return }
        UIApplication.shared.open(url)
    }

    // MARK: Per-window keep-alive (reference-counted in the manager)

    @objc static func setWindowKeepAlive(_ on: Bool, windowId: String) {
        Task { @MainActor in
            LCBackgroundKeepAliveManager.shared.setWindowKeepAlive(on, windowId: windowId)
        }
    }

    @objc static func isWindowKeepAlive(_ windowId: String) -> Bool {
        // Read synchronously from the defaults mirror the manager maintains.
        let ids = LCUtils.appGroupUserDefault.stringArray(forKey: "LCWindowKeepAliveIds") ?? []
        return ids.contains(windowId)
    }

    /// Explicit user restart: bypasses auto-restart toggles/manual-close
    /// gating, but still waits for the old process to actually die.
    @objc static func restartGuest(bundleId: String, dataUUID: String, pid: Int32) {
        MultitaskRelaunchManager.restartGuestExplicitly(bundleId: bundleId, dataUUID: dataUUID, pid: pid)
    }

    // MARK: Window frame hand-off across an explicit restart

    private static let frameKeyPrefix = "LCRestartWindowFrame."

    @objc static func saveWindowFrame(_ frame: CGRect, dataUUID: String) {
        LCUtils.appGroupUserDefault.set(NSCoder.string(for: frame), forKey: frameKeyPrefix + dataUUID)
    }

    @objc static func consumeWindowFrame(dataUUID: String) -> CGRect {
        let key = frameKeyPrefix + dataUUID
        guard let str = LCUtils.appGroupUserDefault.string(forKey: key) else { return .zero }
        LCUtils.appGroupUserDefault.removeObject(forKey: key)
        return NSCoder.cgRect(for: str)
    }

    // MARK: Custom v13 live window-mode migration (virtual ⇄ native)
    //
    // The guest's AppSceneViewController owns the LiveProcess extension
    // request; moving that VC between the decorated virtual window and
    // the native WindowGroup scene migrates the guest WITHOUT restarting
    // its process. These registries hand the VC across the two hosts.

    private static var pendingNativeAdoption: [String: UIViewController] = [:]
    private static var pendingVirtualAdoption: [String: UIViewController] = [:]
    private static var liveSceneVCs: [String: WeakSceneVC] = [:]

    private final class WeakSceneVC {
        weak var vc: UIViewController?
        init(_ vc: UIViewController) { self.vc = vc }
    }

    @objc static func registerSceneVC(_ vc: UIViewController, dataUUID: String) {
        liveSceneVCs[dataUUID] = WeakSceneVC(vc)
    }

    @available(iOS 16.0, *)
    static func sceneVC(dataUUID: String) -> AppSceneViewController? {
        liveSceneVCs[dataUUID]?.vc as? AppSceneViewController
    }

    @objc static func stashForNativeAdoption(_ vc: UIViewController, dataUUID: String) {
        pendingNativeAdoption[dataUUID] = vc
    }

    @available(iOS 16.0, *)
    static func takeNativeAdoption(dataUUID: String) -> AppSceneViewController? {
        pendingNativeAdoption.removeValue(forKey: dataUUID) as? AppSceneViewController
    }

    @objc static func stashForVirtualAdoption(_ vc: UIViewController, dataUUID: String) {
        pendingVirtualAdoption[dataUUID] = vc
    }

    @objc static func takeVirtualAdoption(dataUUID: String) -> UIViewController? {
        pendingVirtualAdoption.removeValue(forKey: dataUUID)
    }

    /// Open the native system window for a guest whose VC was stashed
    /// for adoption (virtual → native).
    @objc static func openNativeWindow(displayName: String, bundleId: String, dataUUID: String) {
        if #available(iOS 16.1, *) {
            MultitaskWindowManager.openAppWindow(displayName: displayName, dataUUID: dataUUID, bundleId: bundleId, pidCallback: nil)
        }
    }

    /// Native → virtual: create the decorated window, which adopts the
    /// stashed VC in its initializer. Returns false if no host window.
    /// `excludingScene` is the guest's native scene being left.
    @discardableResult
    static func openVirtualWindow(displayName: String, bundleId: String, dataUUID: String, excludingScene: UIWindowScene?) -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0 != excludingScene && $0.session.role == .windowApplication }
        let hostScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let rootVC = hostScene?.keyWindow?.rootViewController else { return false }
        guard #available(iOS 16.0, *) else { return false }
        guard let decorated = DecoratedAppSceneViewController(windowName: displayName, bundleId: bundleId, dataUUID: dataUUID, rootVC: rootVC) else { return false }
        // Delegate can be nilled by the window move; re-wire explicitly.
        decorated.appSceneVC.delegate = decorated
        decorated.view.autoresizingMask = [.flexibleTopMargin, .flexibleLeftMargin, .flexibleRightMargin, .flexibleBottomMargin]
        decorated.view.center = rootVC.view.center
        return true
    }
}
