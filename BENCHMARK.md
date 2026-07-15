# Zig 与 Rust 标准模板对比测试

## 测试对象

- Rust：`cargo new` 风格的无依赖二进制项目，benchmark 使用 `--release`。
- Zig：`zig init` 风格的无依赖项目，benchmark 使用 `ReleaseFast`。
- 两边保留原始示例入口，另加独立的 `bench` 可执行文件。

## 统一负载

`compute` 是带数据依赖的 64 位整数乘、加、异或和循环移位；`memory` 对同样大小的连续 `u64` 缓冲区执行相同的初始化、更新和最终校验。两份实现使用完全相同的常量、无符号回绕语义、参数和输出校验值。

测试维度：

1. 项目级干净 release 构建：删除项目生成目录，但保留已经预热的编译器共享缓存。
2. 无源文件变化的增量构建。
3. release 可执行文件大小与项目生成目录占用。
4. 固定计算量的 CPU 速度。
5. 固定缓冲区的内存负载速度、峰值工作集和峰值私有内存。
6. 独立进程 `noop` 的端到端启动延迟（包含进程创建和一行输出）。
7. 更长的固定缓冲区负载，检查退出码、校验值和后半程私有内存线性斜率。

## 运行

在本目录的 PowerShell 中执行：

```powershell
.\run-benchmarks.ps1
```

原始轮次数据和机器环境写入 `results/`。默认完整测试需要数分钟；可以用参数缩短轮次，例如：

```powershell
.\run-benchmarks.ps1 -BuildTrials 3 -RuntimeTrials 5 -StartupTrials 30 -StabilityPasses 1000
```

本机激进优化附加轮次使用独立脚本，不覆盖标准轨道数据：

```powershell
.\run-max-performance.ps1
```

该脚本会把编译时间写入结果但不用于运行性能排名，并输出 `results/maxperf-summary.json` 与 `results/maxperf-runtime-runs.csv`。Rust 使用 native CPU、Fat LTO 和单 codegen unit；Zig 使用经过候选实测筛选的 native ReleaseFast 单线程配置。Full LTO 在当前 Zig 0.17-dev Windows 工具链上可以构建，但对本负载产生严重性能退化，因此不是最终计分配置。

线程调度、同步、分配器、小对象、默认 HashMap 和 128 实例泛型编译压力使用：

```powershell
.\run-extended-benchmarks.ps1
```

该轨道固定 Zig 为 ReleaseFast，不叠加 LTO、单线程或 strip 覆盖；Rust 保持 maxperf。正式默认值为运行场景每种语言 7 轮、泛型项目级干净编译各 3 轮，并额外运行三项较长的稳定性负载。统一结果以根目录 `README.md` 为准。

## 解释边界

本测试只比较两个无第三方依赖的小型 CLI 在当前 Windows x86_64 机器和当前工具链上的表现，不代表 Web 服务、异步运行时、生态库、泛型密集型大型工程或其他平台。构建缓存、杀毒软件、系统负载、温度和电源策略都会影响数字；结论应看多轮中位数和数量级，而不是单次最小值。
