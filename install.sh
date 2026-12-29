#!/usr/bin/env bash
#
# outcrop 安装器 —— 编译、部署 hook、写 tmux 配置、注册 settings.json、核查。
# 幂等，已存在的配置不覆盖。
#
# 用法:
#   ./install.sh
#   ./install.sh --dry-run
#   ./install.sh --ascii            图标退成纯 ASCII（● ✓ · … 显示成方块时）
#   ./install.sh --subshell         标签栏改用子进程渲染
#   ./install.sh --no-tmux          只装 statusline
#   ./install.sh --no-notify        wait 时不发系统通知
#   ./install.sh --done-ttl 600     done 多久褪成 idle，0=不褪
#   ./install.sh --no-dir           pane 边框也不显示目录
#   ./install.sh --tab-dir          标签栏也显示目录（多 pane 时只代表当前那块）
#   ./install.sh --no-pane-count    标签栏不显示分屏块数
#   ./install.sh --no-session       不显示 session 名（跨会话通信寻址用的那个）
#   ./install.sh --session-max 12   session 名最多占几列（默认 16，保末尾截断）
#   ./install.sh --dir-max 12       目录段最多占几列（默认 28，超出保末尾截断）
#   ./install.sh --dir-full         目录段总是显示完整路径（默认与窗口名重复时省略末级）
#   ./install.sh --no-title         pane 边框仍显示进程名，不显示你输入的内容
#   ./install.sh --title-max 24     标题最多占几列（默认 40）
#   ./install.sh --yes              跳过交互菜单，直接按默认装
#   ./install.sh --pricing-sync     装一个每周同步单价的 LaunchAgent
#   ./install.sh --profiles-only    只装启动入口（默认叫 cc-xxx）和 claude-bridge，状态栏 / hook / tmux 都不装
#   ./install.sh --no-profiles      只装状态栏，装完不问要不要建启动入口
#   ./install.sh --update           只更新程序：按上次装的选项重装，不弹菜单、不问建入口
#
# 不带任何配置开关、且在终端里运行时，会先弹一个勾选菜单（已装过的话，上次的选项已填好）。
# 每次装完都把选项记进 ~/.config/claude-tmux/install-options，--update 和菜单都从这里读。
#
set -uo pipefail

echo "===== SCRIPT START ====="
echo

DRY_RUN=0; ASCII=0; SUBSHELL=0; NO_TMUX=0; NOTIFY=1; DONE_TTL=900
NO_DIR=0; TAB_DIR=0; NO_PANE_CNT=0; DIR_MAX=28; DIR_FULL=0; NO_TITLE=0; TITLE_MAX=40
NO_SESS=0; SESS_MAX=16
NO_MENU=0; PRICING_SYNC=0; PROFILES_ONLY=0; NO_PROFILES=0; UPDATE=0
# 菜单里勾了「启动入口」就是已经回答过要建，装完直接进向导，不再问一遍
WIZARD_DIRECT=0

# 记下哪些是用户显式写的 —— 写了开关就说明他知道自己要什么，别再弹菜单打断
CONFIG_ARGS=0
for a in "$@"; do
    case "${a}" in
        --dry-run|-h|--help|--no-menu|--yes|-y|--update) ;;
        --*) CONFIG_ARGS=1 ;;
    esac
    [ "${a}" = "--update" ] && UPDATE=1
done

# ---------------------------------------------------------------------------
# 上次的选项：菜单拿来当初始值，--update 直接照装 —— 升级不该把用户调过的东西打回默认。
# 有记录读记录；没有（v1.4.2 之前装的）就从装好的文件反推能推的那几项。
# ---------------------------------------------------------------------------
OPTS_FILE="${HOME}/.config/claude-tmux/install-options"
PRESET=""; PRESET_FROM=""
infer_flags() {
    local sl="${HOME}/.config/claude-statusline/claude-statusline"
    local hook="${HOME}/.config/claude-tmux/state.sh" f="" v
    if [ ! -x "${sl}" ]; then
        # 没有状态栏但有入口脚本 = 当初只装了入口
        [ -f "${HOME}/.config/claude-tmux/tools/scripts/profile.sh" ] && echo "--profiles-only"
        return
    fi
    if [ ! -f "${hook}" ]; then
        f="${f} --no-tmux"
    else
        v="$(sed -n 's/^NOTIFY=//p' "${hook}" | head -1)";     [ "${v}" = "0" ] && f="${f} --no-notify"
        v="$(sed -n 's/^DONE_TTL=//p' "${hook}" | head -1)";   [ -n "${v}" ] && [ "${v}" != "900" ] && f="${f} --done-ttl ${v}"
        v="$(sed -n 's/^TITLE=//p' "${hook}" | head -1)";      [ "${v}" = "0" ] && f="${f} --no-title"
        v="$(sed -n 's/^TITLE_FILL=//p' "${hook}" | head -1)"; [ -n "${v}" ] && [ "${v}" != "40" ] && f="${f} --title-max ${v}"
    fi
    if [ -f "${HOME}/Library/LaunchAgents/com.outcrop.pricing-sync.plist" ] \
       || [ -f "${HOME}/.config/systemd/user/outcrop-pricing-sync.timer" ]; then
        f="${f} --pricing-sync"
    fi
    echo "${f# }"
}
if [ -f "${OPTS_FILE}" ]; then
    PRESET="$(sed -n 's/^flags=//p' "${OPTS_FILE}" | head -1)"
    PRESET_FROM="上次安装（$(sed -n 's/^version=//p' "${OPTS_FILE}" | head -1)）"
