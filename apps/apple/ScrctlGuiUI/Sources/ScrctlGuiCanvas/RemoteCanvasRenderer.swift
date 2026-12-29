import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import Metal
import MetalKit
import MetalPerformanceShaders
import Observation
import os

#if DEBUG
@MainActor @Observable
public final class CanvasPresentation {
    public nonisolated static let isEnabled =
        ProcessInfo.processInfo.environment["OPENSCREENS_FIRST_FRAME_DIAGNOSTICS"] == "1"

    public enum Stage { case waiting, uploaded, submitted, presented }
    public fileprivate(set) var stage: Stage = .waiting
    fileprivate var generation = 0
}
#endif

/// One group per software texture. Completions run off the main actor and may
/// arrive out of order when mirrors and the main canvas both read the texture.
final class FramebufferGPUAccess: Sendable {
    private let uses = DispatchGroup()

    var isIdle: Bool { uses.wait(timeout: .now()) == .success }

    func begin() -> @Sendable () -> Void {
        uses.enter()
        return { [uses] in uses.leave() }
    }

    func track(_ command: any MTLCommandBuffer) {
        let finish = begin()
        command.addCompletedHandler { _ in finish() }
    }

    // Only used if staging or allocating a replacement texture fails.
    func waitForRecovery() { uses.wait() }
}

/// Renders a remote framebuffer into any `MTKView` and owns the BGRA8 texture that
/// stores the latest frame.
///
/// The renderer is deliberately independent of the VNC engine: frames can be pushed
/// from a mock generator today and from the Rust core through UniFFI later, without
/// changing this public surface.
///
/// All methods are main-actor isolated. Callers that receive frames on a background
/// thread must hop to the main actor before uploading.
@MainActor
public final class RemoteCanvasRenderer {
    #if DEBUG
    public let presentation = CanvasPresentation.isEnabled ? CanvasPresentation() : nil
    #endif
    private var frameDiagnostics: FramePresentationMeter?

    public func startFrameDiagnostics() -> UUID {
        let meter = FramePresentationMeter()
        frameDiagnostics = meter
        requestRedraw()
        return meter.id
    }

    public func stopFrameDiagnostics(_ id: UUID) -> Bool {
        guard frameDiagnostics?.id == id else { return false }
        frameDiagnostics = nil
        return true
    }

    public var distinctPresentedUpdates: UInt64? { frameDiagnostics?.count }
    public var replacedFrameUpdates: UInt64? { frameDiagnostics?.replaced }

    public func takePresentationIntervals() -> PresentationIntervals? {
        frameDiagnostics?.takeIntervals()
    }

    public func recordFrameUpdate(_ sequence: UInt64?) {
        frameDiagnostics?.sequence = sequence
    }

    private static let logger = Logger(subsystem: "app.openscreens.canvas", category: "RemoteCanvas")
    /// Conservative 2D texture limit (the simulator aborts above 8192).
    private static let maxTextureDimension = 8192

    private let device: (any MTLDevice)?
    private let commandQueue: (any MTLCommandQueue)?
    private let pipeline: (any MTLRenderPipelineState)?
    private let fingerprintPipeline: (any MTLComputePipelineState)?
    private var recordedDirectPresentation = false
    private var directFrame: RemoteCanvasTexture?
    // A GPU-owned copy of a leased baseline. Patch blits and host/mirror draws
    // are ordered on the same queue. The CPU only waits for explicit readback.
    // Only GPU commands write this cache. Committed draws retain resources,
    // and every subsequent overwrite is submitted on the same Metal queue.
    private(set) var compositeTarget: (any MTLTexture)?
    private var compositeCommand: (any MTLCommandBuffer)?
    private var compositeReadbackRevision: UInt64?
    // Non-nil only for software framebuffers. The decoder lease and its
    // composite cache are never CPU write targets.
    private var softwareAccess: FramebufferGPUAccess?
    private var texture: (any MTLTexture)?
    public private(set) var frameRevision: UInt64 = 0
    private(set) var frameWidth = 0
    private(set) var frameHeight = 0

    /// Intrinsic size of the current framebuffer in pixels, if a full frame has arrived.
    public private(set) var framePixelSize: CGSize?

    /// Letterboxing behaviour, applied by the hosting view on the next draw.
    public var contentMode: RemoteContentMode = .fit {
        didSet { requestRedraw() }
    }

    /// Rect the framebuffer occupies in the hosting view, in points. When set,
    /// the renderer samples that visible portion at drawable resolution instead
    /// of magnifying a fitted layer, so zoomed content stays sharp.
    /// Normalized desktop region stored in the current texture.
    public var textureCrop: CGRect?

    public var imageRect: CGRect? {
        didSet { requestRedraw() }
    }
    /// Size of the hosting view the rect is expressed in, in points.
    public var containerSize: CGSize = .zero {
        didSet { requestRedraw() }
    }

    /// View that presents this renderer, redrawn only when content changes.
    private weak var hostView: RemoteCanvasMetalView?
    private var frameRedrawScheduled = false

