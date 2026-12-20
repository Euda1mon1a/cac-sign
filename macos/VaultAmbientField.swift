import AppKit
import MetalKit
import SwiftUI

/// Domain-matched ambient palettes for the Ironbark Cryptographic Vault interface.
public enum VaultFieldMood: Int, CaseIterable, Sendable {
    case grove = 0        // Emerald burst / verified 3-reader consensus
    case mending = 1      // Calm seafoam-teal baseline
    case ironbark = 2     // Bronze-gold / active smart-card session
    case forge = 3        // Amber-orange / expiring certificate caution
    case wardIce = 4      // Frozen cyan-white / degraded check
    case wardCrimson = 5  // Frozen crimson-amber / verification failure or error

    public var palette: (UInt32, UInt32, UInt32) {
        switch self {
        case .grove:       (0x2ea06a, 0x6ce39a, 0xd8c870)
        case .mending:     (0x1f9e95, 0x56e0d2, 0xcdf5ef)
        case .ironbark:    (0xc98a2c, 0x3ec47d, 0xf7e1a0)
        case .forge:       (0xd9531e, 0xff8a2b, 0xffd166)
        case .wardIce:     (0x68bdf7, 0xe3f4ff, 0x357ad6)
        case .wardCrimson: (0xd93644, 0xff7b47, 0xffd199)
        }
    }

    public var isFrozen: Bool { self == .wardIce || self == .wardCrimson }
    public var accentColor: Color { Color(vaultHex: palette.1) }
    public var bronzeColor: Color { Color(vaultHex: 0xc98a2c) }
}

public enum VaultAmbientIntensity: String, CaseIterable, Identifiable, Sendable {
    case quiet, balanced, wild
    public var id: String { rawValue }
    public var label: String { rawValue.capitalized }

    public var gain: Float {
        switch self {
        case .quiet: 0.55
        case .balanced: 0.92
        case .wild: 1.25
        }
    }

    public var next: VaultAmbientIntensity {
        switch self {
        case .quiet: .balanced
        case .balanced: .wild
        case .wild: .quiet
        }
    }
}

public struct VaultAmbientBudget: Equatable, Sendable {
    public let fps: Int
    public let particleBudget: Float
    public let maxDimension: CGFloat
    public let paused: Bool

    /// Strictly local frame budget driven by user preference, macOS thermal state, and Reduce Motion.
    public static func evaluate(
        intensity: VaultAmbientIntensity = .balanced,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        reduceMotion: Bool = false
    ) -> VaultAmbientBudget {
        if reduceMotion || thermalState == .critical {
            return VaultAmbientBudget(fps: 0, particleBudget: 0, maxDimension: 560, paused: true)
        }
        if thermalState == .serious {
            return VaultAmbientBudget(fps: 8, particleBudget: 0.25, maxDimension: 640, paused: false)
        }
        if thermalState == .fair {
            return VaultAmbientBudget(fps: 15, particleBudget: 0.55, maxDimension: 780, paused: false)
        }
        switch intensity {
        case .quiet:    return VaultAmbientBudget(fps: 12, particleBudget: 0.5, maxDimension: 860, paused: false)
        case .balanced: return VaultAmbientBudget(fps: 20, particleBudget: 0.85, maxDimension: 960, paused: false)
        case .wild:     return VaultAmbientBudget(fps: 30, particleBudget: 1.0, maxDimension: 1080, paused: false)
        }
    }
}

