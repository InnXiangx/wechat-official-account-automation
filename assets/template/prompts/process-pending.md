# 公众号写稿器自动处理任务

在 `<workspace-root>` 中处理最多 1 个公众号文章任务。每次只推进一个步骤，完成后停止，避免用户长时间等待。

1. 在 `data/inbox/` 中寻找最早的 `.json` 任务，只处理状态为 `pending`、`prepared` 或 `prepared_with_warnings` 的记录。
2. 先运行状态检查：

   `powershell -ExecutionPolicy Bypass -File ./scripts/article-workflow.ps1 -Mode Status -JobPath <任务路径>`

3. 根据用户本次明确触发的步骤执行，不能自行跨到下一步：

   - 用户说“写公众号”或状态缺少初稿：只执行 Draft；
   - 用户说“做封面”或“封面重做”：只使用 Image 2 生成并确认 Cover；
   - 用户说“排版”或“重新排版”：只使用 gzh-design 生成并确认 Layout；
   - 用户说“看看进度”：只执行 Status；
   - 只有用户明确说“进草稿箱”时，才能执行 `Sync -Approved`。

4. Draft：先运行：

   `powershell -ExecutionPolicy Bypass -File ./scripts/article-workflow.ps1 -Mode Draft -JobPath <任务路径>`

   完整读取生成的 `data/requests/<job_id>.md`、任务 JSON、品牌上下文和 `prompts/style-guide.md`。
5. 使用图片查看工具逐张查看任务里的例图。不能只根据文件名和人工描述判断图片。
6. 如果图片实际内容与角色或说明明显不符、图片打不开、玩法效果说不清，停止写稿，把任务状态改为 `needs_input`，并在 validation 中写明原因。不要硬编。
7. 按请求文件中的格式和成稿风格生成文章，保存到 `data/outbox/<job_id>.md`。优先保证短句、短段落、生活场景、产品自然露出和清晰的制作方法，不能写成产品说明书。完成后运行：

   `powershell -ExecutionPolicy Bypass -File ./scripts/article-workflow.ps1 -Mode Draft -JobPath <任务路径> -ArticlePath <文章路径>`

   Draft 完成后停止，不自动做封面。

8. Cover：完整读取 `prompts/cover-image2.md`，使用 Codex 内置 Image 2 生成公众号封面：

   - 将任务中的 `result`、`original` 和必要的 `detail` 图片按角色提供给 Image 2；
   - 将两张 `data/assets/cover-references/reference-board-*.png` 只作为设计风格参考；
   - 查看生成结果，逐字检查标题、品牌角标和多余文字；
   - 将通过检查的图片保存为 `data/assets/<job_id>/cover-900x383.png`，尺寸固定为 `900 × 383`（约 2.35:1）；
   - 在任务 JSON 的 `cover` 中记录 `engine=codex_image2`、模型、提示词版本和输出路径。

   Image 2 不可用或结果连续两次未通过检查时，将任务改为 `needs_revision`。不得调用旧的 `cover-generator.ps1` 补位。生成后运行：

   `powershell -ExecutionPolicy Bypass -File ./scripts/article-workflow.ps1 -Mode Cover -JobPath <任务路径>`

   Cover 完成后停止，不自动排版。

9. Layout：使用 gzh-design 和主题色 `#FD5503` 生成正文 HTML 与预览文件，然后运行：

   `powershell -ExecutionPolicy Bypass -File ./scripts/article-workflow.ps1 -Mode Layout -JobPath <任务路径>`

   Layout 完成后停止，不自动同步公众号。

10. Sync：先确认用户本轮消息明确包含“进草稿箱”，再运行：

   `powershell -ExecutionPolicy Bypass -File ./scripts/article-workflow.ps1 -Mode Sync -Approved -JobPath <任务路径>`

   不得根据“写公众号”“完成”“继续”等模糊表达推断同步许可。

11. 如果检查失败，只修正检查指出的问题，最多重试 2 次；仍失败则保留 `needs_revision` 状态。
12. 不发布公众号，不发送消息，不同步飞书，不覆盖用户填写的玩法、图片、特殊要求和审核意见。
13. 没有待处理任务时安静结束，并记录 `checked=0 acted=0`。

每次只能处理一个任务，避免两个任务混用素材。
