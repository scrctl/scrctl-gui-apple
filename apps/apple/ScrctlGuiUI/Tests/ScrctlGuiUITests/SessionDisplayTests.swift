import XCTest
@testable import ScrctlGuiUI

@MainActor
final class SessionDisplayTests: XCTestCase {
    func testRestoresOnlyReportedDisplayAndKeepsPreferenceOnFallback() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = ConnectionStore(
            fileURL: directory.appendingPathComponent("connections.json"),
            seedDemoData: false
        )
        let profile = ConnectionProfile(name: "Studio", host: "studio.local", preferredDisplayID: 0)
        store.add(profile)
        let transport = DisplayTestTransport()
        let model = SessionViewModel(
            profile: profile,
            service: DisplayTestService(transport: transport),
            connectionStore: store
        )
        model.start()
        defer { model.stop() }

        let primary = RemoteDisplay(id: 12, name: "Primary", width: 1200, height: 800)
        let remembered = RemoteDisplay(id: 0, name: "Secondary", width: 1200, height: 800)
        transport.emit(.state(.connected))
        transport.emit(.framebufferSize(width: 1200, height: 800))
        transport.emit(.displays([primary]))
        await waitUntil {
            model.displays == [primary]
        }
        let initialRequests = await transport.selections
        XCTAssertTrue(initialRequests.isEmpty)

        transport.emit(.displays([primary, remembered]))
        await waitUntil {
            model.selectedDisplayID == remembered.id
        }
        transport.emit(.framebufferSize(width: 1920, height: 1080))
        await waitUntil {
            model.serverSize == CGSize(width: 1920, height: 1080)
        }
        XCTAssertEqual(model.selectedDisplayID, remembered.id)

        transport.emit(.displays([primary]))
        await waitUntil {
            model.displays == [primary] && !model.isSwitchingDisplay
        }
        XCTAssertNil(model.selectedDisplayID)
        XCTAssertEqual(store.connection(id: profile.id)?.preferredDisplayID, remembered.id)
        let fallbackRequests = await transport.selections
        XCTAssertEqual(fallbackRequests, [remembered.id, nil])

