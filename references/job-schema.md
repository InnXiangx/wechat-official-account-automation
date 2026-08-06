# Job schema

Create one UTF-8 JSON file per article under `data/inbox/`.

Required fields:

```json
{
  "job_id": "20260806-example-play",
  "status": "pending",
  "play": {
    "name": "玩法名称",
    "one_line_effect": "上传什么，得到什么",
    "target_user": "目标用户",
    "use_scenario": "使用场景",
    "suitable_photos": "适合的照片"
  },
  "images": [
    {
      "path": "D:/content/example/original.jpg",
      "role": "original",
      "rights_status": "待确认",
      "description": "原始照片"
    },
    {
      "path": "D:/content/example/result.jpg",
      "role": "result",
      "rights_status": "可公开",
      "description": "生成结果"
    }
  ],
  "cta": {
    "text": "微信搜索品牌名，上传一张照片，做我的同款~",
    "url": ""
  }
}
```

Use only these image roles: `original`, `result`, `comparison`, `detail`, `other`.

Use only these rights states: `可公开`, `内部示例`, `待确认`, `不可公开`.

Keep `job_id` to 3-80 ASCII letters, digits, underscores, or hyphens. Make image paths absolute or relative to the job file. Describe facts visible in the image; do not invent identities, testimonials, metrics, or product capabilities.
