import MetalKit
import SwiftUI

/// The assistant's face: a drop of ebru, the Turkish art of floating ink on water.
///
/// It's drawn the way a master makes a "hatip" flower. Rings of ink are dropped inside each other, then a
/// needle is pulled through them. The needle strokes are the real ones from the mathematics of marbling
/// (each displaces the ink along its path, fading with distance), so the state shows in the pattern:
/// calm rings asleep, ripples while listening, a pinwheel while thinking, petals while speaking, and a
/// drop pulled to a point while it is using the mouse.
struct DropView: NSViewRepresentable {
    let phase: Assistant.Phase
    let level: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> DropRenderer? { DropRenderer() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator?.device)
        view.delegate = context.coordinator
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 60
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator?.isStill = reduceMotion
        context.coordinator?.show(DropLook(phase), level: level, in: view)
    }
}

/// Everything that differs between states. Moving from one to another blends all of it.
struct DropLook: Equatable {
    var inks: [SIMD4<Float>]
    /// How far the needle pulls the rings outwards into petals.
    var petals: Float = 0
    /// How far the rings are twisted into a pinwheel.
    var twist: Float = 0
    /// Waves running outwards.
    var ripple: Float = 0
    /// How far the drop is drawn out towards the top left, like a pointer.
    var point: Float = 0
    var speed: Float = 0

    init(_ phase: Assistant.Phase) {
        func ink(_ r: Float, _ g: Float, _ b: Float) -> SIMD4<Float> { SIMD4(r, g, b, 1) }
        switch phase {
        case .asleep:
            inks = [ink(0.36, 0.40, 0.45), ink(0.82, 0.85, 0.87), ink(0.22, 0.25, 0.30), ink(0.58, 0.63, 0.68)]
            speed = 0.05
        case .listening:
            inks = [ink(0.05, 0.62, 0.62), ink(0.93, 0.97, 0.96), ink(0.02, 0.35, 0.41), ink(0.42, 0.82, 0.80)]
            (ripple, speed) = (1, 0.5)
        case .thinking:
            inks = [ink(0.93, 0.68, 0.09), ink(0.99, 0.96, 0.88), ink(0.52, 0.27, 0.05), ink(0.98, 0.84, 0.42)]
            (petals, twist, speed) = (0.16, 1, 0.9)
        case .speaking:
            inks = [ink(0.16, 0.27, 0.62), ink(0.93, 0.95, 0.99), ink(0.07, 0.11, 0.33), ink(0.48, 0.62, 0.90)]
            (petals, speed) = (0.26, 0.25)
        case .acting:
            inks = [ink(0.80, 0.10, 0.20), ink(0.99, 0.94, 0.93), ink(0.40, 0.03, 0.10), ink(0.94, 0.52, 0.52)]
            (point, speed) = (1, 0.3)
        }
    }

    mutating func approach(_ goal: DropLook, by share: Float) {
        for index in inks.indices { inks[index] += (goal.inks[index] - inks[index]) * share }
        petals += (goal.petals - petals) * share
        twist += (goal.twist - twist) * share
        ripple += (goal.ripple - ripple) * share
        point += (goal.point - point) * share
        speed += (goal.speed - speed) * share
    }

    func isClose(to other: DropLook) -> Bool {
        zip(inks, other.inks).allSatisfy { simd_distance($0, $1) < 0.004 } && abs(petals - other.petals) + abs(twist - other.twist) + abs(ripple - other.ripple) + abs(point - other.point) < 0.01
    }
}

final class DropRenderer: NSObject, MTKViewDelegate {
    private struct Uniforms {
        var inks: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        var time: Float
        var level: Float
        var petals: Float
        var twist: Float
        var ripple: Float
        var point: Float
        var pixel: Float
    }

    let device: any MTLDevice
    /// Someone who has asked the system for less motion gets the pattern without the movement.
    var isStill = false
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLRenderPipelineState
    private var look = DropLook(.asleep)
    private var goal = DropLook(.asleep)
    private var level: Float = 0
    private var levelGoal: Float = 0
    private var time: Float = 0
    private var last = CACurrentMediaTime()

    init?(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue(), let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "drop_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "drop_fragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        (self.device, self.queue, self.pipeline) = (device, queue, pipeline)
    }

