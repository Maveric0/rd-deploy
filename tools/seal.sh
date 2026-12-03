#!/usr/bin/env bash
# =============================================================================
# seal.sh —— 把部署脚本（含机密）打包、加密、签名，输出到 bundle/，可以放心提交到公开仓库
#
#   bundle/rustdesk.bundle.enc   AES-256-CBC（PBKDF2-SHA256 20 万轮）加密的 tar.gz
#   bundle/rustdesk.bundle.mac   对 .enc 的 HMAC-SHA256，开机时先验签，不通过绝不解密执行
#
# 密码文件不存在时会自动生成（32 字节随机数）。密码不会打印，也不会出现在命令行参数里。
#
# 用法：tools/seal.sh [源目录] [密码文件]
#   源目录默认 ..（仓库的上一级），里面要有：
#     rustdesk-bootstrap.sh  rustdesk-bootstrap.service  rustdesk-web.service
#   密码文件默认 <源目录>/rustdesk.pass
# =============================================================================
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$(cd "${1:-$REPO_DIR/..}" && pwd)"
PASS_FILE="${2:-$SRC/rustdesk.pass}"
FILES=(rustdesk-bootstrap.sh rustdesk-bootstrap.service rustdesk-web.service)
ITER=200000

die() { echo "错误: $*" >&2; exit 1; }
case "$SRC/" in "$REPO_DIR/"*) die "源目录不能在仓库里面（明文脚本含机密）" ;; esac
for f in "${FILES[@]}"; do [[ -f "$SRC/$f" ]] || die "缺少 $SRC/$f"; done
bash -n "$SRC/rustdesk-bootstrap.sh" || die "rustdesk-bootstrap.sh 语法错误"
command -v openssl >/dev/null || die "需要 openssl"

if [[ ! -s "$PASS_FILE" ]]; then
  (umask 077; openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n' > "$PASS_FILE")
  echo "已生成新密码 $PASS_FILE（未显示）"
fi
chmod 600 "$PASS_FILE"
RDPASS="$(tr -d '\n' < "$PASS_FILE")"
[[ "$RDPASS" =~ ^[A-Za-z0-9_-]{32,}$ ]] || die "密码文件内容不对（应为 32 位以上的字母数字）"
export RDPASS

TMP="$(mktemp -d)"; chmod 700 "$TMP"; trap 'rm -rf "$TMP"' EXIT
# 打包：去掉 macOS 扩展属性；属主统一成 root
# 把 rustdesk-update 填进 bundle 里的开机脚本：这样任何加载器（包括没写 rustdesk-update 的旧版）
# 部署出来的机器都有这个命令。它含 bundle 密码，只出现在加密后的 bundle 里，本机明文脚本不变。
url="$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null)" || die "本仓库没有 origin"
REPO="$(sed -E 's#^(https://github.com/|git@github.com:)##; s#\.git$##' <<<"$url")"
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "仓库名不对: $REPO"
UPD_URL="https://raw.githubusercontent.com/$REPO/main/bundle/rustdesk.bundle"
mkdir "$TMP/src"
for f in "${FILES[@]}"; do cp "$SRC/$f" "$TMP/src/$f"; done
[[ "$(grep -c '^RD_UPDATER_B64=""$' "$SRC/rustdesk-bootstrap.sh")" == 1 ]] || die 'rustdesk-bootstrap.sh 里要有唯一一行 RD_UPDATER_B64=""'
UPD_B64="$(sed -e "s|@P@|$RDPASS|" -e "s|@U@|$UPD_URL|" "$REPO_DIR/tools/rustdesk-update.in" | openssl base64 -A)"
sed "s|^RD_UPDATER_B64=\"\"\$|RD_UPDATER_B64=\"$UPD_B64\"|" "$SRC/rustdesk-bootstrap.sh" > "$TMP/src/rustdesk-bootstrap.sh"
[[ "$(grep -c '^RD_UPDATER_B64="..*"$' "$TMP/src/rustdesk-bootstrap.sh")" == 1 ]] || die "填入 rustdesk-update 失败"
bash -n "$TMP/src/rustdesk-bootstrap.sh" || die "填入 rustdesk-update 后语法错误"
COPYFILE_DISABLE=1 tar --format ustar --no-xattrs --no-mac-metadata --no-acls \
  --uid 0 --gid 0 --uname root --gname root -czf "$TMP/b.tgz" -C "$TMP/src" "${FILES[@]}"

openssl enc -aes-256-cbc -pbkdf2 -iter "$ITER" -md sha256 -salt -pass env:RDPASS \
  -in "$TMP/b.tgz" -out "$TMP/b.enc"
# HMAC 密钥 = sha256("rustdesk-mac:" + 密码)，与加密密钥分开
MACKEY="$(printf 'rustdesk-mac:%s' "$RDPASS" | openssl dgst -sha256 -r | cut -c1-64)"
MAC="$(openssl dgst -sha256 -mac HMAC -macopt "hexkey:$MACKEY" -r "$TMP/b.enc" | cut -c1-64)"

# 自检：解密回来和原文件一致
openssl enc -d -aes-256-cbc -pbkdf2 -iter "$ITER" -md sha256 -pass env:RDPASS -in "$TMP/b.enc" \
  | cmp -s - "$TMP/b.tgz" || die "解密自检失败"

mkdir -p "$REPO_DIR/bundle"
mv -f "$TMP/b.enc" "$REPO_DIR/bundle/rustdesk.bundle.enc"
echo "$MAC" > "$REPO_DIR/bundle/rustdesk.bundle.mac"
echo "已生成 bundle/rustdesk.bundle.enc（$(wc -c < "$REPO_DIR/bundle/rustdesk.bundle.enc" | tr -d ' ') 字节）和 .mac"
echo "下一步：git add bundle && git commit && git push"
