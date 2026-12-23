# SideStore 二合一 On-Device Anisette 修复

本目录保存 iLoader 安装的 `LiveContainer + SideStore nightly` 二合一版本中 On-Device Anisette 登录失败的本地修复。

## 已确认的问题

1. 二合一源码中的 `OnDeviceAnisetteManager` 仍走旧的 `AnisetteDataManager` + 远端 ODA/Android Unicorn 路径，没有使用 macOS CoreADI。
2. 旧路径在 provisioning 失败后没有可靠清理 pending session，后续会持续返回 `-45063`。
3. `midFinishProvisioning` 返回 HTTP 401 时没有清理 pending session、丢弃旧 identity 并换新 identity 重试。
4. `CoreAdi::provisioningFinish` 把 `ProvisioningEnd` 和 `SetIDMSRouting` 绑在一起；routing 失败时调用方会误以为 session 仍未结束，从而对已结束的 session 调用 destroy。
5. GSA 登录请求仍使用旧的 `GrandSlam.userAgent`，与 provisioning 的 `akd` User-Agent 不一致。
6. 默认 client info 仍包含 Apple 已拒绝的 `<macOS;...>` 拼写，应使用 `<Mac OS X;...>`。
7. “Reset adi.pb” 只清 Keychain 中的旧 `adi.pb`，没有清 macOS CoreADI 的 `identity.json` 和 `store/`。
8. SideSign 的 2FA 手机号 ID 在拿不到真实值时回退为 `"1"`，并且仍使用旧 XML 接口和旧 macOS 身份；Apple 会返回 “No Trusted Phone Numbers”。
9. Apple 自 2026-12-12 起校验 GrandSlam 的机型必须与 anisette 设备一致；把机型固定成 `MacBookPro17,1` 而 ODA 是 `MacBookPro13,2`，会在第一个 GrandSlam 请求返回 `-22410`。
10. `Export Account` 仍要求旧远程 Anisette 的 `anisetteIdentifier` / `anisetteAdiBlob`；On-Device 模式把状态存在 `macadi/`，导致导出直接报 “Account or signing data is missing”。

## 修复内容

- `source/AnisetteKit`
  - 拆分 `provisioningEnd` 与 `updateRouting`，保留旧 `provisioningFinish` 兼容接口。
  - 新增 `macadi_provisioning_end` C API 和 `MacCoreADI.provisioningEnd`。
  - 区分 `AlreadyProvisioned` 与普通 CoreADI 错误。
  - 默认 client info 改为 `<MacBookPro13,2> <Mac OS X;13.1;22C65> <com.apple.AuthKit/1 (com.apple.akd/1.0)>`。
  - 默认 User-Agent 改为 `akd/1.0 CFNetwork/1404.0.5 Darwin/22.3.0`。

- `source/SideSign`
  - `MacODAProvider` 在 `ProvisioningEnd` 成功后立即清除 pending session，再单独执行 `SetIDMSRouting`。
  - HTTP 401 或 native `-45063` 时清理 pending session、丢弃旧 identity/store，换新 identity 最多重试一次。
  - HTTP 429 立即失败，不重试。
  - HTTP 434 / `-22421` 的 resync 最多一次，`answerResync` 不会递归重试。
  - 增加 `resetProvisioningState()`，只清 `identity.json` 和 `store/`，保留已下载的 CoreADI 库。
  - GSA 登录请求保留 anisette 设备的真实机型（ODA 为 `MacBookPro13,2`），只把 OS 段改为 `Mac OS X;26.6;25F84`，并使用 anisette 源自己的 User-Agent，避免机型不一致导致的 `-22410`。
  - 2FA 先请求 `GET https://gsa.apple.com/auth` 获取真实 `trustedPhoneNumbers`；拿不到列表时仍允许选 SMS/Phone Call，并用 `PUT /auth/verify/phone` 探测真实手机号 ID。
  - 手机 2FA 改用 `PUT https://gsa.apple.com/auth/verify/phone` JSON 接口；遇到 412 时解析 Apple 返回的真实手机号 ID 并重试一次。最终请求只使用真实 ID，不静默使用 `"1"`。
  - 手机验证码改用 `POST https://gsa.apple.com/auth/verify/phone/securitycode` JSON 接口，并保留旧接口作为兼容回退。
  - 默认 `X-Xcode-Version` 更新为 `27.0 (27A5218g)`，并迁移旧的 GrandSlam User-Agent 配置。
  - 新增 `MacODAProviderTests`，覆盖 401、429、`-45063`、routing 失败、resync、header 一致性和重置。
  - 新增 2FA 手机号解析、412 重试、禁止 `"1"` 回退、保留 anisette 机型和仅升级 OS 段的测试。

- `source/SideStore`
  - `OnDeviceAnisetteManager` 改用 `MacODAProvider`。
  - `AuthManager.signOut(keepAnisetteData: false)` 会清理 macOS CoreADI identity/store。
  - 更新 “Reset adi.pb” 提示文案。
  - `Export Account` 在 On-Device 模式下不再要求旧的远程 Anisette 字段；远程模式保留原备份逻辑，证书缺失时给出明确错误。

