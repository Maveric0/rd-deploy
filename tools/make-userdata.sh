#!/usr/bin/env bash
# =============================================================================
# make-userdata.sh —— 生成填进云面板"开机脚本"框的加载器（不到 1KB，POSIX sh）
#
# 加载器在新实例首次开机时：写入 /usr/local/sbin/rustdesk-update 并执行它：从 GitHub 下载 bundle
# → HMAC 验签 → 解密 → 安装并（重新）启动服务。验签不通过就不执行（仓库被篡改也无法注入代码）。
# 以后在机器上运行 rustdesk-update 即可不重启更新到最新 bundle。
# 之后每次开机运行本机已安装的脚本，不再访问 GitHub。
#
# 用法：tools/make-userdata.sh [选项]
#   --repo 用户/仓库   默认取本仓库的 origin
#   --ref 分支或commit 默认 main（跟随最新 bundle；填 commit 则固定版本）
#   --pass 文件        密码文件（默认 ../rustdesk.pass）
#   --ssh-key 文件     顺便把这个公钥加进 root 登录公钥（默认不加）
#   --append 文件      把另一段脚本追加在最后（比如面板原来的模板脚本）
#   -o 文件            输出文件（默认 ../rustdesk-userdata.sh）
#
# 输出文件含解密密码，勿外传、勿提交。
# =============================================================================
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO=""; REF="main"; PASS_FILE="$REPO_DIR/../rustdesk.pass"; PUBKEY_FILE=""; APPEND=""
OUT="$REPO_DIR/../rustdesk-userdata.sh"
while (($#)); do
  case $1 in
    --repo) REPO=$2; shift ;;
    --ref) REF=$2; shift ;;
    --pass) PASS_FILE=$2; shift ;;
    --ssh-key) PUBKEY_FILE=$2; shift ;;
    --append) APPEND=$2; shift ;;
    -o) OUT=$2; shift ;;
    *) echo "未知参数 $1" >&2; exit 1 ;;
  esac
  shift
done
die() { echo "错误: $*" >&2; exit 1; }

if [[ -z "$REPO" ]]; then
  url="$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null)" || die "本仓库没有 origin，请用 --repo 指定"
  REPO="$(sed -E 's#^(https://github.com/|git@github.com:)##; s#\.git$##' <<<"$url")"
fi
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "仓库名不对: $REPO"
[[ "$REF" =~ ^[A-Za-z0-9_./-]+$ ]] || die "ref 不对: $REF"
[[ -s "$PASS_FILE" ]] || die "找不到密码文件 $PASS_FILE（先运行 tools/seal.sh）"
P="$(tr -d '\n' < "$PASS_FILE")"
[[ "$P" =~ ^[A-Za-z0-9_-]{32,}$ ]] || die "密码文件内容不对"
URL="https://raw.githubusercontent.com/$REPO/$REF/bundle/rustdesk.bundle"

# 测试用：RUSTDESK_TEST_URL=file:///路径/rustdesk.bundle 时跳过 GitHub 检查
if [[ -n "${RUSTDESK_TEST_URL:-}" ]]; then
  URL="$RUSTDESK_TEST_URL"
else
# 确认 GitHub 上的 bundle 能用这个密码验签（也就确认了已经推送、密码对得上）
mackey="$(printf 'rustdesk-mac:%s' "$P" | openssl dgst -sha256 -r | cut -c1-64)"
remote_mac="$(curl -fsSL --max-time 30 "$URL.mac" | tr -d ' \n')" || die "下载 $URL.mac 失败（还没推送？）"
calc_mac="$(curl -fsSL --max-time 120 "$URL.enc" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$mackey" -r | cut -c1-64)"
[[ -n "$remote_mac" && "$remote_mac" == "$calc_mac" ]] \
  || die "GitHub 上的 bundle 验签失败（密码不对，或刚推送 CDN 还没更新，几分钟后再试）"
fi

PUBKEY=""
if [[ -n "$PUBKEY_FILE" ]]; then
  PUBKEY="$(head -n1 "$PUBKEY_FILE")"
  [[ "$PUBKEY" =~ ^(ssh-|ecdsa-)[^\']+$ ]] || die "$PUBKEY_FILE 不像 SSH 公钥"
fi

umask 077
# 加载器先把自己的核心部分写成 /usr/local/sbin/rustdesk-update，再执行它。
# 以后在这台机器上运行 rustdesk-update，就能不重启地更新到 GitHub 上的最新 bundle。
{
  cat <<EOF
#!/bin/sh
umask 077
cat >/usr/local/sbin/rustdesk-update <<'Z'
#!/bin/sh
P='$P'
U=$URL
EOF
  cat <<'EOF'
set -e
command -v openssl >/dev/null && command -v curl >/dev/null || { apt-get update; apt-get install -y openssl curl; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
k=$(printf 'rustdesk-mac:%s' "$P" | openssl dgst -sha256 -r | cut -c1-64)
n=0
until curl -fsSL -o e "$U.enc" && curl -fsSL -o m "$U.mac" && [ "$(openssl dgst -sha256 -mac HMAC -macopt "hexkey:$k" -r e | cut -c1-64)" = "$(tr -d ' \n' < m)" ]; do
  n=$((n+1)); [ $n -lt 30 ] || { echo "verify failed" >&2; exit 1; }; sleep 10
done
RDPASS=$P openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 -pass env:RDPASS -in e | tar xzf -
install -m 700 rustdesk-bootstrap.sh /usr/local/sbin/
install -m 644 rustdesk-bootstrap.service rustdesk-web.service /etc/systemd/system/
cd /
systemctl daemon-reload
systemctl enable rustdesk-bootstrap rustdesk-web
if [ -t 1 ]; then systemctl restart rustdesk-bootstrap rustdesk-web; echo "updated"; else systemctl restart --no-block rustdesk-bootstrap rustdesk-web; fi
Z
chmod 700 /usr/local/sbin/rustdesk-update
/usr/local/sbin/rustdesk-update
EOF
  if [[ -n "$PUBKEY" ]]; then
    printf "mkdir -p /root/.ssh; grep -qxF '%s' /root/.ssh/authorized_keys 2>/dev/null || echo '%s' >> /root/.ssh/authorized_keys\n" "$PUBKEY" "$PUBKEY"
  fi
  if [[ -n "$APPEND" ]]; then
    echo "set +e"
    grep -v '^#!' "$APPEND"
  fi
} > "$OUT"
chmod 600 "$OUT"
sh -n "$OUT" || die "生成的脚本语法有误"
echo "已生成 $OUT（$(wc -c < "$OUT" | tr -d ' ') 字节）。GitHub 上的 bundle 验签通过。"
echo "复制到剪贴板：pbcopy < $OUT"
