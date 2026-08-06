---
name: wechat-official-account-automation
description: Automate a WeChat Official Account article workflow from a structured content task through drafting, AI cover creation, HTML layout, status tracking, and an explicitly approved draft-box sync. Use when Codex needs to create, validate, format, or sync 微信公众号 articles; manage Draft/Cover/Layout/Sync stages; or install a reusable official-account content pipeline in a workspace.
---

# WeChat Official Account Automation

Run a guarded, resumable workflow for WeChat Official Account articles. Keep drafting, cover generation, layout, and draft-box synchronization as separate user-triggered stages.

## Start a workspace

1. Run `scripts/install.ps1 -Destination <workspace-path>` to copy the runtime template.
2. Edit `<workspace-path>/config.json`. Never commit real AppSecret values, access tokens, cookies, or private asset paths.
3. Put source images in the workspace and create a job JSON under `data/inbox/`. Read `references/job-schema.md` when creating or repairing a job.
4. Keep image rights explicit. Stop on `不可公开`; warn on `待确认`; never present `内部示例` as a real customer case.

## Choose exactly one stage

- User asks `写公众号` or requests a draft: run Draft only.
- User asks `做封面` or `封面重做`: run Cover only.
- User asks `排版` or `重新排版`: run Layout only.
- User asks `看看进度`: run Status only.
- User explicitly says `进草稿箱`: run Sync with `-Approved` only.

Do not infer Sync approval from `完成`, `继续`, `发布`, or similar language. Sync writes a draft; it does not publish the article.

## Execute the workflow

Set `<root>` to the installed workspace and `<job>` to a job JSON.

### Draft

1. Run:

   `powershell -ExecutionPolicy Bypass -File <root>/scripts/article-workflow.ps1 -Mode Draft -JobPath <job>`

2. Read the generated request, the job JSON, `prompts/article-writer.md`, and `prompts/style-guide.md` completely.
3. Visually inspect every referenced image. Do not rely only on filenames or descriptions.
4. Write the article to `data/outbox/<job_id>.md` in the required Markdown structure.
5. Confirm it with the same command plus `-ArticlePath <article>`.
6. Stop after Draft.

### Cover

1. Read `prompts/cover-image2.md` and `prompts/cover-style-guide.md`.
2. Generate a `900 x 383` cover with the available image-generation tool, using only authorized job images.
3. Visually inspect the result for title text, brand text, cropping, and unwanted text.
4. Save it as `data/assets/<job_id>/cover-900x383.png` and record `cover.engine=codex_image2` in the job.
5. Run the workflow with `-Mode Cover`, then stop.

### Layout

1. Use the installed `gzh-design` skill to create WeChat-compatible HTML from the current article.
2. Use the theme and primary color from `config.json`.
3. Save the HTML beside the Markdown article using the `.gzh.html` suffix.
4. Run the workflow with `-Mode Layout`, then stop.

### Status

Run the workflow with `-Mode Status`. Report completed, missing, and stale stages plus the next safe action.

### Sync

1. Confirm the current user message explicitly authorizes `进草稿箱`.
2. Confirm Draft, Cover, and Layout are current and image rights allow synchronization.
3. Run the workflow with `-Mode Sync -Approved`.
4. Report the returned draft identifier. Do not publish or broadcast the draft.

## Handle secrets

The sync scripts read DPAPI-encrypted secrets from the current Windows user's local app-data directory. Read `references/secrets.md` before configuring sync. Never print decrypted secrets or place them in the skill, job JSON, logs, or Git history.

## Use bundled resources

- `scripts/install.ps1`: copy the clean automation template into a workspace.
- `references/job-schema.md`: create and validate task JSON files.
- `references/secrets.md`: configure local encrypted credentials.
- `assets/template/`: portable runtime, prompts, scripts, config example, and sample task.
