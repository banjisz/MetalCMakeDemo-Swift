# MetalCMakeDemo-Swift

这是 `MetalCMakeDemo` 的 Swift/AppKit 版本，目标不是做一个“重新设计的简化版”，而是尽量保留原 Objective-C++ 教学工程的主题结构、运行时交互方式、渲染路径和降级逻辑。

当前工程可通过 CMake + Xcode 构建，输出 macOS App Bundle：

```bash
cmake -S . -B build -G Xcode
cmake --build build --config Debug
open build/Debug/MetalCMakeDemoSwift.app
```

也可以直接使用：

```bash
./script/build_and_run.sh
```

## 当前实现范围

Swift 版目前已经保留了这些核心能力：

- 1 到 15 共 15 个主题切换
- AppKit 主窗口 + `CAMetalLayer` 渲染宿主
- 运行时 HUD
- 场景说明页
- 错误示例开关
- CPU/GPU/显存统计
- `Scene / Post / Upscale / Fallback` 路径摘要
- Scene 4 的 ICB 路径与 direct draw fallback
- Scene 5 的 parallel render encoder 路径
- Scene 14 的 MetalFX Spatial Scaler 路径与 compute fallback
- `C` 热键触发单帧 GPU Capture
- 复用原工程的 `triangle.metal`

## 这轮逐场景对齐结果

本轮对齐以原工程 [Renderer.mm](/Users/mtl/Learn/my-demo/MetalCMakeDemo/src/Renderer.mm) 的主题参数和路径摘要逻辑为基准，对 Swift 版 [Renderer.swift](/Users/mtl/Learn/my-demo/MetalCMakeDemo-Swift/Sources/Renderer.swift) 做了逐主题核对。

已完成的对齐项：

- 主题 1 到 15 的主题编号、标题与切换方式一致。
- 主题 1 到 15 的基础参数分支整体与旧版一致。
- 主题 4、5、14 的路径摘要与旧版一致。
- Scene 4 保持 `ICB ExecuteCommands (3 cmds / 3 objs)` 的主路径，并在不支持时保留 fallback 文案。
- Scene 5 保持 `Parallel Encoder` 主路径。
- Scene 14 在支持 MetalFX 时保持 `MetalFX Spatial Scaler`，否则回退 `Compute Bilinear`。

本轮修正的明确偏差：

- Scene 9 在 Swift 版里原先默认开启了时域混合，而旧版默认是 `temporalBlend = 0`。这一项已经修正，所以主题 9 现在更接近原工程的默认视觉表现。

## 运行时稳健性检查

为了避免依赖 UI 自动化和人工切换，Swift 版新增了启动参数：

```bash
build/Debug/MetalCMakeDemoSwift.app/Contents/MacOS/MetalCMakeDemoSwift --topic 4 --self-check-frames 90
```

支持参数：

- `--topic N`：启动到指定主题
- `--self-check-frames N`：运行 N 帧后打印摘要并自动退出

本机这轮实际自检结果：

```text
SELF_CHECK topic=4 title=Indirect_Command_Buffer scene=ICB_ExecuteCommands_(3_cmds_/_3_objs) post=Post_Composite upscale=Off fallback=No cpuMs=0.10 gpuMs=0.57 memoryMB=158.1
SELF_CHECK topic=5 title=Parallel_Render_Encoding scene=Parallel_Encoder post=Post_Composite upscale=Off fallback=No cpuMs=0.20 gpuMs=0.41 memoryMB=158.1
SELF_CHECK topic=14 title=MetalFX_Style_Upscaling scene=Standard_Direct post=Post_Composite_+_Temporal upscale=MetalFX_Spatial_Scaler fallback=No cpuMs=0.20 gpuMs=8.87 memoryMB=158.1
```

结论：

- Scene 4：本机可以正常进入 ICB 主路径，没有 fallback。
- Scene 5：本机可以正常进入 parallel encoder 主路径，没有 fallback。
- Scene 14：本机可以正常进入 MetalFX Spatial Scaler 主路径，没有 fallback。

## 当前仍存在的差异

Swift 版目前已经“功能上接近旧版”，但还没有做到完全逐像素一致。已知剩余差异主要在这些层面：

- 这轮没有完成旧版与 Swift 版的自动截图对照，因为当前环境缺少系统屏幕录制/辅助访问权限，无法稳定抓取原生窗口图像。
- Swift 版宿主当前使用 `Timer` 驱动渲染，而旧版后期已迁移到更贴近显示刷新的路径；这会影响长时间运行时的节奏一致性。
- 本轮完成的是“主题参数 + 路径 + 关键主题运行稳定性”对齐，不是完整的像素级回归测试。

## 建议的后续对齐方向

如果继续往“和旧版尽量一致”推进，优先级建议如下：

1. 把 Swift 版渲染驱动从 `Timer` 迁移到更接近旧版的显示同步路径。
2. 在拿到系统截图权限后，补 scene 1 到 15 的窗口截图比对。
3. 对 scene 9、10、14 做更细的后处理和时域参数对齐。
4. 补一轮 Swift 版长期运行稳定性测试，观察窗口缩放、切场景、GPU Capture 后的状态恢复。
