# macOS 壳（v0.3 第一块）

菜单栏里一个图标，点开是一块 WebView，指向本机跑着的 `resfetch serve`。
壳自身不解析任何链接、不写任务队列——那些仍在 `core/` 与 `cli/` 里，壳只负责"把后端拉起来、把界面打开、退出时收干净"。

## 它做了什么

| 环节 | 做法 | 为什么这么选 |
|---|---|---|
| 选端口 | 从 8787 往上真 bind 一次，第一个成功的就用 | 比"先请求一下试试"更早也更准，且不会被系统代理搅出假失败 |
| 起后端 | `Process` 拉起 `resfetch serve --port … --dir … --ui …` | 不装 launchd 常驻服务：壳走了后端就该走，否则下次打开撞自己上次占的端口 |
| 判断就绪 | 200ms 一次真 connect，最多等 8 秒 | 冷启动 + 恢复任务快照通常 200ms 内；被 Gatekeeper 拦一下时会慢，留余量比"点了没反应"好 |
| 收尾 | 面板退出 → SIGTERM → 等 2 秒 → SIGKILL；同时接住 SIGTERM/SIGINT | 实测 `kill <壳>` 走不到 `applicationWillTerminate`，后端会变成占 8787 的孤儿 |

## 构建

需要 macOS 13+ 与 Command Line Tools 的 `swift`（不需要完整 Xcode）。

```bash
# 先编后端（壳会把 release 版打进 .app）
cargo build --release

cd shell/macos
bash build.sh       # 产出 Resfetch.app（远端不含可执行位，用 bash 调）
open Resfetch.app
```

`build.sh` 做四件事：`swift build -c release`、把 `target/release/resfetch` 与仓库 `ui/` 拷进 `Contents/Resources`、写 `Info.plist`（`LSUIElement`，不占 Dock）、ad-hoc 签名。

第一次打开若被 Gatekeeper 拦：

```bash
xattr -dr com.apple.quarantine Resfetch.app
```

## 开发态直接跑

不打包也能跑，壳会去猜后端与界面在哪：

```bash
RESFETCH_BIN=$PWD/../../target/debug/resfetch \
RESFETCH_UI=$PWD/../../ui \
swift run
```

两个环境变量都是可选的；不设时按 `Resources/resfetch` → `/usr/local/bin/resfetch` → `~/.cargo/bin/resfetch`、
以及 `Resources/ui` → 仓库 `ui/` 的顺序找。找不到会在面板上直接写明是哪一项缺了。

## 已验证 / 未验证

已实测：

- `swift build` 通过（Swift 6.4.2 / Command Line Tools，无 Xcode）
- `build.sh` 产出的 `Resfetch.app` 能启起来，后端从 `Contents/Resources/resfetch` 拉起，`/api/version` 返回 `0.1.0`
- `kill -TERM` 与 `tell application … to quit` 两种退出路径，壳与后端都退干净，8787 立刻释放

未验证：

- 面板的视觉呈现（菜单栏图标点击后的 WebView 实际渲染）没有做人眼确认
- 分享面板接收链接、下载完成通知（下一步）
- 公证 / 正式签名（现在只有 ad-hoc，只能本机跑）

## 下一步

1. 加 `NSExtension` 分享接收：从 Finder / 浏览器把链接拖给菜单栏图标；
2. 下载完成走 `UNUserNotificationCenter`（壳层监听任务状态，内核不掺和 UI）；
3. Windows 壳（WebView2）与安卓壳按同一套接缝做，别把逻辑写进壳。
