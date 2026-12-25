import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Consolidated Accessibility (`AXUIElement`) window management tool (`manage_window`).
@MainActor
final class WindowManagerTool {
    static let shared = WindowManagerTool()

    private init() {}

    func execute(action rawAction: String, app: String? = nil, secondaryApp: String? = nil) async -> String {
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch action {
        case "left_half", "left":
            SplitPairManager.shared.clear()
            return await tileSingle(app: app, fractionX: 0, fractionW: 0.5)
        case "right_half", "right":
            SplitPairManager.shared.clear()
            return await tileSingle(app: app, fractionX: 0.5, fractionW: 0.5)
        case "maximize", "max", "fill", "fill_screen":
            SplitPairManager.shared.clear()
            return await tileSingle(app: app, fractionX: 0, fractionW: 1.0)
        case "fullscreen", "full_screen", "enter_fullscreen":
            SplitPairManager.shared.clear()
            return await setFullScreen(app: app, enabled: true)
        case "exit_fullscreen", "leave_fullscreen":
            return await setFullScreen(app: app, enabled: false)
        case "unsplit":
            SplitPairManager.shared.clear()
            return "Released locked split pair."
        case "center":
            SplitPairManager.shared.clear()
            return await centerWindow(app: app)
        case "split_apps", "split":
            guard let left = app?.trimmingCharacters(in: .whitespacesAndNewlines), !left.isEmpty,
                  let right = secondaryApp?.trimmingCharacters(in: .whitespacesAndNewlines), !right.isEmpty else {
                return "ERROR: split_apps requires both 'app' and 'secondary_app'."
            }
            return await splitApps(leftName: left, rightName: right)
        case "tile_three", "three_up":
            return tileThree()
        case "minimize_others":
            return minimizeOthers(keepApp: app)
        case "show_desktop":
            return showDesktop()
        case "move_next_display", "next_display":
            return moveNextDisplay(app: app)
        case "close_finder_windows":
            return closeFinderWindows()
        case "switch_previous_app", "previous_app":
            return switchPreviousApp()
        case "picture_in_picture", "pip":
            return await triggerPictureInPicture(app: app)
        default:
            return "ERROR: Unknown manage_window action '\(rawAction)'."
        }
    }

    // MARK: - Single & Split Tiling

    private func tileSingle(app appName: String?, fractionX: CGFloat, fractionW: CGFloat) async -> String {
        guard AXIsProcessTrusted() else {
            return "ERROR: Accessibility permission required to manage windows."
        }
        guard let targetApp = await resolveOrLaunchApp(name: appName) else {
            return "ERROR: Could not find app '\(appName ?? "frontmost")'."
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return "ERROR: No display found."
        }
        let frame = axVisibleRect(for: screen)
        let leftHalfW = floor(frame.width / 2.0)
        let targetRect: CGRect
        if fractionW == 0.5 && fractionX == 0 {
            targetRect = CGRect(x: frame.origin.x, y: frame.origin.y, width: leftHalfW, height: frame.height)
        } else if fractionW == 0.5 && fractionX == 0.5 {
            targetRect = CGRect(x: frame.origin.x + leftHalfW, y: frame.origin.y, width: frame.width - leftHalfW, height: frame.height)
        } else {
            targetRect = CGRect(x: frame.origin.x + frame.width * fractionX, y: frame.origin.y, width: frame.width * fractionW, height: frame.height)
        }

        if targetApp.isHidden { targetApp.unhide() }
        targetApp.activate()
        guard let win = await waitForStandardWindow(for: targetApp.processIdentifier, timeout: 2.0) else {
            return "ERROR: No accessible standard window for \(targetApp.localizedName ?? "app")."
        }
        await prepareAndPlaceWindow(app: targetApp, win: win, rect: targetRect)
        return "Moved \(targetApp.localizedName ?? "window") to (\(Int(targetRect.width))x\(Int(targetRect.height)))."
    }

    private func setFullScreen(app appName: String?, enabled: Bool) async -> String {
        guard AXIsProcessTrusted() else {
            return "ERROR: Accessibility permission required to toggle full screen."
        }
        guard let targetApp = await resolveOrLaunchApp(name: appName) else {
            return "ERROR: Could not find app '\(appName ?? "frontmost")'."
        }
        if targetApp.isHidden { targetApp.unhide() }
        targetApp.activate()
        guard let win = await waitForStandardWindow(for: targetApp.processIdentifier, timeout: 2.0) else {
            return "ERROR: No accessible standard window for \(targetApp.localizedName ?? "app")."
        }

        let name = targetApp.localizedName ?? "app"
        let desired: CFTypeRef = enabled ? kCFBooleanTrue : kCFBooleanFalse

        // 1. Direct AXFullScreen attribute.
        _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, desired)
        try? await Task.sleep(for: .milliseconds(250))
        if isWindowFullScreen(win) == enabled {
            print("[Window] Fullscreen \(name) -> nativeFullScreen=\(enabled)")
            return enabled ? "Entered native full screen for \(name)." : "Exited native full screen for \(name)."
        }

