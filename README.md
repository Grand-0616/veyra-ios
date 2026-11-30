# Veyra iOS

短剧聚合播放 Veyra（安卓版 [gybeyond1/Veyra](https://github.com/gybeyond1/Veyra)）的 iOS 移植端。

- **前端完全复用安卓 WebView 资源**（`Veyra/Resources/Web/`），UI 与安卓 1:1。
- 原生层为 WKWebView 桥（`AndroidHost.request` 全量 dispatch 表）+ AVPlayer 播放器。
- 源解析走自建后端（NAS 上部署的 veyra-backend），iOS 为薄客户端；红果 CENC 由后端 `api/web/hongguo/stream` 解密中继。

## 构建

无签名 ipa 走 GitHub Actions（`.github/workflows/build.yml`），产物在 Actions Artifacts（Veyra-ipa）。

本机生成工程：`brew install xcodegen && xcodegen generate`，然后 Xcode 打开 `Veyra.xcodeproj`。

## 侧载

未签名 ipa，用 AltStore / Sideloadly / 爱思助手以个人 Apple ID 重签后安装。

首次启动：登录页填你自己的 Veyra 后端地址（如 `http://192.168.x.x:8888`）+ 账号。

## 结构

```
Veyra/Sources/
  VeyraApp.swift            入口
  WebShell/                 WKWebView 壳 + appassets scheme + shim.js
  Bridge/                   桥中枢 / dispatch 全表 / 服务装配
  Services/                 账号·内容·播放·刷剧·下载·热更新·设备·远程存储
  Player/                    全屏播放器（AVQueuePlayer）
Veyra/Resources/Web/        安卓手机端前端资源（勿手改）
```