elif [ -x "${HOME}/.config/claude-statusline/claude-statusline" ] \
     || [ -f "${HOME}/.config/claude-tmux/tools/scripts/profile.sh" ]; then
    PRESET="$(infer_flags)"
    PRESET_FROM="现有安装反推（目录宽度、ASCII 这类只在 tmux 配置里的项按默认）"
fi
# 只在用户自己没写配置开关时套用：写了开关就是要按开关装
# --update 后面再跟的开关叠加在记录上（比如 --update --ascii）
if { [ "${CONFIG_ARGS}" -eq 0 ] || [ "${UPDATE}" -eq 1 ]; } && [ -n "${PRESET_FROM}" ]; then
    # shellcheck disable=SC2086  # 记录里只有开关和数字，按空格拆正是要的
    set -- ${PRESET} "$@"
fi
if [ "${UPDATE}" -eq 1 ]; then
    if [ -z "${PRESET_FROM}" ]; then
        echo "✗ 这台机器上没装过 outcrop，没什么可更新的 —— 去掉 --update 正常安装"
        echo; echo "===== SCRIPT END ====="; exit 1
    fi
    echo "只更新程序，选项沿用${PRESET_FROM}："
    echo "   ${PRESET:-（全部默认）}"
    echo
fi

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)   DRY_RUN=1 ;;
        --ascii)     ASCII=1 ;;
        --subshell)  SUBSHELL=1 ;;
        --no-tmux)   NO_TMUX=1 ;;
        --no-notify) NOTIFY=0 ;;
        --done-ttl)  shift; DONE_TTL="${1:-900}" ;;
        --no-dir)    NO_DIR=1 ;;
        --tab-dir)   TAB_DIR=1 ;;
        --no-pane-count) NO_PANE_CNT=1 ;;
        --no-session) NO_SESS=1 ;;
        --session-max) shift; SESS_MAX="${1:-16}" ;;
        --dir-max)   shift; DIR_MAX="${1:-28}" ;;
        --dir-full)  DIR_FULL=1 ;;
        --no-title)  NO_TITLE=1 ;;
        --title-max) shift; TITLE_MAX="${1:-40}" ;;
        --no-menu|--yes|-y) NO_MENU=1 ;;
        --pricing-sync)     PRICING_SYNC=1 ;;
        --profiles-only)    PROFILES_ONLY=1 ;;
        --no-profiles)      NO_PROFILES=1 ;;
        --update)           NO_MENU=1; NO_PROFILES=1 ;;
        -h|--help)   awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; echo "===== SCRIPT END ====="; exit 0 ;;
        *)           echo "⚠️  未知参数: $1 （已忽略）" ;;
    esac
    shift
done

# 交互菜单。只在终端里、且没写任何配置开关时弹 —— 管道里、CI 里、
# 已经写明开关的场合都必须安静走默认值，否则脚本化安装会卡死在没人按的菜单前。
MENU_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/menu.sh"
if [ "${NO_MENU}" -eq 0 ] && [ "${CONFIG_ARGS}" -eq 0 ] && [ -f "${MENU_SH}" ]; then
    # shellcheck source=scripts/menu.sh
    . "${MENU_SH}"
    if menu_supported; then
        if menu_run; then
            NO_TMUX=$((1 - TMUX_ON)); NO_DIR=$((1 - DIR_ON)); NO_TITLE=$((1 - TITLE_ON))
            PRICING_SYNC="${SYNC_PRICING}"
            if [ "${STATUS_ON}" -eq 0 ] && [ "${PROFILES_ON}" -eq 0 ]; then
                echo; echo "两样都没勾，什么都没装。"; echo "===== SCRIPT END ====="; exit 0
            fi
            PROFILES_ONLY=$((1 - STATUS_ON))
            # 还没有入口：勾了就是要建，装完直接进向导。已经有入口：勾着只是「照常保留」，
            # 装完不再追问（回车 = 只更新）；要再建用 outcrop-profile wizard
            if [ "${PROFILES_ON}" -eq 0 ] || ls "${HOME}/.config/outcrop/profiles.d/"*.conf >/dev/null 2>&1; then
                NO_PROFILES=1
            else
                WIZARD_DIRECT=1
            fi
            echo
            echo "   已选: ./install.sh ${MENU_FLAGS:-（全部默认）}"
            echo
        else
            echo "===== SCRIPT END ====="; exit 0
        fi
    fi
fi

case "${DONE_TTL}" in
    ''|*[!0-9]*) echo "✗ --done-ttl 必须是非负整数"; echo; echo "===== SCRIPT END ====="; exit 1 ;;
esac
case "${DIR_MAX}" in
    ''|*[!0-9]*) echo "✗ --dir-max 必须是正整数"; echo; echo "===== SCRIPT END ====="; exit 1 ;;
esac
case "${TITLE_MAX}" in
    ''|*[!0-9]*) echo "✗ --title-max 必须是正整数"; echo; echo "===== SCRIPT END ====="; exit 1 ;;
