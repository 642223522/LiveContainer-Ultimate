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

    // MARK: Custom v14 window-mode switching (virtual ⇄ native)
    //
    // v13 tried LIVE migration (reparenting the same AppSceneVC /
    // _UISceneHostingController across UIWindowScenes). Device verdict
    // 2026-12-15: virtual→native flashed then black-screened, return
    // did nothing, ended white. The hosting controller's scene
    // presenter is bound to the host scene it was created in
    // (settings-diff registration, foreground/status-bar settings);
    // re-hosting it is not reliable on this base. v14 therefore
    // switches by RESTART: caller terminates the guest cleanly as a
    // manual close (no auto-restart), we wait for the old pid to die,
    // then relaunch the same guest/data in the target mode through
    // the proven fresh-launch paths. Menu labels say （重启应用）.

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

    /// Per-launch window-mode override consumed by AppSceneVC init, so
    /// a guest switched into native/virtual mode gets correct
    /// status-bar/scene settings even when the global LCMultitaskMode
    /// default is the other mode.
    private static let modeOverridePrefix = "LCWindowModeOverride."

    private static func setModeOverride(native: Bool, dataUUID: String) {
        LCUtils.appGroupUserDefault.set(native, forKey: modeOverridePrefix + dataUUID)
    }

    /// Virtual → native (restart): wait for old pid death, then open
    /// the native system window as a fresh guest launch.
    @objc static func switchGuestToNative(displayName: String, bundleId: String, dataUUID: String, pid: Int32, keepAlive: Bool) {
        Task {
            await waitForDeath(pid: pid)
            await MainActor.run {
                LCRunningGuestRegistry.shared.unregisterGuest(dataUUID: dataUUID)
                if keepAlive { setWindowKeepAlive(true, windowId: dataUUID) }
                setModeOverride(native: true, dataUUID: dataUUID)
                if #available(iOS 16.1, *) {
                    MultitaskWindowManager.openAppWindow(displayName: displayName, dataUUID: dataUUID, bundleId: bundleId, pidCallback: nil)
                    MultitaskDockManager.shared.addRunningApp(displayName, appUUID: dataUUID, view: nil)
                }
            }
        }
    }

    /// Native → virtual (restart): wait for old pid death, then create
    /// a fresh decorated window on a host scene (excluding the native
    /// scene being destroyed).
    static func switchGuestToVirtual(displayName: String, bundleId: String, dataUUID: String, pid: Int32, keepAlive: Bool, excludingScene: UIWindowScene?) {
        Task {
            await waitForDeath(pid: pid)
            await MainActor.run {
                LCRunningGuestRegistry.shared.unregisterGuest(dataUUID: dataUUID)
                if keepAlive { setWindowKeepAlive(true, windowId: dataUUID) }
                setModeOverride(native: false, dataUUID: dataUUID)
                let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .filter { $0 != excludingScene && $0.session.role == .windowApplication }
                let hostScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
                guard let rootVC = hostScene?.keyWindow?.rootViewController,
                      #available(iOS 16.0, *),
                      let decorated = DecoratedAppSceneViewController(windowName: displayName, bundleId: bundleId, dataUUID: dataUUID, rootVC: rootVC) else {
                    // No host scene to land in: fall back to native so
                    // the guest is not lost.
                    setModeOverride(native: true, dataUUID: dataUUID)
                    if #available(iOS 16.1, *) {
                        MultitaskWindowManager.openAppWindow(displayName: displayName, dataUUID: dataUUID, bundleId: bundleId, pidCallback: nil)
                        MultitaskDockManager.shared.addRunningApp(displayName, appUUID: dataUUID, view: nil)
                    }
                    return
                }
                decorated.view.autoresizingMask = [.flexibleTopMargin, .flexibleLeftMargin, .flexibleRightMargin, .flexibleBottomMargin]
                decorated.view.center = rootVC.view.center
            }
        }
    }

    private static func waitForDeath(pid: Int32) async {
        guard pid > 0 else { return }
        // terminate() sends SIGTERM then SIGKILL after 3s; allow margin.
        for _ in 0..<70 {
            if getpgid(pid) <= 0 { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
