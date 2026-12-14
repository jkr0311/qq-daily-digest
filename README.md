# QQ 每日摘要 · 本地探针 + 筛选 + 看板

把 QQ 群消息变成每日摘要的一套**纯本地**工具：离线解析 QQ NT 的本地数据库，导出白名单群消息，关键词筛选出值得看的条目，再喂给一个每日信息看板前端展示。

## 设计原则（红线）

- **纯本地、不联网**：只读 QQ 已经存在你硬盘上的数据库副本，不模拟登录、不碰协议、不注入进程。
- **不从服务器拉数据**：群文件只复制本地已下载的；没下载的只进清单，绝不联网下载。
- **白名单制**：只导出 `config.json` 里列出的群；私聊和非白名单群永远不导出。
- **原库只读**：数据库先复制成快照副本（两遍哈希一致才算干净），解密只在副本上做。
- **密钥只存本机**：16 字符密钥从 QQ 进程内存只读扫描取得，存在本机 `key.txt`，代码从不打印、不上传。`key.txt` 已在 `.gitignore` 中，**不要把真实密钥提交到任何仓库**。

## 架构

```
QQ NT 本地数据库 nt_msg.db（SQLCipher 加密）
        │  probe/qq-db-probe.ps1：定位 → 快照副本 → 只读内存取钥
        ▼
probe/qq_export.py：解密快照 → 白名单群 JSONL + 群文件清单
        │  export/<群号>.jsonl、export/files-manifest.jsonl
        ▼
digest/digest.py：水位线增量 + 关键词筛选 → digest.json / digest.md
        │
        ▼
dashboard/index.html：消费 digest.json 渲染每日条目
```

原部署里，关键词命中还会再经一层 LLM 语义筛选（判断哪条真需要行动、和课表撞不撞），线上看板也是带状态同步的私有部署；本仓库公开的是探针、导出器、确定性筛选和前端演示页，`digest.json` 正是那一层的输入接口。

## 目录

| 路径 | 说明 |
|---|---|
| `probe/qq-db-probe.ps1` | 探针主脚本：找库、快照、取钥、调导出器 |
| `probe/fallback-keyscan.ps1` | 只读内存扫描取钥（OpenProcess + ReadProcessMemory，不注入） |
| `probe/fallback-decrypt.ps1` | 密钥验证 / 备用解密 |
| `probe/qq_export.py` | 导出器：SQLCipher 解密、protobuf 解析、白名单导出、群文件清单与收集 |
| `probe/run-probe.bat` | 双击跑探针 |
| `probe/run-export.bat` | 只重跑导出器 |
| `probe/setup-daily-probe.bat` | 注册每日 06:20 计划任务（错过补跑 + 唤醒 + 电池允许） |
| `probe/install-python.ps1` | 装便携 Python 3.12.8 + sqlcipher3-wheels 到 `probe/python/` |
| `digest/digest.py` | 水位线增量筛选，生成 `digest.json` / `digest.md` |
| `dashboard/index.html` | 看板前端演示（消费 `digest.json`，无数据时用虚构示例） |
| `config.example.json` | 群号白名单配置示例 |

## 使用

前置：Windows + QQ NT 已登录。

1. 把 `config.example.json` 复制为 `probe/config.json`（以及仓库根目录 `config.json` 供 digest 用），填上你要监测的群号。
2. 首次运行 `probe/install-python.ps1`（下载便携 Python 与 sqlcipher3-wheels）。
3. 双击 `probe/run-probe.bat`：自动定位数据库、做快照、取钥、导出到 `probe/export/`。
4. 跑筛选：`python digest/digest.py --export-dir probe/export --config config.json --out-dir dashboard`
5. 用任意静态服务器打开 `dashboard/`（如 `python -m http.server -d dashboard`）看结果。
6. 想每天自动跑：双击 `probe/setup-daily-probe.bat` 注册计划任务（默认每天 06:20，电脑睡眠会唤醒、错过会补跑；QQ 需保持登录）。

## 安全说明

- 本工具只处理**你自己账号、你自己电脑上**的数据；请勿用于抓取他人聊天记录。
- `key.txt`、`config.json`、快照、导出数据都已 gitignore；公开分享代码前请再次确认没有把它们带上。
- 内存扫描是只读的（`PROCESS_QUERY_INFORMATION | PROCESS_VM_READ`），不注入、不挂起、不写内存。

## 致谢

导出器的 protobuf 解析与解密思路参考了开源项目 NS9927/QQ-chat-history-skill 与 QQBackup 的 nt_msg_db_util，代码中保留了出处注释。

## 协议

MIT
