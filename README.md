# CarWithin 春风 150AURA 专用版 · 归档

把 iPhone 上的**本机 CarPlay** 直接投到春风 150AURA 的 6.2 寸仪表上：不需要外接盒子，手机自己当 CarPlay 接收端，仪表通过 Wi-Fi 回连取流。

本仓库是这辆车整套折腾过程的归档：**安装包、图文教程、源码快照、实车日志与结论**。

> 上游项目：[xmz28/CarWithin](https://github.com/xmz28/CarWithin)（AGPL-3.0）。本仓库是面向春风 150AURA 的分支改动 + 中文教程，非官方发布。

---

## 一、先装哪个

**推荐：`releases/CarWithin-1.0.6-150aura-cfmoto-swapclicks-unsigned.ipa`（1.0.6 / build 46）**

- 稳定线，投屏行为与原版 1.0.6 一致；
- 第一次在仪表上出画后，首页的「春风 150AURA 仪表连接」说明卡片会自动收起，只留「本机 CarPlay」；
- 想再看说明：齿轮 → 画面 → 连接引导 → 打开「显示连接引导卡片」；
- **不含任何内置 Wi-Fi 名称／密码**：首次使用请在「Wi-Fi 预设」里添加自己的仪表热点（名称、密码、信道 36）；
- 选择模式里 **双击 SET = 回 CarPlay 主页，三击 SET = 退出选择模式**（单击仍是确认）；
- 进入选择模式时，CarPlay 右上角的「正在播放」名称与锁屏标题显示为 **按键模式**。

`CarWithin-1.0.6-150aura-cfmoto-nopreset-unsigned.ipa`（build 44）是上一版，除上述两条交互/标签改动外完全相同，可作回退备用。

安装方式见 `docs/春风150AURA投屏配置指导.md`，签名/续签见 `docs/AltLoad免电脑续签操作指南.md`。所有 IPA 均为**未签名**包，需要自签工具（AltStore / SideStore / ESign / AltLoad 等）。

## 二、五分钟上手

1. iPhone 装好签名后的 App，授予「本地网络」权限；
2. 车通电，仪表进入「手机互联 / MotoPlay」页；
3. iPhone 加入仪表 Wi-Fi（名称/密码在仪表上，`CFMOTO-xxxxxx` 之类），在 App 的「Wi-Fi 预设」里添加一次；
4. 打开 CarWithin →「启动本机 CarPlay」；
5. 仪表出画。日常上车只要 App 在后台且 Wi-Fi 已连，会自动开始。

## 三、目录

```
docs/       教程正文、先看这里、续签指南
tutorial/   15 张知识卡片 PNG（可直接发群/朋友圈）+ 可改字 HTML
releases/   推荐版与上一版安装包 + SHA256SUMS.txt
source/     源码快照（App / Core / 工程文件，已剔除 MFi 私钥，不含任何内置 Wi-Fi）
logs/       两次实车日志 + BACK / 帧率分析结论
```

## 四、版本一览

| 文件 | 版本(构建) | 说明 |
| --- | --- | --- |
| `CarWithin-1.0.6-...-swapclicks-unsigned.ipa` | 1.0.6 (46) | **推荐**。双击=主页、三击=退出；CarPlay 右上角显示「按键模式」；无内置 Wi-Fi |
| `CarWithin-1.0.6-...-nopreset-unsigned.ipa` | 1.0.6 (44) | 上一版（回退用）。双击=退出、三击=主页；右上角仍显示 CarWithin |
| —（未分发） | 1.0.6 (43) | 同上，但内置了仪表 Wi-Fi 预设 |
| —（未分发） | 1.0.6 (38) | 稳定线：去掉赞赏/反馈/贡献者，菜单只留 150AURA 与浏览器 |
| —（未分发） | 1.0.8 (42) | 试验：BACK 后守候式恢复。**实测无效**，仅留档 |
| —（未分发） | 1.0.7 (39) | 试验：改错模块（cfmoto 10920 链路），对 150AURA 未生效 |
| —（未分发） | 1.0.88 (37) | 圆角屏自适应：48 px 圆角 → CarPlay 安全区 976×464 |
| —（未分发） | 1.0.88 (38) | 30 FPS 实车压力测试版（带每 5 秒帧率/热状态日志） |
| —（未分发） | 1.0.4 (27) | 车把按键最终版：▲▼▲▼ 进选择模式，单击确认/双击退出/三击主页 |
| —（未分发） | 1.0.4 (16) | 150AURA 首次跑通 / 最初移植版 |

> 历史安装包都内置了仪表 Wi-Fi 名称与密码（编在二进制里，解包即可读），为免公开泄露已从仓库移除；版本信息保留在此表中备查。

## 五、实测数据（30 FPS 档）

- 915 次 5 秒采样，平均 **26.47 FPS**（目标 30，27 左右是这台仪表的拉流上限）；
- 热状态 **915/915 正常**，无低电量降频，编码重试偶发 0–1 次；
- 单次连续投屏最长记录 **294 秒**无掉线。

## 六、已知限制：BACK 键屏蔽不了

详细证据在 `logs/日志分析_BACK与帧率.md`。一句话：**车把 BACK 由仪表固件自己消费**，只关 TCP，不给手机发任何按键或控制帧（全日志 `0x20590` 出现 0 次）。所以 App 侧没有可拦截的对象。

实际表现：按 BACK → 仪表退出投屏页 → 回到仪表「手机互联」→ 在 App 里重新点「启动本机 CarPlay」。1.0.7 / 1.0.8 试过自动重连与守候恢复，均被仪表关 socket 打断，不可行。

## 七、源码与构建

`source/` 是 1.0.6 (44) 的完整工程快照：已剔除 `App/BundledIdentity/private.x963` 私钥（构建前需自备 MFi 身份）；仪表 Wi-Fi 预设功能整体移除（App 不内置、不预置任何热点名称／密码），日志里的 SSID 同样脱敏。构建：

```bash
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath ./build CODE_SIGNING_ALLOWED=NO \
  OTHER_SWIFT_FLAGS='$(inherited) -Xfrontend -disable-sandbox' build
```

打包：`Payload/TDSCarKit.app` → `zip -qry xxx.ipa Payload`。

## 八、许可与免责

- 上游代码 **AGPL-3.0**，本仓库同样以 AGPL-3.0 发布，见 `LICENSE`；修改后的源码已随仓库提供。
- 本项目与春风摩托、Apple 无任何关联，仅供个人学习与自用；刷机、签名、行车安全风险自负，请勿用于商业分发。