    // Accessory scenes have their own drawable and always fit the framebuffer.
    private let mirrors = NSHashTable<RemoteCanvasMetalView>.weakObjects()

    func attach(_ view: RemoteCanvasMetalView, asMirror: Bool) {
        if asMirror {
            mirrors.add(view)
        } else {
            hostView = view
        }
    }

    private func redrawFrame() {
        requestRedraw()
        for view in mirrors.allObjects { view.requestRedraw() }
    }

    private func requestRedraw() {
        hostView?.requestRedraw()
    }

    /// Creates the Metal device, queue and pipeline. The renderer remains usable
    /// (uploads are accepted, draws are skipped) if Metal is unavailable.
    public init() {
        let device = MTLCreateSystemDefaultDevice()
        self.device = device

        guard let device else {
            Self.logger.error("Metal is unavailable; remote canvas will not draw")
            commandQueue = nil
            pipeline = nil
            fingerprintPipeline = nil
            return
        }

        commandQueue = device.makeCommandQueue()

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "RemoteCanvasBlit"
            descriptor.vertexFunction = library.makeFunction(name: "canvasVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "canvasFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            fingerprintPipeline = library.makeFunction(name: "canvasFingerprint").flatMap {
                try? device.makeComputePipelineState(function: $0)
            }
        } catch {
            Self.logger.error("Unable to build the remote canvas pipeline: \(error.localizedDescription, privacy: .public)")
            pipeline = nil
            fingerprintPipeline = nil
        }
    }

    /// Bind a completed desktop without uploading pixels. The lease also travels
    /// with every submitted command buffer, including draws on mirror views.
    public func updateFullFrame(texture frame: RemoteCanvasTexture) -> Bool {
        let source = frame.texture
        guard let device, source.device.registryID == device.registryID,
              source.pixelFormat == .bgra8Unorm,
              source.width <= Self.maxTextureDimension, source.height <= Self.maxTextureDimension
        else { return false }
        discardCompositeTargetIfResized(width: source.width, height: source.height)
        directFrame = frame
        compositeCommand = nil
        compositeReadbackRevision = nil
        softwareAccess = nil
        texture = source
        frameWidth = source.width
        frameHeight = source.height
        framePixelSize = CGSize(width: source.width, height: source.height)
        didUpload()
        return true
    }

    /// Uploads a complete BGRA8 frame. `pixels` must contain at least
    /// `width * height * 4` bytes and rows are tightly packed.
    public func updateFullFrame(width: Int, height: Int, pixels: Data) {
        updateFullFrame(width: width, height: height, bytesPerRow: width * 4, pixels: pixels)
    }

