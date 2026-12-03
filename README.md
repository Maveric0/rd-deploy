# rustdesk-autodeploy

在 Debian 12/13 云服务器上**开机自动部署端口转发**（gost + 转发面板的 agent）和 Xboard 节点。（仓库名和脚本名是历史遗留，RustDesk 服务端和下载页已不再部署。）

同一个加载器可以放在任意多台服务器上：转发每台都跑，开机最先启动；Xboard 节点只在转发面板选出的一台"主服务器"上跑（其他服务器把 443 转给它），主服务器掉线约 1 分钟内换到另一台。DNS 由转发面板统一管理。

任何一台新开的服务器只要在面板的"开机脚本"里填一个不到 1KB 的加载器，第一次开机就会自动装好，配置（包括密钥）和其他服务器完全一致，客户端什么都不用改。

## 仓库里有什么

| 路径 | 说明 |
|---|---|
| `bundle/rustdesk.bundle.enc` | 部署脚本和 systemd 服务的打包文件，**已加密**（AES-256-CBC，PBKDF2-SHA256 20 万轮） |
| `bundle/rustdesk.bundle.mac` | 对 `.enc` 的 HMAC-SHA256 签名 |
| `tools/seal.sh` | 打包、加密、签名 |
| `tools/make-userdata.sh` | 生成填进面板的加载器 |
| `tools/rustdesk-update.in` | `rustdesk-update` 命令的模板（加载器和 bundle 共用） |

明文脚本含私钥和令牌，**不在仓库里**；`.gitignore` 也挡住了它们。

## 开机时发生什么

1. 加载器（cloud-init 首次开机执行一次）从本仓库下载 bundle，**先验签**，签名不对就拒绝执行。没有密码的人无法伪造签名，所以仓库被篡改也注入不了代码。
2. 解密，安装 `rustdesk-bootstrap.sh` 和两个 systemd 服务，设为开机自启。
3. **rustdesk-bootstrap.service（重要）**：最先启动转发（gost → agent），然后做网络调优，安装 `rustdesk-update`、`rustdesk-status` 两个命令，并清理旧版本装的 RustDesk 服务端和下载页。
4. **rustdesk-web.service（次要，低优先级，在 3 之后）**：安装 Xboard 节点（只装一次）；装好后这台才能被选为主服务器。是否运行由面板分配的主/备角色决定。它慢或失败都不影响转发。

之后每次开机都运行本机已安装的脚本，不再访问 GitHub。

## 服务器上的命令

| 命令 | 作用 |
|---|---|
| `rustdesk-update` | 不重启，更新到本仓库的最新 bundle 并重新运行部署脚本。可以重复运行。 |
| `rustdesk-status` | 显示这台是主服务器还是备用、相关服务是否在跑、最近的角色变化。 |

这两个命令由部署脚本本身安装，所以不管机器是用哪个版本的加载器开出来的，跑过一次就有。

## 使用

目录约定：仓库放在一个工作目录里，明文文件放在仓库的**上一级**：

```
工作目录/
├── rustdesk-bootstrap.sh        明文脚本（含机密）
├── rustdesk-bootstrap.service
├── rustdesk-web.service
├── rustdesk.pass                bundle 密码（首次运行 seal.sh 自动生成）
└── rustdesk-autodeploy/         本仓库
```

修改脚本后：

```bash
tools/seal.sh                      # 重新加密签名 bundle/
git add bundle && git commit -m "update bundle" && git push
```

生成面板用的开机脚本（会先确认 GitHub 上的 bundle 能验签通过）：

```bash
tools/make-userdata.sh             # 输出 ../rustdesk-userdata.sh
pbcopy < ../rustdesk-userdata.sh   # 粘贴到面板"开机脚本"框
```

常用选项：`--ref <commit>` 固定版本（默认跟随 `main`）、`--ssh-key ~/.ssh/id_ed25519.pub` 顺便加 root 登录公钥、`--append 文件` 追加面板原来的模板脚本。

## 安全说明

- 密码是 32 字节随机数，存在本地 `rustdesk.pass` 和面板的开机脚本里。**拿到密码就能解密所有历史版本的 bundle**（git 历史是公开的）。怀疑泄露时：换掉 bundle 里的令牌（agent 令牌、Xboard 令牌）本身，再删掉 `rustdesk.pass` 重新 `seal.sh`。
- 开机脚本会被面板保存，实例内也能通过云厂商的元数据接口读到。
- 加载器默认跟随 `main` 分支，所以更新 bundle 后，新开的服务器会自动用新版本；已经在跑的服务器不受影响。
