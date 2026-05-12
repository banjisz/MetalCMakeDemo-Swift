enum MetalDemoTopic: Int, CaseIterable {
    case resourceMemory = 1
    case argumentBuffer = 2
    case functionConstants = 3
    case indirectCommandBuffer = 4
    case parallelEncoding = 5
    case deferredLike = 6
    case shadowing = 7
    case pbr = 8
    case hdrBloomTAA = 9
    case computeParticles = 10
    case textureAdvanced = 11
    case syncAndScheduling = 12
    case rayTracing = 13
    case metalFXLike = 14
    case profiling = 15

    var title: String {
        switch self {
        case .resourceMemory: return "Resource And Memory Modes"
        case .argumentBuffer: return "Argument Buffer Binding"
        case .functionConstants: return "Function Constants"
        case .indirectCommandBuffer: return "Indirect Command Buffer"
        case .parallelEncoding: return "Parallel Render Encoding"
        case .deferredLike: return "Deferred Style Composition"
        case .shadowing: return "Shadowing Techniques"
        case .pbr: return "PBR Shading"
        case .hdrBloomTAA: return "HDR Bloom And Temporal"
        case .computeParticles: return "Compute Particles"
        case .textureAdvanced: return "Advanced Texture Sampling"
        case .syncAndScheduling: return "Synchronization And Scheduling"
        case .rayTracing: return "Ray Tracing Fallback"
        case .metalFXLike: return "MetalFX Style Upscaling"
        case .profiling: return "Profiling And Debug Markers"
        }
    }

    static var allTitles: [String] {
        allCases.map(\.title)
    }
}

struct MetalDemoRuntimeStats {
    var cpuFrameTimeMs: Double = 0.0
    var gpuFrameTimeMs: Double = -1.0
    var estimatedMemoryMB: Double = 0.0
    var timeScale: Float = 1.0
    var edgeStrength: Float = 0.9
    var exposure: Float = 1.0
    var bloomStrength: Float = 0.0
    var particleStrength: Float = 0.0
    var temporalBlend: Float = 0.0
    var errorExampleEnabled: Bool = false
}

