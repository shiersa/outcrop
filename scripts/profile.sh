#!/usr/bin/env bash
#
# outcrop 入口管理：生成启动命令（名字随意，默认习惯用 cc- 开头，比如 cc-gpt），每个入口一套独立的 Claude Code 配置目录、
# 一个模型来源（官方账号 / ChatGPT 订阅 / opencode Go / 智谱 / 本地模型 / 任意兼容端点）。
#
# 用法（装好后在 shell 里直接敲 outcrop-profile，首次用 bash 这个脚本的完整路径）：
#   outcrop-profile add <名字> --type <类型> [选项]
#   outcrop-profile list
#   outcrop-profile show <名字>
#   outcrop-profile set <名字> <设置> <值>   改已有入口的一项设置，别的不动（见下面「改设置」）
#   outcrop-profile remove <名字>
#   outcrop-profile login <名字>        ChatGPT 类入口登录（每份凭据一次）
#   outcrop-profile set-key <变量名>    把 API Key 存进 ~/.config/outcrop/secrets.sh（0600）
#   outcrop-profile wizard              一问一答建入口（install.sh 装完会问要不要跑）
#   outcrop-profile regen               按已有配置重新生成 profiles.sh（升级后 install.sh 会自动跑）
#   outcrop-profile unhook              从 shell 启动文件里去掉 outcrop 那几行（入口配置保留）
#
# 类型:
#   claude              Anthropic 官方账号（订阅或 Console），首次启动在 Claude Code 里登录
#   chatgpt             ChatGPT 订阅（Plus/Pro/Business），经本地 claude-bridge
#   opencode-go         opencode Go 里 Anthropic 兼容的模型（minimax、kimi-k3、qwen…）
#   opencode-go-openai  opencode Go 里只有 OpenAI 端点的模型（glm、gpt…），经本地 claude-bridge
#   glm                 智谱 GLM（国内站 open.bigmodel.cn，ZHIPU_API_KEY）
#   zai                 Z.ai GLM（国际站 api.z.ai，ZAI_API_KEY）
#   local               本机 / 局域网的 Anthropic 兼容服务（mlx、llama.cpp、ollama…）
#   anthropic           任意 Anthropic 兼容端点（要给 --base-url 和 --key-env）
#   openai              任意 OpenAI 兼容端点，经本地 claude-bridge（要给 --upstream 和 --key-env）
#
# 选项:
#   --model ID          默认模型（claude 以外的类型必填）；启动时 cc-xxx --model 别的 可以临时换。
#                       写 latest = 每次启动取模型表里最新的主线模型（chatgpt / glm / zai / local）
#   --small-model ID    后台小任务用的模型，默认同 --model
#   --menu ID,ID,ID     /model 菜单里另外放的模型，最多 3 个（对话里随时切）；
#                       chatgpt / glm / zai 入口不给就从模型表自动取最新的几个，给 none 关掉
#   --label 文字        窗口标题和横幅，默认用名字
#   --dir 路径          Claude Code 配置目录，默认 ~/.claude-<名字去掉 cc->；要以 ~/.claude 开头
#   --base-url URL      anthropic / local 类型的端点（不带 /v1）
#   --upstream URL      openai 类型的上游（不带 /v1）
#   --key-env 变量名    密钥放在哪个环境变量里（预设类型有默认值）
#   --auth token|api-key  密钥走 Bearer（token，默认）还是 x-api-key（api-key）
#   --provider 名字     状态栏按哪家算额度/价格（opencode、glm、deepseek…）；预设类型自动填
#   --port N            经 bridge 的类型用哪个本地端口；默认自动分配，同一来源的入口共用一个
#   --auth-file 路径    chatgpt 类型的凭据文件。个人和公司工作区要各用一份，默认
#                       ~/.config/claude-statusline/chatgpt-auth.json
#   --effort 档位       chatgpt 类型的推理强度（low / medium / high / xhigh）
#   --context N|max     上下文窗口。chatgpt / local 默认从 /v1/models 取默认窗口；
#                       max = 取模型表里的最大窗口（ChatGPT 的 Astra 默认 272k、最大 872k）
#   --skip-permissions  启动时带 --dangerously-skip-permissions
#   --force             同名入口已存在时覆盖
#
# 改设置（outcrop-profile set）：值写 default 恢复默认
#   context N|max|default     上下文窗口，同 --context
#   effort 档位|default       chatgpt 的推理强度，同 --effort
#   menu ID,ID,ID|none|default  /model 菜单里另外放的模型，同 --menu
#   model ID                  默认模型（可以写 latest）
#   small-model ID|default    后台小任务用的模型
#   label 文字|default        窗口标题和横幅
#   skip-permissions on|off   启动时带不带 --dangerously-skip-permissions
#
# 例子:
#   outcrop-profile add cc-own --type claude
#   outcrop-profile add cc-gpt --type chatgpt --model latest
#   outcrop-profile add cc-glm --type glm --model latest
#   outcrop-profile add cc-gpt-biz --type chatgpt --model gpt-6.3-astra \
#       --auth-file ~/.config/claude-statusline/chatgpt-auth-biz.json
#   outcrop-profile add cc-go --type opencode-go --model minimax-m3
#   outcrop-profile add cc-goo --type opencode-go-openai --model glm-5.3
#   outcrop-profile add cc-local --type local --base-url http://127.0.0.1:8080 --model qwen3
#   outcrop-profile set cc-gpt context max
#
set -euo pipefail

