# 上游基线与维护流程

本项目不直接修改上游仓库，而是保存“上游快照 + 按仓库拆分的补丁”。
官方更新后，按下面的流程重放补丁、跑测试、再构建 IPA。

## 当前基线

| 仓库 | 上游 | 分支 | 基线提交 |
| --- | --- | --- | --- |
| SideSign | `SideStore/SideSign` | `main` | `752d1ef602aa792a432ffa1e71646dc1ecf7363c` |
| SideStore | `SideStore/SideStore` | `develop` | `452e5f97796e8feae1725e7b15f4b1b0923c8a08` |
| LiveContainer-SideStore | `LiveContainer/SideStore` | `LiveContainerSupport` | `6c257acf15ef95a47759aaf4ff73819d5305d03a` |
| LiveContainer | `LiveContainer/LiveContainer` | `main` | `8db91242de6e8aba139bbb97dcd897dc7ea6294b` |
| AnisetteKit | `mahee96/AnisetteKit` | `main` | `db8b41022697b6c19be8a5f01a1ce834145a2a26` |

## 官方更新后的步骤

1. 先只检查上游有没有动到我们的补丁文件：

   ```bash
   scripts/check_upstream.sh
   ```

   脚本会输出“未触及我们的补丁文件，可跳过测试和构建”或“触及我们的补丁文件”。
   没触及就直接跳过，不需要跑测试，也不需要构建 IPA。

2. 只有脚本提示“触及我们的补丁文件”时，才拉取新的上游提交并用 `git apply --3way` 重放对应补丁：

   ```bash
   git -C source/SideSign fetch origin
   git -C source/SideSign checkout origin/main
   git -C source/SideSign apply --3way ../../patches/SideSign.patch
   ```

   `LiveContainer-SideStore` 的补丁不包含 `Dependencies/SideSign` 子模块内容；
   需要在该子模块里单独应用 `patches/SideSign.patch`，并把
   `source/AnisetteKit` 复制到 `Dependencies/AnisetteKit`。

   `AnisetteKit` 的 `Vendor/UnicornTCI.xcframework` 是本地二进制，不在补丁里；
   更新时从旧 `source/AnisetteKit/Vendor` 复制过去。`LiveContainer` 的
   `litehook` 是子模块，构建前执行 `git submodule update --init --recursive`。

3. 解决冲突后，用 Docker 里的 Swift 6 环境跑测试（有构建缓存，通常很快）：

   ```bash
   scripts/test_swift_docker.sh
   ```

4. 重新生成补丁：

   ```bash
   scripts/refresh_patches.sh
   ```

5. 只有准备装到手机、或者改了打包脚本时，才导出并构建 IPA：

   ```bash
   scripts/export_github_repo.sh
   ```

6. 如果上游已经合并了某个修复，删除对应补丁片段，只保留尚未合并的部分。

## 维护原则

- 每个修复尽量保持独立，便于上游合并后直接删除。
- 不把账号、密码、验证码、完整 Apple 响应或私钥写进仓库。
- 默认只跑 `scripts/check_upstream.sh`；只有触及补丁文件才跑 Swift 测试；只有准备安装或改打包时才构建 IPA。
- `swift:6.0-noble` 镜像和 `sidestore-oda-swift-build` 构建缓存可以保留复用。