func topicDocumentation(_ topic: MetalDemoTopic) -> String {
    switch topic {
    case .resourceMemory:
        return "原理:\n资源与内存模式决定 CPU/GPU 访问路径与带宽成本。\n\n实现:\n按 drawable 尺寸重建 scene/depth/post 纹理，并保持中间纹理复用。\n\n常见坑:\n每帧创建纹理、MSAA 与 resolve 尺寸不一致、depth 格式不匹配。\n\n性能建议:\n只在尺寸变化时重建；中间纹理优先 Private；统计显存峰值。"
    case .argumentBuffer:
        return "原理:\nArgument Buffer 将纹理/采样器集中绑定，减少离散 setTexture 调用。\n\n实现:\nCPU 使用 argumentEncoder 写入材质纹理，渲染时统一绑定 buffer index。\n\n常见坑:\nbuffer index 与 shader 声明不一致，资源 id 映射错误。\n\n性能建议:\n批量材质预编码，按材质组提交 draw，减少 CPU 绑定开销。"
    case .functionConstants:
        return "原理:\nFunction Constants 在编译期裁剪分支，生成多个高效 pipeline 变体。\n\n实现:\n同一 scene_fragment 生成 base/PBR/shadow/AB 四条 pipeline。\n\n常见坑:\n将运行时频繁变化参数放入 function constants 导致变体爆炸。\n\n性能建议:\n只将低频开关做成常量，高频参数仍使用 uniform。"
    case .indirectCommandBuffer:
        return "原理:\nICB 先录制 draw 命令，再由 render encoder 执行，降低 CPU 编码压力。\n\n实现:\n预录制 3 条 drawIndexed 命令，对应 3 个对象实例。\n\n常见坑:\nICB pipeline 与 fragment 资源签名不兼容会导致初始化失败。\n\n性能建议:\n预录制稳定命令，把动态状态收敛到少量可更新数据。"
    case .parallelEncoding:
        return "原理:\nParallel Encoder 允许多线程并行编码渲染命令。\n\n实现:\n主题 5 走 parallelRenderCommandEncoder 路径。\n\n常见坑:\n任务粒度过细导致线程调度成本高于收益。\n\n性能建议:\n只在多对象、多材质场景启用并行编码。"
    case .deferredLike:
        return "原理:\nDeferred 风格强调先产出中间结果，再做光照/后处理组合。\n\n实现:\nscene resolve 后执行 edge compute，再进入 post 合成。\n\n常见坑:\n中间纹理过多导致显存压力，pass 顺序依赖错误。\n\n性能建议:\n压缩中间缓冲分辨率，尽量复用纹理并减少读写回合。"
    case .shadowing:
        return "原理:\n阴影本质是可见性问题，常用 shadow map 或屏幕空间近似。\n\n实现:\n使用 shadow 变体调制片元亮度，展示阴影因子作用。\n\n常见坑:\n偏移参数不当导致 acne 或 peter-panning。\n\n性能建议:\n先用低分辨率阴影贴图验证，再逐步提升质量。"
    case .pbr:
        return "原理:\nPBR 使用能量守恒 BRDF（GGX + Fresnel + Geometry）。\n\n实现:\nscene_fragment 中计算 Cook-Torrance 镜面项与漫反射项。\n\n常见坑:\nroughness/metallic 范围错误，曝光叠加造成过曝。\n\n性能建议:\n预积分 LUT 与材质参数打包可显著降 ALU 成本。"
    case .hdrBloomTAA:
        return "原理:\nHDR 下先提取亮部并模糊，再做 tone mapping 与时域混合。\n\n实现:\nbright_extract -> blur(H/V) -> post 中 exposure + temporal blend。\n\n常见坑:\n阈值过低导致整屏发光，temporal 过高导致拖影。\n\n性能建议:\nBloom 在半分辨率执行，历史混合按运动幅度自适应。"
    case .computeParticles:
        return "原理:\nCompute 并行生成粒子叠加图，再与场景合成。\n\n实现:\nparticle_overlay_kernel 每帧更新 particleTexture。\n\n常见坑:\n线程组尺寸不合理、粒子层数过高导致 fill-rate 紧张。\n\n性能建议:\n控制粒子密度，分辨率与层数按设备能力分档。"
    case .textureAdvanced:
        return "原理:\nmipmap 与各向异性采样提升斜角纹理稳定性。\n\n实现:\n初始化生成 mipmap，主题 11 切换 maxAnisotropy sampler。\n\n常见坑:\n忘记生成 mipmap 或采样器过滤模式与用途不匹配。\n\n性能建议:\n仅在需要的材质上开启高 anisotropy，避免全局拉满。"
    case .syncAndScheduling:
        return "原理:\n帧同步控制 CPU/GPU 在飞帧数，避免积压与阻塞。\n\n实现:\nin-flight semaphore + shared event signal（非阻塞）。\n\n常见坑:\n主线程 waitUntilScheduled/Completed 导致 UI 卡住。\n\n性能建议:\n保持 2~3 帧在飞，使用 completed handler 回收资源。"
    case .rayTracing:
        return "原理:\n先做设备能力探测，再按能力启用或回退效果。\n\n实现:\nsupportsRaytracing 决定参数与视觉路径强度。\n\n常见坑:\n未做 capability check 直接启用高级路径引发兼容问题。\n\n性能建议:\n定义明确的降级矩阵，保持所有设备可运行。"
    case .metalFXLike:
        return "原理:\n低分辨率处理 + 上采样可降低成本并保持可接受清晰度。\n\n实现:\ndownsample_half + upscale_linear 或 MetalFX Spatial Scaler，再进入 post 合成。\n\n常见坑:\n锐化或 temporal 叠加过强造成振铃与鬼影。\n\n性能建议:\n优先做稳定性，再调锐度；分辨率比例按目标帧率调度。"
    case .profiling:
        return "原理:\n通过 Debug Group 与 GPU Capture 定位热点阶段。\n\n实现:\n关键 pass 打标，观察 Scene/Compute/Post 的耗时占比。\n\n常见坑:\n没有分阶段标记，导致性能瓶颈难以归因。\n\n性能建议:\n先定位最大热点，再做单点优化并复测。"
    }
}
