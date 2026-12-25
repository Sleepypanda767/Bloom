import AppKit
import ApplicationServices
import CoreGraphics

@MainActor
final class HotkeyManager {
    private static let rightCommandKeyCode: UInt16 = 54
    private static let leftCommandKeyCode: UInt16 = 55
    private static let spaceKeyCode: UInt16 = 49
    private static let returnKeyCode: UInt16 = 36
    private static let escapeKeyCode: UInt16 = 53
    private static let doubleTapInterval: TimeInterval = 0.35
    private static let doubleEscapeInterval: TimeInterval = 0.40
    private static let takeoverDistanceThreshold: CGFloat = 80.0
    private static let takeoverGraceInterval: TimeInterval = 0.45
    private static let deviceRightCommandMask: UInt64 = 0x10

    private let onPushToTalkStart: () -> Void
    private let onPushToTalkEnd: () -> Void
    private let onPushToTalkCancel: () -> Void
    private let onToggleWake: () -> Void
    private let onEscape: () -> Void
    private let onConfirmReturn: () -> Void
    private let onConfirmCancel: () -> Void
    private let onHumanTakeover: () -> Void

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private var isRightCommandHeld = false
    private var sawDeviceRightCommandMask = false
    private var isCtrlSpaceHeld = false
    private var swallowNextSpaceKeyUp = false
    private var otherKeyPressedDuringPTT = false

    private var pendingLeftCommandTap = false
    private var lastLeftCommandTapTime: Date?
    private var lastEscapeTime: Date?
    private var takeoverAnchorMousePosition: CGPoint?
    private var cursorDrivingStartedAt: Date?

    var isConfirming: Bool = false
    var isWorking: Bool = false
    var isCursorDriving: Bool = false {
        didSet {
            if !oldValue && isCursorDriving {
                takeoverAnchorMousePosition = nil
                cursorDrivingStartedAt = Date()
            } else if !isCursorDriving {
                takeoverAnchorMousePosition = nil
                cursorDrivingStartedAt = nil
            }
        }
    }

    init(
        onPushToTalkStart: @escaping () -> Void,
        onPushToTalkEnd: @escaping () -> Void,
        onPushToTalkCancel: @escaping () -> Void,
        onToggleWake: @escaping () -> Void,
        onEscape: @escaping () -> Void,
        onConfirmReturn: @escaping () -> Void,
        onConfirmCancel: @escaping () -> Void,
        onHumanTakeover: @escaping () -> Void
    ) {
        self.onPushToTalkStart = onPushToTalkStart
        self.onPushToTalkEnd = onPushToTalkEnd
        self.onPushToTalkCancel = onPushToTalkCancel
        self.onToggleWake = onToggleWake
        self.onEscape = onEscape
        self.onConfirmReturn = onConfirmReturn
        self.onConfirmCancel = onConfirmCancel
        self.onHumanTakeover = onHumanTakeover
    }

