// iMac as a second display. MacBook: `send`. iMac: open the app (`receive`), or run receiver.py on Linux.
import AVFoundation
import Cocoa
import Network
import ScreenCaptureKit
import VideoToolbox

let serviceType = "_imacdisplay._tcp"
let port: NWEndpoint.Port = 47800
let maxMessage = 32 << 20

func die(_ message: String) -> Never { print(message); exit(1) }

func tcp() -> NWParameters {
    let o = NWProtocolTCP.Options()
    o.noDelay = true
    // Notice a pulled cable within seconds, even while the screen is static.
    o.enableKeepalive = true
    o.keepaliveIdle = 2
    o.keepaliveInterval = 1
    o.keepaliveCount = 3
    o.connectionDropTime = 5
    return NWParameters(tls: nil, tcp: o)
}

func read(_ c: NWConnection, _ count: Int, _ done: @escaping (Data) -> Void) {
    c.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
        if let data, data.count == count { done(data) } else { c.cancel() }
    }
}

// MARK: - Wire format
// iMac -> MacBook, once: width, height, scale (UInt32 big-endian, panel pixels)
// MacBook -> iMac, per frame: UInt32 length, then UInt8 parameter set count,
// each set as UInt32 length + bytes, then the HEVC frame exactly as VideoToolbox emits it.

func be32(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) } }
func int(_ bytes: some Sequence<UInt8>) -> Int { bytes.reduce(0) { $0 << 8 | Int($1) } }

func pack(_ sample: CMSampleBuffer) -> Data? {
    guard let block = CMSampleBufferGetDataBuffer(sample),
          let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
    let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

    var sets: [Data] = []
    if keyframe {
        var count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        for i in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr else { return nil }
            sets.append(Data(bytes: pointer!, count: size))
        }
    }

    var frame = Data(count: CMBlockBufferGetDataLength(block))
    let copied = frame.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
    guard copied == noErr else { return nil }

    var body = Data([UInt8(sets.count)])
    for set in sets { body += be32(set.count) + set }
    body += frame
    return be32(body.count) + body
}

/// Returns nil for anything malformed. `format` carries over from the last keyframe.
func unpack(_ body: Data, format: inout CMVideoFormatDescription?) -> CMSampleBuffer? {
    var rest = body[...]
    guard let count = rest.popFirst() else { return nil }
    var sets: [NSData] = []
    for _ in 0..<count {
        guard rest.count >= 4 else { return nil }
        let size = int(rest.prefix(4))
        rest = rest.dropFirst(4)
        guard size > 0, rest.count >= size else { return nil }
        sets.append(Data(rest.prefix(size)) as NSData)
        rest = rest.dropFirst(size)
    }
    if !sets.isEmpty {
        format = nil
        withExtendedLifetime(sets) {
            _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count,
                parameterSetPointers: sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) },
                parameterSetSizes: sets.map(\.length), nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        }
    }
    guard let format, !rest.isEmpty else { return nil }

    let frame = Data(rest)
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: frame.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: frame.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    guard let block else { return nil }
    _ = frame.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count) }

    var sample: CMSampleBuffer?
    var size = frame.count
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
    if let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
        let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    return sample
}

func makeEncoder(_ width: Int, _ height: Int) -> VTCompressionSession {
    var session: VTCompressionSession?
    VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard let session else { die("No HEVC encoder for \(width)x\(height)") }
    let settings: [CFString: Any] = [
        kVTCompressionPropertyKey_RealTime: true,
        kVTCompressionPropertyKey_AllowFrameReordering: false,
        kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
        kVTCompressionPropertyKey_AverageBitRate: 150_000_000, // Thunderbolt has bandwidth to spare
        kVTCompressionPropertyKey_ExpectedFrameRate: 60,
        kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 5,
    ]
    VTSessionSetProperties(session, propertyDictionary: settings as CFDictionary)
    return session
}

// MARK: - iMac side

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { NSApp.terminate(nil) } } // Esc
}

