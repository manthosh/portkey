import SwiftUI
import AVFoundation
import Network
import CoreMedia

@main
struct RemoteMacSpikeApp: App {
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark).persistentSystemOverlays(.hidden).statusBarHidden() } }
}

struct ContentView: View {
    @State private var host = UserDefaults.standard.string(forKey: "host") ?? "127.0.0.1:7878"
    @StateObject private var client = StreamClient()
    @State private var scrollScale = UserDefaults.standard.object(forKey: "scrollScale") as? Double ?? 1.0
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if client.connected {
                InputHost(client: client).ignoresSafeArea()
                Text(client.stats + (client.lastInput.isEmpty ? "" : "\n" + client.lastInput)).font(.system(size: 11, design: .monospaced)).padding(6)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6)).padding(8)
                    .onTapGesture(count: 2) { client.disconnect() }
            } else {
                VStack(spacing: 14) {
                    Text("Remote Mac spike").font(.title2.bold())
                    TextField("host:port", text: $host).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    HStack {
                        Text("Scroll speed").font(.footnote)
                        Slider(value: $scrollScale, in: 0.25...3, step: 0.25).frame(width: 180)
                            .onChange(of: scrollScale) { _, v in UserDefaults.standard.set(v, forKey: "scrollScale") }
                        Text(String(format: "%.2g×", scrollScale)).font(.footnote.monospacedDigit()).frame(width: 40)
                    }
                    Button("Connect") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    UserDefaults.standard.set(host, forKey: "host"); client.connect(host)
                }
                        .buttonStyle(.borderedProminent)
                    Text(client.status).font(.footnote).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            // spike convenience: `-autoconnect host:port` launch argument connects immediately
            if let i = CommandLine.arguments.firstIndex(of: "-autoconnect"), i + 1 < CommandLine.arguments.count {
                client.connect(CommandLine.arguments[i + 1])
            }
        }
    }
}

struct InputHost: UIViewRepresentable {
    let client: StreamClient
    func makeUIView(context: Context) -> InputView {
        let v = InputView(layer: client.layer)
        v.send = { [weak client] t, d in client?.sendInput(t, d) }
        v.videoSize = { [weak client] in client?.videoDims ?? .zero }
        v.log = { [weak client] s in DispatchQueue.main.async { client?.lastInput = s } }
        return v
    }
    func updateUIView(_ v: InputView, context: Context) {}
}

struct VideoView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> UIView {
        let v = LayerHost(); v.backgroundColor = .black; layer.videoGravity = .resizeAspect; v.layer.addSublayer(layer); v.hosted = layer; return v
    }
    func updateUIView(_ v: UIView, context: Context) {}
    final class LayerHost: UIView {
        var hosted: CALayer?
        override func layoutSubviews() { super.layoutSubviews(); hosted?.frame = bounds }
    }
}

final class StreamClient: ObservableObject {
    @Published var connected = false
    @Published var status = "Not connected"
    @Published var stats = ""
    @Published var lastInput = ""
    var videoDims = CGSize.zero
    func sendInput(_ type: UInt8, _ d: Data) { q.async { self.send(type, d) } }
    let layer = AVSampleBufferDisplayLayer()
    private var conn: NWConnection?
    private var format: CMVideoFormatDescription?
    private let q = DispatchQueue(label: "net")
    private var frames = 0, bytes = 0, lastTick = CACurrentMediaTime(), decodeErrors = 0
    private var lastArrive: UInt64 = 0, lastCap: UInt64 = 0, jitter: [Double] = [], enqMs: [Double] = []

    func connect(_ hostPort: String) {
        let parts = hostPort.split(separator: ":")
        guard parts.count == 2, let port = NWEndpoint.Port(String(parts[1])) else { status = "Use host:port"; return }
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        if CommandLine.arguments.contains("-iv") { params.serviceClass = .interactiveVideo }
        let c = NWConnection(host: NWEndpoint.Host(String(parts[0])), port: port, using: params)
        conn = c; status = "Connecting…"
        c.stateUpdateHandler = { [weak self] st in
            DispatchQueue.main.async {
                switch st {
                case .ready:
                    self?.connected = true; self?.status = "Connected"
                    self?.sendHello()
                case .failed(let e): self?.status = "Failed: \(e)"; self?.connected = false
                case .waiting(let e): self?.status = "Waiting: \(e)"
                case .cancelled: self?.connected = false
                default: break
                }
            }
        }
        c.start(queue: q)
        read(c)
    }
    // type 20 hello: the phone's real screen + window size so the Mac can size its display to match
    func sendHello() {
        let scr = UIScreen.main
        let win = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first
        let info = String(format: "screen %.0fx%.0f pt scale %.2f native %.0fx%.0f px nativeScale %.2f | window %.0fx%.0f safe %.0f,%.0f,%.0f,%.0f | %@",
                          scr.bounds.width, scr.bounds.height, scr.scale, scr.nativeBounds.width, scr.nativeBounds.height, scr.nativeScale,
                          win?.bounds.width ?? 0, win?.bounds.height ?? 0,
                          win?.safeAreaInsets.top ?? 0, win?.safeAreaInsets.left ?? 0, win?.safeAreaInsets.bottom ?? 0, win?.safeAreaInsets.right ?? 0,
                          UIDevice.current.model)
        q.async { self.send(20, Data(info.utf8)) }
    }
    func disconnect() { conn?.cancel(); conn = nil; connected = false; status = "Disconnected"; layer.sampleBufferRenderer.flush() }

