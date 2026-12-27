# SpektraLab Windows 版

[English](README.md) · **简体中文** · [macOS 项目](https://github.com/JamesQiu2005/SpektraLab/tree/main)

SpektraLab 模拟胶片和放大相纸。Windows v2 使用原生 Vulkan 引擎，提供图库、冲洗和编辑三个工作区；独立图库助手保存目录和编辑。

从 [Windows 2.5.0 Beta 1](https://github.com/JamesQiu2005/SpektraLab/releases/tag/spektralab-windows-v2.5.0-beta.1) 下载安装包或便携 ZIP。测试版使用独立的应用标识，不改写 RAW/TIFF 文件关联。实际显影需要 Windows x64、WebView2 和 Vulkan 驱动。旧版 [Windows 1.x beta.3](https://github.com/JamesQiu2005/SpektraLab/releases/tag/spektralab-windows-v1.3.4-beta.3) 仍可下载。

### Windows 2.5.0 Beta 1 新增功能

- **冲洗 → 胶片与相纸** 支持按名称或 ISO 搜索 121 款胶片，搭配 9 款相纸。缺少实测片边字样的胶片保留片基、齿孔与日期后背。彩色胶片现在也使用各自的颗粒标定，重新冲洗旧照片时颗粒强度可能变化。
- **编辑 → 暗房 → 效果** 可设置 0–16 μm 的颗粒柔度。默认值 0 保持胶片原有的颗粒模糊量。请使用同一次构建的 Windows 宿主和资源。
- **编辑 → 调整 → 色轮** 可互换阴影和高光的色相及饱和度。亮度不变，按 Ctrl+Z 一次即可撤销。
- **编辑 → 调整** 新增鲜艳度、八色 HSL 和 RGB 通道混合。拖动滑块时先显示长边最多 1280 像素的临时预览，松手后恢复精细预览。
- **编辑 → 3D LUT** 支持导入范围 0–1 的 2–65 阶 .cube 文件，直接作用于编码后的 ProPhoto RGB。换电脑时需重新导入原表。
- **编辑 → 编辑组合** 可将冲洗和编辑设置分组保存，批量应用时只有当前照片可撤销。
- **编辑 → 编辑预设** 可保存光线、曲线、颜色、LUT 中的一组或多组，点击名称应用。预设保存在本机当前应用配置中，应用时保留其他组、胶片和裁切。
- **照片 → 评分 → 评分后自动前进** 默认关闭。开启后在图库单选照片，按 0–5 评分，保存成功后选中原顺序中的下一张。多选时保留选择。

### 复制调色设置

按 **Ctrl+Alt+Shift+C**，勾选“编辑调整”并点击“拷贝”。选中目标照片，按 **Ctrl+Shift+V** 粘贴。该组选项包含对比度、曲线、色轮等编辑调整，默认不勾选，以保留目标照片的调色。裁切和镜头校正始终沿用每张照片自己的设置。

- `desktop/` 包含 Tauri 应用、调度器及图库客户端。可在该目录运行 `npm ci`、`npm run check` 和 `npm run build:web`。
- `engine/` 包含 Vulkan 宿主与影像管线，见 [Windows 引擎构建说明](engine/WINDOWS.md) 和 [RAW 支持范围](RAW-SUPPORT-20261117.md)。
- [安装包构建说明](desktop/docs/WINDOWS-INSTALLER.md)涵盖 Windows x64 打包。面向 `Windows_Linux_v2` 的提交和 PR 会运行 Windows 检查，手动打包仅生成测试产物。
- [Windows 首次运行清单](desktop/docs/WINDOWS-V2-CHECKLIST.md)、[Windows 设计指南](desktop/design/windows/README.md)和[图库助手协议](API-SPEC-library-helper.md)记录了行为及验收要求。

## 致谢与许可

胶片过程模型、28 款实测配置与放大 LUT 来自 Andrea Volpato 的 [spektrafilm](https://github.com/andreavolpato/spektrafilm)。4 款黑白胶片配置由 Hanze Qiu 制作。SpektraLab Windows 版在原生 C++ Vulkan 引擎中运行这套模型。

| | |
|---|---|
| 应用与引擎 | GPL-3.0-or-later |
| 胶片与相纸配置、放大 LUT | CC BY-SA 4.0 |

项目和配置许可见 **关于 SpektraLab**。运行时依赖的许可也随打包文件附带。