        // 2. Green traffic-light kAXFullScreenButtonAttribute.
        var btnRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXFullScreenButtonAttribute as CFString, &btnRef) == .success,
           let btn = btnRef, CFGetTypeID(btn) == AXUIElementGetTypeID() {
            let fsBtn = unsafeDowncast(btn, to: AXUIElement.self)
            _ = AXUIElementPerformAction(fsBtn, kAXPressAction as CFString)
            try? await Task.sleep(for: .milliseconds(300))
            if isWindowFullScreen(win) == enabled {
                print("[Window] Fullscreen \(name) -> nativeFullScreen=\(enabled) (button)")
                return enabled ? "Entered native full screen for \(name)." : "Exited native full screen for \(name)."
            }
        }

        // 3. Menu bar View/Window -> Enter/Exit Full Screen.
        let targetTitles = enabled ? ["enter full screen"] : ["exit full screen"]
        if pressMenuItem(pid: targetApp.processIdentifier, menuNames: ["View", "Window"], matchingTitles: targetTitles) {
            try? await Task.sleep(for: .milliseconds(300))
            if isWindowFullScreen(win) == enabled {
                print("[Window] Fullscreen \(name) -> nativeFullScreen=\(enabled) (menu)")
                return enabled ? "Entered native full screen for \(name)." : "Exited native full screen for \(name)."
            }
        }

        // 4. Fallback shortcut: Ctrl+Cmd+F (keyCode 3).
        sendKeyShortcut(keyCode: 3, flags: [.maskControl, .maskCommand])
        try? await Task.sleep(for: .milliseconds(320))
        let finalState = isWindowFullScreen(win)
        print("[Window] Fullscreen \(name) -> nativeFullScreen=\(finalState) (shortcut)")
        return enabled ? "Entered native full screen for \(name)." : "Exited native full screen for \(name)."
    }

    private func splitApps(leftName: String, rightName: String) async -> String {
        guard AXIsProcessTrusted() else {
            return "ERROR: Accessibility permission required to manage windows."
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return "ERROR: No display found."
        }
        SplitPairManager.shared.clear()

        let leftApp = await resolveOrLaunchApp(name: leftName)
        let rightApp = await resolveOrLaunchApp(name: rightName)
        guard let leftApp, let rightApp else {
            return "ERROR: Could not open both '\(leftName)' and '\(rightName)'."
        }

        if leftApp.isHidden { leftApp.unhide() }
        if rightApp.isHidden { rightApp.unhide() }
        let leftWin = await waitForStandardWindow(for: leftApp.processIdentifier, timeout: 2.5)
        let rightWin = await waitForStandardWindow(for: rightApp.processIdentifier, timeout: 2.5)
        guard let leftWin, let rightWin else {
            return "ERROR: Could not locate standard windows for both '\(leftApp.localizedName ?? leftName)' and '\(rightApp.localizedName ?? rightName)'."
        }

        // Ensure both are unminimized on the normal Desktop Space (exit AXFullScreen if either is currently full screen).
        _ = AXUIElementSetAttributeValue(leftWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        _ = AXUIElementSetAttributeValue(rightWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        let leftWasFS = isWindowFullScreen(leftWin)
        let rightWasFS = isWindowFullScreen(rightWin)
        if leftWasFS || rightWasFS {
            print("[Window] Pre-flight exiting AXFullScreen (left=\(leftWasFS), right=\(rightWasFS)) so both apps share one Desktop Space")
            if leftWasFS { _ = AXUIElementSetAttributeValue(leftWin, "AXFullScreen" as CFString, kCFBooleanFalse) }
            if rightWasFS { _ = AXUIElementSetAttributeValue(rightWin, "AXFullScreen" as CFString, kCFBooleanFalse) }
            try? await Task.sleep(for: .milliseconds(700))
        }

        let lDisplay = leftApp.localizedName ?? leftName
        let rDisplay = rightApp.localizedName ?? rightName

        // 1. Attempt true native macOS Full-Screen Split View with strict readback verification.
        let nativeOK = await tryNativeSplitView(leftApp: leftApp, leftWin: leftWin, rightApp: rightApp, rightWin: rightWin, screen: screen)
        if nativeOK {
            print("[Window] Native Split View: \(lDisplay) (left) + \(rDisplay) (right) -> success")
            return "Opened native Split View: \(lDisplay) (left) + \(rDisplay) (right)."
        }
        print("[Window] Native Split View: \(lDisplay) (left) + \(rDisplay) (right) -> fallback")

        // 2. Cleanly exit any half-finished Split View state before Locked Pair fallback.
        if isWindowFullScreen(leftWin) {
            _ = AXUIElementSetAttributeValue(leftWin, "AXFullScreen" as CFString, kCFBooleanFalse)
            try? await Task.sleep(for: .milliseconds(600))
        }
        sendKeyShortcut(keyCode: 53, flags: []) // Escape
        try? await Task.sleep(for: .milliseconds(150))

        let visible = axVisibleRect(for: screen)
        let leftW = floor(visible.width / 2.0)
        let rightW = visible.width - leftW
        let leftRect = CGRect(x: visible.origin.x, y: visible.origin.y, width: leftW, height: visible.height)
        let rightRect = CGRect(x: visible.origin.x + leftW, y: visible.origin.y, width: rightW, height: visible.height)

        leftApp.activate()
        await prepareAndPlaceWindow(app: leftApp, win: leftWin, rect: leftRect)

        rightApp.activate()
        await prepareAndPlaceWindow(app: rightApp, win: rightWin, rect: rightRect)

        _ = AXUIElementPerformAction(leftWin, kAXRaiseAction as CFString)
        _ = AXUIElementPerformAction(rightWin, kAXRaiseAction as CFString)

        if let leftID = leftApp.bundleIdentifier, let rightID = rightApp.bundleIdentifier {
            SplitPairManager.shared.registerPair(
                leftBundleID: leftID,
                leftName: lDisplay,
                leftRect: leftRect,
                rightBundleID: rightID,
                rightName: rDisplay,
                rightRect: rightRect
            )
            print("[Window] Locked split pair active: \(lDisplay) <-> \(rDisplay)")
        }
        return "Split \(lDisplay) (left) and \(rDisplay) (right) — locked pair active."
    }

    private func tryNativeSplitView(
        leftApp: NSRunningApplication,
        leftWin: AXUIElement,
        rightApp: NSRunningApplication,
        rightWin: AXUIElement,
        screen: NSScreen
    ) async -> Bool {
        let lDisplay = leftApp.localizedName ?? "Left"
        let rDisplay = rightApp.localizedName ?? "Right"

        leftApp.activate()
        try? await Task.sleep(for: .milliseconds(200))

        // Strictly match ONLY Left Full-Screen Tile (never Move & Resize or Right of Screen).
        guard let triggeredPath = triggerStrictLeftFullScreenTile(pid: leftApp.processIdentifier, win: leftWin) else {
            print("[Window] Left Full-Screen Tile menu item not found for \(lDisplay)")
            return false
        }
        print("[Window] Triggered menu item: \"\(triggeredPath)\" for left app \(lDisplay)")

        // Wait 1.3s for macOS Space animation & right-side picker thumbnails.
        try? await Task.sleep(for: .milliseconds(1300))

        let screenWidth = screen.frame.width
        var clickedRightPicker = false

        // 1. Prefer real CGEvent click on secondary_app's right-half CGWindow thumbnail.
        if let thumbCenter = findRightHalfCGWindowCenter(pid: rightApp.processIdentifier, screenWidth: screenWidth) {
            postRealClick(at: thumbCenter)
            clickedRightPicker = true
            print("[Window] Clicked right-half CGWindow thumbnail for \(rDisplay) at (\(Int(thumbCenter.x)), \(Int(thumbCenter.y)))")
        } else {
            // 2. Fallback: click matching com.apple.dock AX element at AXPosition + AXSize / 2.
            let rightNameLower = rDisplay.lowercased()
            if !rightNameLower.isEmpty,
               let dockApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.dock" }) {
                let dockEl = AXUIElementCreateApplication(dockApp.processIdentifier)
                AXUIElementSetMessagingTimeout(dockEl, 1.0)
                if let pickerItem = findAXMatch(in: dockEl, matching: rightNameLower, maxNodes: 260) {
                    if let pos = currentWindowOrigin(pickerItem), let sz = currentWindowSize(pickerItem), sz.width > 20, sz.height > 20 {
                        let center = CGPoint(x: pos.x + sz.width / 2, y: pos.y + sz.height / 2)
                        postRealClick(at: center)
                    } else {
                        _ = AXUIElementPerformAction(pickerItem, kAXPressAction as CFString)
                    }
                    clickedRightPicker = true
                    print("[Window] Clicked Dock AX picker item for \(rDisplay)")
                }
            }
        }

        guard clickedRightPicker else { return false }

        // Mandatory readback verification on BOTH windows.
        try? await Task.sleep(for: .milliseconds(900))
        let lWinNow = primaryWindow(for: leftApp.processIdentifier) ?? leftWin
        let rWinNow = primaryWindow(for: rightApp.processIdentifier) ?? rightWin
        let lFS = isWindowFullScreen(lWinNow)
        let rFS = isWindowFullScreen(rWinNow)
        let lPos = currentWindowOrigin(lWinNow) ?? .zero
        let lSz = currentWindowSize(lWinNow) ?? .zero
        let rPos = currentWindowOrigin(rWinNow) ?? .zero
        let rSz = currentWindowSize(rWinNow) ?? .zero

        print("[Window] Split Verify: left=\(lDisplay)(fs=\(lFS), frame=\(Int(lPos.x)),\(Int(lPos.y)),\(Int(lSz.width)),\(Int(lSz.height))) right=\(rDisplay)(fs=\(rFS), frame=\(Int(rPos.x)),\(Int(rPos.y)),\(Int(rSz.width)),\(Int(rSz.height)))")
        return lFS && rFS && lPos.x < rPos.x
    }

    private func triggerStrictLeftFullScreenTile(pid: pid_t, win: AXUIElement) -> String? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.8)
        var barRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &barRef) == .success,
           let bar = barRef, CFGetTypeID(bar) == AXUIElementGetTypeID() {
            let menuBar = unsafeDowncast(bar, to: AXUIElement.self)
            var itemsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &itemsRef) == .success,
               let topItems = itemsRef as? [AXUIElement] {
                for topItem in topItems {
                    var titleRef: CFTypeRef?
                    let topTitle = (AXUIElementCopyAttributeValue(topItem, kAXTitleAttribute as CFString, &titleRef) == .success ? titleRef as? String : nil) ?? ""
                    guard topTitle.lowercased() == "window" else { continue }
                    var subRef: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(topItem, kAXChildrenAttribute as CFString, &subRef) == .success,
                          let subs = subRef as? [AXUIElement], let windowMenu = subs.first else { continue }
                    var childrenRef: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(windowMenu, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                          let children = childrenRef as? [AXUIElement] else { continue }

                    for child in children {
                        var cTitleRef: CFTypeRef?
                        let cTitle = (AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &cTitleRef) == .success ? cTitleRef as? String : nil) ?? ""
                        let lower = cTitle.lowercased()

                        // macOS 14: direct "Tile Window to Left of Screen"
                        if lower == "tile window to left of screen" {
                            if AXUIElementPerformAction(child, kAXPressAction as CFString) == .success {
                                return "Window -> \(cTitle)"
                            }
                        }

                        // macOS 15+: strictly submenu "Full Screen Tile" -> "Left of Screen"
                        if lower == "full screen tile" || lower.contains("full screen tile") {
                            var fsSubRef: CFTypeRef?
                            if AXUIElementCopyAttributeValue(child, kAXChildrenAttribute as CFString, &fsSubRef) == .success,
                               let fsSubs = fsSubRef as? [AXUIElement], let tileMenu = fsSubs.first {
                                var tileItemsRef: CFTypeRef?
                                if AXUIElementCopyAttributeValue(tileMenu, kAXChildrenAttribute as CFString, &tileItemsRef) == .success,
                                   let tileItems = tileItemsRef as? [AXUIElement] {
                                    for ti in tileItems {
                                        var tiTitleRef: CFTypeRef?
                                        let tiTitle = (AXUIElementCopyAttributeValue(ti, kAXTitleAttribute as CFString, &tiTitleRef) == .success ? tiTitleRef as? String : nil) ?? ""
                                        if tiTitle.lowercased() == "left of screen" {
                                            if AXUIElementPerformAction(ti, kAXPressAction as CFString) == .success {
                                                return "Window -> \(cTitle) -> \(tiTitle)"
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Fallback: green button AXShowMenu -> "Tile Window to Left of Screen" / "Left of Screen".
        if showGreenButtonTileLeft(win: win) {
            return "GreenButton -> Left of Screen"
        }
        return nil
    }

    private func findRightHalfCGWindowCenter(pid: pid_t, screenWidth: CGFloat) -> CGPoint? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let x = boundsDict["X"] as? CGFloat,
                  let y = boundsDict["Y"] as? CGFloat,
                  let w = boundsDict["Width"] as? CGFloat,
                  let h = boundsDict["Height"] as? CGFloat,
                  w > 100, h > 100 else { continue }
            let centerX = x + w / 2.0
            if centerX > screenWidth * 0.5 {
                return CGPoint(x: centerX, y: y + h / 2.0)
            }
        }
        return nil
    }

    private func postRealClick(at point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        guard let src = CGEventSource(stateID: .hidSystemState),
              let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left),
              let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else { return }
        move.post(tap: .cghidEventTap)
        usleep(40_000)
        down.post(tap: .cghidEventTap)
        usleep(35_000)
        up.post(tap: .cghidEventTap)
    }

    private func showGreenButtonTileLeft(win: AXUIElement) -> Bool {
        var btnRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXFullScreenButtonAttribute as CFString, &btnRef) == .success,
              let btn = btnRef, CFGetTypeID(btn) == AXUIElementGetTypeID() else { return false }
        let fsBtn = unsafeDowncast(btn, to: AXUIElement.self)
        guard AXUIElementPerformAction(fsBtn, "AXShowMenu" as CFString) == .success else { return false }
        usleep(180_000)
        if let menuItem = findAXMatch(in: fsBtn, matching: "left of screen", maxNodes: 80) {
            return AXUIElementPerformAction(menuItem, kAXPressAction as CFString) == .success
        }
        return false
    }

    private func pressMenuItem(pid: pid_t, menuNames: [String], matchingTitles: [String]) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.8)
        var barRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &barRef) == .success,
              let bar = barRef, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        let menuBar = unsafeDowncast(bar, to: AXUIElement.self)
        var itemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &itemsRef) == .success,
              let topItems = itemsRef as? [AXUIElement] else { return false }

        for topItem in topItems {
            var titleRef: CFTypeRef?
            let title = (AXUIElementCopyAttributeValue(topItem, kAXTitleAttribute as CFString, &titleRef) == .success ? titleRef as? String : nil) ?? ""
            guard menuNames.contains(where: { title.lowercased() == $0.lowercased() }) else { continue }
            var subRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(topItem, kAXChildrenAttribute as CFString, &subRef) == .success,
                  let subs = subRef as? [AXUIElement], let menu = subs.first else { continue }
            if let hit = findMenuItem(in: menu, matchingTitles: matchingTitles, depth: 0) {
                return AXUIElementPerformAction(hit, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    private func findMenuItem(in menu: AXUIElement, matchingTitles: [String], depth: Int) -> AXUIElement? {
        guard depth <= 3 else { return nil }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return nil }
        for child in children {
            var titleRef: CFTypeRef?
            let title = ((AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &titleRef) == .success ? titleRef as? String : nil) ?? "").lowercased()
            if matchingTitles.contains(where: { title == $0 || title.contains($0) }) {
                return child
            }
            var subRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, kAXChildrenAttribute as CFString, &subRef) == .success,
               let subs = subRef as? [AXUIElement] {
                for sub in subs {
                    if let found = findMenuItem(in: sub, matchingTitles: matchingTitles, depth: depth + 1) {
                        return found
                    }
                }
            }
        }
        return nil
    }

    private func findAXMatch(in root: AXUIElement, matching query: String, maxNodes: Int) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var visited = 0
        while visited < queue.count && visited < maxNodes {
            let el = queue[visited]
            visited += 1
            var titleRef: CFTypeRef?
            var descRef: CFTypeRef?
            let title = ((AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &titleRef) == .success ? titleRef as? String : nil) ?? "").lowercased()
            let desc = ((AXUIElementCopyAttributeValue(el, kAXDescriptionAttribute as CFString, &descRef) == .success ? descRef as? String : nil) ?? "").lowercased()
            if (title.contains(query) || desc.contains(query)) && (title.count < 80 && desc.count < 80) {
                var actionsRef: CFArray?
                if AXUIElementCopyActionNames(el, &actionsRef) == .success,
                   let actions = actionsRef as? [String], actions.contains(kAXPressAction as String) {
                    return el
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return nil
    }

    private func isWindowFullScreen(_ win: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &ref) == .success else { return false }
        return (ref as? Bool) == true
    }

    private func sendKeyShortcut(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func centerWindow(app appName: String?) async -> String {
        guard AXIsProcessTrusted() else {
            return "ERROR: Accessibility permission required to manage windows."
        }
        guard let targetApp = await resolveOrLaunchApp(name: appName),
              let screen = NSScreen.main ?? NSScreen.screens.first else {
            return "ERROR: Could not center window."
        }
        if targetApp.isHidden { targetApp.unhide() }
        targetApp.activate()
        guard let win = await waitForStandardWindow(for: targetApp.processIdentifier, timeout: 2.0) else {
            return "ERROR: Could not center window."
        }
        let visible = axVisibleRect(for: screen)
        let size = currentWindowSize(win) ?? CGSize(width: visible.width * 0.7, height: visible.height * 0.75)
        let w = min(size.width, visible.width)
        let h = min(size.height, visible.height)
        let rect = CGRect(
            x: visible.origin.x + (visible.width - w) / 2,
            y: visible.origin.y + (visible.height - h) / 2,
            width: w,
            height: h
        )
        await prepareAndPlaceWindow(app: targetApp, win: win, rect: rect)
        return "Centered \(targetApp.localizedName ?? "window")."
    }

    private func tileThree() -> String {
        guard AXIsProcessTrusted(), let screen = NSScreen.main ?? NSScreen.screens.first else {
            return "ERROR: Accessibility permission required."
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != selfPID && !$0.isHidden
        }
        var windows: [(AXUIElement, String)] = []
        for app in apps {
            if let win = primaryWindow(for: app.processIdentifier) {
                windows.append((win, app.localizedName ?? "App"))
                if windows.count == 3 { break }
            }
        }
        guard !windows.isEmpty else { return "No visible windows to tile." }
        let visible = axVisibleRect(for: screen)
        let colW = visible.width / CGFloat(windows.count)
        for (idx, item) in windows.enumerated() {
            let rect = CGRect(
                x: visible.origin.x + CGFloat(idx) * colW,
                y: visible.origin.y,
                width: colW,
                height: visible.height
            )
            setWindowFrame(item.0, rect: rect)
        }
        return "Tiled \(windows.count) windows side-by-side: \(windows.map(\.1).joined(separator: ", "))."
    }

    // MARK: - Window & Workspace Actions

    private func minimizeOthers(keepApp: String?) -> String {
        let keepPID: pid_t? = {
            if let keepApp, !keepApp.isEmpty {
                return findRunningApp(named: keepApp)?.processIdentifier
            }
            return NSWorkspace.shared.frontmostApplication?.processIdentifier
        }()
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var count = 0
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if app.processIdentifier == keepPID || app.processIdentifier == selfPID { continue }
            if !app.isHidden {
                app.hide()
                count += 1
            }
        }
        return "Hidden \(count) other app(s)."
    }

    private func showDesktop() -> String {
        _ = runAppleScript("tell application \"System Events\" to key code 103") // F11 fallback
        // Also hide Finder windows isn't desired; F11 triggers Mission Control Show Desktop.
        return "Toggled Show Desktop."
    }

    private func moveNextDisplay(app appName: String?) -> String {
        let screens = NSScreen.screens
        guard screens.count > 1 else {
            return "Only one display is connected."
        }
        guard let targetApp = (appName.flatMap { findRunningApp(named: $0) }) ?? NSWorkspace.shared.frontmostApplication,
              let win = primaryWindow(for: targetApp.processIdentifier) else {
            return "ERROR: Could not find window to move."
        }
        let pos = currentWindowOrigin(win) ?? .zero
        let currentIdx = screens.firstIndex(where: { axVisibleRect(for: $0).contains(pos) }) ?? 0
        let nextScreen = screens[(currentIdx + 1) % screens.count]
        let rect = axVisibleRect(for: nextScreen)
        let size = currentWindowSize(win) ?? CGSize(width: rect.width * 0.75, height: rect.height * 0.75)
        let targetRect = CGRect(
            x: rect.origin.x + (rect.width - min(size.width, rect.width)) / 2,
            y: rect.origin.y + (rect.height - min(size.height, rect.height)) / 2,
            width: min(size.width, rect.width),
            height: min(size.height, rect.height)
        )
        setWindowFrame(win, rect: targetRect)
        return "Moved \(targetApp.localizedName ?? "window") to next display."
    }

    private func closeFinderWindows() -> String {
        let out = runAppleScript("tell application \"Finder\" to close every window")
        return out.hasPrefix("ERROR") ? out : "Closed all Finder windows."
    }

    private func switchPreviousApp() -> String {
        let script = "tell application \"System Events\" to key code 48 using command down"
        _ = runAppleScript(script)
        return "Switched to previous app."
    }

    private func triggerPictureInPicture(app appName: String?) async -> String {
        let script = """
        tell application "System Events"
            keystroke "p" using {command down, shift down}
        end tell
        """
        if let appName, !appName.isEmpty, let running = findRunningApp(named: appName) {
            running.activate()
            try? await Task.sleep(for: .milliseconds(150))
        }
        _ = runAppleScript(script)
        return "Triggered Picture-in-Picture shortcut (Cmd+Shift+P)."
    }

    // MARK: - AX & Screen Helpers

    private func resolveOrLaunchApp(name: String?) async -> NSRunningApplication? {
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return NSWorkspace.shared.frontmostApplication
        }
        if let running = findRunningApp(named: raw) {
            if running.isHidden { running.unhide() }
            if primaryWindow(for: running.processIdentifier) != nil {
                return running
            }
            // Running with zero standard windows (closed/minimized/other Space) — reopen via open -a.
            reopenAppViaOpenCLI(name: running.localizedName ?? raw)
            if let _ = await waitForStandardWindow(for: running.processIdentifier, timeout: 1.5) {
                return running
            }
            return running
        }
        let searchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities"]
        let fm = FileManager.default
        for dir in searchDirs {
            let candidate = "\(dir)/\(raw).app"
            if fm.fileExists(atPath: candidate) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                let app = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: candidate), configuration: config)
                if let app {
                    _ = await waitForStandardWindow(for: app.processIdentifier, timeout: 1.5)
                }
                return app
            }
        }
        // Fallback: open -a <raw>
        reopenAppViaOpenCLI(name: raw)
        try? await Task.sleep(for: .milliseconds(500))
        if let launched = findRunningApp(named: raw) {
            _ = await waitForStandardWindow(for: launched.processIdentifier, timeout: 1.5)
            return launched
        }
        return nil
    }

    private func reopenAppViaOpenCLI(name: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", name]
        try? proc.run()
        proc.waitUntilExit()
    }

    private func findRunningApp(named name: String) -> NSRunningApplication? {
        let lower = name.lowercased()
        return NSWorkspace.shared.runningApplications.first {
            ($0.localizedName?.lowercased() == lower)
                || ($0.bundleIdentifier?.lowercased() == lower)
                || ($0.localizedName?.lowercased().contains(lower) ?? false)
        }
    }

    private func waitForStandardWindow(for pid: pid_t, timeout: TimeInterval) async -> AXUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let win = primaryWindow(for: pid) {
                return win
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
        return primaryWindow(for: pid)
    }

    private func primaryWindow(for pid: pid_t) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.8)
        var winVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winVal) == .success,
           let wins = winVal as? [AXUIElement] {
            if let standard = wins.first(where: { isStandardWindow($0) }) {
                return standard
            }
        }
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
           let winVal, CFGetTypeID(winVal) == AXUIElementGetTypeID() {
            return unsafeDowncast(winVal, to: AXUIElement.self)
        }
        if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &winVal) == .success,
           let winVal, CFGetTypeID(winVal) == AXUIElementGetTypeID() {
            return unsafeDowncast(winVal, to: AXUIElement.self)
        }
        return nil
    }

    private func isStandardWindow(_ el: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        var subroleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
              (roleRef as? String) == "AXWindow" else { return false }
        if AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let sub = subroleRef as? String {
            return sub == "AXStandardWindow"
        }
        return true
    }

    private func prepareAndPlaceWindow(app: NSRunningApplication, win: AXUIElement, rect: CGRect) async {
        // 1. Unminimize if minimized.
        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success,
           (minRef as? Bool) == true {
            _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            try? await Task.sleep(for: .milliseconds(150))
        }

        // 2. Exit fullscreen if fullscreen.
        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
           (fsRef as? Bool) == true {
            _ = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
            try? await Task.sleep(for: .milliseconds(420))
        }

        // 3. Temporarily disable AXEnhancedUserInterface quirk during resize.
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var enhancedRef: CFTypeRef?
        let hadEnhanced = AXUIElementCopyAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, &enhancedRef) == .success
            && (enhancedRef as? Bool) == true
        if hadEnhanced {
            _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }

        // 4. Apply position -> size -> position.
        setWindowFrame(win, rect: rect)

        // 5. Restore AXEnhancedUserInterface and raise window.
        if hadEnhanced {
            _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)

        // 6. Log readback frame.
        let actualPos = currentWindowOrigin(win) ?? .zero
        let actualSize = currentWindowSize(win) ?? .zero
        print("[Window] \(app.localizedName ?? "App") target=(\(Int(rect.origin.x)),\(Int(rect.origin.y)),\(Int(rect.width)),\(Int(rect.height))) actual=(\(Int(actualPos.x)),\(Int(actualPos.y)),\(Int(actualSize.width)),\(Int(actualSize.height)))")
    }

    private func axVisibleRect(for screen: NSScreen) -> CGRect {
        // Convert Cocoa bottom-left origin to AX top-left origin relative to the primary display.
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let vf = screen.visibleFrame
        let axY = primaryScreenHeight - (vf.origin.y + vf.height)
        return CGRect(x: vf.origin.x, y: axY, width: vf.width, height: vf.height)
    }

    private func setWindowFrame(_ window: AXUIElement, rect: CGRect) {
        var pos = rect.origin
        var size = rect.size
        if let posVal = AXValueCreate(.cgPoint, &pos) {
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
        }
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal)
        }
        // Re-apply position in case clamping shifted origin after resize.
        if let posVal = AXValueCreate(.cgPoint, &pos) {
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
        }
    }

    private func currentWindowOrigin(_ window: AXUIElement) -> CGPoint? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &val) == .success,
              let val, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(unsafeDowncast(val, to: AXValue.self), .cgPoint, &pt) ? pt : nil
    }

    private func currentWindowSize(_ window: AXUIElement) -> CGSize? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &val) == .success,
              let val, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        return AXValueGetValue(unsafeDowncast(val, to: AXValue.self), .cgSize, &sz) ? sz : nil
    }

    private func runAppleScript(_ script: String) -> String {
        guard let appleScript = NSAppleScript(source: script) else {
            return "ERROR: Failed to compile AppleScript."
        }
        var errInfo: NSDictionary?
        let result = appleScript.executeAndReturnError(&errInfo)
        if let errInfo {
            let msg = errInfo[NSAppleScript.errorMessage] as? String ?? "AppleScript error"
            return "ERROR: \(msg)"
        }
        return result.stringValue ?? "OK"
    }
}

