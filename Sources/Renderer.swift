import Foundation
import Metal
import MetalFX
import QuartzCore
import simd

private let maxFramesInFlight = 3
private let sampleCount = 4

private struct Vertex {
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    var color: SIMD3<Float>
    var uv: SIMD2<Float>
}

private struct Uniforms {
    var viewProjectionMatrix: simd_float4x4 = matrix_identity_float4x4
    var modelViewProjectionMatrix: simd_float4x4 = matrix_identity_float4x4
    var modelMatrix: simd_float4x4 = matrix_identity_float4x4
    var lightDirection = SIMD3<Float>(0.5, 0.8, 0.4)
    var time: Float = 0
    var exposure: Float = 1
    var bloomStrength: Float = 0
    var demoTopic: UInt32 = 1
    var featureFlags: UInt32 = 0
}

private struct PostProcessParams {
    var edgeStrength: Float = 0
    var sceneMix: Float = 1
    var bloomStrength: Float = 0
    var particleStrength: Float = 0
    var temporalBlend: Float = 0
    var exposure: Float = 1
    var texelSize = SIMD2<Float>(1, 1)
}

private struct InstanceData {
    var modelMatrix: simd_float4x4 = matrix_identity_float4x4
    var tint = SIMD3<Float>(1, 1, 1)
    var pad: Float = 0
}

private func matrixTranslation(_ tx: Float, _ ty: Float, _ tz: Float) -> simd_float4x4 {
    simd_float4x4(columns: (
        SIMD4<Float>(1, 0, 0, 0),
        SIMD4<Float>(0, 1, 0, 0),
        SIMD4<Float>(0, 0, 1, 0),
        SIMD4<Float>(tx, ty, tz, 1)
    ))
}

private func matrixRotation(_ angle: Float, _ axis: SIMD3<Float>) -> simd_float4x4 {
    let n = simd_normalize(axis)
    let x = n.x
    let y = n.y
    let z = n.z
    let c = cosf(angle)
    let s = sinf(angle)
    let t = 1.0 - c
    return simd_float4x4(columns: (
        SIMD4<Float>(t * x * x + c,     t * x * y - s * z, t * x * z + s * y, 0),
        SIMD4<Float>(t * x * y + s * z, t * y * y + c,     t * y * z - s * x, 0),
        SIMD4<Float>(t * x * z - s * y, t * y * z + s * x, t * z * z + c,     0),
        SIMD4<Float>(0, 0, 0, 1)
    ))
}

private func matrixPerspective(_ fovYRadians: Float, _ aspect: Float, _ nearZ: Float, _ farZ: Float) -> simd_float4x4 {
    let ys = 1.0 / tanf(fovYRadians * 0.5)
    let xs = ys / aspect
    let zs = farZ / (nearZ - farZ)
    return simd_float4x4(columns: (
        SIMD4<Float>(xs, 0, 0, 0),
        SIMD4<Float>(0, ys, 0, 0),
        SIMD4<Float>(0, 0, zs, -1),
        SIMD4<Float>(0, 0, zs * nearZ, 0)
    ))
}

private func bytesPerPixel(_ format: MTLPixelFormat) -> Int {
    switch format {
    case .bgra8Unorm, .rgba8Unorm, .depth32Float:
        return 4
    case .rgba16Float:
        return 8
    default:
        return 0
    }
}

private func estimatedTextureBytes(_ texture: MTLTexture?) -> UInt64 {
    guard let texture else { return 0 }
    let bpp = bytesPerPixel(texture.pixelFormat)
    guard bpp > 0 else { return 0 }
    let sampleCount = max(1, texture.sampleCount)
    let levelCount = max(1, texture.mipmapLevelCount)
    var total: UInt64 = 0
    for level in 0..<levelCount {
        let w = max(1, texture.width >> level)
        let h = max(1, texture.height >> level)
        total += UInt64(w * h * bpp * sampleCount)
    }
    return total
}

final class Renderer: NSObject {
    private let metalLayer: CAMetalLayer
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue

    private let scenePipelineState: MTLRenderPipelineState
    private let sceneICBPipelineState: MTLRenderPipelineState?
    private let scenePBRPipelineState: MTLRenderPipelineState
    private let sceneShadowPipelineState: MTLRenderPipelineState
    private let sceneArgumentBufferPipelineState: MTLRenderPipelineState
    private let postPipelineState: MTLRenderPipelineState
    private let edgeComputePipelineState: MTLComputePipelineState
    private let brightExtractPipelineState: MTLComputePipelineState
    private let blurPipelineState: MTLComputePipelineState
    private let particlePipelineState: MTLComputePipelineState
    private let downsamplePipelineState: MTLComputePipelineState
    private let upscalePipelineState: MTLComputePipelineState
    private let depthState: MTLDepthStencilState
    private let samplerState: MTLSamplerState
    private let anisoSamplerState: MTLSamplerState

    private let materialArgumentEncoder: MTLArgumentEncoder
    private let materialArgumentBuffer: MTLBuffer

    private let indirectCommandBuffer: MTLIndirectCommandBuffer?
    private let sharedEvent: MTLSharedEvent?

    private let vertexBuffer: MTLBuffer
    private let indexBuffer: MTLBuffer
    private let instanceBuffer: MTLBuffer
    private let indexCount: Int
    private let uniformBuffers: [MTLBuffer]

    private let albedoTexture: MTLTexture
    private let normalTexture: MTLTexture

    private var sceneMSAATexture: MTLTexture?
    private var sceneResolveTexture: MTLTexture?
    private var sceneDepthTexture: MTLTexture?
    private var edgeTexture: MTLTexture?
    private var bloomTextureA: MTLTexture?
    private var bloomTextureB: MTLTexture?
    private var particleTexture: MTLTexture?
    private var historyTexture: MTLTexture?
    private var halfResTexture: MTLTexture?
    private var upscaledTexture: MTLTexture?

    private var frameIndex = 0
    private let inFlightSemaphore = DispatchSemaphore(value: maxFramesInFlight)
    private let startTime = CFAbsoluteTimeGetCurrent()
    private let statsLock = NSLock()
    private var historyValid = false
    private let supportsRayTracing: Bool
    private var captureNextFrame = false
    private var spatialScaler: MTLFXSpatialScaler?

    private(set) var demoTopic: MetalDemoTopic = .resourceMemory
    private var errorExample = false
    private var userTimeScaleGain: Float = 1.0
    private var userEdgeGain: Float = 1.0
    private var userExposureGain: Float = 1.0

    private var lastStats = MetalDemoRuntimeStats()
    private var lastScenePathSummary = "Standard Direct"
    private var lastPostPathSummary = "Post Composite"
    private var lastUpscalePathSummary = "Off"
    private var lastRuntimeFallbackSummary = "No"