- `source/LiveContainer-SideStore`
  - 已同步上述 SideSign、SideStore 和 AnisetteKit 修复。
  - 拿不到手机号列表时，UI 和 CLI 仍允许选 SMS/Phone Call，通过现代接口探测真实 ID；如果 Apple 明确表示没有受信任手机号，会提示先在 Apple ID 设置里添加。
  - `Dependencies/SideSign/Package.swift` 改为本地 `../AnisetteKit`。
  - 已移除 Xcode workspace `Package.resolved` 中的远端 AnisetteKit pin。
  - `Dependencies/AnisetteKit` 是 `source/AnisetteKit` 的完整副本，包含 `Vendor/UnicornTCI.xcframework`。

- `source/LiveContainer`
  - `.github/build_github.sh` 支持通过 `SIDESTORE_IPA=/path/to/SideStore.ipa` 使用本地构建的 SideStore IPA。

## 验证状态

已在 Linux 上完成：

- `AnisetteKit` 完整编译通过。
- `SideSign` 完整编译通过，22 个测试全部通过（Docker `swift:6.0-noble`，Swift 6.0.3）。
- `LiveContainer-SideStore/Dependencies/SideSign` 完整编译通过，22 个测试全部通过。
- 使用真实 Apple provisioning 流程动态验证了 `ProvisioningEnd` → `SetIDMSRouting` → `headers`，以及 pending session 的 destroy 后重新 begin。
- 修改过的 SideStore Swift 文件（含 `ImportedAccount` 的旧字段兼容解码修复）通过 `swiftc -parse`，构建脚本通过 `sh -n`。

已通过 GitHub Actions 的 macOS runner 完成完整 IPA 构建：

- 构建仓库：<https://github.com/nfrhnh/sidestore-oda-fix>
- 构建运行：<https://github.com/nfrhnh/sidestore-oda-fix/actions/runs/51250412156>
- 最终 IPA：`dist/LiveContainer+SideStore-oda-fix.ipa`
- SHA-256：`15c480eedd685787ec12ebc70425d023a6aed9718e24a9f41430f96551f0c5db`
- 已检查新 IPA 中的 `SideStoreApp.framework/SideStore` 包含新的导出错误提示字符串，且不再包含旧的 `Account or signing data is missing`。

真机验证结果：

- 已在 iPhone 上用 iLoader 覆盖安装 `71957389...` 版本，确认登录和 SMS 2FA 恢复正常（`-22410` 修复生效）。
- 本版新增的 `Export Account` On-Device 修复尚未做真机验证。

尚未完成：

- 在 iPhone 上用 iLoader 安装本版 IPA，验证 `Export Account` 不再报 `Account or signing data is missing`。

## 维护

官方更新后不需要每次都跑测试和构建：

1. 先运行 `scripts/check_upstream.sh`，只检查上游有没有动到我们补丁涉及的文件。
2. 只有提示“触及我们的补丁文件”时，才重放补丁并运行 `scripts/test_swift_docker.sh`。
3. 只有准备装到手机或改了打包脚本时，才导出并构建 IPA。

基线提交、补丁重放步骤和 Docker Swift 6 环境说明见 `UPSTREAM.md`。

## 上游反馈

- SideSign #2：<https://github.com/SideStore/SideSign/issues/2#issuecomment-7961502934>
- SideStore #1765：<https://github.com/SideStore/SideStore/issues/1765#issuecomment-7961509354>
- SideStore #1789：<https://github.com/SideStore/SideStore/issues/1789#issuecomment-7961515699>
- SideStore #1745：<https://github.com/SideStore/SideStore/issues/1745#issuecomment-7961521341>
- LiveContainer #1818：<https://github.com/LiveContainer/LiveContainer/issues/1818>

## 目录

- `source/AnisetteKit`：AnisetteKit 修复源码。
- `source/SideSign`：SideSign 修复源码和测试。
- `source/SideStore`：SideStore 修复源码。
- `source/LiveContainer-SideStore`：二合一实际使用的 SideStore 源码树，已同步修复。
- `source/LiveContainer`：LiveContainer 源码树和打包脚本。
- `patches/`：各仓库的 unified diff，便于审查或移植。
- `scripts/build_macos.sh`：macOS/Xcode 一键构建脚本。
- `scripts/export_github_repo.sh`：导出不含 `.git`/`.build` 的干净仓库目录，供 GitHub Actions 构建。
- `.github/workflows/build-oda-fix.yml`：GitHub Actions macOS 构建 workflow。

原始 IPA 保留在 `../iOS开发/`，未修改、未覆盖。

- `LiveContainer+SideStore.ipa` SHA-256：`9cc00834bc7256e8f8c1923dfaf01e8aafa8d8338188378268fd82b07ad90027`
- `LiveContainer+SideStore-login-fix3.ipa` SHA-256：`1da79b4914706c1e466bb33153b49317ae4c6e3e0a78d8340b06deb490de4e16`