OUT_DIR="${HOME}/.config/outcrop"
CONF_DIR="${OUT_DIR}/profiles.d"
PROFILES_SH="${OUT_DIR}/profiles.sh"
SECRETS="${OUT_DIR}/secrets.sh"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${SELF_DIR}/profile-lib.sh"
TOOLS_DIR="${HOME}/.config/claude-tmux/tools"
BRIDGE="${HOME}/.config/claude-statusline/claude-bridge"
BEGIN_MARK="# >>> outcrop profiles >>>"
END_MARK="# <<< outcrop profiles <<<"

die() { echo "✗ $*" >&2; exit 1; }
ok()  { echo "✓ $*"; }

usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "${BASH_SOURCE[0]}"; }

# ── 校验：值会写进生成的 shell 代码，所以只放行不需要转义的字符 ─────────
# 正则放变量里：写在 [[ ]] 里的话 & ~ 这些字符要各自转义，转错了就悄悄放行反斜杠
RE_NAME='^[A-Za-z][A-Za-z0-9_-]{0,39}$'
RE_ID='^[A-Za-z0-9._:/@+-]{1,120}$'
RE_URL='^https?://[A-Za-z0-9._:/@%?=&+~-]+$'
RE_ENV='^[A-Za-z_][A-Za-z0-9_]{0,63}$'
RE_PATH='^[A-Za-z0-9._/~-]{1,200}$'
RE_NUM='^[0-9]{1,9}$'
valid_name()  { [[ "$1" =~ $RE_NAME ]]; }
valid_id()    { [[ "$1" =~ $RE_ID ]]; }
valid_url()   { [[ "$1" =~ $RE_URL ]]; }
valid_env()   { [[ "$1" =~ $RE_ENV ]]; }
valid_path()  { [[ "$1" =~ $RE_PATH ]] && [[ "$1" != *..* ]]; }
valid_num()   { [[ "$1" =~ $RE_NUM ]]; }
valid_label() { [[ "$1" != *[\'\"\\\$\`]* ]] && [ "${#1}" -le 60 ] && [ -n "$1" ]; }

# 路径统一存成相对 HOME 的形式（~/xxx），生成代码时再展开成 $HOME/xxx，
# 这样 profiles.d 整个目录拷到另一台机器（用户名不同）也能用
norm_path() {
  local p="$1"
  case "$p" in
    "~/"*) echo "$p" ;;
    "${HOME}/"*) echo "~/${p#"${HOME}/"}" ;;
    *) die "路径要在家目录下（~/...）：$p" ;;
  esac
}
expand_path() { echo "${HOME}/${1#\~/}"; }

conf_get() { # $1=文件 $2=键
  local line
  while IFS= read -r line; do
    [ "${line%%=*}" = "$2" ] && { echo "${line#*=}"; return 0; }
  done < "$1"
  return 0
}


# ── 端口：同一来源（上游 + 凭据文件）共用一个 bridge，不同来源各占一个 ──────
pick_port() { # $1=upstream $2=authfile $3=首选端口 $4=当前入口名（覆盖自己时不算冲突）
  # 8398 / 8399 是 chatgpt 和 opencode-go-openai 的默认端口，自动分配给别的来源时绕开，
  # 免得以后再建那两类入口时默认端口已经被占
  local f used=" 8398 8399 " p
  used="${used/ $3 / }"
  for f in "${CONF_DIR}"/*.conf; do
    [ -e "$f" ] || continue
    [ "$(basename "$f" .conf)" = "$4" ] && continue
    p="$(conf_get "$f" port)"; [ -n "$p" ] || continue
    if [ "$(conf_get "$f" upstream)" = "$1" ] && [ "$(conf_get "$f" authfile)" = "$2" ]; then
      echo "$p"; return
    fi
    used="${used} ${p} "
  done
  p="$3"
  while [[ "${used}" == *" ${p} "* ]]; do p=$((p + 1)); done
  echo "$p"
}

# ── shell 启动文件 ───────────────────────────────────────────────────────
rc_file() {
  if [ -n "${OUTCROP_RC:-}" ]; then echo "${OUTCROP_RC}"; return; fi
  case "$(basename "${SHELL:-}")" in
    zsh)  echo "${ZDOTDIR:-$HOME}/.zshrc" ;;
    bash) if [ "$(uname -s)" = "Darwin" ]; then echo "${HOME}/.bash_profile"; else echo "${HOME}/.bashrc"; fi ;;
    *)    echo "${HOME}/.profile" ;;
  esac
}

hook_rc() {
  local rc; rc="$(rc_file)"
  if [ -f "$rc" ] && grep -qF "$BEGIN_MARK" "$rc"; then return; fi
  [ -s "$rc" ] && cp "$rc" "${rc}.bak.$(date +%Y%m%d-%H%M%S)"
  {
    echo ""
    echo "$BEGIN_MARK"
    echo "# outcrop 启动入口和 outcrop-profile 命令；去掉用 outcrop-profile unhook"
    echo "[ -f \"\$HOME/.config/outcrop/profiles.sh\" ] && . \"\$HOME/.config/outcrop/profiles.sh\""
    echo "$END_MARK"
  } >> "$rc"
  ok "已在 $rc 末尾加了一段加载 outcrop 入口（原文件有备份）"
}

cmd_unhook() {
  local rc; rc="$(rc_file)"
  if [ ! -f "$rc" ] || ! grep -qF "$BEGIN_MARK" "$rc"; then echo "-  $rc 里没有 outcrop 那一段"; return; fi
  cp "$rc" "${rc}.bak.$(date +%Y%m%d-%H%M%S)"
  awk -v b="$BEGIN_MARK" -v e="$END_MARK" '$0==b{skip=1} !skip{print} $0==e{skip=0}' "$rc" > "${rc}.tmp"
  mv "${rc}.tmp" "$rc"
  ok "已从 $rc 去掉 outcrop 那一段（入口配置还在 ${CONF_DIR}，重新 add 任意入口会再加回来）"
}

# ── 生成 profiles.sh ─────────────────────────────────────────────────────
gen_line() { # $1=conf 文件 → 一行函数定义
  local f="$1" name k v args=""
  name="$(basename "$f" .conf)"
  while IFS= read -r line; do
    k="${line%%=*}"; v="${line#*=}"
    [ -n "$k" ] && [ -n "$v" ] || continue
    case "$k" in
      dir|authfile) args="${args} ${k}=\"\$HOME/${v#\~/}\"" ;;
      *)            args="${args} ${k}='${v}'" ;;
    esac
  done < "$f"
  echo "${name}() { _outcrop_launch name='${name}'${args} -- \"\$@\"; }"
}

cmd_regen() {
  [ -f "$LIB" ] || die "缺 $LIB —— 重跑 outcrop 的 install.sh"
  mkdir -p "$OUT_DIR"
  local tmp="${PROFILES_SH}.tmp.$$" f
  {
    echo "# 由 outcrop-profile 生成，勿手改 —— 改入口用 outcrop-profile add / set / remove，配置在 ${CONF_DIR/#$HOME/~}/"
    echo "[ -f \"\$HOME/.config/outcrop/secrets.sh\" ] && . \"\$HOME/.config/outcrop/secrets.sh\""
    echo "outcrop-profile() { bash \"\$HOME/.config/claude-tmux/tools/scripts/profile.sh\" \"\$@\"; }"
    echo "outcrop-update() { bash \"\$HOME/.config/claude-tmux/tools/scripts/update.sh\" \"\$@\"; }"
    echo ""
    cat "$LIB"
    echo ""
    echo "# ── 入口 ──"
    for f in "${CONF_DIR}"/*.conf; do [ -e "$f" ] && gen_line "$f"; done
  } > "$tmp"
  bash -n "$tmp" || { rm -f "$tmp"; die "生成的 profiles.sh 语法有问题（不该发生），原文件没动"; }
  if command -v zsh >/dev/null 2>&1; then
    zsh -n "$tmp" || { rm -f "$tmp"; die "生成的 profiles.sh 在 zsh 下语法有问题（不该发生），原文件没动"; }
  fi
  mv "$tmp" "$PROFILES_SH"
}

register_dirs() {
  local reg="${TOOLS_DIR}/scripts/register.py"
  # 没装状态栏（install.sh --profiles-only）就没什么可注册的，入口照样能用
  [ -x "${HOME}/.config/claude-statusline/claude-statusline" ] || return 0
  [ -f "$reg" ] || { echo "   ⚠️  没找到 register.py，新目录里没有状态栏 —— 重跑 install.sh"; return; }
  python3 "$reg" \
    --binary "${HOME}/.config/claude-statusline/claude-statusline" \
    --state  "${HOME}/.config/claude-tmux/state.sh" \
    --win    "${HOME}/.config/claude-tmux/win-state.sh" >/dev/null 2>&1 \
    && echo "   状态栏和 hook 已注册进新目录" \
    || echo "   ⚠️  register.py 失败，新目录可能不显示状态栏 —— 重跑 install.sh"
}

# ── add ─────────────────────────────────────────────────────────────────
cmd_add() {
  local name="${1:-}"; [ -n "$name" ] || die "缺名字：outcrop-profile add <名字> --type <类型> ..."
  shift
  valid_name "$name" || die "名字只能是字母开头的字母、数字、- 和 _：$name"
  local type="" model="" small="" label="" dir="" base="" upstream="" keyenv="" auth="" provider=""
  local port="" authfile="" effort="" ctx="" skip=0 force=0 defport="" menu="" m rest n
  while [ $# -gt 0 ]; do
    case "$1" in
      --type) type="${2:-}"; shift ;;
      --model) model="${2:-}"; shift ;;
      --small-model) small="${2:-}"; shift ;;
      --menu) menu="${2:-}"; shift ;;
      --label) label="${2:-}"; shift ;;
      --dir) dir="${2:-}"; shift ;;
      --base-url) base="${2:-}"; shift ;;
      --upstream) upstream="${2:-}"; shift ;;
      --key-env) keyenv="${2:-}"; shift ;;
      --auth) auth="${2:-}"; shift ;;
      --provider) provider="${2:-}"; shift ;;
      --port) port="${2:-}"; shift ;;
      --auth-file) authfile="${2:-}"; shift ;;
      --effort) effort="${2:-}"; shift ;;
      --context) ctx="${2:-}"; shift ;;
      --skip-permissions) skip=1 ;;
      --force) force=1 ;;
      *) die "不认识的选项：$1（看 outcrop-profile help）" ;;
    esac
    shift
  done

  # 预设：把各家固定的端点、密钥变量、鉴权方式填好，用户只管名字和模型
  case "$type" in
    claude) ;;
    chatgpt)
      upstream="chatgpt"; defport=8398 ;;
    opencode-go)
      type=anthropic; base="https://opencode.ai/zen/go/"; auth="api-key"
      keyenv="${keyenv:-OPENCODE_API_KEY}"; provider="${provider:-opencode}" ;;
    opencode-go-openai)
      type=openai; upstream="https://opencode.ai/zen/go"
      keyenv="${keyenv:-OPENCODE_API_KEY}"; provider="${provider:-opencode}"; defport=8399 ;;
    zai)
      type=anthropic; base="https://api.z.ai/api/anthropic"; auth="${auth:-token}"
      keyenv="${keyenv:-ZAI_API_KEY}"; provider="${provider:-glm}" ;;
    glm)
      type=anthropic; base="https://open.bigmodel.cn/api/anthropic"; auth="${auth:-token}"
      keyenv="${keyenv:-ZHIPU_API_KEY}"; provider="${provider:-glm}" ;;
    local)
      [ -n "$base" ] || die "local 类型要给 --base-url（比如 http://127.0.0.1:8080）" ;;
    anthropic)
      [ -n "$base" ] || die "anthropic 类型要给 --base-url"
      [ -n "$keyenv" ] || die "anthropic 类型要给 --key-env（密钥所在的环境变量名）" ;;
    openai)
      [ -n "$upstream" ] || die "openai 类型要给 --upstream"
      [ -n "$keyenv" ] || die "openai 类型要给 --key-env（密钥所在的环境变量名）"
      defport=8400 ;;
    "") die "缺 --type（claude / chatgpt / opencode-go / opencode-go-openai / glm / zai / local / anthropic / openai）" ;;
    *) die "不认识的类型：$type" ;;
  esac

  if [ "$type" != "claude" ]; then
    [ -n "$model" ] || die "要给 --model（这个入口默认用哪个模型）"
  fi
  [ -z "$model" ] || valid_id "$model" || die "模型 ID 里有不支持的字符：$model"
  [ -z "$small" ] || valid_id "$small" || die "模型 ID 里有不支持的字符：$small"
  if [ -n "$menu" ] && [ "$menu" != "none" ]; then
    [ "$type" != "claude" ] || die "claude 类型用官方的 /model 菜单，不用 --menu"
    menu="${menu// /}"; rest="$menu"; n=0
    while [ -n "$rest" ]; do
      m="${rest%%,*}"
      if [ "$m" = "$rest" ]; then rest=""; else rest="${rest#*,}"; fi
      [ -n "$m" ] || continue
      valid_id "$m" || die "--menu 里的模型 ID 有不支持的字符：$m"
      n=$((n + 1))
    done
    [ "$n" -le 3 ] || die "--menu 最多 3 个（/model 菜单就那么几格）"
  fi
  [ -z "$base" ] || valid_url "$base" || die "URL 格式不对：$base"
  [ -z "$upstream" ] || [ "$upstream" = "chatgpt" ] || valid_url "$upstream" || die "URL 格式不对：$upstream"
  [ -z "$keyenv" ] || valid_env "$keyenv" || die "环境变量名不对：$keyenv"
  [ -z "$provider" ] || valid_name "$provider" || die "provider 名字不对：$provider"
  [ -z "$port" ] || valid_num "$port" || die "端口要是数字：$port"
  [ -z "$ctx" ] || [ "$ctx" = "max" ] || valid_num "$ctx" || die "--context 要是数字或 max：$ctx"
  [ "$ctx" != "max" ] || [ "$type" = "chatgpt" ] || [ "$type" = "local" ] \
    || die "--context max 要读模型表，只对 chatgpt / local 类型有用；其他类型写具体数字"
  case "$auth" in ""|token|api-key) ;; *) die "--auth 只能是 token 或 api-key" ;; esac
  case "$effort" in ""|minimal|low|medium|high|xhigh) ;; *) die "--effort 只能是 minimal / low / medium / high / xhigh" ;; esac
  [ -z "$effort" ] || [ "$type" = "chatgpt" ] || die "--effort 只对 chatgpt 类型有用"
  [ -z "$authfile" ] || [ "$type" = "chatgpt" ] || die "--auth-file 只对 chatgpt 类型有用"
  base="${base%/}"; [ "$base" = "https://opencode.ai/zen/go" ] && base="https://opencode.ai/zen/go/"
  upstream="${upstream%/}"

  label="${label:-$name}"
  valid_label "$label" || die "标签里不能有引号、反斜杠、\$ 和反引号，最长 60 字"
  if [ -z "$dir" ]; then dir="~/.claude-${name#cc-}"; fi
  valid_path "$dir" || die "目录路径里有不支持的字符：$dir"
  dir="$(norm_path "$dir")"
  case "$dir" in "~/.claude"|"~/.claude-"*) ;; *) die "目录要是 ~/.claude 或 ~/.claude-<名字>，状态栏只认这些：$dir" ;; esac
  if [ -n "$authfile" ]; then
    valid_path "$authfile" || die "凭据路径里有不支持的字符：$authfile"
    authfile="$(norm_path "$authfile")"
  fi

  # 名字随便起，但不能把已有的命令盖掉：入口是 shell 函数，和 ls、git 同名的话
  # 敲 ls 就会启动 Claude Code。claude 本身和管理命令无论如何都不行。
  case "$name" in
    claude|outcrop-profile|_outcrop*) die "${name} 这个名字不能用（会盖掉 claude 本身或 outcrop 自己的命令）" ;;
  esac
  if [ "$force" -ne 1 ] && { type -P "$name" >/dev/null 2>&1 || [ "$(type -t "$name" 2>/dev/null)" = "builtin" ] \
                             || [ "$(type -t "$name" 2>/dev/null)" = "keyword" ]; }; then
    die "系统里已经有 ${name} 这个命令了，建成入口会把它盖掉 —— 换个名字（确定要盖就加 --force）"
  fi

  mkdir -p "$CONF_DIR"
  local conf="${CONF_DIR}/${name}.conf"
  [ ! -f "$conf" ] || [ "$force" -eq 1 ] || die "已经有入口 $name 了 —— 覆盖加 --force，或先 outcrop-profile remove $name"

  # 和别的 shell 函数同名会互相覆盖，谁后加载谁生效 —— 说一声
  local rc; rc="$(rc_file)"
  if [ -f "$rc" ] && grep -qE "^[[:space:]]*(function[[:space:]]+)?${name}[[:space:]]*\(\)" "$rc"; then
    echo "⚠️  $rc 里已经有一个叫 $name 的函数。两个会互相覆盖，以后加载的那个为准 —— 建议换个名字"
  fi

  if [ -n "$defport" ] && [ -z "$port" ]; then
    port="$(pick_port "$upstream" "$authfile" "$defport" "$name")"
  elif [ -n "$port" ]; then
    # 手选端口：一个端口只能跑一个 bridge，来源（上游 + 凭据）不同的入口不能挤在一起
    local f
    for f in "${CONF_DIR}"/*.conf; do
      [ -e "$f" ] || continue
      [ "$(basename "$f" .conf)" = "$name" ] && continue
      [ "$(conf_get "$f" port)" = "$port" ] || continue
      if [ "$(conf_get "$f" upstream)" != "$upstream" ] || [ "$(conf_get "$f" authfile)" != "$authfile" ]; then
        die "端口 ${port} 已经给 $(basename "$f" .conf) 用了，它接的来源不一样 —— 换个端口，或不给 --port 让它自动分"
      fi
    done
  fi

  {
    echo "type=$type"
    echo "label=$label"
    echo "dir=$dir"
    [ -n "$model" ]    && echo "model=$model"
    [ -n "$small" ]    && echo "small=$small"
    [ -n "$menu" ]     && echo "menu=$menu"
    [ -n "$base" ]     && echo "base=$base"
    [ -n "$upstream" ] && echo "upstream=$upstream"
    [ -n "$keyenv" ]   && echo "keyenv=$keyenv"
    [ -n "$auth" ]     && echo "auth=$auth"
    [ -n "$provider" ] && echo "provider=$provider"
    [ -n "$port" ]     && echo "port=$port"
    [ -n "$authfile" ] && echo "authfile=$authfile"
    [ -n "$effort" ]   && echo "effort=$effort"
    [ -n "$ctx" ]      && echo "ctx=$ctx"
    [ "$skip" -eq 1 ]  && echo "skip=1"
    true
  } > "${conf}.tmp"
  mv "${conf}.tmp" "$conf"

  cmd_regen
  mkdir -p "$(expand_path "$dir")"
  hook_rc
  register_dirs

  ok "入口 $name 已加好（$type${model:+ · $model}${port:+ · 端口 $port}，目录 ${dir}）"
  # 向导里接下来的事（登录、设密钥）会当场问，不用再列
  [ -n "${OUTCROP_WIZARD:-}" ] && return 0
  echo
  echo "接下来："
  echo "  1. 让当前窗口认得新命令：source $(rc_file)（或新开一个终端）"
  case "$type" in
    claude)  echo "  2. 运行 ${name}，第一次会让你在 Claude Code 里登录这个账号" ;;
    chatgpt) echo "  2. 登录 ChatGPT（每份凭据一次）：outcrop-profile login $name"
             echo "  3. 运行 $name" ;;
    local)   echo "  2. 确认服务在跑：curl -s $base/v1/models"
             echo "  3. 运行 ${name}（局域网换机器：$name --192.168.x.x）" ;;
    *)       echo "  2. 设密钥（如果还没设过）：outcrop-profile set-key $keyenv"
             echo "  3. 运行 $name" ;;
  esac
}

# ── 其他子命令 ───────────────────────────────────────────────────────────
need_conf() {
  local conf="${CONF_DIR}/${1:-}.conf"
  [ -n "${1:-}" ] && [ -f "$conf" ] || die "没有入口 ${1:-（没给名字）} —— 看 outcrop-profile list"
  echo "$conf"
}

cmd_list() {
  local f any=0 name type model where
  # 表头单独写：printf 按字节补齐，中文一个字 3 字节只占 2 列，用 %-Ns 会对不齐
  echo "入口             类型       模型                       目录 / 来源"
  for f in "${CONF_DIR}"/*.conf; do
    [ -e "$f" ] || continue
    any=1
    name="$(basename "$f" .conf)"; type="$(conf_get "$f" type)"; model="$(conf_get "$f" model)"
    where="$(conf_get "$f" dir)"
    case "$type" in
      chatgpt)   where="$where · bridge :$(conf_get "$f" port)"
                 [ -z "$(conf_get "$f" authfile)" ] || where="$where · 凭据 $(conf_get "$f" authfile)" ;;
      openai)    where="$where · bridge :$(conf_get "$f" port) → $(conf_get "$f" upstream)" ;;
      anthropic|local) where="$where · $(conf_get "$f" base)" ;;
    esac
    printf '%-16s %-10s %-26s %s\n' "$name" "$type" "${model:--}" "$where"
  done
  [ "$any" -eq 1 ] || echo "（还没有入口 —— outcrop-profile add <名字> --type <类型>，看 outcrop-profile help）"
}

cmd_show() {
  local conf; conf="$(need_conf "${1:-}")"
  cat "$conf"
  echo "---"
  gen_line "$conf"
}

# 改一个键：$1=文件 $2=键 $3=值（空 = 删掉这一行）。原有行原位替换，没有就追加
conf_set() {
  local line done=0 tmp="${1}.tmp.$$"
  {
    while IFS= read -r line || [ -n "$line" ]; do
      if [ "${line%%=*}" = "$2" ]; then
        [ "$done" -eq 0 ] && [ -n "$3" ] && echo "$2=$3"
        done=1
      else
        echo "$line"
      fi
    done < "$1"
    [ "$done" -eq 0 ] && [ -n "$3" ] && echo "$2=$3"
    true
  } > "$tmp"
  mv "$tmp" "$1"
}

cmd_set() {
  local name="${1:-}" key="${2:-}" val="${3:-}" conf type ck m rest n old
  [ -n "$name" ] && [ -n "$key" ] && [ -n "$val" ] \
    || die "用法：outcrop-profile set <名字> <设置> <值>（设置：context / effort / menu / model / small-model / label / skip-permissions；值写 default 恢复默认）"
  conf="$(need_conf "$name")"
  type="$(conf_get "$conf" type)"
  case "$key" in
    context)
      ck=ctx
      if [ "$val" != "default" ]; then
        [ "$val" = "max" ] || valid_num "$val" || die "context 要是数字、max 或 default：$val"
        [ "$val" != "max" ] || [ "$type" = "chatgpt" ] || [ "$type" = "local" ] \
          || die "context max 要读模型表，只对 chatgpt / local 类型有用；其他类型写具体数字"
      fi ;;
    effort)
      ck=effort
      [ "$type" = "chatgpt" ] || die "effort 只对 chatgpt 类型有用"
      case "$val" in default|minimal|low|medium|high|xhigh) ;; *) die "effort 只能是 minimal / low / medium / high / xhigh / default" ;; esac ;;
    menu)
      ck=menu
      [ "$type" != "claude" ] || die "claude 类型用官方的 /model 菜单，不用 menu"
      if [ "$val" != "default" ] && [ "$val" != "none" ]; then
        val="${val// /}"; rest="$val"; n=0
        while [ -n "$rest" ]; do
          m="${rest%%,*}"
          if [ "$m" = "$rest" ]; then rest=""; else rest="${rest#*,}"; fi
          [ -n "$m" ] || continue
          valid_id "$m" || die "menu 里的模型 ID 有不支持的字符：$m"
          n=$((n + 1))
        done
        [ "$n" -le 3 ] || die "menu 最多 3 个（/model 菜单就那么几格）"
      fi ;;
    model)
      ck=model
      if [ "$val" = "default" ]; then
        [ "$type" = "claude" ] || die "${type} 类型的入口必须有默认模型，写一个模型 ID 或 latest"
      else
        valid_id "$val" || die "模型 ID 里有不支持的字符：$val"
      fi ;;
    small-model)
      ck=small
      [ "$val" = "default" ] || valid_id "$val" || die "模型 ID 里有不支持的字符：$val" ;;
    label)
      ck=label
      [ "$val" != "default" ] || val="$name"
      valid_label "$val" || die "标签里不能有引号、反斜杠、\$ 和反引号，最长 60 字" ;;
    skip-permissions)
      ck=skip
      case "$val" in on) val=1 ;; off|default) val=default ;; *) die "skip-permissions 只能是 on 或 off" ;; esac ;;
    *) die "不认识的设置：${key}（可以改：context / effort / menu / model / small-model / label / skip-permissions）" ;;
  esac
  old="$(conf_get "$conf" "$ck")"
  [ "$val" = "default" ] && val=""
  conf_set "$conf" "$ck" "$val"
  cmd_regen
  if [ "$ck" = "skip" ]; then old="${old:+on}"; old="${old:-off}"; val="${val:+on}"; val="${val:-off}"; fi
  ok "${name}：${key} ${old:-默认} → ${val:-默认}"
  echo "  新开的 ${name} 生效（当前窗口先 source $(rc_file)，或新开一个终端）；已经开着的会话不变"
}

cmd_remove() {
  local conf dir; conf="$(need_conf "${1:-}")"
  dir="$(conf_get "$conf" dir)"
  rm -f "$conf"
  cmd_regen
  ok "已删除入口 ${1}（配置目录 ${dir} 没动，里面有会话记录；不要了自己删）"
  echo "   当前窗口里这个命令要等 source $(rc_file) 或新开终端后才消失"
}

cmd_login() {
  local name="${1:-}" conf; conf="$(need_conf "$name")"; shift
  [ "$(conf_get "$conf" type)" = "chatgpt" ] || die "$name 不是 chatgpt 类型，不需要 login"
  [ -x "$BRIDGE" ] || die "没装 claude-bridge —— 重跑 outcrop 的 install.sh"
  local af; af="$(conf_get "$conf" authfile)"
  if [ -n "$af" ]; then
    af="$(expand_path "$af")"
    mkdir -p "$(dirname "$af")"
    echo "凭据会存到 $af"
    OUTCROP_CHATGPT_AUTH="$af" "$BRIDGE" login "$@"
  else
    "$BRIDGE" login "$@"
  fi
}

cmd_set_key() {
  local var="${1:-}" val line tmp
  valid_env "$var" || die "用法：outcrop-profile set-key <环境变量名>，比如 OPENCODE_API_KEY"
  [ -t 0 ] || die "要在终端里运行（会提示你粘贴密钥，不回显）"
  printf '粘贴 %s 的值（不回显），回车结束: ' "$var"
  IFS= read -rs val; echo
  [ -n "$val" ] || die "没输入，什么都没改"
  [[ "$val" != *$'\n'* ]] || die "密钥里不能有换行"
  mkdir -p "$OUT_DIR"
  tmp="${SECRETS}.tmp.$$"
  ( umask 077
    { [ -f "$SECRETS" ] && grep -v "^export ${var}=" "$SECRETS" || echo "# outcrop 入口用的 API Key —— 权限 600，别提交、别拷给别人"
      # 单引号包起来，值里的 ' 换成 '\''（bash 3.2 和 5 对 ${//} 里的反斜杠处理不一样，用 sed 稳）
      printf "export %s='%s'\n" "$var" "$(printf '%s' "$val" | sed "s/'/'\\\\''/g")"
    } > "$tmp" )
  chmod 600 "$tmp"; mv "$tmp" "$SECRETS"
  ok "已存进 ${SECRETS}（0600）。当前窗口要 source $(rc_file) 才生效"
}

# ── wizard：一问一答建入口 ───────────────────────────────────────────────
# 问答只收集参数，真正干活的还是 cmd_add —— 校验、端口分配、写 rc 都只有一份实现。
# cmd_add / cmd_login 出错会 exit，所以都放在子 shell 里跑：一个入口建失败不该把整个向导带走。

ask() { # $1=提示 $2=默认值 → 输出回答；读不到（EOF）返回 1
  local ans
  if [ -n "${2:-}" ]; then printf '%s [%s]: ' "$1" "$2" >&2; else printf '%s: ' "$1" >&2; fi
  IFS= read -r ans || return 1
  echo "${ans:-${2:-}}"
}

yes_no() { # $1=提示 $2=默认 y|n
  local ans hint="y/N"
  [ "${2:-n}" = "y" ] && hint="Y/n"
  printf '%s [%s] ' "$1" "$hint" >&2
  IFS= read -r ans || return 1
  case "${ans:-${2:-n}}" in y|Y|yes|是) return 0 ;; *) return 1 ;; esac
}

has_key() { # 变量在当前环境或 secrets 文件里已经有值
  local v=""
  eval "v=\"\${$1:-}\""
  [ -n "$v" ] && return 0
  [ -f "$SECRETS" ] && grep -q "^export $1=" "$SECRETS"
}

wizard_one() {
  local t type name model base up keyenv auth="" authfile="" ids f others=0 menu=""
  local -a extra=()
  echo >&2
  echo "入口类型：" >&2
  echo "  1) claude              Anthropic 官方账号（Pro/Max 订阅或 Console）" >&2
  echo "  2) chatgpt             ChatGPT 订阅（Plus/Pro/Business）" >&2
  echo "  3) opencode-go         opencode Go · Anthropic 兼容的模型（minimax、kimi-k3、qwen…）" >&2
  echo "  4) opencode-go-openai  opencode Go · 只有 OpenAI 端点的模型（glm、gpt…）" >&2
  echo "  5) glm                 智谱 GLM（国内站）" >&2
  echo "  6) zai                 Z.ai GLM（国际站）" >&2
  echo "  7) local               本机 / 局域网模型服务（mlx、llama.cpp、ollama…）" >&2
  echo "  8) anthropic           其他 Anthropic 兼容端点" >&2
  echo "  9) openai              其他 OpenAI 兼容端点" >&2
  t="$(ask "选一个（1-9，回车取消）" "")" || return 1
  case "$t" in
    1) type=claude ;; 2) type=chatgpt ;; 3) type=opencode-go ;; 4) type=opencode-go-openai ;;
    5) type=glm ;; 6) type=zai ;; 7) type=local ;; 8) type=anthropic ;; 9) type=openai ;;
    "") return 1 ;;
    *) echo "✗ 没有这个选项：$t" >&2; return 0 ;;
  esac

  case "$type" in
    claude) name=cc-own ;; chatgpt) name=cc-gpt ;; opencode-go) name=cc-go ;;
    opencode-go-openai) name=cc-goo ;; glm) name=cc-glm ;; zai) name=cc-zai ;; local) name=cc-local ;;
    anthropic) name=cc-api ;; openai) name=cc-oai ;;
  esac
  # 默认名已被占用就往后编号，免得回车就撞上「已经有入口」
  if [ -f "${CONF_DIR}/${name}.conf" ]; then
    f=2; while [ -f "${CONF_DIR}/${name}${f}.conf" ]; do f=$((f + 1)); done; name="${name}${f}"
  fi
  name="$(ask "命令名（以后敲它启动；默认 cc- 开头，也可以随便起）" "$name")" || return 1
  if [ -f "${CONF_DIR}/${name}.conf" ]; then
    echo "✗ 已经有入口 ${name} 了，换个名字重来（要改它：outcrop-profile remove ${name} 再建）" >&2
    return 0
  fi

  case "$type" in
    local)
      base="$(ask "服务地址（不带 /v1）" "http://127.0.0.1:8080")" || return 1
      extra+=(--base-url "$base")
      # 服务在跑的话直接把模型列出来，省得去翻
      ids="$(curl -sf -m 3 "${base%/}/v1/models" 2>/dev/null | grep -o '"id":"[^"]*"' | cut -d'"' -f4 | tr '\n' ' ')" || true
      if [ -n "$ids" ]; then echo "   这个服务上的模型：$ids" >&2
      else echo "   （$base/v1/models 现在连不上，模型名先照你知道的填）" >&2; fi ;;
    anthropic)
      base="$(ask "端点地址（不带 /v1）" "")" || return 1
      keyenv="$(ask "密钥放在哪个环境变量" "")" || return 1
      auth="$(ask "鉴权方式 token（Bearer）/ api-key（x-api-key）" "token")" || return 1
      extra+=(--base-url "$base" --key-env "$keyenv" --auth "$auth") ;;
    openai)
      up="$(ask "上游地址（不带 /v1）" "")" || return 1
      keyenv="$(ask "密钥放在哪个环境变量" "")" || return 1
      extra+=(--upstream "$up" --key-env "$keyenv") ;;
    chatgpt)
      # 已经有一个用默认凭据的 chatgpt 入口：这个多半是另一个账号 / 工作区
      for f in "${CONF_DIR}"/*.conf; do
        [ -e "$f" ] || continue
        [ "$(conf_get "$f" type)" = "chatgpt" ] && [ -z "$(conf_get "$f" authfile)" ] && others=1
      done
      if [ "$others" -eq 1 ] && yes_no "已有 ChatGPT 入口。这个是另一个账号或工作区（比如公司 Business）吗？" n; then
        authfile="~/.config/claude-statusline/chatgpt-auth-${name}.json"
        extra+=(--auth-file "$authfile")
        echo "   用单独的凭据文件 ${authfile}，和已有的入口分开计额度" >&2
      fi ;;
  esac
  case "$type" in opencode-go|opencode-go-openai) keyenv=OPENCODE_API_KEY ;; glm) keyenv=ZHIPU_API_KEY ;; zai) keyenv=ZAI_API_KEY ;; esac

  if [ "$type" != "claude" ]; then
    local defmodel=""
    case "$type" in
      chatgpt|glm|zai)
        echo "   latest = 每次启动取最新的主线模型（出新模型不用改配置）；也可以写死一个，比如 $([ "$type" = chatgpt ] && echo gpt-6.3-astra || echo glm-5.4)" >&2
        defmodel=latest ;;
      opencode-go) echo "   例：minimax-m3、kimi-k3、qwen3.8-max" >&2 ;;
      opencode-go-openai) echo "   例：glm-5.3" >&2 ;;
    esac
    model="$(ask "默认模型" "$defmodel")" || return 1
    [ -n "$model" ] || { echo "✗ 模型不能空，这个入口没建" >&2; return 0; }
    extra+=(--model "$model")
    case "$type" in
      chatgpt|glm|zai) echo "   /model 菜单里另外放几个模型，对话里能切。留空 = 每次启动从模型表取最新的 3 个；none = 不放" >&2 ;;
      *)       echo "   /model 菜单里另外放几个模型，对话里能切（逗号分隔，最多 3 个）。留空 = 只放默认模型" >&2 ;;
    esac
    menu="$(ask "菜单模型" "")" || return 1
    [ -n "$menu" ] && extra+=(--menu "$menu")
  fi
  if yes_no "启动时跳过权限确认（--dangerously-skip-permissions）？" n; then extra+=(--skip-permissions); fi

  echo >&2
  # ${extra[@]+...}：macOS 自带的 bash 3.2 在 set -u 下展开空数组会报 unbound variable
  if ! ( OUTCROP_WIZARD=1 cmd_add "$name" --type "$type" ${extra[@]+"${extra[@]}"} ); then
    echo "   这个入口没建成，可以重来" >&2
    return 0
  fi

  if [ "$type" = "chatgpt" ] && [ -x "$BRIDGE" ] && yes_no "现在登录 ChatGPT？（会打开浏览器）" y; then
    ( cmd_login "$name" ) || echo "   登录没完成，以后跑：outcrop-profile login $name" >&2
  fi
  if [ -n "$keyenv" ] && ! has_key "$keyenv" && yes_no "现在设密钥 ${keyenv}？" y; then
    ( cmd_set_key "$keyenv" ) || echo "   没设上，以后跑：outcrop-profile set-key $keyenv" >&2
  fi
  return 0
}

cmd_wizard() {
  [ -t 0 ] && [ -t 1 ] || die "要在终端里运行（一问一答）"
  if [ "${1:-}" = "--ask" ]; then
    echo "启动入口：一条命令开一种 Claude Code（官方账号 / ChatGPT 订阅 / opencode Go / 本地模型…），"
    echo "各用各的配置目录。以后随时可以 outcrop-profile wizard 再建。"
    yes_no "现在建一个入口吗？" n || { echo "-  跳过"; return 0; }
  fi
  while true; do
    wizard_one || break
    echo
    yes_no "再建一个？" n || break
  done
  echo
  cmd_list
  [ -f "$PROFILES_SH" ] && echo && echo "新开一个终端（或 source $(rc_file)）后就能用上面这些命令"
  return 0
}

case "${1:-help}" in
  add)     shift; cmd_add "$@" ;;
  list|ls) cmd_list ;;
  show)    shift; cmd_show "$@" ;;
  set)     shift; cmd_set "$@" ;;
  remove|rm) shift; cmd_remove "$@" ;;
  login)   shift; cmd_login "$@" ;;
  set-key) shift; cmd_set_key "$@" ;;
  wizard)  shift; cmd_wizard "$@" ;;
  regen)   cmd_regen; ok "已重新生成 $PROFILES_SH" ;;
  unhook)  cmd_unhook ;;
  help|-h|--help) usage ;;
  *) die "不认识的子命令：$1（看 outcrop-profile help）" ;;
esac
