# 在 macOS/Xcode 上构建修复 IPA

当前 Linux 主机没有 `xcodebuild`/`xcrun` 和 iOS Swift SDK，因此完整 IPA 需要在 macOS 上构建。源码和测试已经同步到 `source/LiveContainer-SideStore`。

## 前置条件

- macOS + Xcode 27.2（与项目 nightly workflow 一致；较旧 Xcode 未验证）
- Homebrew
- `ldid`、`wget`、`zip`、`unzip`

```sh
brew install ldid wget
```

## 一键构建

在项目根目录执行：

```sh
chmod +x scripts/build_macos.sh
./scripts/build_macos.sh
```

脚本会：

1. 在 `source/LiveContainer-SideStore` 执行 `make build fakesign ipa`，生成 `SideStore.ipa`。
2. 在 `source/LiveContainer` 用 `xcodebuild archive` 构建 LiveContainer。
3. 用 `SIDESTORE_IPA=...` 调用 `.github/build_github.sh` 合并二合一 IPA。
4. 把结果复制到 `dist/LiveContainer+SideStore-oda-fix.ipa`。

如果已经有构建好的 SideStore IPA，可以跳过第一步：

```sh
SIDESTORE_IPA=/absolute/path/to/SideStore.ipa ./scripts/build_macos.sh
```

## 手动构建

### 1. 构建 SideStore

```sh
cd source/LiveContainer-SideStore
make build fakesign ipa
```

产物：`source/LiveContainer-SideStore/SideStore.ipa`。

### 2. 构建 LiveContainer

```sh
cd source/LiveContainer
xcodebuild archive \
  -archivePath archive \
  -scheme LiveContainer \
  -project LiveContainer.xcodeproj \
  -sdk iphoneos \
  -arch arm64 \
  -configuration Release
```

### 3. 合并二合一 IPA

```sh
cd source/LiveContainer
scheme=LiveContainer \
archive_path=archive \
SIDESTORE_IPA=/absolute/path/to/SideStore.ipa \
sh .github/build_github.sh
```

产物：`source/LiveContainer/LiveContainer+SideStore.ipa`。

## GitHub Actions 云端 macOS 构建

如果本机没有 macOS，可以把项目导出成干净仓库后推到 GitHub，用 GitHub Actions 的 macOS runner 构建。

```sh
cd /home/xyn/Workspaces/Projects/sidestore-oda-fix
./scripts/export_github_repo.sh
```

导出目录默认是 `dist/github-repo/`。把它推到一个 GitHub 仓库后，在 Actions 页面运行 `Build LiveContainer+SideStore ODA Fix`，完成后下载 artifact `LiveContainer+SideStore-oda-fix`。

说明：

- public 仓库使用 GitHub 标准 macOS runner 不消耗付费分钟；private 仓库会按 macOS 倍率消耗账户的免费 Actions 额度，超出可能计费。
- workflow 使用 `xcode-27` runner 和 Xcode 27.2，与项目 nightly workflow 一致。
- 推送代码到 GitHub 属于外部写入，需要你确认仓库和授权后再执行。

## 真机验证建议

1. 用 iLoader 安装新构建的 `LiveContainer+SideStore.ipa`。
2. 在 SideStore 设置中启用 On-Device Anisette。
3. 先执行一次 “Reset adi.pb”，确认会清掉旧的 `macadi/identity.json` 和 `macadi/store/`。
4. 重新登录 Apple ID，观察日志中是否出现：
   - `[MacODAProvider] Provisioning completed with Apple CoreADI`
   - `[OnDeviceAnisetteManager] [Fetch] Generated macOS CoreADI headers successfully.`
5. 如果仍失败，保留日志中的 `MacODAProvider`、`OnDeviceAnisetteManager` 和 `SideSign` 行；不要提供 Apple ID、密码、验证码或完整 `identity.json`。

## 补丁说明

- `patches/AnisetteKit.patch`：AnisetteKit 源码和 native bridge 修改；`Vendor/UnicornTCI.xcframework` 是二进制依赖，已直接放在 `source/AnisetteKit/Vendor` 和 `source/LiveContainer-SideStore/Dependencies/AnisetteKit/Vendor`，不包含在文本 patch 中。
- `patches/SideSign.patch`：SideSign 源码和测试修改。
- `patches/SideStore.patch`：SideStore 的 On-Device 接入和重置逻辑。
- `patches/LiveContainer.patch`：LiveContainer 打包脚本支持 `SIDESTORE_IPA`。
- `patches/LiveContainer-SideStore.patch`：二合一父仓库中的 SideStore 文件修改。
- `patches/LiveContainer-SideStore-SideSign.patch`：二合一子模块中的 SideSign 修改，包含本地 AnisetteKit 路径。
