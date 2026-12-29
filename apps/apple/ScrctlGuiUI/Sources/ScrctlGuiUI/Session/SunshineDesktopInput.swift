/// Hardware keys have independent make/break events. A shortcut or a text
/// commit, by contrast, is delivered as one complete RemoteKeyEvent.
public protocol SunshineDesktopInput: Sendable {
    func sendPhysicalKey(_ virtualKey: UInt16, down: Bool) async
    func sendSideButton(_ button: UInt8, down: Bool) async
    func releaseDesktopInput() async
}

public extension SessionViewModel {
    func sendPhysicalKey(_ virtualKey: UInt16, down: Bool) {
        guard profile.usesSunshine, acceptsInput, typingPreview == nil else { return }
        inputQueue?.events.yield(.physicalKey(virtualKey, down))
    }

    func sendSideButton(_ button: UInt8, down: Bool) {
        guard profile.usesSunshine, acceptsInput, button == 4 || button == 5 else { return }
        inputQueue?.events.yield(.sideButton(button, down))
    }

    func releaseDesktopInput() {
        guard profile.usesSunshine else { return }
        clearStickyModifiers()
        inputQueue?.events.yield(.releaseDesktopInput)
    }

    #if os(macOS)
    var sunshineAcceptsInput: Bool { profile.usesSunshine && acceptsInput }

    func setSunshineLocalIME(_ enabled: Bool) {
        guard sunshineAcceptsInput, sunshineLocalIME != enabled else { return }
        mouseInput.cancel()
        sunshineLocalIME = enabled
    }

    var sunshineMouseAbsolute: Bool? {
        guard sunshineAcceptsInput, canUseSpiceAbsolute, canUseSpiceRelative else { return nil }
        return spiceMouseAbsolute
    }

    func setSunshineMouseAbsolute(_ absolute: Bool) {
        guard sunshineMouseAbsolute != nil else { return }
        requestMouseMode(absolute: absolute)
    }
    #endif
}