final class Receiver: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let testSize: String? // --window [WxH]: run in a window and claim to be that panel
    let windowed: Bool
    let video = AVSampleBufferDisplayLayer()
    let status = NSTextField(labelWithString: "")
    var window: KeyWindow!
    var listener: NWListener!
    var connection: NWConnection?
    var format: CMVideoFormatDescription?
    var activity: NSObjectProtocol?
    var frames = 0

    init(windowed: Bool, testSize: String?) { self.windowed = windowed; self.testSize = testSize }

    func applicationDidFinishLaunching(_: Notification) {
        let screen = NSScreen.main!
        window = KeyWindow(contentRect: windowed ? NSRect(x: 80, y: 80, width: 960, height: 540) : screen.frame,
                           styleMask: windowed ? [.titled, .closable] : .borderless, backing: .buffered, defer: false)
        window.delegate = self
        window.backgroundColor = .black
        let content = window.contentView!
        let picture = NSView(frame: content.bounds)
        video.videoGravity = .resizeAspect
        picture.layer = video
        picture.wantsLayer = true
        picture.autoresizingMask = [.width, .height]
        status.textColor = .gray
        status.alignment = .center
        status.frame = NSRect(x: 0, y: content.bounds.midY - 12, width: content.bounds.width, height: 24)
        status.autoresizingMask = [.width, .minYMargin, .maxYMargin]
        content.addSubview(picture)
        content.addSubview(status)

        let menu = NSMenu(), item = NSMenuItem()
        menu.addItem(item)
        item.submenu = NSMenu()
        item.submenu!.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        if !windowed {
            NSApp.presentationOptions = [.hideDock, .hideMenuBar]
            NSCursor.hide()
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Acting as a display")
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if windowed { print("window", window.windowNumber) }
        idle()
        listen()
    }

    func windowWillClose(_: Notification) { NSApp.terminate(nil) }

    func idle() {
        video.flushAndRemoveImage()
        format = nil
        status.stringValue = "Waiting for the MacBook… (Esc to quit)"
        status.isHidden = false
    }

    func listen() {
        let parameters = tcp()
        parameters.allowLocalEndpointReuse = true
        parameters.prohibitedInterfaceTypes = [.wifi]
        do { listener = try NWListener(using: parameters, on: port) } catch { die("Cannot listen: \(error)") }
        listener.service = NWListener.Service(type: serviceType)
        listener.stateUpdateHandler = { [unowned self] state in
            if case .failed(let error) = state { status.stringValue = "Cannot listen: \(error.localizedDescription)" }
        }
        listener.newConnectionHandler = { [unowned self] new in
            guard connection == nil else { return new.cancel() }
            connection = new
            new.stateUpdateHandler = { [unowned self] state in
                switch state {
                case .ready: greet(new)
                case .failed: new.cancel()
                case .cancelled: connection = nil; print("disconnected after \(frames) frames"); frames = 0; idle()
                default: break
                }
            }
            new.start(queue: .main)
        }
        listener.start(queue: .main)
    }

    func greet(_ c: NWConnection) {
        let screen = window.screen ?? NSScreen.main!
        var scale = Int(screen.backingScaleFactor)
        var width = Int(screen.frame.width) * scale, height = Int(screen.frame.height) * scale
        if let parts = testSize?.split(separator: "x").compactMap({ Int($0) }), parts.count == 2 {
            (width, height, scale) = (parts[0], parts[1], 2)
        }
        c.send(content: be32(width) + be32(height) + be32(scale), completion: .idempotent)
        nextFrame(c)
    }

    func nextFrame(_ c: NWConnection) {
        read(c, 4) { [unowned self] header in
            let length = int(header)
            guard length > 0, length <= maxMessage else { return c.cancel() }
            read(c, length) { [unowned self] body in
                if let sample = unpack(body, format: &format) {
                    if video.status == .failed { video.flush() }
                    video.enqueue(sample)
                    status.isHidden = true
                    frames += 1
                }
                nextFrame(c)
            }
        }
    }
}

// MARK: - MacBook side