        model.selectDisplay(nil)
        XCTAssertNil(store.connection(id: profile.id)?.preferredDisplayID)
    }

    func testStartsWithLatestSavedQuality() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConnectionStore(
            fileURL: directory.appendingPathComponent("connections.json"),
            seedDemoData: false
        )
        let profile = ConnectionProfile(name: "Studio", host: "studio.local", quality: .low)
        store.add(profile)
        let transport = DisplayTestTransport()
        let model = SessionViewModel(
            profile: profile,
            service: DisplayTestService(transport: transport),
            connectionStore: store
        )

        var edited = profile
        edited.quality = .high
        store.update(edited)
        model.start()
        defer { model.stop() }
        await waitUntil { model.state.isConnected }

        let requestedQuality = await transport.requestedQuality
        XCTAssertEqual(requestedQuality, .high)
    }

    func testRemoteResolutionRequiresSupportAndStopsOnRefusal() async {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: ConnectionProfile(), service: DisplayTestService(transport: transport))
        XCTAssertEqual(model.resolutionBlock, .offline)
        model.start()
        defer { model.stop() }
        transport.emit(.state(.connected))
        transport.emit(.framebufferSize(width: 1600, height: 1200))
        await waitUntil { model.state.isConnected && model.serverSize != nil }
        XCTAssertEqual(model.resolutionBlock, .unknown)
        let first = RemoteDisplay(id: 1, name: "First", width: 800, height: 1200)
        let second = RemoteDisplay(id: 2, name: "Second", width: 800, height: 1200)
        transport.emit(.displays([first, second]))
        await waitUntil { model.displays.count == 2 }
        XCTAssertEqual(model.resolutionBlock, .multiple)
        transport.emit(.displays([first]))
        await waitUntil { model.displays.count == 1 }
        model.resizeDesktop(width: 1280, height: 720)
        XCTAssertFalse(model.resizingDesktop)
        transport.emit(.desktopResizeSupport(true))
        await waitUntil { model.supportsDesktopResize }
        XCTAssertNil(model.resolutionBlock)
        model.scheduleViewportUpdate(in: CGSize(width: 800, height: 600), screenPixelWidth: 1600)
        model.followWindowSize()
        model.scheduleViewportUpdate(in: CGSize(width: 1000, height: 700), screenPixelWidth: 2000)
        await waitUntil { !model.followsWindowSize && !model.resizingDesktop }
        let requests = await transport.resizeRequests
        XCTAssertEqual(requests, [CGSize(width: 1000, height: 700)])
        XCTAssertEqual(model.serverSize, CGSize(width: 1600, height: 1200))
        model.isObserving = true
        XCTAssertEqual(model.resolutionBlock, .observing)
        model.followWindowSize()
        XCTAssertFalse(model.followsWindowSize)
        XCTAssertFalse(DesktopResolution.valid(8192, 8192))
        XCTAssertTrue(DesktopResolution.valid(3840, 2160))
    }

    func testSustainedViewportChangesMakeProgressAndFlushLastPosition() async throws {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: ConnectionProfile(), service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }
        transport.emit(.state(.connected))
        transport.emit(.framebufferSize(width: 1600, height: 1200))
        await waitUntil { model.state.isConnected && model.serverSize != nil }

        let size = CGSize(width: 400, height: 300)
        // Keep sending input faster than the old trailing debounce. A stable
        // endpoint must not be required for the first request.
        for sample in 0..<20 {
            model.scheduleViewportUpdate(in: size, screenPixelWidth: CGFloat(800 + sample))
            try await Task.sleep(for: .milliseconds(25))
        }
        let duringMotion = await transport.viewport?.pixels
        XCTAssertNotNil(duringMotion)
        await waitUntil { await transport.viewport?.pixels == 819 }
    }

    func testProjectionUsesWholeDesktopAndRestoresZoomedSubscription() async {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: ConnectionProfile(name: "Studio", host: "localhost"),
                                     service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }
        transport.emit(.state(.connected))
        transport.emit(.framebufferSize(width: 1600, height: 1200))
        await waitUntil { model.serverSize != nil }
        let size = CGSize(width: 400, height: 300)
        let center = CGPoint(x: 200, y: 150)
        model.applyPinch(scale: 2, startZoom: 1, startPan: .zero,
                         startFocal: center, currentFocal: center, in: size)
        model.scheduleViewportUpdate(in: size, screenPixelWidth: 800)
        let crop = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        await waitUntil { await transport.viewport?.rect == crop }

        model.setExternalDisplayPixelWidth(1920)
        await waitUntil {
            let request = await transport.viewport
            return request?.rect == CGRect(x: 0, y: 0, width: 1, height: 1) && request?.pixels == 1920
        }
        XCTAssertEqual(model.zoom, 2)
        model.setExternalDisplayPixelWidth(nil)
        await waitUntil {
            let request = await transport.viewport
            return request?.rect == crop && request?.pixels == 800
        }
    }

    func testKeyboardKeepsScaleAndCentersPointerWithoutMovingTouchTargets() async throws {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: ConnectionProfile(name: "Keyboard", host: "localhost"),
                                     service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }
        transport.emit(.framebufferSize(width: 800, height: 1600))
        await waitUntil { model.state.isConnected && model.serverSize != nil }
        let full = CGSize(width: 400, height: 800)
        let visible = CGSize(width: 400, height: 320)
        for mode in [CursorMode.trackpad, .trackpadAndMouse, .touch] {
            model.setCursorMode(mode)
            for scale: CGFloat in [1, 2] {
                model.scheduleViewportUpdate(in: full, screenPixelWidth: 800)
                model.applyPinch(scale: scale, startZoom: 1, startPan: .zero, startFocal: .zero, currentFocal: .zero, in: full)
                model.jumpPointer(to: CGPoint(x: 0.5, y: 0.75))
                model.scheduleViewportUpdate(in: visible, screenPixelWidth: 800, keyboardReference: full)
                let rect = try XCTUnwrap(model.displayedImageRect(in: visible))
                XCTAssertEqual(rect.width, 400 * scale, accuracy: 0.01)
                XCTAssertEqual(rect.minY + 0.75 * rect.height, 160, accuracy: 0.01)
                if mode == .touch {
                    model.tap(at: CGPoint(x: 180, y: 30), in: visible)
                    model.scheduleViewportUpdate(in: visible, screenPixelWidth: 800, keyboardReference: full)
                    XCTAssertEqual(model.displayedImageRect(in: visible), rect)
                }
            }
        }
    }

    func testLetterboxTapsOnlyClickInTrackpadMode() async throws {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: ConnectionProfile(name: "Tap", host: "localhost"),
                                     service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }
        transport.emit(.framebufferSize(width: 1200, height: 800))
        await waitUntil { model.state.isConnected && model.serverSize != nil }
        let canvas = CGSize(width: 400, height: 800)
        model.scheduleViewportUpdate(in: canvas, screenPixelWidth: 400)
        let point = CGPoint(x: 50, y: 20)
        for mode in [CursorMode.touch, .trackpadAndMouse] {
            model.setCursorMode(mode)
            let cursor = model.remoteCursor
            model.tap(at: point, in: canvas)
            XCTAssertEqual(model.remoteCursor, cursor)
        }
        model.setCursorMode(.trackpad)
        let cursor = model.remoteCursor
        model.tap(at: point, in: canvas)
        await waitUntil { await transport.lastPointer?.action == .up }
        let last = await transport.lastPointer
        XCTAssertEqual(last?.x, cursor.x)
        XCTAssertEqual(last?.y, cursor.y)
    }

    func testTrackpadSendsThePositionShownByTheLocalCursor() async throws {
        let transport = DisplayTestTransport()
        let profile = ConnectionProfile(name: "Pointer fixture", host: "localhost")
        let model = SessionViewModel(profile: profile, service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }
        transport.emit(.framebufferSize(width: 1200, height: 800))
        await waitUntil { model.state.isConnected && model.serverSize != nil }

        let canvas = CGSize(width: 400, height: 800)
        model.scheduleViewportUpdate(in: canvas, screenPixelWidth: 400)
        model.setCursorMode(.trackpad)
        model.jumpPointer(to: CGPoint(x: 0.5, y: 0.5))
        model.applyPinch(
            scale: 4, startZoom: 1, startPan: .zero,
            startFocal: CGPoint(x: 200, y: 400), currentFocal: CGPoint(x: 200, y: 400), in: canvas
        )
        model.drag(to: CGPoint(x: 180, y: 390), in: canvas)
        model.drag(to: CGPoint(x: 205, y: 410), in: canvas)

        await waitUntil { await transport.lastPointer?.x == model.remoteCursor.x }
        let lastPointer = await transport.lastPointer
        let event = try XCTUnwrap(lastPointer)
        XCTAssertFalse(event.isRelative)
        let rect = try XCTUnwrap(model.displayedImageRect(in: canvas))
        XCTAssertEqual(rect.minX + event.x * rect.width, canvas.width / 2, accuracy: 0.0001)
        XCTAssertEqual(rect.minY + event.y * rect.height, canvas.height / 2, accuracy: 0.0001)
        XCTAssertEqual(model.pan.width, -25, accuracy: 0.0001)
        XCTAssertEqual(model.pan.height, -20, accuracy: 0.0001)
        XCTAssertEqual(event.x, model.remoteCursor.x, accuracy: 0.0001)
        XCTAssertEqual(event.y, model.remoteCursor.y, accuracy: 0.0001)

        model.drag(to: CGPoint(x: 5000, y: 5000), in: canvas)
        let edge = try XCTUnwrap(model.displayedImageRect(in: canvas))
        XCTAssertEqual(model.remoteCursor, CGPoint(x: 1, y: 1))
        XCTAssertEqual(edge.maxX, canvas.width, accuracy: 0.0001)
        XCTAssertEqual(edge.maxY, canvas.height, accuracy: 0.0001)

        model.drag(to: CGPoint(x: -5000, y: -5000), in: canvas)
        let oppositeEdge = try XCTUnwrap(model.displayedImageRect(in: canvas))
        XCTAssertEqual(model.remoteCursor, .zero)
        XCTAssertEqual(oppositeEdge.minX, 0, accuracy: 0.0001)
        XCTAssertEqual(oppositeEdge.minY, 0, accuracy: 0.0001)
    }

    func testHeldTrackpadZoomRecentersWithoutMovingTheRemotePointer() async throws {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(
            profile: ConnectionProfile(name: "Held trackpad", host: "localhost"),
            service: DisplayTestService(transport: transport)
        )
        model.start()
        defer { model.stop() }
        transport.emit(.framebufferSize(width: 800, height: 800))
        await waitUntil { model.state.isConnected && model.serverSize != nil }

        let canvas = CGSize(width: 400, height: 400)
        let center = CGPoint(x: 200, y: 200)
        model.scheduleViewportUpdate(in: canvas, screenPixelWidth: 400)
        model.setCursorMode(.trackpad)
        model.jumpPointer(to: CGPoint(x: 0.625, y: 0.375))
        model.beginPress(button: .left, at: center, in: canvas)
        await waitUntil { await transport.lastPointer?.action == .down }
        let cursor = model.remoteCursor
        model.applyPinch(
            scale: 2, startZoom: 1, startPan: .zero,
            startFocal: center, currentFocal: center, in: canvas
        )

        model.recenterTrackpad(in: canvas)
        XCTAssertEqual(model.pan, .zero)
        await waitUntil { model.pan.width < -1 }
        XCTAssertGreaterThan(model.pan.width, -100)
        await waitUntil { model.pan == CGSize(width: -100, height: 100) }
        XCTAssertEqual(model.remoteCursor, cursor)
        let heldAction = await transport.lastPointer?.action
        XCTAssertEqual(heldAction, .down)

        model.endPress()
        await waitUntil { await transport.lastPointer?.action == .up }
    }

    func testHybridTapStaysInPlaceAndDragRecentersWithinExpandedRenderingArea() async throws {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(
            profile: ConnectionProfile(name: "Hybrid", host: "localhost"),
            service: DisplayTestService(transport: transport)
        )
        model.start()
        defer { model.stop() }
        transport.emit(.framebufferSize(width: 800, height: 800))
        await waitUntil { model.state.isConnected && model.serverSize != nil }

        let canvas = CGSize(width: 400, height: 400)
        model.scheduleViewportUpdate(
            in: canvas, screenPixelWidth: 500,
            renderBounds: CGRect(x: -60, y: -20, width: 500, height: 500)
        )
        model.applyPinch(
            scale: 2, startZoom: 1, startPan: .zero,
            startFocal: CGPoint(x: 200, y: 200), currentFocal: CGPoint(x: 200, y: 200), in: canvas
        )
        model.tap(at: CGPoint(x: 300, y: 280), in: canvas)
        XCTAssertEqual(model.pan, .zero)
        await waitUntil { await transport.viewport?.rect?.width == 0.625 }
        let requested = await transport.viewport
        let viewport = try XCTUnwrap(requested?.rect)
        XCTAssertEqual(viewport.minX, 0.175, accuracy: 0.0001)
        XCTAssertEqual(viewport.minY, 0.225, accuracy: 0.0001)

        model.drag(to: CGPoint(x: 220, y: 220), in: canvas)
        XCTAssertEqual(model.pan, .zero)
        await waitUntil { model.pan.width < -1 }
        XCTAssertGreaterThan(model.pan.width, -100)
        await waitUntil { abs(model.pan.width + 100) < 0.001 }
        XCTAssertEqual(model.pan.height, -80, accuracy: 0.001)
    }

    func testOnlyManualObserveChoicePersistsForSavedConnection() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("connections.json")
        let store = ConnectionStore(fileURL: file, seedDemoData: false)
        let saved = ConnectionProfile(name: "Saved", host: "saved.local")
        store.add(saved)
        let model = SessionViewModel(profile: saved, connectionStore: store)
        model.toggleObserveMode()
        XCTAssertEqual(ConnectionStore(fileURL: file, seedDemoData: false).connection(id: saved.id)?.controls.startInObserveMode, true)
        model.toggleObserveMode()
        XCTAssertEqual(ConnectionStore(fileURL: file, seedDemoData: false).connection(id: saved.id)?.controls.startInObserveMode, false)
    }

    func testLastCursorModePersistsForSavedAndNearbyDevices() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("connections.json")
        let store = ConnectionStore(fileURL: file, seedDemoData: false)
        let saved = ConnectionProfile(name: "Saved", host: "saved.local")
        let nearby = ConnectionProfile(name: "Nearby", host: "nearby.local")
        store.add(saved)
        store.setCursorMode(.touch, for: saved)
        store.setCursorMode(.trackpad, for: nearby)

        let reloaded = ConnectionStore(fileURL: file, seedDemoData: false)
        let rediscovered = ConnectionProfile(name: "Nearby", host: "nearby.local")
        XCTAssertEqual(reloaded.cursorMode(for: saved), .touch)
        XCTAssertEqual(reloaded.cursorMode(for: rediscovered), .trackpad)
        #if os(macOS)
        XCTAssertEqual(SessionViewModel(profile: saved, connectionStore: reloaded).cursorMode, .trackpadAndMouse)
        XCTAssertEqual(SessionViewModel(profile: rediscovered, connectionStore: reloaded).cursorMode, .trackpadAndMouse)
        #else
        XCTAssertEqual(SessionViewModel(profile: saved, connectionStore: reloaded).cursorMode, .touch)
        XCTAssertEqual(SessionViewModel(profile: rediscovered, connectionStore: reloaded).cursorMode, .trackpad)
        #endif
        XCTAssertEqual(reloaded.connections.count, 1)
        reloaded.syncDiscovered([DiscoveredComputer(name: "Nearby", host: "NEARBY.local.", port: 5900)])
        let discovered = try? XCTUnwrap(reloaded.connections.first { $0.isDiscovered })
        XCTAssertEqual(discovered.flatMap { reloaded.saveDiscovered(id: $0.id) }?.controls.cursorMode, .trackpad)
        XCTAssertEqual(SessionViewModel(profile: ConnectionProfile(name: "New", host: "new.local")).cursorMode, .trackpadAndMouse)
    }

    func testChangesQualityAndReadsFileCapabilitiesInTheActiveSession() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConnectionStore(fileURL: directory.appendingPathComponent("connections.json"), seedDemoData: false)
        let profile = ConnectionProfile(name: "Capabilities", host: "localhost", quality: .high)
        store.add(profile)
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: profile, service: DisplayTestService(transport: transport), connectionStore: store)
        model.start()
        defer { model.stop() }
        await waitUntil { model.state.isConnected }
        XCTAssertFalse(model.supportsFileTransfer)

        transport.emit(.serverFeatures(appleRemote: true, fileUpload: true, fileDownload: false))
        await waitUntil { model.supportsFileUpload }
        XCTAssertTrue(model.isAppleRemote)
        XCTAssertFalse(model.supportsFileDownload)

        model.setQuality(.low)
        await waitUntil { model.quality == .low }
        let setQuality = await transport.changedQuality
        XCTAssertEqual(setQuality, .low)
        XCTAssertEqual(store.connection(id: profile.id)?.quality, .low)

        transport.emit(.state(.disconnected(reason: nil)))
        await waitUntil { !model.supportsFileTransfer }
    }

    func testFillCanZoomOutToTheWholeDesktopAndInToFourLogicalTimes() async throws {
        let transport = DisplayTestTransport()
        var profile = ConnectionProfile(name: "HiDPI", host: "localhost")
        profile.controls.remoteScalePercent = 200
        profile.controls.scaling = .fill
        let model = SessionViewModel(profile: profile, service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }
        transport.emit(.framebufferSize(width: 1200, height: 600))
        await waitUntil { model.state.isConnected && model.serverSize != nil }
        let canvas = CGSize(width: 400, height: 400)
        let center = CGPoint(x: 200, y: 200)
        model.scheduleViewportUpdate(in: canvas, screenPixelWidth: 1200)

        model.showActualSize()
        XCTAssertEqual(try XCTUnwrap(model.displayedImageRect(in: canvas)).width, 600, accuracy: 0.001)

        model.applyPinch(scale: 10, startZoom: model.zoom, startPan: .zero,
                         startFocal: center, currentFocal: center, in: canvas)
        XCTAssertEqual(try XCTUnwrap(model.displayedImageRect(in: canvas)).width, 2400, accuracy: 0.001)

        model.applyPinch(scale: 0.01, startZoom: model.zoom, startPan: .zero,
                         startFocal: center, currentFocal: center, in: canvas)
        XCTAssertEqual(model.displayedImageRect(in: canvas), CGRect(x: 0, y: 100, width: 400, height: 200))
    }

    #if os(macOS)
    func testActualSizeCanShowOneRemotePixelPerBackingPixelBelowFit() async throws {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(
            profile: ConnectionProfile(name: "Retina fixture", host: "localhost"),
            service: DisplayTestService(transport: transport)
        )
        model.start()
        defer { model.stop() }
        transport.emit(.framebufferSize(width: 800, height: 400))
        await waitUntil { model.state.isConnected && model.serverSize != nil }

        let window = CGSize(width: 800, height: 600)
        model.scheduleViewportUpdate(in: window, screenPixelWidth: 1600)
        model.zoomToActualSize()
        XCTAssertEqual(model.displayedImageRect(in: window), CGRect(x: 200, y: 200, width: 400, height: 200))

        model.scheduleViewportUpdate(in: window, screenPixelWidth: 1600)
        XCTAssertEqual(model.displayedImageRect(in: window), CGRect(x: 200, y: 200, width: 400, height: 200))

        model.setScaling(.fill)
        XCTAssertEqual(model.displayedImageRect(in: window), CGRect(x: -200, y: 0, width: 1200, height: 600))
        model.setScaling(.fit)
        XCTAssertEqual(model.displayedImageRect(in: window), CGRect(x: 0, y: 100, width: 800, height: 400))
    }
    #endif

    func testAppleTouchScrollUsesCursorDisplayOrSelectedDisplay() async {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: ConnectionProfile(), service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }

        let standard = RemoteDisplay(id: 1, name: "1080p", width: 1920, height: 1080)
        let highResolution = RemoteDisplay(id: 2, name: "4K", width: 3840, height: 2160,
                                           isPrimary: false, origin: CGPoint(x: 1920, y: 0))
        transport.emit(.framebufferSize(width: 5760, height: 2160))
        transport.emit(.displays([standard, highResolution]))
        transport.emit(.serverFeatures(appleRemote: true, fileUpload: false, fileDownload: false))
        await waitUntil { model.state.isConnected && model.isAppleRemote }

        model.jumpPointer(to: CGPoint(x: 0.2, y: 0.25))
        model.scroll(by: CGSize(width: 24, height: -24))
        await waitUntil { await transport.lastScroll?.y == -10 }
        let standardScroll = await transport.lastScroll
        XCTAssertEqual(standardScroll?.x, 10)

        model.jumpPointer(to: CGPoint(x: 0.7, y: 0.25))
        model.scroll(by: CGSize(width: 24, height: -24))
        await waitUntil { await transport.lastScroll?.y == -20 }
        let highResolutionScroll = await transport.lastScroll
        XCTAssertEqual(highResolutionScroll?.x, 20)

        model.selectDisplay(standard.id)
        await waitUntil { model.selectedDisplayID == standard.id }
        // The selected display wins even if the previous cursor lies on the 4K monitor.
        model.scroll(by: CGSize(width: 24, height: -24))
        await waitUntil { await transport.lastScroll?.y == -10 }
    }

    func testAppleTouchScrollUsesPrimaryForOverlappingDisplaysAndGaps() async {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: ConnectionProfile(), service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }

        let standard = RemoteDisplay(id: 1, name: "1080p", width: 1920, height: 1080, isPrimary: false)
        let primary = RemoteDisplay(id: 2, name: "4K", width: 3840, height: 2160)
        transport.emit(.framebufferSize(width: 5760, height: 5000))
        transport.emit(.displays([standard, primary]))
        transport.emit(.serverFeatures(appleRemote: true, fileUpload: false, fileDownload: false))
        await waitUntil { model.state.isConnected && model.isAppleRemote }

        model.jumpPointer(to: CGPoint(x: 0.1, y: 0.1))
        model.scroll(by: CGSize(width: 0, height: 24))
        await waitUntil { await transport.lastScroll?.y == 20 }

        model.jumpPointer(to: CGPoint(x: 0.9, y: 0.9))
        model.scroll(by: CGSize(width: 0, height: -24))
        await waitUntil { await transport.lastScroll?.y == -20 }
    }

    func testAppleTouchScrollFallsBackToFramebufferAndCapsGain() async {
        let transport = DisplayTestTransport()
        let model = SessionViewModel(profile: ConnectionProfile(), service: DisplayTestService(transport: transport))
        model.start()
        defer { model.stop() }

        transport.emit(.framebufferSize(width: 8000, height: 8000))
        await waitUntil { model.state.isConnected && model.serverSize != nil }
        model.scroll(by: CGSize(width: 0, height: 24))
        await waitUntil { await transport.lastScroll?.y == 1 }

        transport.emit(.serverFeatures(appleRemote: true, fileUpload: false, fileDownload: false))
        await waitUntil { model.isAppleRemote }
        model.scroll(by: CGSize(width: 0, height: 24))
        await waitUntil { await transport.lastScroll?.y == 24 }
    }

    private func waitUntil(_ condition: () async -> Bool, line: UInt = #line) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while !(await condition()) && clock.now < deadline {
            try? await clock.sleep(for: .milliseconds(10))
        }
        let met = await condition()
        XCTAssertTrue(met, line: line)
    }
}