    init?(layer: CAMetalLayer) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return nil
        }
        self.metalLayer = layer
        self.device = device
        self.commandQueue = commandQueue

        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false

        guard let library = try? device.makeDefaultLibrary(bundle: .main) else {
            return nil
        }

        guard let sceneVertex = library.makeFunction(name: "scene_vertex"),
              let sceneFragmentICB = library.makeFunction(name: "scene_fragment_icb"),
              let postVertex = library.makeFunction(name: "post_vertex"),
              let postFragment = library.makeFunction(name: "post_fragment"),
              let edgeKernel = library.makeFunction(name: "edge_detect_kernel"),
              let brightKernel = library.makeFunction(name: "bright_extract_kernel"),
              let blurKernel = library.makeFunction(name: "blur_kernel"),
              let particleKernel = library.makeFunction(name: "particle_overlay_kernel"),
              let downsampleKernel = library.makeFunction(name: "downsample_half_kernel"),
              let upscaleKernel = library.makeFunction(name: "upscale_linear_kernel") else {
            return nil
        }

        func makeSceneFragment(usePBR: Bool, useShadow: Bool, useArg: Bool) -> MTLFunction? {
            let constants = MTLFunctionConstantValues()
            var p = usePBR
            var s = useShadow
            var a = useArg
            constants.setConstantValue(&p, type: .bool, index: 0)
            constants.setConstantValue(&s, type: .bool, index: 1)
            constants.setConstantValue(&a, type: .bool, index: 2)
            return try? library.makeFunction(name: "scene_fragment", constantValues: constants)
        }

        guard let sceneFragmentBase = makeSceneFragment(usePBR: false, useShadow: false, useArg: false),
              let sceneFragmentPBR = makeSceneFragment(usePBR: true, useShadow: false, useArg: false),
              let sceneFragmentShadow = makeSceneFragment(usePBR: false, useShadow: true, useArg: false),
              let sceneFragmentArg = makeSceneFragment(usePBR: false, useShadow: false, useArg: true) else {
            return nil
        }

        let sceneDescriptor = MTLRenderPipelineDescriptor()
        sceneDescriptor.vertexFunction = sceneVertex
        sceneDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        sceneDescriptor.depthAttachmentPixelFormat = .depth32Float
        sceneDescriptor.rasterSampleCount = sampleCount

        do {
            sceneDescriptor.fragmentFunction = sceneFragmentBase
            scenePipelineState = try device.makeRenderPipelineState(descriptor: sceneDescriptor)

            let icbDescriptor = sceneDescriptor.copy() as! MTLRenderPipelineDescriptor
            icbDescriptor.fragmentFunction = sceneFragmentICB
            icbDescriptor.supportIndirectCommandBuffers = true
            sceneICBPipelineState = try? device.makeRenderPipelineState(descriptor: icbDescriptor)

            sceneDescriptor.fragmentFunction = sceneFragmentPBR
            scenePBRPipelineState = try device.makeRenderPipelineState(descriptor: sceneDescriptor)

            sceneDescriptor.fragmentFunction = sceneFragmentShadow
            sceneShadowPipelineState = try device.makeRenderPipelineState(descriptor: sceneDescriptor)

            sceneDescriptor.fragmentFunction = sceneFragmentArg
            sceneArgumentBufferPipelineState = try device.makeRenderPipelineState(descriptor: sceneDescriptor)

            let postDescriptor = MTLRenderPipelineDescriptor()
            postDescriptor.vertexFunction = postVertex
            postDescriptor.fragmentFunction = postFragment
            postDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            postPipelineState = try device.makeRenderPipelineState(descriptor: postDescriptor)

            edgeComputePipelineState = try device.makeComputePipelineState(function: edgeKernel)
            brightExtractPipelineState = try device.makeComputePipelineState(function: brightKernel)
            blurPipelineState = try device.makeComputePipelineState(function: blurKernel)
            particlePipelineState = try device.makeComputePipelineState(function: particleKernel)
            downsamplePipelineState = try device.makeComputePipelineState(function: downsampleKernel)
            upscalePipelineState = try device.makeComputePipelineState(function: upscaleKernel)
        } catch {
            return nil
        }

                let materialArgumentEncoder = sceneFragmentArg.makeArgumentEncoder(bufferIndex: 2)
                guard let materialArgumentBuffer = device.makeBuffer(length: materialArgumentEncoder.encodedLength, options: .storageModeShared) else {
            return nil
        }
        self.materialArgumentEncoder = materialArgumentEncoder
        self.materialArgumentBuffer = materialArgumentBuffer

        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .less
        depthDescriptor.isDepthWriteEnabled = true
        guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else { return nil }
        self.depthState = depthState

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .repeat
        samplerDescriptor.tAddressMode = .repeat
        guard let samplerState = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
        self.samplerState = samplerState

        let anisoDescriptor = MTLSamplerDescriptor()
        anisoDescriptor.minFilter = .linear
        anisoDescriptor.magFilter = .linear
        anisoDescriptor.sAddressMode = .repeat
        anisoDescriptor.tAddressMode = .repeat
        anisoDescriptor.maxAnisotropy = 8
        guard let anisoSamplerState = device.makeSamplerState(descriptor: anisoDescriptor) else { return nil }
        self.anisoSamplerState = anisoSamplerState

        if #available(macOS 10.14, *) {
            self.sharedEvent = device.makeSharedEvent()
        } else {
            self.sharedEvent = nil
        }
        if #available(macOS 11.0, *) {
            self.supportsRayTracing = device.supportsRaytracing
        } else {
            self.supportsRayTracing = false
        }

        let icbDescriptor = MTLIndirectCommandBufferDescriptor()
        icbDescriptor.commandTypes = .drawIndexed
        icbDescriptor.inheritPipelineState = true
        icbDescriptor.inheritBuffers = true
        icbDescriptor.maxVertexBufferBindCount = 0
        icbDescriptor.maxFragmentBufferBindCount = 0
        self.indirectCommandBuffer = device.makeIndirectCommandBuffer(descriptor: icbDescriptor, maxCommandCount: 3, options: [])

        let cubeVertices: [Vertex] = [
            Vertex(position: [-1,-1, 1], normal: [ 0, 0, 1], color: [0.95,0.95,0.95], uv: [0,0]),
            Vertex(position: [ 1,-1, 1], normal: [ 0, 0, 1], color: [0.95,0.95,0.95], uv: [1,0]),
            Vertex(position: [ 1, 1, 1], normal: [ 0, 0, 1], color: [0.95,0.95,0.95], uv: [1,1]),
            Vertex(position: [-1, 1, 1], normal: [ 0, 0, 1], color: [0.95,0.95,0.95], uv: [0,1]),
            Vertex(position: [ 1,-1,-1], normal: [ 0, 0,-1], color: [0.95,0.95,0.95], uv: [0,0]),
            Vertex(position: [-1,-1,-1], normal: [ 0, 0,-1], color: [0.95,0.95,0.95], uv: [1,0]),
            Vertex(position: [-1, 1,-1], normal: [ 0, 0,-1], color: [0.95,0.95,0.95], uv: [1,1]),
            Vertex(position: [ 1, 1,-1], normal: [ 0, 0,-1], color: [0.95,0.95,0.95], uv: [0,1]),
            Vertex(position: [-1,-1,-1], normal: [-1, 0, 0], color: [0.95,0.95,0.95], uv: [0,0]),
            Vertex(position: [-1,-1, 1], normal: [-1, 0, 0], color: [0.95,0.95,0.95], uv: [1,0]),
            Vertex(position: [-1, 1, 1], normal: [-1, 0, 0], color: [0.95,0.95,0.95], uv: [1,1]),
            Vertex(position: [-1, 1,-1], normal: [-1, 0, 0], color: [0.95,0.95,0.95], uv: [0,1]),
            Vertex(position: [ 1,-1, 1], normal: [ 1, 0, 0], color: [0.95,0.95,0.95], uv: [0,0]),
            Vertex(position: [ 1,-1,-1], normal: [ 1, 0, 0], color: [0.95,0.95,0.95], uv: [1,0]),
            Vertex(position: [ 1, 1,-1], normal: [ 1, 0, 0], color: [0.95,0.95,0.95], uv: [1,1]),
            Vertex(position: [ 1, 1, 1], normal: [ 1, 0, 0], color: [0.95,0.95,0.95], uv: [0,1]),
            Vertex(position: [-1, 1, 1], normal: [ 0, 1, 0], color: [0.95,0.95,0.95], uv: [0,0]),
            Vertex(position: [ 1, 1, 1], normal: [ 0, 1, 0], color: [0.95,0.95,0.95], uv: [1,0]),
            Vertex(position: [ 1, 1,-1], normal: [ 0, 1, 0], color: [0.95,0.95,0.95], uv: [1,1]),
            Vertex(position: [-1, 1,-1], normal: [ 0, 1, 0], color: [0.95,0.95,0.95], uv: [0,1]),
            Vertex(position: [-1,-1,-1], normal: [ 0,-1, 0], color: [0.95,0.95,0.95], uv: [0,0]),
            Vertex(position: [ 1,-1,-1], normal: [ 0,-1, 0], color: [0.95,0.95,0.95], uv: [1,0]),
            Vertex(position: [ 1,-1, 1], normal: [ 0,-1, 0], color: [0.95,0.95,0.95], uv: [1,1]),
            Vertex(position: [-1,-1, 1], normal: [ 0,-1, 0], color: [0.95,0.95,0.95], uv: [0,1])
        ]
        let cubeIndices: [UInt16] = [
            0, 1, 2, 2, 3, 0,
            4, 5, 6, 6, 7, 4,
            8, 9, 10, 10, 11, 8,
            12, 13, 14, 14, 15, 12,
            16, 17, 18, 18, 19, 16,
            20, 21, 22, 22, 23, 20
        ]

        guard let vertexStaging = device.makeBuffer(bytes: cubeVertices, length: MemoryLayout<Vertex>.stride * cubeVertices.count, options: .storageModeShared),
              let indexStaging = device.makeBuffer(bytes: cubeIndices, length: MemoryLayout<UInt16>.stride * cubeIndices.count, options: .storageModeShared),
              let vertexBuffer = device.makeBuffer(length: MemoryLayout<Vertex>.stride * cubeVertices.count, options: .storageModePrivate),
              let indexBuffer = device.makeBuffer(length: MemoryLayout<UInt16>.stride * cubeIndices.count, options: .storageModePrivate),
              let instanceBuffer = device.makeBuffer(length: MemoryLayout<InstanceData>.stride * 3, options: .storageModeShared) else {
            return nil
        }
        self.vertexBuffer = vertexBuffer
        self.indexBuffer = indexBuffer
        self.instanceBuffer = instanceBuffer
        self.indexCount = cubeIndices.count

        var uniformBuffers: [MTLBuffer] = []
        for _ in 0..<maxFramesInFlight {
            guard let buffer = device.makeBuffer(length: MemoryLayout<Uniforms>.stride, options: .storageModeShared) else {
                return nil
            }
            uniformBuffers.append(buffer)
        }
        self.uniformBuffers = uniformBuffers

        guard let albedoTexture = Renderer.createAlbedoTexture(device: device),
              let normalTexture = Renderer.createNormalTexture(device: device) else {
            return nil
        }
        self.albedoTexture = albedoTexture
        self.normalTexture = normalTexture

        materialArgumentEncoder.setArgumentBuffer(materialArgumentBuffer, offset: 0)
        materialArgumentEncoder.setTexture(albedoTexture, index: 0)
        materialArgumentEncoder.setTexture(normalTexture, index: 1)

        guard let setupCommandBuffer = commandQueue.makeCommandBuffer(),
              let blitEncoder = setupCommandBuffer.makeBlitCommandEncoder() else {
            return nil
        }
        blitEncoder.copy(from: vertexStaging, sourceOffset: 0, to: vertexBuffer, destinationOffset: 0, size: MemoryLayout<Vertex>.stride * cubeVertices.count)
        blitEncoder.copy(from: indexStaging, sourceOffset: 0, to: indexBuffer, destinationOffset: 0, size: MemoryLayout<UInt16>.stride * cubeIndices.count)
        blitEncoder.generateMipmaps(for: albedoTexture)
        blitEncoder.generateMipmaps(for: normalTexture)
        blitEncoder.endEncoding()
        setupCommandBuffer.commit()
        setupCommandBuffer.waitUntilCompleted()

        if let indirectCommandBuffer {
            for commandIndex in 0..<3 {
                let command = indirectCommandBuffer.indirectRenderCommandAt(commandIndex)
                command.drawIndexedPrimitives(.triangle,
                                              indexCount: indexCount,
                                              indexType: .uint16,
                                              indexBuffer: indexBuffer,
                                              indexBufferOffset: 0,
                                              instanceCount: 1,
                                              baseVertex: 0,
                                              baseInstance: commandIndex)
            }
        }

        super.init()
    }

    func setDemoTopic(_ topic: MetalDemoTopic) {
        demoTopic = topic
    }

    func demoTopicTitle() -> String {
        demoTopic.title
    }

    func setErrorExampleEnabled(_ enabled: Bool) {
        errorExample = enabled
    }

    func errorExampleEnabled() -> Bool {
        errorExample
    }

    func setUserParameterTimeScale(_ timeScale: Float, edgeGain: Float, exposureGain: Float) {
        userTimeScaleGain = min(max(timeScale, 0.25), 3.0)
        userEdgeGain = min(max(edgeGain, 0.1), 3.0)
        userExposureGain = min(max(exposureGain, 0.25), 3.0)
    }

    func runtimeStats() -> MetalDemoRuntimeStats {
        statsLock.lock()
        defer { statsLock.unlock() }
        return lastStats
    }

    func requestOneFrameCapture() {
        captureNextFrame = true
    }

    func scenePathSummary() -> String { lastScenePathSummary }
    func postPathSummary() -> String { lastPostPathSummary }
    func upscalePathSummary() -> String { lastUpscalePathSummary }
    func runtimeFallbackSummary() -> String { lastRuntimeFallbackSummary }

    func errorExampleSummary() -> String {
        switch demoTopic {
        case .resourceMemory: return "每帧强制重建渲染目标，模拟资源抖动导致的卡顿。"
        case .argumentBuffer: return "故意放大后期混合参数，观察绑定/合成配置错误导致的画面过曝。"
        case .functionConstants: return "缩短变体切换周期，观察频繁路径切换导致的视觉不稳定。"
        case .indirectCommandBuffer: return "3 条 ICB 命令对应 3 个对象，观察 CPU 编码路径收敛。"
        case .parallelEncoding: return "提升时间缩放与计算负载，观察 CPU 编码与 GPU 并发失衡。"
        case .deferredLike: return "边缘权重过高，演示 deferred 合成参数失衡带来的伪影。"
        case .shadowing: return "阴影混合过重，展示可见性计算错误对暗部层次的破坏。"
        case .pbr: return "曝光和高光增强过量，展示 BRDF 参数超界导致的能量不守恒。"
        case .hdrBloomTAA: return "高 bloom + 高 temporal，演示拖影和过亮 bloom 的典型错误。"
        case .computeParticles: return "提升粒子强度并增加计算轮次，观察填充率与合成瓶颈。"
        case .textureAdvanced: return "纹理边缘权重拉高，演示采样过滤配置不合理造成的锯齿。"
        case .syncAndScheduling: return "增加 GPU 压力，观察调度节奏不匹配时的帧时抖动。"
        case .rayTracing: return "在回退路径上叠加负载，演示能力探测与降级策略不足的问题。"
        case .metalFXLike: return "提升 temporal 与曝光，演示上采样链路中的鬼影和光晕。"
        case .profiling: return "增加冗余 compute 轮次；按 C 触发单帧 GPU Capture 观察热点阶段。"
        }
    }

    private static func createAlbedoTexture(device: MTLDevice) -> MTLTexture? {
        let size = 256
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: true)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let checker = (((x / 32) + (y / 32)) % 2) == 0
                let u = Float(x) / Float(size - 1)
                let v = Float(y) / Float(size - 1)
                let r = checker ? (0.2 + 0.7 * u) : (0.1 + 0.3 * v)
                let g = checker ? (0.4 + 0.4 * v) : (0.2 + 0.5 * u)
                let b = checker ? (0.8 - 0.5 * u) : (0.15 + 0.45 * v)
                let i = (y * size + x) * 4
                pixels[i + 0] = UInt8(max(0, min(255, Int(r * 255))))
                pixels[i + 1] = UInt8(max(0, min(255, Int(g * 255))))
                pixels[i + 2] = UInt8(max(0, min(255, Int(b * 255))))
                pixels[i + 3] = 255
            }
        }
        texture.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0, withBytes: pixels, bytesPerRow: size * 4)
        return texture
    }

    private static func createNormalTexture(device: MTLDevice) -> MTLTexture? {
        let size = 256
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: true)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let u = (Float(x) / Float(size - 1)) * 2.0 - 1.0
                let v = (Float(y) / Float(size - 1)) * 2.0 - 1.0
                let nx = sinf(u * 9.0) * 0.35
                let ny = cosf(v * 9.0) * 0.35
                let nz = sqrtf(max(1.0 - nx * nx - ny * ny, 0.0))
                let i = (y * size + x) * 4
                pixels[i + 0] = UInt8(max(0, min(255, Int((nx * 0.5 + 0.5) * 255))))
                pixels[i + 1] = UInt8(max(0, min(255, Int((ny * 0.5 + 0.5) * 255))))
                pixels[i + 2] = UInt8(max(0, min(255, Int((nz * 0.5 + 0.5) * 255))))
                pixels[i + 3] = 255
            }
        }
        texture.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0, withBytes: pixels, bytesPerRow: size * 4)
        return texture
    }

    private func ensureRenderTargets(for drawable: CAMetalDrawable) {
        let width = drawable.texture.width
        let height = drawable.texture.height
        if let sceneResolveTexture,
           sceneResolveTexture.width == width,
           sceneResolveTexture.height == height {
            return
        }

        let sceneMSAADesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        sceneMSAADesc.textureType = .type2DMultisample
        sceneMSAADesc.sampleCount = sampleCount
        sceneMSAADesc.storageMode = .private
        sceneMSAADesc.usage = .renderTarget
        sceneMSAATexture = device.makeTexture(descriptor: sceneMSAADesc)

        let sceneResolveDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        sceneResolveDesc.storageMode = .private
        sceneResolveDesc.usage = [.renderTarget, .shaderRead]
        sceneResolveTexture = device.makeTexture(descriptor: sceneResolveDesc)

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        depthDesc.textureType = .type2DMultisample
        depthDesc.sampleCount = sampleCount
        depthDesc.storageMode = .private
        depthDesc.usage = .renderTarget
        sceneDepthTexture = device.makeTexture(descriptor: depthDesc)

        let edgeDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        edgeDesc.storageMode = .private
        edgeDesc.usage = [.shaderRead, .shaderWrite]
        edgeTexture = device.makeTexture(descriptor: edgeDesc)

        let halfWidth = max(1, width / 2)
        let halfHeight = max(1, height / 2)

        let bloomDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: halfWidth, height: halfHeight, mipmapped: false)
        bloomDesc.storageMode = .private
        bloomDesc.usage = [.shaderRead, .shaderWrite]
        bloomTextureA = device.makeTexture(descriptor: bloomDesc)
        bloomTextureB = device.makeTexture(descriptor: bloomDesc)

        let particleDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: halfWidth, height: halfHeight, mipmapped: false)
        particleDesc.storageMode = .private
        particleDesc.usage = [.shaderRead, .shaderWrite]
        particleTexture = device.makeTexture(descriptor: particleDesc)

        let historyDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        historyDesc.storageMode = .private
        historyDesc.usage = [.shaderRead, .shaderWrite]
        historyTexture = device.makeTexture(descriptor: historyDesc)

        let halfDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: halfWidth, height: halfHeight, mipmapped: false)
        halfDesc.storageMode = .private
        halfDesc.usage = [.shaderRead, .shaderWrite]
        halfResTexture = device.makeTexture(descriptor: halfDesc)

        let upscaledDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        upscaledDesc.storageMode = .private
        upscaledDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        upscaledTexture = device.makeTexture(descriptor: upscaledDesc)

        if #available(macOS 13.0, *) {
            let desc = MTLFXSpatialScalerDescriptor()
            desc.inputWidth = halfWidth
            desc.inputHeight = halfHeight
            desc.outputWidth = width
            desc.outputHeight = height
            desc.colorTextureFormat = .rgba16Float
            desc.outputTextureFormat = .rgba16Float
            desc.colorProcessingMode = .perceptual
            spatialScaler = desc.makeSpatialScaler(device: device)
        } else {
            spatialScaler = nil
        }
        historyValid = false
    }

    private func estimatedVideoMemoryBytes() -> UInt64 {
        var total: UInt64 = 0
        total += estimatedTextureBytes(sceneMSAATexture)
        total += estimatedTextureBytes(sceneResolveTexture)
        total += estimatedTextureBytes(sceneDepthTexture)
        total += estimatedTextureBytes(edgeTexture)
        total += estimatedTextureBytes(bloomTextureA)
        total += estimatedTextureBytes(bloomTextureB)
        total += estimatedTextureBytes(particleTexture)
        total += estimatedTextureBytes(historyTexture)
        total += estimatedTextureBytes(halfResTexture)
        total += estimatedTextureBytes(upscaledTexture)
        total += estimatedTextureBytes(albedoTexture)
        total += estimatedTextureBytes(normalTexture)
        total += UInt64(vertexBuffer.length + indexBuffer.length + instanceBuffer.length + materialArgumentBuffer.length)
        for uniformBuffer in uniformBuffers {
            total += UInt64(uniformBuffer.length)
        }
        return total
    }

    private func dispatch2D(_ encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        encoder.setComputePipelineState(pipeline)
        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        let tg = MTLSize(width: tw, height: th, depth: 1)
        let grid = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: tg)
    }

    func render() {
        let cpuStart = CFAbsoluteTimeGetCurrent()
        inFlightSemaphore.wait()

        guard let drawable = metalLayer.nextDrawable() else {
            inFlightSemaphore.signal()
            return
        }
        ensureRenderTargets(for: drawable)
        guard let sceneMSAATexture,
              let sceneResolveTexture,
              let sceneDepthTexture,
              let edgeTexture,
              let bloomTextureA,
              let bloomTextureB,
              let particleTexture,
              let historyTexture,
              let halfResTexture,
              let upscaledTexture,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            inFlightSemaphore.signal()
            return
        }

        var didStartCapture = false
        if captureNextFrame {
            captureNextFrame = false
            let captureManager = MTLCaptureManager.shared()
            let descriptor = MTLCaptureDescriptor()
            descriptor.captureObject = device
            descriptor.destination = .gpuTraceDocument
            descriptor.outputURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("MetalDemoSwift_frame.gputrace")
            if (try? captureManager.startCapture(with: descriptor)) != nil {
                didStartCapture = true
            }
        }

        let bufferIndex = frameIndex % maxFramesInFlight
        frameIndex += 1

        let elapsedBase = Float(CFAbsoluteTimeGetCurrent() - startTime)
        var timeScale: Float = 1.0
        var edgeStrength: Float = 0.9
        var sceneMix: Float = 1.0
        var exposure: Float = 1.0
        var bloomStrength: Float = 0.0
        var particleStrength: Float = 0.0
        var temporalBlend: Float = 0.0
        var clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0)
        var extraStressPasses: Int = 0

        let useArgumentShader = demoTopic == .argumentBuffer
        let useICB = demoTopic == .indirectCommandBuffer && sceneICBPipelineState != nil && indirectCommandBuffer != nil
        let useParallel = demoTopic == .parallelEncoding
        let useDeferredLike = demoTopic == .deferredLike
        var useShadow = demoTopic == .shadowing
        var usePBR = demoTopic == .pbr
        let useBloom = demoTopic == .hdrBloomTAA
        let useParticles = demoTopic == .computeParticles
        let useAnisoSampler = demoTopic == .textureAdvanced
        let useSyncScheduling = demoTopic == .syncAndScheduling
        let useRayTracingTopic = demoTopic == .rayTracing
        let useUpscale = demoTopic == .metalFXLike
        let useProfiling = demoTopic == .profiling

        if demoTopic == .functionConstants {
            usePBR = fmodf(elapsedBase, 4.0) > 2.0
            useShadow = !usePBR
            edgeStrength = 0.25
        }

        switch demoTopic {
        case .resourceMemory:
            clearColor = MTLClearColor(red: 0.03, green: 0.06, blue: 0.10, alpha: 1.0)
        case .argumentBuffer:
            clearColor = MTLClearColor(red: 0.08, green: 0.06, blue: 0.03, alpha: 1.0)
            edgeStrength = 0.45
        case .indirectCommandBuffer:
            timeScale = 1.25
            clearColor = MTLClearColor(red: 0.02, green: 0.02, blue: 0.05, alpha: 1.0)
        case .parallelEncoding:
            timeScale = 1.4
            sceneMix = 0.95
        case .deferredLike:
            edgeStrength = 1.2
            sceneMix = 0.90
        case .shadowing:
            edgeStrength = 0.35
            sceneMix = 0.85
        case .pbr:
            exposure = 1.25
        case .hdrBloomTAA:
            edgeStrength = 0.02
            bloomStrength = 0.08
            temporalBlend = 0.0
        case .computeParticles:
            edgeStrength = 0.65
            particleStrength = 0.45
            sceneMix = 0.95
        case .textureAdvanced:
            clearColor = MTLClearColor(red: 0.02, green: 0.08, blue: 0.07, alpha: 1.0)
        case .syncAndScheduling:
            timeScale = 0.65
        case .rayTracing:
            edgeStrength = supportsRayTracing ? 0.10 : 1.1
            exposure = supportsRayTracing ? 1.3 : 1.0
        case .metalFXLike:
            sceneMix = 0.82
            exposure = 1.3
            temporalBlend = historyValid ? 0.6 : 0.0
        case .profiling:
            edgeStrength = 1.0
            sceneMix = 0.96
        case .functionConstants:
            break
        }

        if errorExample {
            switch demoTopic {
            case .resourceMemory:
                extraStressPasses = 1
            case .argumentBuffer:
                sceneMix = 1.25
                edgeStrength = 1.8
            case .functionConstants:
                timeScale = 2.2
            case .indirectCommandBuffer:
                extraStressPasses = 2
            case .parallelEncoding:
                timeScale = 2.4
                extraStressPasses = 2
            case .deferredLike:
                edgeStrength = 2.2
                sceneMix = 0.75
            case .shadowing:
                sceneMix = 0.72
                edgeStrength = 1.5
            case .pbr:
                exposure = 2.1
            case .hdrBloomTAA:
                bloomStrength = 0.70
                temporalBlend = historyValid ? 0.92 : 0.0
            case .computeParticles:
                particleStrength = 1.2
                extraStressPasses = 2
            case .textureAdvanced:
                edgeStrength = 1.4
            case .syncAndScheduling:
                extraStressPasses = 3
            case .rayTracing:
                exposure = supportsRayTracing ? 1.9 : 1.2
                edgeStrength = supportsRayTracing ? 0.5 : 1.7
            case .metalFXLike:
                temporalBlend = historyValid ? 0.95 : 0.0
                exposure = 1.75
            case .profiling:
                extraStressPasses = 4
            }
        }

        timeScale = max(0.1, timeScale * userTimeScaleGain)
        edgeStrength = max(0.0, edgeStrength * userEdgeGain)
        let useEdgeCompute = edgeStrength > 0.05
        if !useEdgeCompute {
            edgeStrength = 0.0
        }
        exposure = max(0.1, exposure * userExposureGain)
        updatePathSummaries(useICB: useICB, usePBR: usePBR, useShadow: useShadow, useDeferredLike: useDeferredLike, useBloom: useBloom, useParticles: useParticles, useUpscale: useUpscale, temporalBlend: temporalBlend)

        let elapsed = elapsedBase * timeScale
        let aspect = Float(sceneResolveTexture.width) / Float(max(1, sceneResolveTexture.height))
        let projection = matrixPerspective(65.0 * .pi / 180.0, aspect, 0.1, 100.0)
        let view = matrixTranslation(0, 0, -5.2)
        let viewProjection = projection * view
        let model = matrixRotation(elapsed * 0.8, SIMD3<Float>(0, 1, 0)) * matrixRotation(elapsed * 0.5, SIMD3<Float>(1, 0, 0))
        let modelView = view * model
        var uniforms = Uniforms()
        uniforms.viewProjectionMatrix = viewProjection
        uniforms.modelViewProjectionMatrix = projection * modelView
        uniforms.modelMatrix = model
        uniforms.lightDirection = simd_normalize(SIMD3<Float>(0.5, 0.8, 0.4))
        uniforms.time = elapsed
        uniforms.exposure = exposure
        uniforms.bloomStrength = bloomStrength
        uniforms.demoTopic = UInt32(demoTopic.rawValue)
        uniforms.featureFlags = (useBloom ? 1 : 0) | (useParticles ? 2 : 0) | (useRayTracingTopic ? 4 : 0) | (useUpscale ? 8 : 0)
        memcpy(uniformBuffers[bufferIndex].contents(), &uniforms, MemoryLayout<Uniforms>.stride)

        let instancePointer = instanceBuffer.contents().bindMemory(to: InstanceData.self, capacity: 3)
        let xOffsets: [Float] = [-2.35, 0.0, 2.35]
        let tints: [SIMD3<Float>] = [[1.00, 0.72, 0.72], [0.72, 1.00, 0.80], [0.74, 0.84, 1.00]]
        let phases: [Float] = [0.0, 1.4, 2.8]
        for i in 0..<3 {
            var instance = InstanceData()
            instance.modelMatrix = matrixTranslation(xOffsets[i], 0, 0)
                * (matrixRotation(elapsed * (0.75 + 0.12 * Float(i)) + phases[i], SIMD3<Float>(0, 1, 0))
                * matrixRotation(elapsed * (0.45 + 0.08 * Float(i)), SIMD3<Float>(1, 0, 0)))
            instance.tint = tints[i]
            instancePointer[i] = instance
        }

        var selectedScenePipeline = scenePipelineState
        if useICB, let sceneICBPipelineState {
            selectedScenePipeline = sceneICBPipelineState
        } else if useArgumentShader {
            selectedScenePipeline = sceneArgumentBufferPipelineState
        } else if usePBR {
            selectedScenePipeline = scenePBRPipelineState
        } else if useShadow {
            selectedScenePipeline = sceneShadowPipelineState
        }

        let scenePass = MTLRenderPassDescriptor()
        scenePass.colorAttachments[0].texture = sceneMSAATexture
        scenePass.colorAttachments[0].resolveTexture = sceneResolveTexture
        scenePass.colorAttachments[0].loadAction = .clear
        scenePass.colorAttachments[0].storeAction = .multisampleResolve
        scenePass.colorAttachments[0].clearColor = clearColor
        scenePass.depthAttachment.texture = sceneDepthTexture
        scenePass.depthAttachment.loadAction = .clear
        scenePass.depthAttachment.storeAction = .dontCare
        scenePass.depthAttachment.clearDepth = 1.0

        let sceneSampler = useAnisoSampler ? anisoSamplerState : samplerState

        if useParallel {
            if let parallelEncoder = commandBuffer.makeParallelRenderCommandEncoder(descriptor: scenePass),
               let encoderA = parallelEncoder.makeRenderCommandEncoder(),
               let encoderB = parallelEncoder.makeRenderCommandEncoder() {
                let firstCount = indexCount / 2
                let secondOffset = firstCount * MemoryLayout<UInt16>.stride
                for encoder in [encoderA, encoderB] {
                    encoder.setRenderPipelineState(selectedScenePipeline)
                    encoder.setDepthStencilState(depthState)
                    encoder.setCullMode(.back)
                    encoder.setFrontFacing(.counterClockwise)
                    encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
                    encoder.setVertexBuffer(uniformBuffers[bufferIndex], offset: 0, index: 1)
                    encoder.setVertexBuffer(instanceBuffer, offset: 0, index: 2)
                    encoder.setFragmentBuffer(uniformBuffers[bufferIndex], offset: 0, index: 1)
                    encoder.setFragmentBuffer(materialArgumentBuffer, offset: 0, index: 2)
                    encoder.setFragmentTexture(albedoTexture, index: 0)
                    encoder.setFragmentTexture(normalTexture, index: 1)
                    encoder.setFragmentSamplerState(sceneSampler, index: 0)
                }
                encoderA.drawIndexedPrimitives(type: .triangle, indexCount: firstCount, indexType: .uint16, indexBuffer: indexBuffer, indexBufferOffset: 0)
                encoderB.drawIndexedPrimitives(type: .triangle, indexCount: indexCount - firstCount, indexType: .uint16, indexBuffer: indexBuffer, indexBufferOffset: secondOffset)
                encoderA.endEncoding()
                encoderB.endEncoding()
                parallelEncoder.endEncoding()
            }
        } else if let sceneEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: scenePass) {
            if useProfiling {
                sceneEncoder.pushDebugGroup("ScenePass")
            }
            sceneEncoder.setRenderPipelineState(selectedScenePipeline)
            sceneEncoder.setDepthStencilState(depthState)
            sceneEncoder.setCullMode(.back)
            sceneEncoder.setFrontFacing(.counterClockwise)
            sceneEncoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
            sceneEncoder.setVertexBuffer(uniformBuffers[bufferIndex], offset: 0, index: 1)
            sceneEncoder.setVertexBuffer(instanceBuffer, offset: 0, index: 2)
            if useICB, let indirectCommandBuffer {
                sceneEncoder.useResource(indexBuffer, usage: .read, stages: .vertex)
                sceneEncoder.executeCommandsInBuffer(indirectCommandBuffer, range: 0..<3)
            } else {
                sceneEncoder.setFragmentBuffer(uniformBuffers[bufferIndex], offset: 0, index: 1)
                sceneEncoder.setFragmentBuffer(materialArgumentBuffer, offset: 0, index: 2)
                sceneEncoder.setFragmentSamplerState(sceneSampler, index: 0)
                if useArgumentShader {
                    sceneEncoder.useResource(albedoTexture, usage: .read, stages: .fragment)
                    sceneEncoder.useResource(normalTexture, usage: .read, stages: .fragment)
                } else {
                    sceneEncoder.setFragmentTexture(albedoTexture, index: 0)
                    sceneEncoder.setFragmentTexture(normalTexture, index: 1)
                }
                sceneEncoder.drawIndexedPrimitives(type: .triangle, indexCount: indexCount, indexType: .uint16, indexBuffer: indexBuffer, indexBufferOffset: 0)
            }
            if useProfiling {
                sceneEncoder.popDebugGroup()
            }
            sceneEncoder.endEncoding()
        }

        if useDeferredLike && useEdgeCompute, let deferredEdge = commandBuffer.makeComputeCommandEncoder() {
            deferredEdge.setTexture(sceneResolveTexture, index: 0)
            deferredEdge.setTexture(edgeTexture, index: 1)
            dispatch2D(deferredEdge, pipeline: edgeComputePipelineState, width: edgeTexture.width, height: edgeTexture.height)
            deferredEdge.endEncoding()
        }

        if !useDeferredLike && useEdgeCompute, let edgeEncoder = commandBuffer.makeComputeCommandEncoder() {
            edgeEncoder.setTexture(sceneResolveTexture, index: 0)
            edgeEncoder.setTexture(edgeTexture, index: 1)
            dispatch2D(edgeEncoder, pipeline: edgeComputePipelineState, width: edgeTexture.width, height: edgeTexture.height)
            for _ in 0..<extraStressPasses {
                dispatch2D(edgeEncoder, pipeline: edgeComputePipelineState, width: edgeTexture.width, height: edgeTexture.height)
            }
            edgeEncoder.endEncoding()
        }

        if useBloom, let bloomEncoder = commandBuffer.makeComputeCommandEncoder() {
            var threshold: Float = demoTopic == .hdrBloomTAA ? 1.30 : 0.90
            bloomEncoder.setTexture(sceneResolveTexture, index: 0)
            bloomEncoder.setTexture(bloomTextureA, index: 1)
            bloomEncoder.setBytes(&threshold, length: MemoryLayout<Float>.stride, index: 0)
            dispatch2D(bloomEncoder, pipeline: brightExtractPipelineState, width: bloomTextureA.width, height: bloomTextureA.height)
            bloomEncoder.memoryBarrier(scope: .textures)

            var horizontal: UInt32 = 1
            bloomEncoder.setTexture(bloomTextureA, index: 0)
            bloomEncoder.setTexture(bloomTextureB, index: 1)
            bloomEncoder.setBytes(&horizontal, length: MemoryLayout<UInt32>.stride, index: 0)
            dispatch2D(bloomEncoder, pipeline: blurPipelineState, width: bloomTextureB.width, height: bloomTextureB.height)
            bloomEncoder.memoryBarrier(scope: .textures)

            horizontal = 0
            bloomEncoder.setTexture(bloomTextureB, index: 0)
            bloomEncoder.setTexture(bloomTextureA, index: 1)
            bloomEncoder.setBytes(&horizontal, length: MemoryLayout<UInt32>.stride, index: 0)
            dispatch2D(bloomEncoder, pipeline: blurPipelineState, width: bloomTextureA.width, height: bloomTextureA.height)

            if errorExample && demoTopic == .hdrBloomTAA {
                bloomEncoder.memoryBarrier(scope: .textures)
                horizontal = 1
                bloomEncoder.setTexture(bloomTextureA, index: 0)
                bloomEncoder.setTexture(bloomTextureB, index: 1)
                bloomEncoder.setBytes(&horizontal, length: MemoryLayout<UInt32>.stride, index: 0)
                dispatch2D(bloomEncoder, pipeline: blurPipelineState, width: bloomTextureB.width, height: bloomTextureB.height)
            }
            bloomEncoder.endEncoding()
        }

        if useParticles, let particleEncoder = commandBuffer.makeComputeCommandEncoder() {
            var timeValue = elapsed
            particleEncoder.setTexture(particleTexture, index: 0)
            particleEncoder.setBytes(&timeValue, length: MemoryLayout<Float>.stride, index: 0)
            dispatch2D(particleEncoder, pipeline: particlePipelineState, width: particleTexture.width, height: particleTexture.height)
            particleEncoder.endEncoding()
        }

        var sceneForPost: MTLTexture = sceneResolveTexture
        if useUpscale {
            if let downsampleEncoder = commandBuffer.makeComputeCommandEncoder() {
                downsampleEncoder.setTexture(sceneResolveTexture, index: 0)
                downsampleEncoder.setTexture(halfResTexture, index: 1)
                dispatch2D(downsampleEncoder, pipeline: downsamplePipelineState, width: halfResTexture.width, height: halfResTexture.height)
                downsampleEncoder.endEncoding()
            }
            if #available(macOS 13.0, *), let spatialScaler {
                spatialScaler.colorTexture = halfResTexture
                spatialScaler.outputTexture = upscaledTexture
                spatialScaler.encode(commandBuffer: commandBuffer)
            } else if let upscaleEncoder = commandBuffer.makeComputeCommandEncoder() {
                upscaleEncoder.setTexture(halfResTexture, index: 0)
                upscaleEncoder.setTexture(upscaledTexture, index: 1)
                dispatch2D(upscaleEncoder, pipeline: upscalePipelineState, width: upscaledTexture.width, height: upscaledTexture.height)
                upscaleEncoder.endEncoding()
            }
            sceneForPost = upscaledTexture
        }

        let postPass = MTLRenderPassDescriptor()
        postPass.colorAttachments[0].texture = drawable.texture
        postPass.colorAttachments[0].loadAction = .clear
        postPass.colorAttachments[0].storeAction = .store
        postPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        if let postEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: postPass) {
            var params = PostProcessParams()
            params.edgeStrength = edgeStrength
            params.sceneMix = sceneMix
            params.bloomStrength = bloomStrength
            params.particleStrength = particleStrength
            params.temporalBlend = temporalBlend
            params.exposure = exposure
            params.texelSize = SIMD2<Float>(1.0 / Float(sceneResolveTexture.width), 1.0 / Float(sceneResolveTexture.height))
            postEncoder.setRenderPipelineState(postPipelineState)
            postEncoder.setFragmentTexture(sceneForPost, index: 0)
            postEncoder.setFragmentTexture(edgeTexture, index: 1)
            postEncoder.setFragmentTexture(bloomTextureA, index: 2)
            postEncoder.setFragmentTexture(particleTexture, index: 3)
            postEncoder.setFragmentTexture(historyTexture, index: 4)
            postEncoder.setFragmentSamplerState(sceneSampler, index: 0)
            postEncoder.setFragmentBytes(&params, length: MemoryLayout<PostProcessParams>.stride, index: 0)
            postEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            postEncoder.endEncoding()
        }

        if temporalBlend > 0 || useUpscale, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.copy(from: sceneForPost,
                      sourceSlice: 0,
                      sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: sceneForPost.width, height: sceneForPost.height, depth: 1),
                      to: historyTexture,
                      destinationSlice: 0,
                      destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            historyValid = true
        }

        if useSyncScheduling, let sharedEvent {
            commandBuffer.encodeSignalEvent(sharedEvent, value: UInt64(frameIndex))
        }
        if useProfiling {
            commandBuffer.pushDebugGroup("FrameCommit")
            commandBuffer.popDebugGroup()
        }

        commandBuffer.addCompletedHandler { [weak self] buffer in
            guard let self else { return }
            if didStartCapture {
                MTLCaptureManager.shared().stopCapture()
            }
            let gpuMs = buffer.gpuEndTime > buffer.gpuStartTime ? (buffer.gpuEndTime - buffer.gpuStartTime) * 1000.0 : -1.0
            self.statsLock.lock()
            self.lastStats.gpuFrameTimeMs = gpuMs
            self.statsLock.unlock()
            self.inFlightSemaphore.signal()
        }

        statsLock.lock()
        lastStats.cpuFrameTimeMs = (CFAbsoluteTimeGetCurrent() - cpuStart) * 1000.0
        lastStats.estimatedMemoryMB = Double(estimatedVideoMemoryBytes()) / (1024.0 * 1024.0)
        lastStats.timeScale = timeScale
        lastStats.edgeStrength = edgeStrength
        lastStats.exposure = exposure
        lastStats.bloomStrength = bloomStrength
        lastStats.particleStrength = particleStrength
        lastStats.temporalBlend = temporalBlend
        lastStats.errorExampleEnabled = errorExample
        statsLock.unlock()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func updatePathSummaries(useICB: Bool, usePBR: Bool, useShadow: Bool, useDeferredLike: Bool, useBloom: Bool, useParticles: Bool, useUpscale: Bool, temporalBlend: Float) {
        if demoTopic == .indirectCommandBuffer {
            if useICB {
                lastScenePathSummary = "ICB ExecuteCommands (3 cmds / 3 objs)"
                lastPostPathSummary = "Post Composite"
                lastUpscalePathSummary = "Off"
                lastRuntimeFallbackSummary = "No"
            } else if sceneICBPipelineState == nil {
                lastScenePathSummary = "Direct Draw"
                lastPostPathSummary = "Post Composite"
                lastUpscalePathSummary = "Off"
                lastRuntimeFallbackSummary = "Yes: ICB pipeline unsupported"
            } else {
                lastScenePathSummary = "Direct Draw"
                lastPostPathSummary = "Post Composite"
                lastUpscalePathSummary = "Off"
                lastRuntimeFallbackSummary = "Yes: ICB buffer unavailable"
            }
            return
        }
        if demoTopic == .parallelEncoding {
            lastScenePathSummary = "Parallel Encoder"
            lastPostPathSummary = "Post Composite"
            lastUpscalePathSummary = "Off"
            lastRuntimeFallbackSummary = "No"
            return
        }
        if demoTopic == .argumentBuffer {
            lastScenePathSummary = "Argument Buffer Shader"
            lastPostPathSummary = "Post Composite"
            lastUpscalePathSummary = "Off"
            lastRuntimeFallbackSummary = "No"
            return
        }
        if demoTopic == .metalFXLike {
            lastScenePathSummary = "Standard Direct"
            lastPostPathSummary = "Post Composite + Temporal"
            lastUpscalePathSummary = spatialScaler != nil ? "MetalFX Spatial Scaler" : "Compute Bilinear"
            lastRuntimeFallbackSummary = spatialScaler != nil ? "No" : "Yes: MetalFX unavailable"
            return
        }
        if usePBR {
            lastScenePathSummary = "PBR Pipeline"
            lastPostPathSummary = "Post Composite"
            lastUpscalePathSummary = "Off"
            lastRuntimeFallbackSummary = "No"
            return
        }
        if useShadow {
            lastScenePathSummary = "Shadow Pipeline"
            lastPostPathSummary = "Post Composite"
            lastUpscalePathSummary = "Off"
            lastRuntimeFallbackSummary = "No"
            return
        }
        if useDeferredLike {
            lastScenePathSummary = "Standard Direct"
            lastPostPathSummary = "Edge Compute + Post Composite"
            lastUpscalePathSummary = "Off"
            lastRuntimeFallbackSummary = "No"
            return
        }
        lastScenePathSummary = "Standard Direct"
        lastPostPathSummary = (useBloom || useParticles || temporalBlend > 0) ? "Post Composite + Effects" : "Post Composite"
        lastUpscalePathSummary = useUpscale ? "Compute Bilinear" : "Off"
        lastRuntimeFallbackSummary = "No"
    }
}