    /// Uploads a complete BGRA8 frame with an explicit source stride.
    public func updateFullFrame(width: Int, height: Int, bytesPerRow: Int, pixels: Data) {
        guard width > 0, height > 0, bytesPerRow >= width * 4,
              pixels.count >= bytesPerRow * height,
              let texture = makeTextureIfNeeded(width: width, height: height)
        else { return }

        let region = MTLRegionMake2D(0, 0, width, height)
        pixels.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
        }
        didUpload()
    }

    // A one-shot presentation barrier for the main canvas. Replacing or
    // cancelling the request also invalidates callbacks already in flight.
    private var presentationID: UUID?
    private var onPresentation: (@MainActor @Sendable () -> Void)?

    private var presentationRetry: Task<Void, Never>?
    #if os(macOS)
    private var discardedDrawable = false
    #endif

    public func afterNextPresentation(
        _ callback: (@MainActor @Sendable () -> Void)?,
        onTimeout: (@MainActor @Sendable () -> Void)? = nil
    ) {
        presentationRetry?.cancel()
        presentationRetry = nil
        presentationID = callback == nil ? nil : UUID()
        #if os(macOS)
        discardedDrawable = false
        #endif
        onPresentation = callback
        guard let id = presentationID else { return }
        // The upload may already have drawn. A static desktop won't send
        // another frame just because the canvas becomes visible again.
        requestRedraw()
        #if os(macOS)
        presentationRetry = Task { [weak self] in
            var visibleAttempts = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, presentationID == id else { return }
                guard let view = hostView, let window = view.window,
                      window.isVisible, window.occlusionState.contains(.visible),
                      !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty else { continue }
                // A sliver of title bar makes AppKit report a visible window
                // even if every canvas drawable is discarded. The GPU is
                // progressing, but the user still hasn't seen a frame.
                if discardedDrawable {
                    discardedDrawable = false
                    visibleAttempts = 0
                }
                if visibleAttempts >= 50 {
                    afterNextPresentation(nil)
                    onTimeout?()
                    return
                }
                visibleAttempts += 1
                view.requestRedraw()
                view.displayIfNeeded()
            }
        }
        #endif
    }

    // Keep the pool slot alive until all submitted draws complete. Retaining
    // the Metal texture alone does not reserve the CVPixelBuffer.
    private final class VideoLease: @unchecked Sendable {
        let frame: CVPixelBuffer
        init(_ frame: CVPixelBuffer) { self.frame = frame }
    }

    func videoTexture(_ frame: CVPixelBuffer) -> RemoteCanvasTexture? {
        guard let device else { return nil }
        #if os(macOS)
        guard device.hasUnifiedMemory else { return nil }
        #endif
        guard
              CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
              let surface = CVPixelBufferGetIOSurface(frame)?.takeUnretainedValue() else { return nil }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
        guard width > 0, height > 0, width <= Self.maxTextureDimension, height <= Self.maxTextureDimension
        else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
        else { return nil }
        return RemoteCanvasTexture(texture: texture, lease: VideoLease(frame))
    }

    /// Directly bind an immutable BGRA surface when no crop is required.
    /// Fall back to a stride-aware upload for padded or CPU-only buffers.
    /// The single-strip 1080p encoder centres 1080 rows within 1088.
    @discardableResult
    public func updateFullFrame(pixelBuffer: CVPixelBuffer, visibleWidth: Int? = nil, visibleHeight: Int? = nil) -> Bool {
        let codedHeight = CVPixelBufferGetHeight(pixelBuffer)
        let codedWidth = CVPixelBufferGetWidth(pixelBuffer)
        if (visibleWidth ?? codedWidth) == codedWidth, (visibleHeight ?? codedHeight) == codedHeight,
           let frame = videoTexture(pixelBuffer), updateFullFrame(texture: frame) { return true }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess
        else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = visibleWidth ?? codedWidth
        guard width > 0, width <= codedWidth else { return false }
        let height = visibleHeight ?? CVPixelBufferGetHeight(pixelBuffer)
        guard height > 0, height <= CVPixelBufferGetHeight(pixelBuffer) else { return false }
        let top = (CVPixelBufferGetHeight(pixelBuffer) - height) / 2
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer),
              let texture = makeTextureIfNeeded(width: width, height: height)
        else { return false }

        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: base.advanced(by: top * bytesPerRow + (codedWidth - width) / 2 * 4),
            bytesPerRow: bytesPerRow
        )
        didUpload()
        return true
    }

    /// Uploads a sub-region of the current frame. `width` and `height` are the
    /// dimensions of the *whole* framebuffer; `region` and `pixels` describe the
    /// update only. Rows in `pixels` are tightly packed.
    ///
    public func update(region: RemoteRegion, width: Int, height: Int, pixels: Data) {
        update(region: region, width: width, height: height, bytesPerRow: region.width * 4, pixels: pixels)
    }

    /// Uploads a sub-region with an explicit source stride.
    public func update(region: RemoteRegion, width: Int, height: Int, bytesPerRow: Int, pixels: Data) {
        guard !region.isEmpty,
              width > 0, height > 0,
              region.isContained(inWidth: width, height: height),
              bytesPerRow >= region.width * 4,
              pixels.count >= bytesPerRow * region.height
        else { return }

        if width == frameWidth, height == frameHeight, texture != nil, !canPatchOnCPU {
            // The last draw may still be sampling these texels. A staging
            // texture lets the existing queue order the blit after the draw.
            if composePatch(region: region, width: width, height: height,
                            bytesPerRow: bytesPerRow, pixels: pixels) { return }

            if let softwareAccess {
                softwareAccess.waitForRecovery()
                guard waitForCompositeReadback() else { return }
            } else {
                // A decoder lease cannot be modified, even after its draw ends.
                guard let texture, waitForCompositeReadback(),
                      let image = Self.image(from: texture, opaque: false),
                      let baseline = image.dataProvider?.data
                else { return }
                updateFullFrame(width: width, height: height, pixels: baseline as Data)
                guard softwareAccess != nil else { return }
            }
        }
        let needsInitialization = texture == nil || frameWidth != width || frameHeight != height
        guard let texture = makeTextureIfNeeded(width: width, height: height) else { return }

        if needsInitialization {
            let zeros = Data(count: width * height * 4)
            zeros.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width * 4
                )
            }
        }

        let metalRegion = MTLRegionMake2D(region.x, region.y, region.width, region.height)
        pixels.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.replace(region: metalRegion, mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
        }
        didUpload()
    }

    private var canPatchOnCPU: Bool {
        guard softwareAccess?.isIdle == true else { return false }
        guard let compositeCommand else { return true }
        // Managed CPU storage is stale after a GPU patch. Continue blitting
        // there until a full upload or explicit readback synchronizes it.
        return compositeCommand.status == .completed &&
            (texture?.storageMode == .shared || compositeReadbackRevision == frameRevision)
    }

    private func composePatch(
        region: RemoteRegion, width: Int, height: Int, bytesPerRow: Int, pixels: Data
    ) -> Bool {
        guard let device, let commandQueue, let current = texture else { return false }
        let leasedBaseline = directFrame
        let destination: any MTLTexture
        if leasedBaseline != nil {
            if let compositeTarget {
                destination = compositeTarget
            } else {
                guard let target = allocateFramebufferTexture(
                    device: device, width: width, height: height
                ) else { return false }
                destination = target
            }
        } else {
            destination = current
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: region.width, height: region.height, mipmapped: false)
        descriptor.storageMode = destination.storageMode
        guard let patch = device.makeTexture(descriptor: descriptor),
              let command = commandQueue.makeCommandBuffer()
        else { return false }
        patch.label = "RemoteCanvasPatch"
        pixels.withUnsafeBytes { buffer in
            patch.replace(region: MTLRegionMake2D(0, 0, region.width, region.height), mipmapLevel: 0,
                          withBytes: buffer.baseAddress!, bytesPerRow: bytesPerRow)
        }

        command.label = "RemoteCanvasComposite"
        if let leasedBaseline {
            guard encodeCompositeBaseline(leasedBaseline.texture, into: destination, command: command)
            else { return false }
            command.addCompletedHandler { _ in withExtendedLifetime(leasedBaseline) {} }
        }
        guard encodeCompositePatch(patch, into: destination, region: region, command: command)
        else { return false }

        softwareAccess?.track(command)
        command.commit()
        if leasedBaseline != nil { compositeTarget = destination }
        texture = destination
        directFrame = nil
        compositeCommand = command
        compositeReadbackRevision = nil
        didUpload()
        return true
    }

    private func encodeCompositeBaseline(
        _ source: any MTLTexture, into destination: any MTLTexture, command: any MTLCommandBuffer
    ) -> Bool {
        guard let blit = command.makeBlitCommandEncoder() else { return false }
        blit.label = "RemoteCanvasCompositeBaseline"
        blit.copy(from: source, to: destination)
        blit.endEncoding()
        return true
    }

    private func encodeCompositePatch(
        _ source: any MTLTexture, into destination: any MTLTexture,
        region: RemoteRegion, command: any MTLCommandBuffer
    ) -> Bool {
        guard let blit = command.makeBlitCommandEncoder() else { return false }
        blit.label = "RemoteCanvasCompositePatch"
        blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                  sourceSize: MTLSize(width: region.width, height: region.height, depth: 1),
                  to: destination, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: region.x, y: region.y, z: 0))
        blit.endEncoding()
        return true
    }

    private func waitForCompositeReadback() -> Bool {
        guard let command = compositeCommand else { return true }
        if compositeReadbackRevision == frameRevision { return true }
        command.waitUntilCompleted()
        guard command.status == .completed else { return false }
        #if os(macOS)
        if let texture, texture.storageMode == .managed {
            guard let sync = commandQueue?.makeCommandBuffer(),
                  let blit = sync.makeBlitCommandEncoder() else { return false }
            blit.synchronize(resource: texture)
            blit.endEncoding()
            sync.commit()
            sync.waitUntilCompleted()
            guard sync.status == .completed else { return false }
        }
        #endif
        compositeReadbackRevision = frameRevision
        return true
    }

    private func didUpload() {
        frameRevision &+= 1
        #if DEBUG
        if let presentation, presentation.stage == .waiting { presentation.stage = .uploaded }
        #endif
        // Framebuffer rectangles can arrive back-to-back on the main actor.
        // Upload each one, then invalidate the host and mirrors together.
        guard !frameRedrawScheduled else { return }
        frameRedrawScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            frameRedrawScheduled = false
            redrawFrame()
        }
    }

    /// Discards the current frame, e.g. when a session disconnects.
    public func reset() {
        afterNextPresentation(nil)
        textureCrop = nil
        frameDiagnostics?.resetFrame()
        #if DEBUG
        presentation?.generation += 1
        presentation?.stage = .waiting
        #endif
        texture = nil
        softwareAccess = nil
        compositeTarget = nil
        recordedDirectPresentation = false
        directFrame = nil
        compositeCommand = nil
        compositeReadbackRevision = nil
        frameWidth = 0
        frameHeight = 0
        framePixelSize = nil
        redrawFrame()
    }

    /// Copies the latest frame into an immutable image, or returns nil when no
    /// frame has arrived yet.
    public func snapshot() -> CGImage? {
        guard let texture, frameWidth > 0, frameHeight > 0, waitForCompositeReadback() else { return nil }

        return Self.image(from: texture, opaque: false)
    }

    /// Read back only card-sized pixels, without copying the desktop to a full-sized CPU image.
    public func thumbnail(maxDimension: Int) -> CGImage? {
        guard let texture, let device, let commandQueue, maxDimension > 0 else { return nil }
        let longest = max(frameWidth, frameHeight)
        if longest <= maxDimension {
            guard waitForCompositeReadback() else { return nil }
            return Self.image(from: texture, opaque: true)
        }
        let width = max(1, frameWidth * maxDimension / longest)
        let height = max(1, frameHeight * maxDimension / longest)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderWrite, .shaderRead]
        #if os(macOS)
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        descriptor.storageMode = .shared
        #endif
        guard let scaled = device.makeTexture(descriptor: descriptor),
              let command = commandQueue.makeCommandBuffer() else { return nil }
        MPSImageBilinearScale(device: device).encode(commandBuffer: command, sourceTexture: texture,
                                                    destinationTexture: scaled)
        #if os(macOS)
        if scaled.storageMode == .managed {
            guard let blit = command.makeBlitCommandEncoder() else { return nil }
            blit.synchronize(resource: scaled)
            blit.endEncoding()
        }
        #endif
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { return nil }
        return Self.image(from: scaled, opaque: true)
    }

    private static func image(from texture: any MTLTexture, opaque: Bool) -> CGImage? {
        let frameWidth = texture.width
        let frameHeight = texture.height
        let bytesPerRow = frameWidth * 4
        var pixels = Data(count: bytesPerRow * frameHeight)
        let copied = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            texture.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, frameWidth, frameHeight),
                mipmapLevel: 0
            )
            return true
        }
        guard copied, let provider = CGDataProvider(data: pixels as CFData) else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: (opaque ? CGImageAlphaInfo.noneSkipFirst : .premultipliedFirst).rawValue)
            .union(.byteOrder32Little)
        return CGImage(
            width: frameWidth,
            height: frameHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Draws the latest frame into the supplied view.
    func draw(in view: MTKView, asMirror: Bool) {
        guard let pipeline, let commandQueue, let texture,
              let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable
        else { return }

        let target = view.drawableSize
        guard target.width > 0, target.height > 0,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        else { return }

        encoder.label = "RemoteCanvasDraw"
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)

        var uniforms = canvasUniforms(for: target, asMirror: asMirror)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        #if DEBUG
        if !asMirror, let presentation, presentation.stage == .uploaded {
            presentation.stage = .submitted
            // The simulator SDK exposes submission but no drawable presentation callback.
            #if !targetEnvironment(simulator)
            let generation = presentation.generation
            drawable.addPresentedHandler { [weak presentation] drawable in
                guard drawable.presentedTime > 0 else { return }
                Task { @MainActor in
                    guard let presentation, presentation.generation == generation else { return }
                    presentation.stage = .presented
                }
            }
            #endif
        }
        #endif
        #if !targetEnvironment(simulator)
        if !asMirror, let meter = frameDiagnostics, uniforms.size.x > 0, uniforms.size.y > 0 {
            let origin = uniforms.origin
            let size = uniforms.size
            let u0 = min(1, max(0, -origin.x / size.x))
            let v0 = min(1, max(0, -origin.y / size.y))
            let u1 = min(1, max(0, (1 - origin.x) / size.x))
            let v1 = min(1, max(0, (1 - origin.y) / size.y))
            let visible = CGRect(x: CGFloat(u0) * CGFloat(frameWidth), y: CGFloat(v0) * CGFloat(frameHeight),
                                 width: CGFloat(u1 - u0) * CGFloat(frameWidth), height: CGFloat(v1 - v0) * CGFloat(frameHeight))
            measurePresentation(of: texture, visible: visible, meter: meter,
                                command: commandBuffer, drawable: drawable)
        }
        if !asMirror, let id = presentationID {
            drawable.addPresentedHandler { [weak self] shown in
                let displayed = shown.presentedTime > 0
                Task { @MainActor in
                    guard let self, self.presentationID == id else { return }
                    guard displayed else {
                        #if os(macOS)
                        self.discardedDrawable = true
                        #endif
                        return
                    }
                    let callback = self.onPresentation
                    self.afterNextPresentation(nil)
                    callback?()
                }
            }
        }
        #endif
        if let directFrame {
            #if !targetEnvironment(simulator)
            if !asMirror, !recordedDirectPresentation {
                recordedDirectPresentation = true
                let logger = Self.logger
                drawable.addPresentedHandler { drawable in
                    if drawable.presentedTime > 0 {
                        logger.notice("Presented Metal decoder texture directly")
                    }
                }
            }
            #endif
            commandBuffer.addCompletedHandler { _ in withExtendedLifetime(directFrame) {} }
        }
        softwareAccess?.track(commandBuffer)
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    #if !targetEnvironment(simulator)
    private func measurePresentation(
        of texture: any MTLTexture, visible: CGRect, meter: FramePresentationMeter,
        command: any MTLCommandBuffer, drawable: any CAMetalDrawable
    ) {
        let bounds = visible.integral.intersection(CGRect(x: 0, y: 0, width: texture.width, height: texture.height))
        guard !bounds.isNull, !bounds.isEmpty,
              let sample = meter.beginSample(revision: frameRevision, bounds: bounds)
        else { return }
        drawable.addPresentedHandler { [weak meter] drawable in
            let time = drawable.presentedTime
            guard time > 0 else { return }
            Task { @MainActor in meter?.finishPresentation(sample.token, at: time) }
        }
        guard sample.needsHash else { return }
        guard let device, let fingerprintPipeline, let buffer = device.makeBuffer(length: FrameFingerprintReadback.byteCount, options: .storageModeShared),
              let encoder = command.makeComputeCommandEncoder()
        else {
            meter.finishHash(sample.token, fingerprint: nil)
            return
        }
        let readback = FrameFingerprintReadback(buffer: buffer)
        let width = Int(bounds.width), height = Int(bounds.height)
        var region = SIMD4(UInt32(bounds.minX), UInt32(bounds.minY), UInt32(width), UInt32(height))
        encoder.label = "RemoteCanvasFingerprint"
        encoder.setComputePipelineState(fingerprintPipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setBytes(&region, length: MemoryLayout.size(ofValue: region), index: 1)
        encoder.dispatchThreadgroups(MTLSize(width: FrameFingerprintReadback.blockCount, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: fingerprintPipeline.threadExecutionWidth,
                                                                    height: 1, depth: 1))
        encoder.endEncoding()

        command.addCompletedHandler { [weak meter] command in
            let fingerprint = command.status == .completed
                ? readback.fingerprint(width: width, height: height) : nil
            Task { @MainActor in meter?.finishHash(sample.token, fingerprint: fingerprint) }
        }
    }
    #endif

    /// Device exposed to the hosting view. Internal on purpose.
    var metalDevice: (any MTLDevice)? { device }

    // MARK: - Private

    private struct CanvasUniforms {
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
    }

    private func canvasUniforms(for target: CGSize, asMirror: Bool) -> CanvasUniforms {
        if !asMirror, var imageRect, containerSize.width > 0, containerSize.height > 0,
           imageRect.width > 0, imageRect.height > 0 {
            if let crop = textureCrop {
                imageRect = CGRect(
                    x: imageRect.minX + crop.minX * imageRect.width,
                    y: imageRect.minY + crop.minY * imageRect.height,
                    width: crop.width * imageRect.width,
                    height: crop.height * imageRect.height
                )
            }
            return CanvasUniforms(
                origin: SIMD2(
                    Float(imageRect.minX / containerSize.width),
                    Float(imageRect.minY / containerSize.height)
                ),
                size: SIMD2(
                    Float(imageRect.width / containerSize.width),
                    Float(imageRect.height / containerSize.height)
                )
            )
        }
        let scale = viewportScale(for: target, mode: asMirror ? .fit : contentMode)
        return CanvasUniforms(
            origin: SIMD2((1 - scale.x) / 2, (1 - scale.y) / 2),
            size: scale
        )
    }

    private func makeTextureIfNeeded(width: Int, height: Int) -> (any MTLTexture)? {
        guard let device else { return nil }
        guard width <= Self.maxTextureDimension, height <= Self.maxTextureDimension else {
            Self.logger.error(
                "Framebuffer \(width)x\(height) exceeds the \(Self.maxTextureDimension) texel limit"
            )
            return nil
        }
        if let softwareAccess, texture != nil, frameWidth == width, frameHeight == height {
            if !softwareAccess.isIdle {
                // A full upload needs no old pixels. Rotate instead of waiting
                // for the GPU; submitted commands retain the previous texture.
                if let replacement = allocateFramebufferTexture(device: device, width: width, height: height) {
                    self.texture = replacement
                    self.softwareAccess = FramebufferGPUAccess()
                } else {
                    softwareAccess.waitForRecovery()
                }
            }
            compositeCommand = nil
            compositeReadbackRevision = nil
            return self.texture
        }

        guard let newTexture = allocateFramebufferTexture(device: device, width: width, height: height)
        else { return nil }
        discardCompositeTargetIfResized(width: width, height: height)
        directFrame = nil
        compositeCommand = nil
        compositeReadbackRevision = nil
        softwareAccess = FramebufferGPUAccess()
        texture = newTexture
        frameWidth = width
        frameHeight = height
        framePixelSize = CGSize(width: width, height: height)
        return newTexture
    }

    private func discardCompositeTargetIfResized(width: Int, height: Int) {
        if let compositeTarget, compositeTarget.width != width || compositeTarget.height != height {
            self.compositeTarget = nil
        }
    }

    private func allocateFramebufferTexture(
        device: any MTLDevice, width: Int, height: Int
    ) -> (any MTLTexture)? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        #if os(macOS)
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        descriptor.storageMode = .shared
        #endif

        guard let newTexture = device.makeTexture(descriptor: descriptor) else {
            Self.logger.error("Unable to allocate a \(width)x\(height) remote framebuffer texture")
            return nil
        }
        newTexture.label = "RemoteFramebuffer"
        return newTexture
    }

    private func viewportScale(for target: CGSize, mode: RemoteContentMode) -> SIMD2<Float> {
        guard frameWidth > 0, frameHeight > 0 else { return SIMD2(1, 1) }
        let frameAspect = CGFloat(frameWidth) / CGFloat(frameHeight)
        let targetAspect = target.width / target.height

        switch mode {
        case .stretch:
            return SIMD2(1, 1)
        case .fit:
            // The quad shrinks on one axis and is letterboxed by the clear colour.
            if targetAspect > frameAspect {
                return SIMD2(Float(frameAspect / targetAspect), 1)
            }
            return SIMD2(1, Float(targetAspect / frameAspect))
        case .fill:
            // The quad grows past the drawable on one axis; clipping crops it.
            if targetAspect > frameAspect {
                return SIMD2(1, Float(targetAspect / frameAspect))
            }
            return SIMD2(Float(frameAspect / targetAspect), 1)
        }
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CanvasVertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct CanvasUniforms {
        float2 origin;
        float2 size;
    };

    vertex CanvasVertexOut canvasVertex(uint vertexID [[vertex_id]],
                                        constant CanvasUniforms &uniforms [[buffer(0)]]) {
        const float2 positions[3] = {
            float2(-1.0, -1.0),
            float2( 3.0, -1.0),
            float2(-1.0,  3.0)
        };
        // Full-screen triangle; screenUV is 0..1 over the visible viewport.
        const float2 screenUVs[3] = {
            float2(0.0, 1.0),
            float2(2.0, 1.0),
            float2(0.0, -1.0)
        };

        CanvasVertexOut out;
        out.position = float4(positions[vertexID], 0.0, 1.0);
        // Map the viewport onto the image rect. Coordinates outside 0..1 fall
        // in the letterbox and are discarded by the fragment stage.
        out.texCoord = (screenUVs[vertexID] - uniforms.origin) / uniforms.size;
        return out;
    }

    fragment float4 canvasFragment(CanvasVertexOut in [[stage_in]],
                                   texture2d<float> remoteTexture [[texture(0)]]) {
        if (in.texCoord.x < 0.0 || in.texCoord.x > 1.0 ||
            in.texCoord.y < 0.0 || in.texCoord.y > 1.0) {
            discard_fragment();
        }
        constexpr sampler remoteSampler(coord::normalized,
                                        address::clamp_to_edge,
                                        filter::linear);
        return remoteTexture.sample(remoteSampler, in.texCoord);
    }

    // One SIMD group per hash. Adjacent lanes read adjacent texels, and
    // only the 4 KB of reduced results returns to the CPU.
    kernel void canvasFingerprint(texture2d<float, access::read> texture [[texture(0)]],
                                  device uint *result [[buffer(0)]],
                                  constant uint4 &region [[buffer(1)]],
                                  uint block [[threadgroup_position_in_grid]],
                                  uint lane [[thread_index_in_simdgroup]],
                                  uint simdWidth [[threads_per_simdgroup]]) {
        const uint blockCount = 1024;
        uint count = region.z * region.w;
        uint hash = 2166136261u ^ lane;
        for (uint index = block * simdWidth + lane; index < count; index += blockCount * simdWidth) {
            uint2 coordinate = region.xy + uint2(index % region.z, index / region.z);
            uint4 pixel = uint4(round(texture.read(coordinate) * 255.0f));
            uint packed = pixel.x | (pixel.y << 8) | (pixel.z << 16) | (pixel.w << 24);
            hash = (hash ^ packed) * 16777619u;
        }
        hash = simd_xor(hash);
        if (lane == 0) result[block] = hash;
    }
    """
}

private struct FrameFingerprintReadback: @unchecked Sendable {
    static let blockCount = 1024
    static let byteCount = blockCount * MemoryLayout<UInt32>.stride
    let buffer: any MTLBuffer

    func fingerprint(width: Int, height: Int) -> FramePresentationMeter.Fingerprint {
        // Only called after completion of the sole GPU writer to this buffer.
        let bytes = UnsafeRawBufferPointer(start: buffer.contents(), count: Self.byteCount)
        var hash = SHA256()
        hash.update(bufferPointer: bytes)
        return .init(width: width, height: height, digest: hash.finalize())
    }
}

/// Intervals between distinct visible frames ending in this sample window.
/// A longer pause may reflect an idle desktop, so exclude it from both metrics.
public struct PresentationIntervals: Sendable {
    public private(set) var longCount = 0
    public private(set) var maximumMilliseconds: Double?

    fileprivate mutating func record(_ seconds: CFTimeInterval) {
        // Round away floating-point noise at the 100 and 500 ms boundaries.
        let microseconds = (seconds * 1_000_000).rounded()
        guard microseconds > 0, microseconds <= 500_000 else { return }
        if microseconds > 100_000 { longCount += 1 }
        maximumMilliseconds = max(maximumMilliseconds ?? 0, microseconds / 1_000)
    }
}

@MainActor
final class FramePresentationMeter {
    struct Fingerprint: Equatable, Sendable {
        let width: Int
        let height: Int
        let digest: SHA256.Digest
    }

    struct SampleToken: Hashable, Sendable {
        let generation: UInt64
        let id: UInt64
    }

    private struct Sample {
        let token: SampleToken
        let sequence: UInt64?
        let revision: UInt64
        let bounds: CGRect
        var awaitsHash: Bool
        var fingerprint: Fingerprint?
        var presentedTime: CFTimeInterval?
        var expired = false
    }

    private static let maximumDraws = 32
    private static let maximumHashes = 4
    let id = UUID()
    private var generation: UInt64 = 0
    private var nextID: UInt64 = 0
    private var pending: [Sample] = []
    private var activeHashes: Set<SampleToken> = []
    private var cached: (id: UInt64, revision: UInt64, bounds: CGRect, fingerprint: Fingerprint)?
    private var replacementGap = false
    private var distinctGap = false
    private var distinctUnknownUntil: CFTimeInterval = 0
    private var replacementsUnknownUntil: CFTimeInterval = 0
    private var lastSequence: UInt64?
    var sequence: UInt64?
    private var lastPresented: Fingerprint?
    private var lastDistinctTime: CFTimeInterval?
    private var intervals = PresentationIntervals()
    private var lastTime: CFTimeInterval = 0
    private var seen: UInt64 = 0
    private var skipped: UInt64 = 0

    var count: UInt64? { lastPresented != nil && CACurrentMediaTime() >= distinctUnknownUntil ? seen : nil }
    var replaced: UInt64? { lastSequence != nil && CACurrentMediaTime() >= replacementsUnknownUntil ? skipped : nil }

    func takeIntervals() -> PresentationIntervals? {
        // Keep the previous distinct timestamp across window boundaries.
        defer { intervals = PresentationIntervals() }
        return count == nil ? nil : intervals
    }

    func resetFrame() {
        generation &+= 1
        sequence = nil
        lastSequence = nil
        lastPresented = nil
        lastDistinctTime = nil
        intervals = PresentationIntervals()
        lastTime = 0
        pending.removeAll(keepingCapacity: true)
        cached = nil
        replacementGap = false
        distinctGap = false
        distinctUnknownUntil = 0
        replacementsUnknownUntil = 0
    }

    func beginSample(revision: UInt64, bounds: CGRect) -> (token: SampleToken, needsHash: Bool)? {
        guard pending.count < Self.maximumDraws else {
            // Ignore this group of samples until an ordered baseline can resume.
            generation &+= 1
            pending.removeAll(keepingCapacity: true)
            replacementGap = true
            distinctGap = true
            replacementsUnknownUntil = CACurrentMediaTime() + 1.1
            distinctUnknownUntil = replacementsUnknownUntil
            return nil
        }
        nextID &+= 1
        let token = SampleToken(generation: generation, id: nextID)
        let fingerprint = cached.flatMap { $0.revision == revision && $0.bounds == bounds ? $0.fingerprint : nil }
        let needsHash = fingerprint == nil && activeHashes.count < Self.maximumHashes
        if needsHash { activeHashes.insert(token) }
        pending.append(Sample(token: token, sequence: sequence, revision: revision, bounds: bounds,
                              awaitsHash: needsHash, fingerprint: fingerprint))
        Task { @MainActor [weak self] in
            // A submitted drawable can be discarded without a presentation callback.
            try? await Task.sleep(for: .milliseconds(500))
            self?.expire(token)
        }
        return (token, needsHash)
    }

    func finishHash(_ token: SampleToken, fingerprint: Fingerprint?) {
        guard activeHashes.remove(token) != nil,
              let index = pending.firstIndex(where: { $0.token == token }) else { return }
        pending[index].awaitsHash = false
        pending[index].fingerprint = fingerprint
        if let fingerprint, token.id > (cached?.id ?? 0) {
            cached = (token.id, pending[index].revision, pending[index].bounds, fingerprint)
        }
        drain()
    }

    func finishPresentation(_ token: SampleToken, at time: CFTimeInterval) {
        guard let index = pending.firstIndex(where: { $0.token == token }) else { return }
        pending[index].presentedTime = time
        drain()
    }

    func expire(_ token: SampleToken) {
        guard let index = pending.firstIndex(where: { $0.token == token }) else { return }
        pending[index].expired = true
        drain()
    }

    private func drain() {
        while let first = pending.first {
            guard first.expired || (first.presentedTime != nil && !first.awaitsHash) else { return }
            pending.removeFirst()
            guard let time = first.presentedTime else {
                // An unpresented drawable normally has no callback. Its sequence
                // may be counted as replaced once a later drawable presents.
                continue
            }
            guard time > lastTime else { continue }
            lastTime = time
            if replacementGap {
                lastSequence = first.sequence
                replacementGap = false
            } else if let sequence = first.sequence, sequence > (lastSequence ?? 0) {
                if let lastSequence { skipped += sequence - lastSequence - 1 }
                lastSequence = sequence
            }
            guard let fingerprint = first.fingerprint else {
                distinctGap = true
                distinctUnknownUntil = CACurrentMediaTime() + 1.1
                continue
            }
            if distinctGap {
                // A missed fingerprint breaks the interval, even if the next
                // observed frame matches the last one before the gap.
                lastDistinctTime = time
            } else if lastPresented != fingerprint {
                seen += 1
                if let lastDistinctTime { intervals.record(time - lastDistinctTime) }
                lastDistinctTime = time
            }
            lastPresented = fingerprint
            distinctGap = false
        }
    }
}