public enum VaultAmbientShader {
    public static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 position [[position]]; float2 uv; };
    vertex V vaultFieldVertex(uint id [[vertex_id]]) {
        float2 p = float2((id << 1) & 2, id & 2);
        return { float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0), p };
    }
    static float hash21(float2 p) {
        float3 q = fract(p.xyx * float3(0.1031, 0.1030, 0.0973));
        q += dot(q, q.yzx + 33.33);
        return fract((q.x + q.y) * q.z);
    }
    static float noise2(float2 p) {
        float2 i = floor(p), f = fract(p);
        f = f * f * (3.0 - 2.0 * f);
        return mix(mix(hash21(i), hash21(i + float2(1, 0)), f.x),
                   mix(hash21(i + float2(0, 1)), hash21(i + float2(1, 1)), f.x), f.y);
    }
    static float fbm(float2 p) {
        const float2x2 rot = float2x2(float2(1.62, -1.23), float2(1.23, 1.62));
        float v = noise2(p) * 0.58; p = rot * p + 3.8;
        v += noise2(p) * 0.28; p = rot * p + 9.1;
        return v + noise2(p) * 0.14;
    }
    fragment float4 vaultFieldFragment(V in [[stage_in]], constant float4 *p [[buffer(0)]]) {
        // p[0]: (time, aspect, energy, gain)
        // p[1]: (particleBudget, burstAge, frozen, isDark)
        // p[2..4]: 3 RGB stops
        float2 uv = in.uv;
        float t = p[0].x, aspect = max(0.35, p[0].y), energy = saturate(p[0].z), gain = p[0].w;
        float budget = saturate(p[1].x), burstAge = max(0.0, p[1].y), frozen = step(0.5, p[1].z), isDark = p[1].w;
        float3 c0 = p[2].xyz, c1 = p[3].xyz, c2 = p[4].xyz;
        float flare = exp(-burstAge * 2.4);
        float tFlow = mix(t, 1.7, frozen);
        float dx = min(uv.x, 1.0 - uv.x) * aspect;
        float dy = min(uv.y, 1.0 - uv.y);
        float side = step(0.5, uv.x);
        float flow = fbm(float2(dx * 5.2 + side * 9.0, uv.y * 3.1 + tFlow * (0.09 + energy * 0.14)));
        float swirl = fbm(float2(dx * 8.4 - tFlow * 0.06, uv.y * 6.0 + flow * 1.9));
        float band = 0.048 + 0.075 * (energy + flare * 0.45) + (flow - 0.45) * 0.10;
        float edge = (1.0 - smoothstep(0.0, band, dx)) * 0.88 + (1.0 - smoothstep(0.0, 0.048 + flare * 0.036, dy)) * 0.50;
        float strand = smoothstep(0.42, 0.92, swirl) * edge;
        float3 hue = mix(c0, c1, smoothstep(0.2, 0.8, flow));
        hue = mix(hue, c2, smoothstep(0.55, 0.98, swirl + flare * 0.35));
        float2 cell = floor(float2(dx * 16.0, uv.y * 12.0 + tFlow * 0.85));
        float2 f = fract(float2(dx * 16.0, uv.y * 12.0 + tFlow * 0.85));
        float rnd = hash21(cell + side * 23.7);
        float on = step(1.0 - 0.22 * budget * (0.35 + energy), rnd);
        float d = length(f - (0.28 + 0.44 * float2(hash21(cell + 4.1), hash21(cell + 8.7))));
        float mote = on * exp(-d * 18.0) * (1.0 - smoothstep(0.0, 0.18, dx)) * (1.0 - frozen * 0.5);
        float strength = (edge * 0.30 + strand * 0.48 + mote * 0.80) * (0.32 + energy * 0.62 + flare * 0.62) * gain;
        float alpha = saturate(strength * mix(0.22, 0.62, isDark));
        float3 col = hue * alpha;
        return float4(col, alpha);
    }
    """
}

@MainActor final class VaultAmbientPipeline {
    static let shared = VaultAmbientPipeline()
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(maxCommandBufferCount: 2) else { return nil }
        do {
            let lib = try device.makeLibrary(source: VaultAmbientShader.source, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vaultFieldVertex")
            desc.fragmentFunction = lib.makeFunction(name: "vaultFieldFragment")
            let att = desc.colorAttachments[0]!
            att.pixelFormat = .bgra8Unorm
            att.isBlendingEnabled = true
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.pipeline = try device.makeRenderPipelineState(descriptor: desc)
            self.device = device
            self.queue = queue
        } catch {
            NSLog("VaultAmbientPipeline unavailable: %@", error.localizedDescription)
            return nil
        }
    }
}

final class VaultAmbientMTKView: MTKView, MTKViewDelegate {
    private let sharedPipeline: VaultAmbientPipeline
    private var mood: VaultFieldMood = .mending
    private var energy: Float = 0.2
    private var intensity: VaultAmbientIntensity = .balanced
    private var level: Float = 1.0
    private var budget = VaultAmbientBudget.evaluate()
    private var isDark = true
    private var startTime = CACurrentMediaTime()
    private var burstKey: UUID?
    private var burstTime = CACurrentMediaTime() - 10

    init(pipeline: VaultAmbientPipeline) {
        self.sharedPipeline = pipeline
        super.init(frame: .zero, device: pipeline.device)
        delegate = self
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColorMake(0, 0, 0, 0)
        layer?.isOpaque = false
        framebufferOnly = true
        enableSetNeedsDisplay = false
        preferredFramesPerSecond = 20
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateRunState),
            name: NSWindow.didChangeOcclusionStateNotification, object: nil
        )
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); updateDrawable() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateRunState() }

    private func updateDrawable() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let s = min(1.0, budget.maxDimension / max(bounds.width, bounds.height))
        drawableSize = CGSize(width: max(1, (bounds.width * s).rounded()), height: max(1, (bounds.height * s).rounded()))
    }

    @objc private func updateRunState() {
        let vis = (window?.occlusionState.contains(.visible) == true) && !isHiddenOrHasHiddenAncestor
        isPaused = budget.paused || !vis
        enableSetNeedsDisplay = isPaused
        if !isPaused { preferredFramesPerSecond = max(1, budget.fps) }
        else if vis { needsDisplay = true }
    }

    func update(
        mood: VaultFieldMood,
        energy: Float,
        intensity: VaultAmbientIntensity,
        level: Float = 1.0,
        reduceMotion: Bool,
        isDark: Bool,
        burstKey: UUID?
    ) {
        self.mood = mood
        self.energy = max(0, min(1, energy))
        self.intensity = intensity
        self.level = max(0.25, min(1.5, level))
        self.isDark = isDark
        self.budget = VaultAmbientBudget.evaluate(
            intensity: intensity,
            thermalState: ProcessInfo.processInfo.thermalState,
            reduceMotion: reduceMotion
        )
        if let burstKey, burstKey != self.burstKey {
            self.burstKey = burstKey
            self.burstTime = CACurrentMediaTime()
        }
        updateDrawable()
        updateRunState()
        if isPaused { needsDisplay = true }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let cmd = sharedPipeline.queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        func rgb(_ hex: UInt32) -> SIMD4<Float> {
            [Float((hex >> 16) & 255) / 255, Float((hex >> 8) & 255) / 255, Float(hex & 255) / 255, 1]
        }
        let now = CACurrentMediaTime()
        let pal = mood.palette
        var params: [SIMD4<Float>] = [
            [Float(now - startTime), Float(bounds.width / max(1, bounds.height)), energy, intensity.gain * level],
            [budget.particleBudget, Float(max(0, now - burstTime)), mood.isFrozen ? 1 : 0, isDark ? 1 : 0],
            rgb(pal.0), rgb(pal.1), rgb(pal.2),
        ]
        enc.setRenderPipelineState(sharedPipeline.pipeline)
        params.withUnsafeMutableBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }
}

public struct VaultAmbientFieldView: NSViewRepresentable {
    public var mood: VaultFieldMood
    public var energy: Double
    public var intensity: VaultAmbientIntensity
    public var level: Double
    public var burstKey: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    public init(
        mood: VaultFieldMood,
        energy: Double = 0.25,
        intensity: VaultAmbientIntensity = .balanced,
        level: Double = 1.0,
        burstKey: UUID? = nil
    ) {
        self.mood = mood
        self.energy = energy
        self.intensity = intensity
        self.level = min(1.5, max(0.25, level))
        self.burstKey = burstKey
    }

    public func makeNSView(context: Context) -> NSView {
        if let pipe = VaultAmbientPipeline.shared { return VaultAmbientMTKView(pipeline: pipe) }
        return NSView()
    }

    public func updateNSView(_ view: NSView, context: Context) {
        guard let mtk = view as? VaultAmbientMTKView else { return }
        mtk.update(
            mood: mood,
            energy: Float(energy),
            intensity: intensity,
            level: Float(level),
            reduceMotion: reduceMotion,
            isDark: colorScheme == .dark,
            burstKey: burstKey
        )
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        guard let mtk = nsView as? VaultAmbientMTKView else { return }
        mtk.isPaused = true
        mtk.delegate = nil
        NotificationCenter.default.removeObserver(mtk)
    }
}

/// Ambient aura controls: On/Off switch, continuous 0.25...1.5 slider, and Quiet/Balanced/Wild style picker.
public struct VaultAmbientControls: View {
    @Binding public var enabled: Bool
    @Binding public var level: Double
    @Binding public var intensity: VaultAmbientIntensity
    public var accent: Color

    public init(
        enabled: Binding<Bool>,
        level: Binding<Double>,
        intensity: Binding<VaultAmbientIntensity>,
        accent: Color = .accentColor
    ) {
        self._enabled = enabled
        self._level = level
        self._intensity = intensity
        self.accent = accent
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Ambient aura", isOn: $enabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(accent)
            if enabled {
                HStack(spacing: 8) {
                    Image(systemName: "sun.min")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $level, in: 0.25...1.5)
                        .tint(accent)
                        .accessibilityLabel("Ambient aura intensity")
                    Image(systemName: "sun.max")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(Int((level * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
                Picker("Style", selection: $intensity) {
                    ForEach(VaultAmbientIntensity.allCases) { item in
                        Text(item.label).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Ambient aura style")
            }
        }
    }
}

/// Compact 1-click toolbar popover button exposing `VaultAmbientControls`.
public struct VaultAmbientPopoverButton: View {
    @Binding public var enabled: Bool
    @Binding public var level: Double
    @Binding public var intensity: VaultAmbientIntensity
    public var accent: Color
    @State private var showing = false

    public init(
        enabled: Binding<Bool>,
        level: Binding<Double>,
        intensity: Binding<VaultAmbientIntensity>,
        accent: Color = .accentColor
    ) {
        self._enabled = enabled
        self._level = level
        self._intensity = intensity
        self.accent = accent
    }

    public var body: some View {
        Button {
            showing.toggle()
        } label: {
            Image(systemName: enabled ? "sparkles" : "eye.slash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(enabled ? accent : .secondary)
                .frame(width: 24, height: 24)
                .background(
                    (enabled ? accent : Color.primary).opacity(enabled ? 0.12 : 0.05),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke((enabled ? accent : Color.primary).opacity(enabled ? 0.3 : 0.12), lineWidth: 0.75)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(enabled ? "Ambient aura: \(intensity.label) · \(Int((level * 100).rounded()))%" : "Ambient aura off")
        .accessibilityLabel(enabled ? "Ambient aura controls" : "Ambient aura off")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VaultAmbientControls(enabled: $enabled, level: $level, intensity: $intensity, accent: accent)
                .padding(14)
                .frame(width: 264)
        }
    }
}

public extension View {
    func vaultAmbientField(
        mood: VaultFieldMood,
        energy: Double = 0.25,
        intensity: VaultAmbientIntensity = .balanced,
        level: Double = 1.0,
        enabled: Bool = true,
        burstKey: UUID? = nil
    ) -> some View {
        overlay {
            if enabled {
                VaultAmbientFieldView(
                    mood: mood,
                    energy: energy,
                    intensity: intensity,
                    level: level,
                    burstKey: burstKey
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            } else {
                EmptyView()
            }
        }
    }
}

public extension Color {
    init(vaultHex hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 255) / 255,
            green: Double((hex >> 8) & 255) / 255,
            blue: Double(hex & 255) / 255,
            opacity: 1
        )
    }
}