    func show(_ look: DropLook, level: Float, in view: MTKView) {
        goal = look
        levelGoal = level
        if view.isPaused {
            last = CACurrentMediaTime()
            view.isPaused = false
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        advance(Float(min(now - last, 0.1)))
        last = now
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable, let buffer = queue.makeCommandBuffer() else { return }
        encode(into: buffer, pass, size: Float(view.drawableSize.width))
        buffer.present(drawable)
        buffer.commit()
        // Nothing moves while it sleeps, so nothing has to be drawn.
        if goal == DropLook(.asleep), look.isClose(to: goal), level < 0.01 { view.isPaused = true }
    }

    func advance(_ seconds: Float) {
        look.approach(goal, by: min(seconds * 7, 1))
        // Quick to rise and slow to fall, like a surface that has been touched.
        level += (levelGoal - level) * min(seconds * (levelGoal > level ? 22 : 7), 1)
        if !isStill { time += seconds * look.speed }
    }

    private func encode(into buffer: any MTLCommandBuffer, _ pass: MTLRenderPassDescriptor, size: Float) {
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var uniforms = Uniforms(
            inks: (look.inks[0], look.inks[1], look.inks[2], look.inks[3]), time: time, level: isStill ? 0 : level,
            petals: look.petals, twist: look.twist, ripple: look.ripple, point: look.point, pixel: 2 / max(size, 1))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    /// A still picture of one state, for looking at the design.
    func picture(of phase: Assistant.Phase, level: Float, seconds: Float, size: Int) -> CGImage? {
        goal = DropLook(phase)
        look = goal
        self.level = level
        levelGoal = level
        time = seconds * look.speed
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor), let buffer = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        encode(into: buffer, pass, size: Float(size))
        buffer.commit()
        buffer.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        texture.getBytes(&bytes, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGContext(data: &bytes, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)?.makeImage()
    }

    private static let shader = """
        #include <metal_stdlib>
        using namespace metal;

        struct Corner { float4 position [[position]]; float2 at; };
        struct Uniforms { float4 inks[4]; float time, level, petals, twist, ripple, point, pixel; };

        vertex Corner drop_vertex(uint id [[vertex_id]]) {
            float2 corner = float2((id << 1) & 2, id & 2);
            return { float4(corner * 2 - 1, 0, 1), corner * 2 - 1 };
        }

        // Where the ink at p was before a needle was pulled from the centre along `way`.
        static float2 undo_stroke(float2 p, float2 way, float pull, float width) {
            float along = dot(p, way);
            float away = abs(p.x * way.y - p.y * way.x);
            return p - way * pull * exp(-away / width) * smoothstep(0.0, 0.35, along);
        }

        fragment float4 drop_fragment(Corner in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
            // Petals reach outwards, so make room for them.
            float pull = u.petals * (0.55 + 1.3 * u.level);
            float2 p = in.at * (1.0 + 0.95 * pull);

            // The point: ink dragged towards the top left, as far as the edge.
            p = undo_stroke(p, normalize(float2(-0.72, 0.69)), u.point * (0.30 + 0.08 * u.level), 0.34);

            float r = length(p);
            // Turning rings, strongest halfway out: the pinwheel.
            float turn = u.time * 1.4 + u.twist * 1.5 * exp(-abs(r - 0.30) / 0.34);
            float2 q = float2(p.x * cos(turn) - p.y * sin(turn), p.x * sin(turn) + p.y * cos(turn));

            // Petals: strokes outwards, with strokes inwards between them.
            for (int i = 0; i < 5; i++) {
                float a = 6.2832 * float(i) / 5.0;
                q = undo_stroke(q, float2(cos(a), sin(a)), pull, 0.13);
                q = undo_stroke(q, float2(cos(a + 0.6283), sin(a + 0.6283)), -pull * 0.7, 0.10);
            }

            float ring = length(q);
            // No hand drops ink in perfect circles.
            float a = atan2(q.y, q.x);
            ring *= 1.0 + 0.030 * sin(2.0 * a + 1.0 + u.time * 0.7) + 0.022 * sin(3.0 * a - 0.6 - u.time * 0.5);
            ring += u.ripple * (0.012 + 0.075 * u.level) * sin(ring * 17.0 - u.time * 13.0);

            float edge = 0.86 + 0.05 * u.level;
            float soft = u.pixel * 1.3 * (1.0 + 0.95 * pull);
            // From the middle out. The pale ring is bare water showing between two inks.
            float limits[5] = { 0.17, 0.27, 0.50, 0.60, 0.74 };
            float3 inks[6] = { u.inks[2].rgb, u.inks[1].rgb, u.inks[0].rgb, u.inks[3].rgb, u.inks[1].rgb, u.inks[0].rgb };
            float3 color = inks[0];
            for (int i = 0; i < 5; i++) color = mix(color, inks[i + 1], smoothstep(limits[i] - soft, limits[i] + soft, ring));
            // Ink gathers and darkens at the rim of a drop.
            color = mix(color, u.inks[2].rgb, 0.75 * smoothstep(edge - 0.07, edge, ring));

            float alpha = 1.0 - smoothstep(edge - soft, edge + soft, ring);
            return float4(color * alpha, alpha);
        }
        """
}
