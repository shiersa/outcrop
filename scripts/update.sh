#!/usr/bin/env bash
#
# outcrop-update：下载最新 release，校验 sha256，按上次装的选项重装（install.sh --update）。
# 入口配置、密钥、ChatGPT 登录、状态栏的选项都不动，只换程序本体。
#
# 用法:
#   outcrop-update              有新版就装，已是最新就退出
#   outcrop-update --check      只看有没有新版，不装
#   outcrop-update --force      已是最新也重装一遍
#   outcrop-update v1.4.2       装指定版本
#
# 本机没有 outcrop-update 命令（没建过入口）时：bash ~/.config/claude-tmux/tools/scripts/update.sh
#
set -euo pipefail

REPO="shiersa/outcrop"
OPTS_FILE="${HOME}/.config/claude-tmux/install-options"

die() { echo "✗ $*" >&2; exit 1; }

check=0; force=0; want=""
for a in "$@"; do
    case "$a" in
        --check) check=1 ;;
        --force) force=1 ;;
        -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        v[0-9]*) want="$a" ;;
        *) die "不认识的参数：${a}（--help 看用法）" ;;
    esac
done

command -v curl >/dev/null 2>&1 || die "需要 curl"

case "$(uname -s)-$(uname -m)" in
    Darwin-*)                    plat="darwin-universal" ;;
    Linux-x86_64)                plat="linux-amd64" ;;
    Linux-aarch64|Linux-arm64)   plat="linux-arm64" ;;
    *) die "没有这个平台的安装包：$(uname -s) $(uname -m)" ;;
esac

current=""
[ -f "${OPTS_FILE}" ] && current="$(sed -n 's/^version=//p' "${OPTS_FILE}" | head -1)"

# 最新版本号：跟 /releases/latest 的跳转拿 tag，不走 API（没有限流、不用 token）
if [ -z "$want" ]; then
    url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")" \
        || die "连不上 GitHub —— 检查网络或代理"
    want="${url##*/}"
    case "$want" in v[0-9]*) ;; *) die "没拿到最新版本号（${url}）" ;; esac
fi

# v1.4.2 之前的安装包不认 --update，会按默认选项重装、把配置冲掉 —— 不让装
ver_num() { local v="${1#v}"; v="${v%%-*}"; IFS=. read -r a b c <<<"$v"; echo $(( ${a:-0} * 1000000 + ${b:-0} * 1000 + ${c:-0} )); }

echo "当前：${current:-未知（v1.4.2 之前装的不记版本）}"
echo "最新：${want}"
if [ "$want" = "$current" ] && [ "$force" -eq 0 ]; then
    echo "✓ 已是最新"
    exit 0
fi
[ "$check" -eq 1 ] && { echo "有新版，运行 outcrop-update 安装"; exit 0; }
[ "$(ver_num "$want")" -ge "$(ver_num v1.4.2)" ] \
    || die "${want} 还没有「只更新」功能，用它会按默认选项重装。要装旧版就下载安装包手动跑"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pkg="outcrop-${want}-${plat}.sh"
base="https://github.com/${REPO}/releases/download/${want}"
echo
echo "下载 ${pkg} ..."
curl -fL --progress-bar -o "${tmp}/${pkg}" "${base}/${pkg}" || die "下载失败：${base}/${pkg}"
curl -fsSL -o "${tmp}/${pkg}.sha256" "${base}/${pkg}.sha256" || die "下载校验文件失败"
if command -v shasum >/dev/null 2>&1; then
    ( cd "$tmp" && shasum -a 256 -c "${pkg}.sha256" >/dev/null ) || die "sha256 不对，没装"
else
    ( cd "$tmp" && sha256sum -c "${pkg}.sha256" >/dev/null ) || die "sha256 不对，没装"
fi
echo "✓ 校验通过"
echo

bash "${tmp}/${pkg}" --update