@available(macOS 12.3, *)
final class Sender: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "sender") // all state below is touched only here
    let maxWidth: Int
    var browser: NWBrowser?
    var connection: NWConnection?
    var display: CGVirtualDisplay?
    var stream: SCStream?
    var encoder: VTCompressionSession?
    var busy = 0
    var waiting: CMSampleBuffer? // newest frame held back while the link was busy
    var frames = 0, bytes = 0
    var timer: DispatchSourceTimer?

    init(maxWidth: Int) { self.maxWidth = maxWidth }

    func start(host: String?) {
        if let host { return connect(.hostPort(host: NWEndpoint.Host(host), port: port), over: nil) }
        print("Looking for the iMac on Thunderbolt…")
        let b = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
        browser = b
        b.browseResultsChangedHandler = { [unowned self] results, _ in
            guard connection == nil, !results.isEmpty else { return }
            // Screen contents go over the cable only, never to whatever answers on Wi-Fi.
            for result in results {
                if let link = result.interfaces.first(where: { $0.name == "bridge0" }) {
                    b.cancel()
                    return connect(result.endpoint, over: link)
                }
            }
            print("Found an iMac, but not over Thunderbolt. Check the cable, or pass its address: send <address>")
        }
        b.start(queue: queue)
    }

    func connect(_ endpoint: NWEndpoint, over link: NWInterface?) {
        let parameters = tcp()
        parameters.requiredInterface = link
        let c = NWConnection(to: endpoint, using: parameters)
        connection = c
        c.stateUpdateHandler = { [unowned self] state in
            switch state {
            case .ready:
                read(c, 12) { [unowned self] hello in
                    let width = int(hello.prefix(4)), height = int(hello.dropFirst(4).prefix(4)), scale = int(hello.suffix(4))
                    guard (640...8192).contains(width), (480...8192).contains(height), (1...2).contains(scale) else { die("Bad reply from the iMac") }
                    setUp(width, height, scale)
                    // Nothing more is expected; this only notices the iMac app quitting.
                    c.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in die("The iMac disconnected") }
                }
            case .waiting(let error): print("Waiting for the iMac: \(error)")
            case .failed(let error): die("Connection lost: \(error)")
            case .cancelled: die("The iMac disconnected")
            default: break
            }
        }
        c.start(queue: queue)
    }

    func setUp(_ width: Int, _ height: Int, _ scale: Int) {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = queue
        descriptor.name = "iMac"
        descriptor.maxPixelsWide = UInt32(width)
        descriptor.maxPixelsHigh = UInt32(height)
        let millimeters = width > 4096 ? 597 : 476 // 27" or 21.5"
        descriptor.sizeInMillimeters = CGSize(width: millimeters, height: millimeters * height / width)
        descriptor.vendorID = 0x1D07 // fixed IDs, so macOS remembers where you put the display
        descriptor.productID = 1
        descriptor.serialNum = 1
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = scale == 2 ? 1 : 0
        settings.modes = [CGVirtualDisplayMode(width: numericCast(width / scale), height: numericCast(height / scale), refreshRate: 60)]
        guard let virtual = CGVirtualDisplay(descriptor: descriptor), virtual.apply(settings) else { die("macOS refused to create the virtual display") }
        display = virtual

        let outWidth = min(width, maxWidth) & ~1, outHeight = (height * outWidth / width) & ~1 // 4:2:0 needs even sizes
        encoder = makeEncoder(outWidth, outHeight)
        print("iMac panel \(width)x\(height), streaming \(outWidth)x\(outHeight)")
        capture(virtual.displayID, outWidth, outHeight, tries: 40)
    }

    func capture(_ id: CGDirectDisplayID, _ width: Int, _ height: Int, tries: Int) {
        SCShareableContent.getWithCompletionHandler { [unowned self] content, error in
            queue.asyncAfter(deadline: .now() + 0.25) { [unowned self] in
                guard let screen = content?.displays.first(where: { $0.displayID == id }) else {
                    if tries == 0 { die("The virtual display never appeared: \(error?.localizedDescription ?? "not listed")") }
                    return capture(id, width, height, tries: tries - 1)
                }
                let config = SCStreamConfiguration()
                config.width = width
                config.height = height
                config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
                config.queueDepth = 5
                let s = SCStream(filter: SCContentFilter(display: screen, excludingWindows: []), configuration: config, delegate: self)
                do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) } catch { die("Capture failed: \(error)") }
                s.startCapture { if let e = $0 { die("Capture failed: \(e.localizedDescription)") } }
                stream = s
                report()
                print("Connected. Arrange the \"iMac\" display in System Settings > Displays. Ctrl-C to stop.")
            }
        }
    }

    func report() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [unowned self] in
            if frames > 0 { print("\(frames / 5) fps, \(bytes * 8 / 5_000_000) Mbit/s") }
            (frames, bytes) = (0, 0)
        }
        t.resume()
        timer = t
    }

    func stream(_: SCStream, didStopWithError error: Error) { die("Capture stopped: \(error.localizedDescription)") }

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        guard type == .screen, info?.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
              CMSampleBufferGetImageBuffer(sample) != nil else { return }
        // Skip before encoding, never after: dropping an encoded frame corrupts the picture.
        if busy < 3 { waiting = nil; encode(sample) } else { waiting = sample }
    }

    func encode(_ sample: CMSampleBuffer) {
        busy += 1
        let result = VTCompressionSessionEncodeFrame(encoder!, imageBuffer: CMSampleBufferGetImageBuffer(sample)!, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [unowned self] status, _, encoded in
            queue.async { [unowned self] in
                guard status == noErr, let encoded, let data = pack(encoded) else {
                    if status != noErr { print("Encode failed: \(status)") }
                    return finished()
                }
                connection!.send(content: data, completion: .contentProcessed { [unowned self] _ in
                    frames += 1
                    bytes += data.count
                    finished()
                })
            }
        }
        if result != noErr { print("Encode failed: \(result)"); busy -= 1 }
    }

    func finished() {
        busy -= 1
        if let sample = waiting, busy < 3 { waiting = nil; encode(sample) }
    }
}

