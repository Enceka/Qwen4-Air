# Qwen4 Air

Lightweight native macOS SwiftUI launcher specialized for running **Qwen4-35B-A3B** smoothly on **Apple Silicon Macs** (especially **16 GB / 24 GB unified memory**), powered by the [Splash](https://github.com/incoai/splash) inference engine and our 16 GB-optimized Metal fork [`Enceka/splash` (`metal-16gb-opt`)](https://github.com/Enceka/splash/tree/metal-16gb-opt).

轻量级 macOS 原生 SwiftUI 启动器，专为 **Apple Silicon（特别是 16 GB / 24 GB 统一内存 MacBook Air / Pro）** 本地运行 **Qwen4-35B-A3B** 打造。支持 **4K – 256K** 上下文、**弹性按需识图**、**DFlash2 推测加速**、**NVFP4 KV 缓存**，以及开箱即用的 OpenAI / Anthropic 兼容本地 API 与内置 Web 聊天界面。

---

## 核心特性 / Highlights

- **16 GB 内存也能满血跑长上下文**：搭配 [`Enceka/splash` (`metal-16gb-opt`)](https://github.com/Enceka/splash/tree/metal-16gb-opt) 编译的优化版引擎，通过三项核心内存优化在 16 GB Mac 上实现 **+88% ~ +95% 生成速度提升**：
  1. **弹性按需识图（Elastic Vision Weights）**：视觉编码权重（~860 MiB）在无图或图像编码完成后立即释放，全额归还给 MoE 专家缓存。
  2. **Prefill / Decode 专家分时复用**：Prefill 结束后释放 `PrefillArena` + `Qwen4Steps::prefill_`（约 1,236 MiB），Decode 阶段全额让渡给 `ExpertStore` 缓存热专家。
  3. **16 GB 紧凑预留与 SSD 分块并行读取**：优化常驻显存余量与专家槽位下限，大幅降低换页（Swap）。
- **自适应硬件推荐**：自动检测本机统一内存容量（16 GB / 24 GB / 32 GB+），一键匹配最佳显存上限、KV 精度（`NVFP4` / `INT8` / `BF16`）和 PLE 缓存。
- **单一干净模型入口**：默认仅暴露 `local/qwen4-35b-a3b`（告别客户端出现重复模型名），也可按需填写自定义 API 别名。
- **通用本地模型支持**：支持单文件 / 分片 **GGUF**（如 `UD-Q2_K_XL` / `IQ4_XS` / `Q4_K_M`）与 **MLX** 目录，支持自定义 `mmproj` 与 `DFlash2` 草稿目录。
- **局域网与外网安全开放**：内置三档网络模式（`仅本机 127.0.0.1` / `局域网 0.0.0.0` / `外网域名`），自动识别本机局域网 IP 与 `.local` 主机名，支持一键生成 `SPLASH_API_KEY` 访问密钥、配置反向代理/穿透域名白名单（`--allowed-host`）与跨域 CORS（`--allowed-origin '*'`），并在启动前自动检测端口冲突、支持一键切换空闲端口。
- **实时遥测状态栏**：直接读取 Splash `/status`，实时显示上下文容量、图文状态、常驻 MoE 专家槽位数与系统温控状态。

---

## 实测性能 / Verified Benchmarks

测试环境：**MacBook Air (Apple M5, 16 GB Unified Memory)**，`Qwen4-35B-A3B`（`UD-Q2_K_XL` / `UD-Q4_K_M`）+ `mmproj-BF16.gguf` + `DFlash2`，参数 `--kv-format nvfp4 --ple-memory 64M`，**开启图片识别**，长文检索 + 图像识别全部正确（输出 256 tokens）：

| 模型与上下文窗口 | 引擎与显存上限 | Prefill 速度 | Decode 生成速度 | 总耗时 | 常驻专家 |
| :--- | :--- | :---: | :---: | :---: | :---: |
| `UD-Q2_K_XL` · **64K** (`65,195` tok) | Stock Splash 1.8.2 (`7.5 GB`) | 646.0 tok/s | 15.2 tok/s | 117.9 s | 635 / 10,240 |
| `UD-Q2_K_XL` · **64K** (`65,195` tok) | **Qwen4 Air 1.8.2 opt (`7.5 GB`)** | **720.8 tok/s** | **28.7 tok/s (+88.8%)** | **99.4 s** | **2,851 / 10,240** |
| `UD-Q2_K_XL` · **128K** (`130,720` tok) | **Qwen4 Air 1.8.2 opt (`7.5 GB`)** | **633.4 tok/s** | **26.1 tok/s (+94.8%)** | **216.3 s** | **2,535 / 10,240** |
| `UD-Q2_K_XL` · **200K** (`204,432` tok) | **Qwen4 Air 1.8.2 opt (`7.5 GB`)** | **776.3 tok/s** | **27.1 tok/s** | **273.0 s** | **2,168 / 10,240** |
| `UD-Q2_K_XL` · **256K** (`261,802` tok) | **Qwen4 Air 1.8.2 opt (`7.5 GB`)** | **706.4 tok/s** | **22.4 tok/s** | **382.3 s** | **1,891 / 10,240** |
| `UD-Q4_K_M` · **64K** (`65,009` tok) | **Qwen4 Air 1.9.2 opt (`7.5 GB`)** | **1,278.5 tok/s** | **16.3 tok/s** | **66.8 s** | **1,236 / 10,240** |
| `UD-Q4_K_M` · **64K** (`65,009` tok) | **Qwen4 Air 1.9.2 opt (`8.5 GB`)** | **1,258.9 tok/s** | **19.6 tok/s** | **65.1 s** | **1,782 / 10,240** |
| `UD-Q4_K_M` · **200K** (`204,136` tok) | **Qwen4 Air 1.9.2 opt (`8.5 GB`)** | **1,102.7 tok/s** | **15.0 tok/s** | **202.6 s** | **1,316 / 10,240** |

---

## 环境要求 / Prerequisites

- **Apple Silicon Mac**（推荐 M3 / M4 / M5，16 GB 或以上统一内存）
- **macOS 26.4+**（Splash Metal 引擎运行要求）
- **Xcode Command Line Tools**（`xcode-select --install`）
- **Homebrew Splash 运行时**：
  ```bash
  brew install incoai/tap/splash
  ```

---

## 快速开始 / Quick Start

### 1. 克隆仓库
```bash
git clone https://github.com/Enceka/Qwen4-Air.git
cd Qwen4-Air
```

### 2. （强烈推荐）一键编译安装 16 GB 优化版 Splash 引擎
无需完整 Xcode（仅需 Command Line Tools `clang++`，自动复用 Homebrew Splash 对应的 `.metallib`）：
```bash
./scripts/build-optimized-splash.sh
```
编译产物会安装到 `~/Library/Application Support/Qwen4-Air/engine/splash`，启动器将自动识别并显示绿色 **「优化版 metal-16gb-opt」** 标识。

### 3. （可选）下载 DFlash2 推测草稿模型（约 754 MiB）
```bash
./scripts/download-dflash2.sh
```
模型将下载到 `~/Models/Qwen4-35B-A3B/Qwen4-35B-A3B-DFlash2`，启动器会自动扫描 `~/Models` 目录发现模型、DFlash2 与 `mmproj`。

### 4. 编译并打开 `Qwen4 Air.app`
```bash
./scripts/build-app.sh
open "build/Qwen4 Air.app"
```
首次打开后，在 **「模型路径与高级设置」** 中选择你的本地 `Qwen4-35B-A3B` GGUF 模型文件（分片 GGUF 选中 `00001-of-*.gguf` 即可）或 MLX 模型目录，以及可选的 `mmproj-BF16.gguf`，点击 **「启动模型」** 即可使用！

---

## API 接入 / Local API Usage

服务默认监听 `http://127.0.0.1:18080`，兼容 OpenAI Chat Completions 与 Anthropic Messages API，同时内置 Web 聊天页面（点击 **「打开聊天」** 直接访问）：

- **Base URL**: `http://127.0.0.1:18080/v1`
- **Model ID**: `local/qwen4-35b-a3b`
- **API Key**: 任意非空字符串（如 `local`）

```bash
curl http://127.0.0.1:18080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "local/qwen4-35b-a3b",
    "messages": [{"role": "user", "content": "你好，请用一句话介绍自己。"}]
  }'
```

### 局域网 / 外网访问

在主界面 **「网络开放」** 中按需切换：
- **仅本机**：绑定 `127.0.0.1`，仅限本机访问（默认）。
- **局域网**：绑定 `0.0.0.0`，自动放行本机局域网 IP 与 `.local` 主机名，头部自动显示可复制的局域网 API 地址，可选设置 API Key 与 CORS。
- **外网 / 域名**：绑定 `0.0.0.0`，自动生成 `sk-q4air-...` 访问密钥（通过 `SPLASH_API_KEY` 环境变量传递，不出现在进程命令行中），并支持填写反向代理 / Cloudflare Tunnel / frp / DDNS 的域名白名单（`--allowed-host`）。

> [!TIP]
> 公网开放建议前置 HTTPS 反向代理或隧道（如 Cloudflare Tunnel、Tailscale Funnel、Nginx + TLS 或 frp），并在外部客户端请求头中携带 `Authorization: Bearer <API Key>`。

---

## 开源许可 / License

本项目采用 **[Apache License 2.0](./LICENSE)** 开源授权，与上游 [Splash](https://github.com/incoai/splash) 引擎及 **Qwen4-35B-A3B** 保持一致，允许自由用于个人、学术与商业用途（包含明确的专利授权条款）。

## 致谢 / Acknowledgements

- [incoai/splash](https://github.com/incoai/splash) — 高性能 Apple Silicon Metal 推理引擎
- [Qwen Team](https://github.com/QwenLM) — Qwen4-35B-A3B 模型与 DFlash2 生态
