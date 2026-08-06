# 微信公众号自动化 Skill

一个用于 Codex 的微信公众号内容自动化 Skill，将文章生产拆分为可检查、可恢复的五个阶段：写稿、封面、排版、状态检查和草稿箱同步。

它不会自动选题，也不会直接发布文章。只有用户明确说出“进草稿箱”时，才允许把当前版本同步到微信公众号草稿箱。

## 能做什么

- 根据结构化任务和真实例图生成公众号文章；
- 输出推荐标题、5 个备选标题、摘要、正文、配图说明、单一 CTA 和朋友圈分享文案；
- 使用图片生成工具制作 `900 × 383` 公众号封面；
- 配合 `gzh-design` 生成微信公众号兼容 HTML；
- 跟踪 Draft、Cover、Layout 和 Sync 的完成与过期状态；
- 在同步前检查文章版本、封面、排版和图片授权；
- 使用本机加密凭据写入公众号草稿箱，但不自动发布。

## 工作流程

| 用户口令 | 阶段 | 结果 |
| --- | --- | --- |
| `写公众号：……` | Draft | 标题、摘要、正文、配图说明和 CTA |
| `做封面` / `封面重做` | Cover | `900 × 383` 公众号封面 |
| `排版` / `重新排版` | Layout | 微信公众号兼容 HTML 和预览页 |
| `看看进度` | Status | 已完成、缺失、过期阶段及下一步建议 |
| `进草稿箱` | Sync | 经明确授权后写入或更新公众号草稿 |

每次只推进一个阶段。正文修改后，旧排版和草稿同步会被标记为过期；标题修改后，旧封面也会被标记为过期。

## 安装 Skill

克隆仓库：

```powershell
git clone https://github.com/InnXiangx/wechat-official-account-automation.git
```

将整个仓库文件夹放入 Codex 的 Skills 目录，或在 Codex 中直接指定该目录并调用：

```text
Use $wechat-official-account-automation to create a WeChat Official Account article task.
```

如果希望把自动化运行环境安装到独立工作目录，执行：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1 `
  -Destination D:\wechat-content-workspace
```

安装程序会复制干净模板，并从 `config.example.json` 创建本地 `config.json`。

## 开始使用

1. 编辑工作目录中的 `config.json`，填写品牌名、公众号 AppID、排版主题和其他公开配置。
2. 参考 [`references/job-schema.md`](references/job-schema.md)，在 `data/inbox/` 创建一个任务 JSON。
3. 确认任务里的图片路径、图片角色和授权状态真实准确。
4. 在 Codex 中说 `写公众号：<玩法名称>`，完成初稿后再分别触发封面、排版和草稿箱同步。

示例任务位于 [`assets/template/examples/sample/job.json`](assets/template/examples/sample/job.json)。请先替换其中的图片路径和品牌信息。

## 图片授权状态

- `可公开`：允许用于公开内容；
- `内部示例`：允许起草，但不能包装成真实用户案例；
- `待确认`：允许起草，进入草稿箱前必须人工确认；
- `不可公开`：流程立即停止。

## 凭据安全

不要把 AppSecret、访问令牌、Cookie 或真实业务素材提交到 GitHub。

同步脚本从当前 Windows 用户的本地应用数据目录读取 DPAPI 加密凭据。配置方法见 [`references/secrets.md`](references/secrets.md)。仓库中的 `.gitignore` 会排除本地配置、运行数据、加密凭据和日志。

## 目录结构

```text
wechat-official-account-automation/
├── SKILL.md                       # Codex 执行协议
├── agents/openai.yaml             # Skill 展示信息
├── scripts/install.ps1            # 工作目录安装脚本
├── references/
│   ├── job-schema.md              # 任务 JSON 格式
│   └── secrets.md                 # 本机凭据配置
└── assets/template/
    ├── config.example.json        # 无敏感信息的配置模板
    ├── prompts/                   # 写稿、封面和自动处理规则
    ├── scripts/                   # 流程、校验与同步脚本
    └── examples/                  # 示例任务
```

## 系统要求

- Windows PowerShell 5.1 或 PowerShell 7；
- Codex；
- 生成封面时需要可用的图片生成工具；
- 排版时需要安装 `gzh-design` Skill；
- 同步草稿箱时需要已认证的微信公众号 AppID 与 AppSecret。

## 安全边界

- 不从模糊表达推断草稿箱同步许可；
- 不自动公开发布公众号文章；
- 不虚构用户身份、评价、数据或产品能力；
- 不使用授权状态为“不可公开”的素材；
- 不把解密后的凭据写入文件、日志或终端输出。