    func start() {
        stop()

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.mouseMoved.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else {
                return Unmanaged.passUnretained(event)
            }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                return MainActor.assumeIsolated {
                    if let tap = manager.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                        print("[Hotkey] CGEventTap re-enabled after disable event (\(type.rawValue))")
                    }
                    return Unmanaged.passUnretained(event)
                }
            }

            let shouldConsume = MainActor.assumeIsolated {
                manager.handleCGEvent(type: type, event: event)
            }
            return shouldConsume ? nil : Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            print("[Hotkey ERROR] CGEvent.tapCreate failed — check Accessibility permission in System Settings")
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            print("[Hotkey ERROR] Failed to create CFRunLoopSource for CGEventTap")
            return
        }

        self.eventTap = tap
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        print("[Hotkey] Active CGEventTap installed (Ctrl+Space swallowed, Right Command, Escape, mouse takeover)")
    }

    func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            self.runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            self.eventTap = nil
        }
        isRightCommandHeld = false
        sawDeviceRightCommandMask = false
        isCtrlSpaceHeld = false
        swallowNextSpaceKeyUp = false
        otherKeyPressedDuringPTT = false
        takeoverAnchorMousePosition = nil
    }

    static func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    static func promptAccessibilityIfNeeded() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Returns true to swallow the event so the active app never receives it.
    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Bool {
        // Ignore Bloom's own synthetic keyboard and mouse events (e.g. Esc to exit fullscreen).
        if event.getIntegerValueField(.eventSourceUserData) == MacExecutor.syntheticEventTag {
            return false
        }

        if type == .mouseMoved {
            handleMouseMoved(event)
            return false
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let relevantModifiers = flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])

        switch type {
        case .keyDown:
            pendingLeftCommandTap = false

            if isConfirming {
                if keyCode == Self.returnKeyCode {
                    onConfirmReturn()
                    return true
                }
                if keyCode == Self.escapeKeyCode {
                    onConfirmCancel()
                    return true
                }
            }

            if keyCode == Self.escapeKeyCode {
                isRightCommandHeld = false
                sawDeviceRightCommandMask = false
                isCtrlSpaceHeld = false
                swallowNextSpaceKeyUp = false
                otherKeyPressedDuringPTT = false

                let now = Date()
                let isDoubleEsc = lastEscapeTime.map { now.timeIntervalSince($0) <= Self.doubleEscapeInterval } ?? false
                lastEscapeTime = isDoubleEsc ? nil : now

                if isWorking || isCursorDriving || isDoubleEsc {
                    print("[Hotkey] \(isDoubleEsc ? "Double-Esc" : "Esc") human takeover")
                    onHumanTakeover()
                } else {
                    onEscape()
                }
                return false
            }

            if keyCode == Self.spaceKeyCode {
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if isCtrlSpaceHeld || (swallowNextSpaceKeyUp && isRepeat) {
                    return true
                }
                if relevantModifiers == [.maskControl] && !isRightCommandHeld {
                    if !isRepeat {
                        isCtrlSpaceHeld = true
                        swallowNextSpaceKeyUp = true
                        otherKeyPressedDuringPTT = false
                        print("[Hotkey] PTT start (Ctrl+Space)")
                        onPushToTalkStart()
                    }
                    return true
                }
            }

            if (isRightCommandHeld || isCtrlSpaceHeld) && !otherKeyPressedDuringPTT {
                otherKeyPressedDuringPTT = true
                onPushToTalkCancel()
            }
            return false

        case .keyUp:
            if keyCode == Self.spaceKeyCode {
                if isCtrlSpaceHeld {
                    let wasCanceled = otherKeyPressedDuringPTT
                    isCtrlSpaceHeld = false
                    swallowNextSpaceKeyUp = false
                    otherKeyPressedDuringPTT = false
                    if !wasCanceled {
                        print("[Hotkey] PTT end (Ctrl+Space)")
                        onPushToTalkEnd()
                    }
                    return true
                } else if swallowNextSpaceKeyUp {
                    swallowNextSpaceKeyUp = false
                    return true
                }
            }
            return false

        case .flagsChanged:
            handleFlagsChanged(keyCode: keyCode, flags: flags, relevantModifiers: relevantModifiers)
            return false

        default:
            return false
        }
    }

    private func handleMouseMoved(_ event: CGEvent) {
        // Only treat mouse movement as takeover while MacExecutor is actively driving the cursor/clicks.
        guard isCursorDriving else { return }
        // Ignore Bloom's own synthetic mouse events.
        if event.getIntegerValueField(.eventSourceUserData) == MacExecutor.syntheticEventTag {
            return
        }
        // Ignore initial jitter during the first 450ms after cursor driving begins.
        if let started = cursorDrivingStartedAt, Date().timeIntervalSince(started) < Self.takeoverGraceInterval {
            return
        }

        let pos = event.location
        if let anchor = takeoverAnchorMousePosition {
            let distance = hypot(pos.x - anchor.x, pos.y - anchor.y)
            if distance > Self.takeoverDistanceThreshold {
                takeoverAnchorMousePosition = nil
                print("[Hotkey] Human mouse takeover (\(Int(distance))pt moved)")
                onHumanTakeover()
            }
        } else {
            takeoverAnchorMousePosition = pos
        }
    }

    private func handleFlagsChanged(
        keyCode: UInt16,
        flags: CGEventFlags,
        relevantModifiers: CGEventFlags
    ) {
        let commandHeld = relevantModifiers.contains(.maskCommand)
        let controlHeld = relevantModifiers.contains(.maskControl)
        let onlyCommandHeld = relevantModifiers == [.maskCommand]
        let rightMaskSet = (flags.rawValue & Self.deviceRightCommandMask) != 0

        if isCtrlSpaceHeld && !controlHeld {
            let wasCanceled = otherKeyPressedDuringPTT
            isCtrlSpaceHeld = false
            otherKeyPressedDuringPTT = false
            if !wasCanceled {
                print("[Hotkey] PTT end (Ctrl+Space)")
                onPushToTalkEnd()
            }
            return
        }

        if keyCode == Self.rightCommandKeyCode {
            if !isRightCommandHeld && !isCtrlSpaceHeld {
                if commandHeld && onlyCommandHeld {
                    pendingLeftCommandTap = false
                    isRightCommandHeld = true
                    sawDeviceRightCommandMask = rightMaskSet
                    otherKeyPressedDuringPTT = false
                    print("[Hotkey] PTT start (Right Command)")
                    onPushToTalkStart()
                }
            } else if isRightCommandHeld {
                let released = !commandHeld || (sawDeviceRightCommandMask && !rightMaskSet)
                if released {
                    let wasCanceled = otherKeyPressedDuringPTT
                    isRightCommandHeld = false
                    sawDeviceRightCommandMask = false
                    otherKeyPressedDuringPTT = false
                    if !wasCanceled {
                        print("[Hotkey] PTT end (Right Command)")
                        onPushToTalkEnd()
                    }
                }
            }
            return
        }

        if keyCode == Self.leftCommandKeyCode {
            if isRightCommandHeld || isCtrlSpaceHeld {
                if !otherKeyPressedDuringPTT {
                    otherKeyPressedDuringPTT = true
                    onPushToTalkCancel()
                }
                return
            }

            if commandHeld && onlyCommandHeld {
                pendingLeftCommandTap = true
            } else if !commandHeld && pendingLeftCommandTap {
                pendingLeftCommandTap = false
                let now = Date()
                if let last = lastLeftCommandTapTime, now.timeIntervalSince(last) <= Self.doubleTapInterval {
                    lastLeftCommandTapTime = nil
                    onToggleWake()
                } else {
                    lastLeftCommandTapTime = now
                }
            } else {
                pendingLeftCommandTap = false
            }
            return
        }

        pendingLeftCommandTap = false
        if isRightCommandHeld && !otherKeyPressedDuringPTT {
            otherKeyPressedDuringPTT = true
            onPushToTalkCancel()
        }
    }
}