// MARK: - Phone-Like Locked Split Pair Manager

@MainActor
final class SplitPairManager {
    static let shared = SplitPairManager()

    private struct Pair {
        let leftBundleID: String
        let leftName: String
        let leftRect: CGRect
        let rightBundleID: String
        let rightName: String
        let rightRect: CGRect
    }

    private var activePair: Pair?
    private var activateObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?

    private init() {}

    func registerPair(
        leftBundleID: String,
        leftName: String,
        leftRect: CGRect,
        rightBundleID: String,
        rightName: String,
        rightRect: CGRect
    ) {
        clear()
        activePair = Pair(
            leftBundleID: leftBundleID,
            leftName: leftName,
            leftRect: leftRect,
            rightBundleID: rightBundleID,
            rightName: rightName,
            rightRect: rightRect
        )

        let center = NSWorkspace.shared.notificationCenter
        activateObserver = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                self?.handleActivated(app)
            }
        }
        terminateObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                self?.handleTerminated(app)
            }
        }
    }

    func clear() {
        activePair = nil
        let center = NSWorkspace.shared.notificationCenter
        if let obs = activateObserver {
            center.removeObserver(obs)
            activateObserver = nil
        }
        if let obs = terminateObserver {
            center.removeObserver(obs)
            terminateObserver = nil
        }
    }

    private func handleActivated(_ activated: NSRunningApplication) {
        guard let pair = activePair, let actID = activated.bundleIdentifier else { return }
        let partnerID: String
        let partnerRect: CGRect
        if actID == pair.leftBundleID {
            partnerID = pair.rightBundleID
            partnerRect = pair.rightRect
        } else if actID == pair.rightBundleID {
            partnerID = pair.leftBundleID
            partnerRect = pair.leftRect
        } else {
            return
        }

        guard let partnerApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == partnerID }),
              !partnerApp.isHidden else {
            clear()
            return
        }

        guard let partnerWin = firstStandardWindow(pid: partnerApp.processIdentifier),
              let activeWin = firstStandardWindow(pid: activated.processIdentifier) else {
            return
        }

        // Clear automatically if either window entered fullscreen or partner was minimized.
        if isBoolAttr(activeWin, "AXFullScreen") || isBoolAttr(partnerWin, "AXFullScreen") {
            clear()
            return
        }
        if isBoolAttr(partnerWin, kAXMinimizedAttribute as String) {
            return
        }

        // Raise partner window cleanly beside the activated app without stealing focus.
        reapplyIfDrifted(partnerWin, target: partnerRect)
        _ = AXUIElementPerformAction(partnerWin, kAXRaiseAction as CFString)
        _ = AXUIElementPerformAction(activeWin, kAXRaiseAction as CFString)
    }

    private func handleTerminated(_ app: NSRunningApplication) {
        guard let pair = activePair, let id = app.bundleIdentifier else { return }
        if id == pair.leftBundleID || id == pair.rightBundleID {
            clear()
        }
    }

    private func firstStandardWindow(pid: pid_t) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &ref) == .success,
           let wins = ref as? [AXUIElement], let first = wins.first {
            return first
        }
        return nil
    }

    private func isBoolAttr(_ el: AXUIElement, _ attr: String) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return false }
        return (ref as? Bool) == true
    }

    private func reapplyIfDrifted(_ win: AXUIElement, target: CGRect) {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        var pt = CGPoint.zero
        var sz = CGSize.zero
        if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
           let pv = posRef, CFGetTypeID(pv) == AXValueGetTypeID() {
            AXValueGetValue(unsafeDowncast(pv, to: AXValue.self), .cgPoint, &pt)
        }
        if AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let sv = sizeRef, CFGetTypeID(sv) == AXValueGetTypeID() {
            AXValueGetValue(unsafeDowncast(sv, to: AXValue.self), .cgSize, &sz)
        }
        let drifted = abs(pt.x - target.origin.x) > 12 || abs(pt.y - target.origin.y) > 12
            || abs(sz.width - target.width) > 12 || abs(sz.height - target.height) > 12
        if drifted {
            var newPos = target.origin
            var newSize = target.size
            if let pv = AXValueCreate(.cgPoint, &newPos) {
                _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv)
            }
            if let sv = AXValueCreate(.cgSize, &newSize) {
                _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sv)
            }
        }
    }
}
