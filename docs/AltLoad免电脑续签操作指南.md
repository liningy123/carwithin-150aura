# AltLoad 免电脑续签 CarWithin 操作指南

> 目标：用 AltLoad 在 iPhone 上给 CarWithin 签名并自动续签，摆脱每 7 天连电脑重签。
> 适用：iOS 27 及以上（你的系统 27.2 符合），免费 Apple ID 即可。

---

## 一、先说清楚现实约束

1. **AltLoad 不是"和 CarWithin 打包成一个 App"**，它是一个独立的签名工具 App，装在手机上后负责给其它 IPA 签名、安装和续签。这是 iOS 安全机制决定的——App 无法给自己签名。
2. **首次安装 AltLoad 本身需要签名**。你已有 Mac 和开发证书，可直接签名安装（最简单）；若想完全免电脑，按官方 Apple ID Install 路线（见文末官方链接）。
3. **AltLoad 需要你的 Apple ID 密码**（用于向 Apple 申请证书）。免费账号签出的 App 有效期 7 天，AltLoad 会在到期前自动续签。
4. **需要装一个 App Store 的辅助 App**：LocalDevVPN（App Store 搜索 `id6755608044`）。
5. **AltLoad 只从官方渠道获取**：`altload.org` 和 `github.com/mirazbakis/AltLoad`。它的自定义许可证禁止从其它地方分发。

---

## 二、已为你准备的文件

| 文件 | 说明 |
|---|---|
| `AltLoad-1.8.0.ipa` | 官方 v1.8.0（2026-11-23 发布），12 MB |
| `CarWithin-1.0.4-150aura-named-unsigned.ipa` | 你的 150AURA 专用版，未签名 |

AltLoad IPA 校验：
- SHA256：`07c81a25a22785f360d71c48f8668e7c41e2d493136f462aff16420a59f58178`（与 GitHub 官方记录一致）
- 签名状态：ad-hoc（官方发布格式），需你自行签名后安装
- Bundle ID：`com.mirazbakis.altload`

---

## 三、操作步骤

### 第 1 步：安装 AltLoad（用你已有的证书，最简单）

和你之前签 CarWithin 一样，用你的 IPA 签名工具签 `AltLoad-1.8.0.ipa` 并安装到 iPhone。 Bundle ID 保持 `com.mirazbakis.altload`。

安装后在 设置 → 通用 → VPN 与设备管理 中信任证书。

### 第 2 步：开启开发者模式

设置 → 隐私与安全性 → 开发者模式 → 开启（需要重启一次）。

### 第 3 步：安装 LocalDevVPN

从 App Store 安装 LocalDevVPN（App Store 搜 `id6755608044`）。

### 第 4 步：手机自配对

1. 打开 AltLoad → **Tools → Pair**
2. 按提示到 设置 → 隐私与安全性 → 开发者模式 → **Pair with AltLoad**
3. 输入 AltLoad 屏幕上显示的配对码

> iOS 27 可直接完成，无需电脑。

### 第 5 步：登录 Apple ID

在 AltLoad 里登录你的 Apple ID（免费账号即可）。密码只发给 Apple。若登录失败：设置 → Anisette 保持 Automatic，或点 Reset Anisette Data 后等几分钟重试。

### 第 6 步：用 AltLoad 签 CarWithin

1. 打开 **LocalDevVPN**（必须处于连接状态）
2. 在 AltLoad 的 **Install** 页，点右上角 `…` → **Install IPA from Files**
3. 选择 `CarWithin-1.0.4-150aura-named-unsigned.ipa`
   - 若 IPA 在 Mac 上，先通过 AirDrop / 文件 App 传到 iPhone
4. 签名并安装完成后，主屏幕出现 CarWithin

### 第 7 步：验证自动续签

- 保持 LocalDevVPN 开启、Apple ID 密码已保存
- AltLoad 会在证书到期前自动续签
- 在 AltLoad 的 Settings → Logs 可查看签名记录

---

## 四、已知限制与注意事项

1. **免费 Apple ID 限制**：每周最多创建 10 个 App ID；同时存在的开发证书数量有限（通常是 2 个），超限需要吊销旧证书。
2. **App 扩展额度**：CarWithin 没有扩展，不受影响。
3. **LocalDevVPN 必须开着**才能自动续签，这是该方案的硬性要求。
4. **Apple ID 凭据安全**：AltLoad 处理你的 Apple ID 密码，务必只从官方渠道获取，不要使用来路不明的 IPA。
5. **项目较新**：AltLoad 创建于 2026-09，仍在活跃开发；v1.8.0 是当前版本。遇到问题可查官方 Troubleshooting 文档。
6. **CarWithin 本身的限制不变**：iOS 私有接口、真机适配等仍如之前所述，AltLoad 只解决签名问题，不解决投屏功能问题。

---

## 五、官方链接

- 项目主页：https://github.com/mirazbakis/AltLoad
- 安装页：https://altload.org/
- 中文 README：https://github.com/mirazbakis/AltLoad/blob/main/README.zh-Hans.md
- 免电脑安装 Apple ID 路线：https://github.com/mirazbakis/AltLoad/blob/main/altpair/README.md
- 故障排查：https://github.com/mirazbakis/AltLoad/blob/main/docs/TROUBLESHOOTING.md
- 工作原理：https://github.com/mirazbakis/AltLoad/blob/main/docs/HOW-IT-WORKS.md

---

## 六、验证清单

- [ ] AltLoad 已用你的证书签名并安装
- [ ] 开发者模式已开启
- [ ] LocalDevVPN 已从 App Store 安装
- [ ] Tools → Pair 完成手机自配对
- [ ] Apple ID 登录成功
- [ ] CarWithin IPA 已通过 Install IPA from Files 签名安装
- [ ] CarWithin 能正常打开
- [ ] AltLoad Logs 中可见签名记录