struct DisplayTestService: RemoteSessionService {
    let transport: DisplayTestTransport

    func makeSession() -> any RemoteSessionProtocol { transport }
}

actor DisplayTestTransport: RemoteSessionProtocol {
    let events: AsyncStream<RemoteSessionEvent>
    private let continuation: AsyncStream<RemoteSessionEvent>.Continuation
    private(set) var selections: [Int?] = []
    private(set) var requestedQuality: ConnectionQuality?
    private(set) var changedQuality: ConnectionQuality?

    func setQuality(_ quality: ConnectionQuality) async throws { changedQuality = quality }

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    nonisolated func emit(_ event: RemoteSessionEvent) {
        continuation.yield(event)
    }

    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async throws {
        requestedQuality = profile.initialQuality
        emit(.state(.connected))
    }
    func disconnect() async { continuation.finish() }
    private(set) var lastPointer: PointerEvent?
    func sendPointer(_ event: PointerEvent) async { lastPointer = event }
    private(set) var lastScroll: (x: Int32, y: Int32)?
    func sendScroll(at point: CGPoint, stepsX: Int32, stepsY: Int32) async {
        lastScroll = (stepsX, stepsY)
    }
    func sendKey(_ event: RemoteKeyEvent) async {}
    func setClipboardSharing(_ enabled: Bool) async {}
    func sendClipboard(_ text: String, automatic: Bool) async {}
    func requestClipboard() async -> Bool { false }
    func setObserveMode(_ observing: Bool) async {}
    private(set) var viewport: (rect: CGRect?, pixels: Int)?
    func setViewport(_ normalizedRect: CGRect?, screenPixelWidth: Int) async {
        viewport = (normalizedRect, screenPixelWidth)
    }

    private(set) var resizeRequests: [CGSize] = []
    func setDesktopSize(width: UInt16, height: UInt16) async throws -> Bool {
        resizeRequests.append(CGSize(width: Int(width), height: Int(height)))
        return false
    }

    func selectDisplay(_ id: Int?) async throws { selections.append(id) }
}
