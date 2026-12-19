# 发布与推送流程

> owner 2026-12-19 长期授权：**pp-hub 验证通过后自动提交并推送 `master`，不再逐次询问。**
> 异常（远端有新提交导致非快进、合并冲突、需要强推、远端不可用/鉴权失败）一律停手并报告 owner。
> 本仓库独立于 pp 主仓库：`github.com/Leowuqunqun/pp-hub`，主分支 `master`。

## 每次改动后的固定步骤

1. **构建**：`./build.sh`（产出 `build/pp-hub.app`，build/ 与 _reference/ 不入库）
2. **验证**（至少跑与本次改动相关的项）：
   - `./Tests/smoke.sh`（需要运行中的 app 与辅助功能/麦克风权限）
   - `build/pp-hub.app/Contents/MacOS/pp-hub --selftest polish`
   - `build/pp-hub.app/Contents/MacOS/pp-hub --selftest voicefile <音频>`（音频 → 转写 + 纠错）
   - `build/pp-hub.app/Contents/MacOS/pp-hub --selftest summary <会议.md>`（会议转写 → 要点纪要）
   - 改到听写/会议的，用 `pphub://ctl/key`、`pphub://ctl/tapcmd` 或真人操作跑一遍真实应用进程
3. **更新版本说明**：`Resources/Info.plist` 的 `CFBundleShortVersionString`、README 有需要时同步
4. **检查**：`git status`（应干净或只有本次改动）+ `git diff` 自审；提交信息写清「改了什么 + 怎么验的」
5. **提交**：`git add … && git commit -m "…"`
6. **取远端**：`git fetch origin`；确认快进：`git rev-list --left-right --count origin/master...master` 应为 `0 N`
7. **推送**：`git push origin master`（普通推送，禁止任何强制形式）
8. **核对**：`git ls-remote origin refs/heads/master` 与 `git rev-parse HEAD` 一致
9. **落档**：SESSION.md 日志记「提交哈希 / 验证命令与结果 / 推送结果」

## 永不执行（即使出现异常也不绕路）

- `git push --force` / `-f` / `--force-with-lease`
- `git rebase`、`git reset --hard`、`git commit --amend`、`git branch -D`
- 推送前不 `git status`/`git diff` 检查、或非快进仍硬推

出现非快进/冲突：停手，把远端差异报告 owner，等指示。

## Tag / GitHub Release

tag 与 GitHub Release 的创建不在本授权内（按 owner 的明确指示再执行）。
发 Release 的步骤：`./build.sh package` 产出 zip → 打 tag `vX.Y.Z` → 推送 tag →
GitHub 上传资产，release notes 写明自签包需 `xattr -dr com.apple.quarantine` 放行。