esac
# hook 存进 tmux option 的上限要盖得住显示上限，否则 --title-max 调大也没料可显示
TITLE_STORE=120
[ "${TITLE_MAX}" -gt "${TITLE_STORE}" ] && TITLE_STORE=$((TITLE_MAX + 20))

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TS="$(date +%Y%m%d-%H%M%S)"
BRIDGE_CHANGED=0
SL_DIR="${HOME}/.config/claude-statusline"
HOOK_DIR="${HOME}/.config/claude-tmux"
STATE_DIR="${XDG_STATE_HOME:-${HOME}/.local/state}/claude-tmux"
BIN="${SL_DIR}/claude-statusline"
TOOLS_DIR="${HOOK_DIR}/tools"
SYNC_LABEL="com.outcrop.pricing-sync"

# 两用：包根目录有可执行的 claude-statusline 就是发布包（直接 cp），否则现场编译。
PREBUILT=0
[ -x "${ROOT}/claude-statusline" ] && PREBUILT=1

# 预编译二进制先试跑一次：拿错平台的包（比如 Linux 上装 darwin 包）时，
# Exec format error 要在这里就说清楚，不能等装完 statusline 静默渲染不出来。
if [ "${PREBUILT}" -eq 1 ] && ! "${ROOT}/claude-statusline" --version >/dev/null 2>&1; then
    echo "✗ 包里的二进制在本机跑不起来（$(uname -s)/$(uname -m)）—— 平台拿错了？"
    echo "   包名里的平台要和本机对上：darwin=macOS，linux-amd64=x86_64，linux-arm64=aarch64"
    echo
    echo "===== SCRIPT END ====="
    exit 1
fi

run() { if [ "${DRY_RUN}" -eq 1 ]; then echo "   [dry-run] $*"; else eval "$@"; fi; }

# 这次装的选项记下来，下次菜单和 --update 用。只记「装成什么样」的开关，
# --no-profiles / --yes 这类只管这一次流程的不记。
save_options() {
    [ "${DRY_RUN}" -eq 1 ] && return 0
    local f="" ver=""
    if [ "${PROFILES_ONLY}" -eq 1 ]; then
        f="--profiles-only"
    else
        [ "${NO_TMUX}" -eq 1 ] && [ "${TMUX_AUTO_SKIP:-0}" -eq 0 ] && f="${f} --no-tmux"
        [ "${ASCII}" -eq 1 ]       && f="${f} --ascii"
        [ "${SUBSHELL}" -eq 1 ]    && f="${f} --subshell"
        if [ "${NO_DIR}" -eq 1 ]; then f="${f} --no-dir"; elif [ "${TAB_DIR}" -eq 1 ]; then f="${f} --tab-dir"; fi
        [ "${NO_PANE_CNT}" -eq 1 ] && f="${f} --no-pane-count"
        [ "${NO_SESS}" -eq 1 ]     && f="${f} --no-session"
        [ "${SESS_MAX}" -ne 16 ]   && f="${f} --session-max ${SESS_MAX}"
        [ "${DIR_MAX}" -ne 28 ]    && f="${f} --dir-max ${DIR_MAX}"
        [ "${DIR_FULL}" -eq 1 ]    && f="${f} --dir-full"
        [ "${NO_TITLE}" -eq 1 ]    && f="${f} --no-title"
        [ "${TITLE_MAX}" -ne 40 ]  && f="${f} --title-max ${TITLE_MAX}"
        [ "${NOTIFY}" -eq 0 ]      && f="${f} --no-notify"
        [ "${DONE_TTL}" -ne 900 ]  && f="${f} --done-ttl ${DONE_TTL}"
        [ "${PRICING_SYNC}" -eq 1 ] && f="${f} --pricing-sync"
    fi
    if [ -f "${ROOT}/VERSION" ]; then ver="$(head -1 "${ROOT}/VERSION")"
    else ver="$(git -C "${ROOT}" describe --tags --always --dirty 2>/dev/null || echo dev)"
    fi
    mkdir -p "$(dirname "${OPTS_FILE}")"
    {
        echo "# outcrop 上次安装的选项 —— install.sh 的菜单拿它当初始值，--update 照它装。可以手改。"
        echo "version=${ver}"
        echo "date=$(date '+%Y-%m-%d %H:%M')"
        echo "flags=${f# }"
    } > "${OPTS_FILE}"
}