// MARK: - Self-check: encode -> pack -> unpack -> decode, at 4K

func selftest() {
    let width = 4096, height = 2304, total = 60
    let encoder = makeEncoder(width, height)
    var pixels: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
    var messages: [Data] = []
    let encodeStart = Date()
    for i in 0..<total {
        VTCompressionSessionEncodeFrame(encoder, imageBuffer: pixels!, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, encoded in
            precondition(status == noErr, "encode \(status)")
            messages.append(pack(encoded!)!)
        }
    }
    VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
    let encodeFps = Double(total) / -encodeStart.timeIntervalSinceNow

    var format: CMVideoFormatDescription?
    var decoder: VTDecompressionSession?
    var decoded = 0
    let decodeStart = Date()
    for message in messages {
        precondition(int(message.prefix(4)) == message.count - 4, "bad length prefix")
        let sample = unpack(message.dropFirst(4), format: &format)!
        if decoder == nil { VTDecompressionSessionCreate(allocator: nil, formatDescription: format!, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &decoder) }
        VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            precondition(status == noErr && CVPixelBufferGetWidth(image!) == width, "decode \(status)")
            decoded += 1
        }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(decoder!)
    let decodeFps = Double(total) / -decodeStart.timeIntervalSinceNow
    precondition(decoded == total, "decoded \(decoded) of \(total)")

    var none: CMVideoFormatDescription?
    precondition(unpack(Data(), format: &none) == nil)
    precondition(unpack(Data([3, 0, 0]), format: &none) == nil)
    precondition(unpack(Data([1, 255, 255, 255, 255, 0]), format: &none) == nil)
    precondition(unpack(Data([0, 1, 2, 3]), format: &none) == nil) // frame before any keyframe
    print("ok: 4K round trip, encode \(Int(encodeFps)) fps, decode \(Int(decodeFps)) fps")
}

// MARK: - Entry

setlinebuf(stdout)
var arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    let value = arguments[i + 1]
    arguments.removeSubrange(i...(i + 1))
    return value
}

switch arguments.first {
case "selftest":
    selftest()
case "send":
    guard #available(macOS 12.3, *) else { die("Sending needs macOS 12.3 or later") }
    guard CGPreflightScreenCaptureAccess() else {
        CGRequestScreenCaptureAccess()
        die("Allow Screen Recording for your terminal in System Settings > Privacy & Security, then run this again.")
    }
    let maxWidth = option("--width").flatMap(Int.init) ?? 4096 // 5K encodes below 60 fps on an M3
    let sender = Sender(maxWidth: max(640, maxWidth))
    sender.queue.async { sender.start(host: arguments.dropFirst().first) }
    RunLoop.main.run()
default: // Finder launches with no arguments
    let windowed = arguments.contains("--window")
    let app = NSApplication.shared
    let receiver = Receiver(windowed: windowed, testSize: option("--window"))
    app.delegate = receiver
    app.setActivationPolicy(.regular)
    app.run()
}
