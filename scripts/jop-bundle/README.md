# jop macOS 离线包

在 MacBook 上使用 JumpServer 跳板 CLI（`jop`），与 `jump-ops-panel` + `mcp-jumpserver-gui-sucks` 开发机行为一致。

## 要求

- macOS 11+
- **Python 3.12+**（推荐 `brew install python@3.12`）
- 能访问各环境 JumpServer URL（公司 VPN/网络）
- 可选：`brew install tesseract` — Stage/Singtel 验证码登录 OCR 更稳

## 安装

```bash
tar xzf jop-macos-*.tar.gz
cd jop-macos-bundle
./install-mac.sh
```

覆盖已有安装：`./install-mac.sh --force`

自定义安装路径：

```bash
JOP_HOME="$HOME/jop" ./install-mac.sh
```

## 配置

1. 编辑 `~/.local/share/jop-bundle/jump-ops-panel/config/profiles.yaml`（安装器已从 example 复制）
2. 密码：在该目录创建 `.env`（参考 `config/local.env.example`），写入 `profiles.yaml` 里的 `password_env` 变量  
   **勿把 `.env` 提交 git 或打进包。**

```bash
export PATH="$HOME/bin:$PATH"
jop use cube
jop login cube
jop doctor
jop id
```

## 环境变量（高级）

| 变量 | 说明 |
|------|------|
| `JOP_DATA_DIR` | auth-state、current-profile（默认 `~/.local/state/jop`） |
| `JOP_CONFIG` | 覆盖 profiles.yaml 路径 |
| `CUBE_EXEC_TIMEOUT` | 远程命令总超时 |
| `JOP_BUNDLE` | 安装根（`install-mac.sh` 写入 launcher） |

## 故障排查

- **`python3` 版本过低**：设置 `CUBE_PYTHON=/opt/homebrew/bin/python3.12` 后重跑 `install-mac.sh`
- **验证码失败**：`export MCP_JUMPSERVER_GUI_SUCKS_AUTO_CAPTCHA=false` 后 `jop login <profile>` 手动输入
- **找不到 jop**：确认 `~/bin` 在 `PATH` 中

## 包内容

- `jump-ops-panel/` — `jop.sh`、配置示例、`jump_ops_panel` 源码
- `mcp-jumpserver-gui-sucks/` — KoKo 终端 / SFTP / 登录 MCP 实现
- `install-mac.sh` — 创建 venv、`pip install -e`、写入 `~/bin/jop`