# 正在跑的 claude-bridge 换成刚装的新版：换了程序文件，旧进程不重启就一直是旧版。
# 只动从 ${SL_DIR}/claude-bridge 起的进程；版本一样且这次没换文件就不动。
# 端口上有请求在进行就等，最多 30 秒，等不到就不动、提示手动。重启用原来的参数、
# 凭据和端口，几十毫秒就回来，开着但空闲的 cc-gpt 会话下一条消息照常。
# $1=这次是否换了程序文件（1/0）
restart_bridges() {
    [ "${DRY_RUN}" -eq 1 ] && return 0
    local changed="$1" bin="${SL_DIR}/claude-bridge"
    [ -x "${bin}" ] && command -v pgrep >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || return 0
    local newv pid args rest port health oldv auth n i told=0
    newv="$("${bin}" --version 2>/dev/null | awk '{print $2}')"
    for pid in $(pgrep -f "^${bin} "); do
        args="$(ps -o args= -p "${pid}" 2>/dev/null)" || continue
        rest="${args#"${bin}" }"
        [ "${rest}" != "${args}" ] || continue
        port="$(printf '%s\n' "${rest}" | sed -n 's/.*--port[ =]\([0-9][0-9]*\).*/\1/p')"
        [ -n "${port}" ] || continue
        health="$(curl -sf -m 2 "http://127.0.0.1:${port}/health" 2>/dev/null)"
        oldv="$(printf '%s' "${health}" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
        auth="$(printf '%s' "${health}" | sed -n 's/.*"auth_file":"\([^"]*\)".*/\1/p')"
        [ "${changed}" -eq 0 ] && [ -n "${oldv}" ] && [ "${oldv}" = "${newv}" ] && continue
        if [ "${told}" -eq 0 ]; then
            told=1
            echo
            echo "↻  有 claude-bridge 正在运行（cc-gpt 这类入口在用），重启一下才会换成新版："
            echo "   · 开着但空闲的会话不受影响，下一条消息照常发"
            echo "   · 正在出结果的会先等它结束（最多 30 秒），等不到就不动它"
        fi
        n=""
        for i in $(seq 1 30); do
            if command -v lsof >/dev/null 2>&1; then
                n="$(lsof -nP -a -p "${pid}" -iTCP -sTCP:ESTABLISHED 2>/dev/null | grep -c ":${port}->")"
            elif command -v ss >/dev/null 2>&1; then
                n="$(ss -Htn state established "( sport = :${port} )" 2>/dev/null | wc -l | tr -d ' ')"
            fi
            [ "${n}" = "0" ] && break
            [ -z "${n}" ] && break
            [ "${i}" -eq 1 ] && echo "   ${port} 端口上的 bridge 正在处理请求，等它空下来（最多 30 秒）..."
            sleep 1
        done
        if [ "${n}" != "0" ]; then
            echo "⚠️  ${port} 端口上的 bridge 还是旧版（$([ -z "${n}" ] && echo "查不了连接，没敢重启" || echo "一直有请求在进行")）"
            echo "   等用它的会话都结束后：pkill -f claude-bridge；下次启动入口会自动用新版"
            continue
        fi
        kill "${pid}" 2>/dev/null
        for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
            kill -0 "${pid}" 2>/dev/null || break
            sleep 0.1
        done
        # shellcheck disable=SC2086 # 原样拆回参数：都是开关、端口、名字，不含空格
        if [ -n "${auth}" ]; then
            ( OUTCROP_CHATGPT_AUTH="${auth}" nohup "${bin}" ${rest} >>"${SL_DIR}/cache/bridge-${port}.log" 2>&1 & )
        else
            ( nohup "${bin}" ${rest} >>"${SL_DIR}/cache/bridge-${port}.log" 2>&1 & )
        fi
        health=""
        for i in $(seq 1 50); do
            sleep 0.1
            health="$(curl -sf -m 1 "http://127.0.0.1:${port}/health" 2>/dev/null)" && break
        done
        if [ -n "${health}" ]; then
            if [ "${oldv}" = "${newv}" ]; then
                echo "✓ ${port} 端口上的 bridge 已用新文件重启（${newv}）"
            else
                echo "✓ ${port} 端口上的 bridge 已换成新版（${oldv:-旧版} → ${newv}）"
            fi
        else
            echo "⚠️  ${port} 端口上的 bridge 没重新起来 —— 下次启动入口会自动拉起，日志 ${SL_DIR}/cache/bridge-${port}.log"
        fi
    done
}

# ---------------------------------------------------------------------------
# --profiles-only：只要 cc-xxx 入口的机器（不用 tmux、不要状态栏）。
# 装两样东西就够：入口管理脚本，和 chatgpt / opencode-go-openai 类入口要的 claude-bridge。
# 不碰 settings.json、.tmux.conf，也不跑核查 —— 那些都是状态栏那条线的。
# ---------------------------------------------------------------------------
if [ "${PROFILES_ONLY}" -eq 1 ]; then
    echo "===== 只装启动入口（--profiles-only）====="
    echo
    BRIDGE="${SL_DIR}/claude-bridge"
    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "   [dry-run] 部署 claude-bridge -> ${BRIDGE}"
        echo "   [dry-run] 部署 profile.sh / profile-lib.sh -> ${TOOLS_DIR}/scripts/"
        echo; echo "===== SCRIPT END ====="; exit 0
    fi
    mkdir -p "${SL_DIR}/cache" "${TOOLS_DIR}/scripts"

    # bridge：只有 chatgpt / opencode-go-openai / openai 类入口用得到，装不上不拦
    NEWB="${BRIDGE}.new-${TS}"
    if [ "${PREBUILT}" -eq 1 ] && [ -f "${ROOT}/claude-bridge" ]; then
        cp "${ROOT}/claude-bridge" "${NEWB}"
    elif [ "${PREBUILT}" -eq 0 ] && command -v go >/dev/null 2>&1; then
        ( cd "${ROOT}" && GOFLAGS=-mod=mod go build -ldflags="-s -w" -o "${NEWB}" ./cmd/bridge ) || rm -f "${NEWB}"
    fi
    if [ ! -f "${NEWB}" ]; then
        echo "⚠️  claude-bridge 没装上（$([ "${PREBUILT}" -eq 1 ] && echo "包里没有" || echo "没有 Go 或编译失败")）"
        echo "   chatgpt / opencode-go-openai 类入口用不了，其他类型不受影响"
    elif [ -f "${BRIDGE}" ] && cmp -s "${NEWB}" "${BRIDGE}"; then
        rm -f "${NEWB}"
        echo "-  ${BRIDGE} 已是最新"
    else
        [ -f "${BRIDGE}" ] && cp "${BRIDGE}" "${BRIDGE}.bak-${TS}"
        mv "${NEWB}" "${BRIDGE}"
        chmod 0755 "${BRIDGE}"
        xattr -dr com.apple.quarantine "${BRIDGE}" 2>/dev/null || true
        echo "✓ ${BRIDGE}"
        BRIDGE_CHANGED=1
    fi
    restart_bridges "${BRIDGE_CHANGED}"

    for rel in scripts/profile.sh scripts/profile-lib.sh scripts/update.sh; do
        [ -f "${ROOT}/${rel}" ] || continue
        cmp -s "${ROOT}/${rel}" "${TOOLS_DIR}/${rel}" 2>/dev/null || cp "${ROOT}/${rel}" "${TOOLS_DIR}/${rel}"
        chmod 0755 "${TOOLS_DIR}/${rel}"
    done
    echo "✓ ${TOOLS_DIR}/scripts/profile.sh"
    if ls "${HOME}/.config/outcrop/profiles.d/"*.conf >/dev/null 2>&1; then
        bash "${TOOLS_DIR}/scripts/profile.sh" regen >/dev/null && echo "   已有入口已按新版重新生成"
    fi
    echo

    save_options
    if [ "${UPDATE}" -eq 1 ]; then
        :
    elif ls "${HOME}/.config/outcrop/profiles.d/"*.conf >/dev/null 2>&1; then
        echo "再建入口：outcrop-profile wizard"
    elif [ "${NO_MENU}" -eq 0 ] && [ "${NO_PROFILES}" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
        bash "${TOOLS_DIR}/scripts/profile.sh" wizard || true
    else
        echo "建入口：bash ${TOOLS_DIR}/scripts/profile.sh wizard（一问一答）"
        echo "    或：bash ${TOOLS_DIR}/scripts/profile.sh add <名字> --type <类型> ...（help 看全部选项）"
    fi
    echo
    echo "以后更新：outcrop-update（或 bash ${TOOLS_DIR}/scripts/update.sh），配置不变"
    echo "以后不要了：bash ${TOOLS_DIR}/scripts/profile.sh unhook，再删 ~/.config/outcrop 和 ${TOOLS_DIR}"
    echo "以后想加状态栏：不带 --profiles-only 再跑一次 install.sh，已建的入口会自动接上"
    echo
    echo "✓ 完成"
    echo
    echo "===== SCRIPT END ====="
    exit 0
fi

echo "===== 1. 前置检查 ====="
echo
# Go 只在需要现场编译时才是硬依赖；发布包带了预编译二进制就不需要。
if [ "${PREBUILT}" -eq 1 ]; then
    echo "✓ 使用预编译二进制（发布包），无需 Go"
else
    command -v go >/dev/null 2>&1 \
        && echo "✓ Go: $(go version | awk '{print $3}')" \
        || { echo "✗ 未找到 go（macOS: brew install go；Linux: apt/dnf install golang 或官网装）"; echo; echo "===== SCRIPT END ====="; exit 1; }
fi
command -v python3 >/dev/null 2>&1 \
    && echo "✓ python3: $(python3 -V 2>&1)" \
    || { echo "✗ 未找到 python3"; echo; echo "===== SCRIPT END ====="; exit 1; }
if [ "${NO_TMUX}" -eq 0 ] && command -v tmux >/dev/null 2>&1; then
    echo "✓ tmux: $(tmux -V | awk '{print $2}')"
    [ -z "${TMUX:-}" ] && echo "   ⚠️  不在 tmux 会话内 —— 读不到现有 window-status-format，标签栏部分会跳过"
elif [ "${NO_TMUX}" -eq 0 ]; then
    echo "⚠️  未找到 tmux，自动跳过状态图标层"
    NO_TMUX=1; TMUX_AUTO_SKIP=1   # 不是用户选的，不记进 install-options：以后装了 tmux 再更新会补上
fi
echo

if [ "${PREBUILT}" -eq 1 ]; then
    echo "===== 2. 部署二进制（预编译）====="
else
    echo "===== 2. 编译 ====="
fi
echo
run "mkdir -p '${SL_DIR}/cache' '${HOOK_DIR}' '${STATE_DIR}'"
# 二进制 5MB 一份，无条件备份最伤 —— 曾攒到 18 份 104MB，其中只有 6 种。
# 和 .tmux.conf / settings.json 一样：先比对，一样就既不备份也不覆盖。
if [ "${PREBUILT}" -eq 1 ]; then
    if [ "${DRY_RUN}" -eq 0 ]; then
        if [ -f "${BIN}" ] && cmp -s "${ROOT}/claude-statusline" "${BIN}"; then
            echo "-  ${BIN} 已是最新（未改动，不产生备份）"
        else
            [ -f "${BIN}" ] && cp "${BIN}" "${BIN}.bak-${TS}"
            # 先拷成新文件再 mv 换掉：cp 直接覆盖会沿用旧文件的 inode，macOS 按旧
            # 签名缓存校验，跑过的旧二进制被这样覆盖后，新的一启动就被杀（退出码 137）
            cp "${ROOT}/claude-statusline" "${BIN}.new-${TS}" && mv "${BIN}.new-${TS}" "${BIN}"
            chmod 0755 "${BIN}"
            # 没有代码签名，从网络传过去的二进制会被 macOS 隔离，
            # 运行时报"无法验证开发者"——cp 之后去掉隔离属性。
            xattr -dr com.apple.quarantine "${BIN}" 2>/dev/null || true
            ARCH="$(file "${BIN}" | grep -oE 'universal|arm64|x86_64' | head -1)"
            echo "✓ ${BIN} （$(ls -lh "${BIN}" | awk '{print $5}')，预编译 ${ARCH}）"
        fi
    else
        echo "   [dry-run] cp 预编译二进制 -> ${BIN}"
    fi
elif [ "${DRY_RUN}" -eq 0 ]; then
    # 先编到临时文件才知道结果和现有的一不一样。编失败时旧二进制没被碰过。
    NEWBIN="${BIN}.new-${TS}"
    if ( cd "${ROOT}" && GOFLAGS=-mod=mod go build -ldflags="-s -w" -o "${NEWBIN}" ./cmd/statusline ); then
        if [ -f "${BIN}" ] && cmp -s "${NEWBIN}" "${BIN}"; then
            rm -f "${NEWBIN}"
            echo "-  ${BIN} 已是最新（未改动，不产生备份）"
        else
            [ -f "${BIN}" ] && cp "${BIN}" "${BIN}.bak-${TS}"
            mv "${NEWBIN}" "${BIN}"
            chmod 0755 "${BIN}"
            echo "✓ ${BIN} （$(ls -lh "${BIN}" | awk '{print $5}')，$(uname -m)）"
        fi
    else
        rm -f "${NEWBIN}"
        echo "✗ 编译失败 —— 旧二进制仍在原位，statusline 不受影响"
        echo; echo "===== SCRIPT END ====="; exit 1
    fi
else
    echo "   [dry-run] go build ./cmd/statusline"
fi

# claude-bridge：Anthropic -> OpenAI 协议转换代理（cc-goo 这类入口用）。
# 部署逻辑与 statusline 相同：先比对，一样就不动。区别在失败语义 ——
# bridge 是可选组件，编译失败/包里没有都不拦主链路安装，只是 cc-goo 不可用。
BRIDGE="${SL_DIR}/claude-bridge"
if [ "${PREBUILT}" -eq 1 ]; then
    if [ ! -f "${ROOT}/claude-bridge" ]; then
        echo "-  包里没有 claude-bridge（旧版包），跳过"
    elif [ "${DRY_RUN}" -eq 0 ]; then
        if [ -f "${BRIDGE}" ] && cmp -s "${ROOT}/claude-bridge" "${BRIDGE}"; then
            echo "-  ${BRIDGE} 已是最新（未改动，不产生备份）"
        else
            [ -f "${BRIDGE}" ] && cp "${BRIDGE}" "${BRIDGE}.bak-${TS}"
            # 先拷再 mv，原因同上面的 claude-statusline
            cp "${ROOT}/claude-bridge" "${BRIDGE}.new-${TS}" && mv "${BRIDGE}.new-${TS}" "${BRIDGE}"
            chmod 0755 "${BRIDGE}"
            xattr -dr com.apple.quarantine "${BRIDGE}" 2>/dev/null || true
            echo "✓ ${BRIDGE} （$(ls -lh "${BRIDGE}" | awk '{print $5}')，预编译）"
            BRIDGE_CHANGED=1
        fi
    else
        echo "   [dry-run] cp 预编译二进制 -> ${BRIDGE}"
    fi
elif [ "${DRY_RUN}" -eq 0 ]; then
    NEWB="${BRIDGE}.new-${TS}"
    if ( cd "${ROOT}" && GOFLAGS=-mod=mod go build -ldflags="-s -w" -o "${NEWB}" ./cmd/bridge ); then
        if [ -f "${BRIDGE}" ] && cmp -s "${NEWB}" "${BRIDGE}"; then
            rm -f "${NEWB}"
            echo "-  ${BRIDGE} 已是最新（未改动，不产生备份）"
        else
            [ -f "${BRIDGE}" ] && cp "${BRIDGE}" "${BRIDGE}.bak-${TS}"
            mv "${NEWB}" "${BRIDGE}"
            chmod 0755 "${BRIDGE}"
            echo "✓ ${BRIDGE} （$(ls -lh "${BRIDGE}" | awk '{print $5}')）"
            BRIDGE_CHANGED=1
        fi
    else
        rm -f "${NEWB}"
        echo "⚠️  claude-bridge 编译失败 —— 可选组件不拦安装，cc-goo 入口会不可用"
    fi
else
    echo "   [dry-run] go build ./cmd/bridge"
fi
restart_bridges "${BRIDGE_CHANGED}"
echo

echo "===== 3. 部署 hook ====="
echo
if [ "${NO_TMUX}" -eq 1 ]; then
    echo "-  跳过（--no-tmux）"
else
    for h in state.sh win-state.sh; do
        [ -f "${ROOT}/hooks/${h}" ] || { echo "✗ 项目里缺 hooks/${h}"; continue; }
        if [ "${DRY_RUN}" -eq 0 ]; then
            # NOTIFY / DONE_TTL / TITLE 是部署时注入的，项目里那份是模板。
            # TITLE_STORE 是「存进 tmux option 的上限」，跟显示上限
            # （--title-max，由 tmux/setup.sh 用）是两码事，别混。
            sed -e "s/^NOTIFY=.*/NOTIFY=${NOTIFY}/" \
                -e "s/^DONE_TTL=.*/DONE_TTL=${DONE_TTL}/" \
                -e "s/^TITLE=.*/TITLE=$((1 - NO_TITLE))/" \
                -e "s/^TITLE_STORE=.*/TITLE_STORE=${TITLE_STORE}/" \
                -e "s/^TITLE_FILL=.*/TITLE_FILL=${TITLE_MAX}/" \
                "${ROOT}/hooks/${h}" > "${HOOK_DIR}/${h}"
            chmod 0755 "${HOOK_DIR}/${h}"
            bash -n "${HOOK_DIR}/${h}" || echo "   ✗ ${h} 语法错误"
        fi
        echo "✓ ${HOOK_DIR}/${h}"
    done
    echo "   通知=${NOTIFY}  done 褪色=${DONE_TTL}s  pane 标题=$((1 - NO_TITLE))"
fi
echo

# 卸载器和核查脚本要留在机器上 —— 自解压安装包装完就把临时目录删了，
# 不留一份的话这套东西以后既卸不掉也查不了。
# 目录结构照搬仓库布局，uninstall.sh 里的 ${ROOT}/tmux/setup.sh 才能解析到。
echo "===== 3b. 维护脚本 ====="
echo
if [ "${DRY_RUN}" -eq 1 ]; then
    echo "   [dry-run] 部署 uninstall.sh / doctor.sh 到 ${TOOLS_DIR}"
else
    mkdir -p "${TOOLS_DIR}/tmux" "${TOOLS_DIR}/scripts"
    for rel in uninstall.sh tmux/setup.sh scripts/register.py scripts/doctor.sh \
               scripts/profile.sh scripts/profile-lib.sh scripts/update.sh; do
        if [ -f "${ROOT}/${rel}" ]; then
            # 内容一样就别动，免得每次安装都刷新时间戳
            cmp -s "${ROOT}/${rel}" "${TOOLS_DIR}/${rel}" 2>/dev/null \
                || cp "${ROOT}/${rel}" "${TOOLS_DIR}/${rel}"
            chmod 0755 "${TOOLS_DIR}/${rel}"
        else
            echo "   ⚠️  缺 ${rel}"
        fi
    done
    echo "✓ ${TOOLS_DIR}/"
    echo "   卸载: bash ${TOOLS_DIR}/uninstall.sh"
    echo "   核查: bash ${TOOLS_DIR}/scripts/doctor.sh"
    # 已经建过入口的话，按新版运行时重新生成 profiles.sh —— 升级后入口跟着用上新逻辑。
    # 只重新生成，不碰 shell 启动文件：那一行是用户第一次 add 时同意加的。
    if ls "${HOME}/.config/outcrop/profiles.d/"*.conf >/dev/null 2>&1; then
        bash "${TOOLS_DIR}/scripts/profile.sh" regen >/dev/null \
            && echo "   入口: 已按新版重新生成（outcrop-profile list 查看）" \
            || echo "   ⚠️  入口重新生成失败 —— 手动跑 bash ${TOOLS_DIR}/scripts/profile.sh regen 看报错"
    else
        echo "   入口: bash ${TOOLS_DIR}/scripts/profile.sh add <名字> --type <类型> ...（help 看类型）"
    fi
fi
echo

echo "===== 4. 配置模板 ====="
echo
for c in pricing.json context_windows.json display.json glm.json; do
    if [ -f "${SL_DIR}/${c}" ]; then
        echo "-  ${c} 已存在，保留"
    elif [ -f "${ROOT}/config/${c}.example" ]; then
        run "cp '${ROOT}/config/${c}.example' '${SL_DIR}/${c}'"
        run "chmod 0600 '${SL_DIR}/${c}'"
        echo "✓ ${SL_DIR}/${c}"
    else
        echo "-  没有 ${c}.example，跳过（程序会用内置默认值）"
    fi
done
echo

echo "===== 5. 注册 settings.json ====="
echo
ARGS="--binary '${BIN}' --state '${HOOK_DIR}/state.sh' --win '${HOOK_DIR}/win-state.sh'"
[ "${DRY_RUN}" -eq 1 ] && ARGS="${ARGS} --dry-run"
eval "python3 '${ROOT}/scripts/register.py' ${ARGS}" || echo "   ✗ 注册失败"
echo

echo "===== 6. tmux 配置 ====="
echo
if [ "${NO_TMUX}" -eq 1 ]; then
    echo "-  跳过"
else
    TARGS=""
    [ "${ASCII}" -eq 1 ]    && TARGS="${TARGS} --ascii"
    [ "${SUBSHELL}" -eq 1 ] && TARGS="${TARGS} --subshell"
    [ "${DRY_RUN}" -eq 1 ]  && TARGS="${TARGS} --dry-run"
    [ "${NO_DIR}" -eq 1 ]   && TARGS="${TARGS} --no-dir"
    [ "${TAB_DIR}" -eq 1 ]  && TARGS="${TARGS} --tab-dir"
    [ "${NO_PANE_CNT}" -eq 1 ] && TARGS="${TARGS} --no-pane-count"
    [ "${NO_SESS}" -eq 1 ]  && TARGS="${TARGS} --no-session"
    [ "${DIR_FULL}" -eq 1 ] && TARGS="${TARGS} --dir-full"
    [ "${NO_TITLE}" -eq 1 ] && TARGS="${TARGS} --no-title"
    TARGS="${TARGS} --dir-max ${DIR_MAX} --title-max ${TITLE_MAX} --session-max ${SESS_MAX}"
    bash "${ROOT}/tmux/setup.sh" ${TARGS}
fi
echo

# 单价定期同步。第三方 provider（DeepSeek 之类）调价频繁，手填不现实；
# LiteLLM 那份社区价目表是实时的，让 launchd 每周拉一次就行。
# 不放进 statusline 的渲染路径 —— 那东西每次重绘都跑，不能带网络请求。
echo "===== 6b. 单价定期同步 ====="
echo
PLIST="${HOME}/Library/LaunchAgents/${SYNC_LABEL}.plist"
SYSD_UNIT="outcrop-pricing-sync"
SYSD_DIR="${HOME}/.config/systemd/user"
if [ "${PRICING_SYNC}" -eq 1 ] && [ "$(uname -s)" = "Linux" ]; then
    # Linux 走 systemd user timer（launchd 的对等物）。没有 systemd 用户会话
    # （WSL 默认、容器、部分服务器）就明说不装，别硬塞一个不会跑的定时器。
    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "   [dry-run] 写入 ${SYSD_DIR}/${SYSD_UNIT}.{service,timer} 并 enable"
    elif command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        mkdir -p "${SYSD_DIR}"
        cat > "${SYSD_DIR}/${SYSD_UNIT}.service" <<UNIT_EOF
[Unit]
Description=outcrop pricing sync

[Service]
Type=oneshot
ExecStart=${BIN} --sync-pricing
StandardOutput=append:${SL_DIR}/cache/sync-pricing.log
StandardError=append:${SL_DIR}/cache/sync-pricing.log
UNIT_EOF
        cat > "${SYSD_DIR}/${SYSD_UNIT}.timer" <<UNIT_EOF
[Unit]
Description=outcrop pricing sync (weekly)

[Timer]
# OnUnitActiveSec 而不是 OnCalendar：和 macOS 侧 StartInterval 的理由相同，
# 机器睡过点的任务按间隔排会补跑；Persistent 让关机错过的也补。
OnBootSec=5min
OnUnitActiveSec=7d
Persistent=true

[Install]
WantedBy=timers.target
UNIT_EOF
        if systemctl --user daemon-reload 2>/dev/null \
           && systemctl --user enable --now "${SYSD_UNIT}.timer" 2>/dev/null; then
            echo "✓ ${SYSD_DIR}/${SYSD_UNIT}.timer"
            echo "   每 7 天从 LiteLLM 同步一次单价，日志在 ${SL_DIR}/cache/sync-pricing.log"
        else
            echo "⚠️  unit 已写入但启用失败，手动: systemctl --user enable --now ${SYSD_UNIT}.timer"
        fi
    else
        echo "⚠️  没有 systemd 用户会话（WSL/容器常见），定时同步装不了"
        echo "   替代：手动跑 ${BIN} --sync-pricing，或自己加 crontab"
    fi
elif [ "${PRICING_SYNC}" -eq 1 ]; then
    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "   [dry-run] 写入 ${PLIST} 并加载"
    else
        mkdir -p "${HOME}/Library/LaunchAgents"
        cat > "${PLIST}" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${SYNC_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${BIN}</string>
    <string>--sync-pricing</string>
  </array>
  <!-- StartInterval 而不是 StartCalendarInterval：笔记本经常睡着，
       按日历排的任务错过就直接跳过，按间隔排的会在唤醒后补跑。 -->
  <key>StartInterval</key><integer>604800</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>${SL_DIR}/cache/sync-pricing.log</string>
  <key>StandardErrorPath</key><string>${SL_DIR}/cache/sync-pricing.log</string>
</dict>
</plist>
PLIST_EOF
        launchctl bootout "gui/$(id -u)/${SYNC_LABEL}" 2>/dev/null || true
        if launchctl bootstrap "gui/$(id -u)" "${PLIST}" 2>/dev/null; then
            echo "✓ ${PLIST}"
            echo "   每 7 天从 LiteLLM 同步一次单价，日志在 ${SL_DIR}/cache/sync-pricing.log"
        else
            echo "⚠️  plist 已写入但加载失败，手动: launchctl bootstrap gui/$(id -u) ${PLIST}"
        fi
    fi
else
    echo "-  未启用（--pricing-sync 开启；只对 DeepSeek/OpenAI 这类需要估价的 provider 有意义）"
fi
echo

echo "===== 7. 完整性核查 ====="
echo
if [ "${DRY_RUN}" -eq 1 ]; then
    echo "   [dry-run] 跳过"
else
    bash "${ROOT}/scripts/doctor.sh" || true
fi

echo

# 装完问一句要不要建入口。和安装菜单同一套条件：只在终端里、没带 --yes 时问，
# 管道 / CI / 脚本化安装照样一路走完不停。
if [ "${DRY_RUN}" -eq 0 ] && [ "${NO_MENU}" -eq 0 ] && [ "${NO_PROFILES}" -eq 0 ] \
   && [ -t 0 ] && [ -t 1 ] && [ -f "${TOOLS_DIR}/scripts/profile.sh" ]; then
    echo "===== 8. 启动入口 ====="
    echo
    if [ "${WIZARD_DIRECT}" -eq 1 ]; then
        bash "${TOOLS_DIR}/scripts/profile.sh" wizard || true
    else
        bash "${TOOLS_DIR}/scripts/profile.sh" wizard --ask || true
    fi
    echo
fi

save_options
echo "✓ 完成"
echo "   以后更新：outcrop-update（或 bash ${TOOLS_DIR}/scripts/update.sh），配置不变"
echo
echo "===== SCRIPT END ====="