    private func send(_ type: UInt8, _ payload: Data) {
        var m = Data([type]); var len = UInt32(payload.count).bigEndian
        m.append(Data(bytes: &len, count: 4)); m.append(payload)
        conn?.send(content: m, completion: .contentProcessed { _ in })
    }
    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] h, _, done, err in
            guard let self, let h, h.count == 5, err == nil, !done else {
                DispatchQueue.main.async { self?.connected = false; self?.status = "Connection closed" }; return }
            let type = h[h.startIndex]
            let len = Int(h.subdata(in: h.startIndex + 1 ..< h.startIndex + 5).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            c.receive(minimumIncompleteLength: len, maximumLength: len) { p, _, _, _ in
                self.handle(type, p ?? Data())
                self.read(c)
            }
        }
    }
    private func handle(_ type: UInt8, _ p: Data) {
        bytes += p.count + 5
        switch type {
        case 1: makeFormat(p)
        case 2: frame(p)
        case 4: send(12, p)            // pong
        default: break
        }
        let now = CACurrentMediaTime()
        if now - lastTick >= 1 {
            let s = String(format: "%d fps  %.1f Mb/s  %@  errors %d", frames, Double(bytes) * 8 / 1e6,
                           format.map { "\(CMVideoFormatDescriptionGetDimensions($0).width)x\(CMVideoFormatDescriptionGetDimensions($0).height)" } ?? "-", decodeErrors)
            let j = jitter.sorted()
            if !j.isEmpty {
                let r = String(format: "p50 %.1f p95 %.1f max %.1f ms, late>16ms %d, >50ms %d (n=%d) | enqueue max %.1f ms, >16ms %d",
                               j[j.count / 2], j[min(j.count - 1, j.count * 95 / 100)], j.last!,
                               j.filter { $0 > 16 }.count, j.filter { $0 > 50 }.count, j.count,
                               enqMs.max() ?? 0, enqMs.filter { $0 > 16 }.count)
                enqMs = []
                send(21, Data(r.utf8))
            }
            jitter = []
            frames = 0; bytes = 0; lastTick = now
            DispatchQueue.main.async { self.stats = s }
        }
    }
    private func makeFormat(_ p: Data) {
        var sets: [Data] = []; var i = p.startIndex
        while i + 4 <= p.endIndex {
            let n = Int(p.subdata(in: i ..< i + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }); i += 4
            sets.append(p.subdata(in: i ..< i + n)); i += n
        }
        guard sets.count >= 3 else { return }
        var fd: CMVideoFormatDescription?
        let ptrs = sets.map { d -> UnsafePointer<UInt8> in
            let m = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count); d.copyBytes(to: m, count: d.count); return UnsafePointer(m) }
        defer { ptrs.forEach { UnsafeMutablePointer(mutating: $0).deallocate() } }
        let sizes = sets.map { $0.count }
        let st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                                                                     parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
        if st == noErr, let fd {
            format = fd
            let d = CMVideoFormatDescriptionGetDimensions(fd); videoDims = CGSize(width: Int(d.width), height: Int(d.height))
        }
    }
    private func frame(_ p: Data) {
        guard let fd = format, p.count > 13 else { return }
        let base = p.startIndex
        let id = p.subdata(in: base ..< base + 4)
        let cap = p.subdata(in: base + 4 ..< base + 12).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        let arrive = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if lastArrive != 0 && cap > lastCap {
            // how much later this frame arrived than its capture spacing predicts
            jitter.append((Double(arrive &- lastArrive) - Double(cap - lastCap)) / 1e6)
        }
        lastArrive = arrive; lastCap = cap
        let nal = p.subdata(in: base + 13 ..< p.endIndex)
        var bb: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: nal.count, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: nal.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb)
        guard let bb else { return }
        nal.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: nal.count) }
        var sb: CMSampleBuffer?; var size = nal.count
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fd, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        guard let sb else { return }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(a) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush(); decodeErrors += 1 }
        let te = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        renderer.enqueue(sb)
        enqMs.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - te) / 1e6)
        frames += 1
        send(10, id)                    // ack after enqueue
    }
}
