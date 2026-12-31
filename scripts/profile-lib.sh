# outcrop profile 运行时。scripts/profile.sh 生成 ~/.config/outcrop/profiles.sh 时把这份原样嵌进去，
# 每个入口函数（cc-xxx）都只是一行 _outcrop_launch key=value ... -- "$@"。
#
# zsh 和 bash 都会 source 它，写法上的约束：
#   - local 只在函数开头声明一次。zsh 里对已存在的变量再写一次 `local x`（不带赋值）会把值打印出来。
#   - 不依赖分词：zsh 默认不对 $var 分词，所有参数都走数组或分支。
#   - 不用 ${!var} / ${(P)var}：两种 shell 各一套，密钥用 eval 取（变量名在生成时已校验过）。
#   - 后台起 bridge 用 ( ... & )：直接 & 在 zsh 里会打印 [1] 12345 的作业信息。

_outcrop_banner() {
  printf '\033]0;CC:%s\007' "$1"
  printf '\033[1;36m▶ Claude Code 窗口入口: \033[1;33m%s\033[0m\n' "$1"
}

# 从 /v1/models 的 JSON 里取某个模型的 context_length（bridge 和不少本地推理服务都给这个字段）
_outcrop_ctx_of() {
  tr '{' '\n' <<<"$1" | grep "\"id\":\"$2\"" | grep -o '"context_length":[0-9]*' | head -1 | cut -d: -f2
}

# 最大窗口：bridge 给的 max_context_length（比默认窗口大时才有），没有就退回 context_length
_outcrop_maxctx_of() {
  local l c
  l="$(tr '{' '\n' <<<"$1" | grep "\"id\":\"$2\"" | head -1)"
  c="$(grep -o '"max_context_length":[0-9]*' <<<"$l" | head -1 | cut -d: -f2)"
  [ -n "$c" ] || c="$(grep -o '"context_length":[0-9]*' <<<"$l" | head -1 | cut -d: -f2)"
  printf '%s' "$c"
}

# ChatGPT 入口的默认窗口：500k，但不超过账号的最大窗口、不小于模型自己的默认窗口。
# 模型表里没有最大窗口（bridge 是旧版）就按模型默认窗口，不去猜上游收不收。
# 2027-01 起：Astra 默认窗口只有 272k，24 万左右就压缩，太频繁；500k 是 OpenAI 给
# Sol / Terra 的默认值，实测 Astra 收 83 万 token 的请求也正常
_outcrop_gptctx_of() {
  local c m t=500000
  c="$(_outcrop_ctx_of "$1" "$2")"
  m="$(tr '{' '\n' <<<"$1" | grep "\"id\":\"$2\"" | head -1 | grep -o '"max_context_length":[0-9]*' | head -1 | cut -d: -f2)"
  if [ -z "$m" ] || [ -z "$c" ]; then printf '%s' "$c"; return; fi
  [ "$m" -lt "$t" ] && t="$m"
  [ "$c" -gt "$t" ] && t="$c"
  printf '%s' "$t"
}

_outcrop_name_of() { # 模型表里的 display_name（opencode 叫 name），没有就用 id
  local n l
  l="$(tr '{' '\n' <<<"$1" | grep "\"id\":\"$2\"" | head -1)"
  n="$(grep -o '"display_name":"[^"]*"' <<<"$l" | head -1 | cut -d'"' -f4)"
  [ -n "$n" ] || n="$(grep -o '"name":"[^"]*"' <<<"$l" | head -1 | cut -d'"' -f4)"
  printf '%s' "${n:-$2}"
}

# 模型表 → 按发布时间从新到旧的 id，一行一个，跳过变体。
#   时间取 created_at（智谱 / z.ai，ISO 字符串）或 created（opencode，unix 秒），字典序就是时间序；
#   都没有（ChatGPT 全是 1970）就保留上游给的顺序（稳定排序）。
#   变体 = 名字是另一个模型加 -后缀（glm-5.3-flash、glm-4.5-air、glm-5-turbo）：
#   latest 和自动菜单都该挑主线，不该挑到 glm-5.3-flashx-legal 这种专用款。
_outcrop_ranked() {
  local all ids id x v line k tab
  tab="$(printf '\t')"
  all="$(tr '{' '\n' <<<"$1" | grep '"id":"' | while IFS= read -r line; do
      id="$(grep -o '"id":"[^"]*"' <<<"$line" | head -1 | cut -d'"' -f4)"
      k="$(grep -o '"created_at":"[^"]*"' <<<"$line" | head -1 | cut -d'"' -f4)"
      [ -n "$k" ] || k="$(grep -o '"created":[0-9]*' <<<"$line" | head -1 | cut -d: -f2)"
      printf '%s\t%s\n' "${k:-0}" "$id"
    done)"
  [ -n "$all" ] || return 0
  ids="$(cut -f2 <<<"$all")"
  sort -s -r -t "$tab" -k1,1 <<<"$all" | cut -f2 | while IFS= read -r id; do
    v=0
    while IFS= read -r x; do
      if [ "$x" != "$id" ] && [ "${id#"$x"-}" != "$id" ]; then v=1; break; fi
    done <<<"$ids"
    [ "$v" -eq 0 ] && echo "$id"
  done
}

# 入口默认模型写 latest：每次启动换成模型表里最新的主线模型。改的是调用方的 model / want
#（bash 和 zsh 的函数都是动态作用域）。
_outcrop_resolve_latest() {
  local r
  [ "$model" = "latest" ] || [ "$want" = "latest" ] || return 0
  r="$(_outcrop_ranked "$models" | head -1)"
  [ -n "$r" ] || { echo "✗ 拿不到模型表，latest 解析不了 —— 检查网络，或启动时 --model 指定一个"; return 1; }
  echo "  latest → $r"
  [ "$model" = "latest" ] && model="$r"
  [ "$want" = "latest" ] && want="$r"
  return 0
}

# $1=模型表 $2=id $3=说明 → "说明 · 272k"，有更大的最大窗口时 "说明 · 272k（最大 872k）"
_outcrop_desc_of() {
  local c m
  c="$(_outcrop_ctx_of "$1" "$2")"
  m="$(_outcrop_maxctx_of "$1" "$2")"
  if [ -z "$c" ]; then printf '%s' "$3"
  elif [ -n "$m" ] && [ "$m" -gt "$c" ]; then printf '%s · %sk（最大 %sk）' "$3" "$((c / 1000))" "$((m / 1000))"
  else printf '%s · %sk' "$3" "$((c / 1000))"; fi
}

_outcrop_ids_of() {
  grep -o '"id":"[^"]*"' <<<"$1" | cut -d'"' -f4 | tr '\n' ' '
}

# 确保 port 上跑着 claude-bridge；没跑就起一个。$1=port $2=upstream $3=凭据文件(可空) $4=effort(可空)
# 输出 /health 的内容；起不来返回 1。
_outcrop_bridge_up() {
  local port="$1" up="$2" authfile="$3" effort="$4"
  local bridge="$HOME/.config/claude-statusline/claude-bridge"
  local log="$HOME/.config/claude-statusline/cache/bridge-$port.log"
  local health i
  health="$(curl -sf -m 1 "http://127.0.0.1:$port/health" 2>/dev/null)"
  if [ -z "$health" ]; then
    [ -x "$bridge" ] || { echo "✗ 没装 claude-bridge —— 重跑一次 outcrop 的 install.sh" >&2; return 1; }
    mkdir -p "$HOME/.config/claude-statusline/cache"
    if [ -n "$authfile" ] && [ -n "$effort" ]; then
      ( OUTCROP_CHATGPT_AUTH="$authfile" nohup "$bridge" --upstream "$up" --port "$port" --effort "$effort" >>"$log" 2>&1 & )
    elif [ -n "$authfile" ]; then
      ( OUTCROP_CHATGPT_AUTH="$authfile" nohup "$bridge" --upstream "$up" --port "$port" >>"$log" 2>&1 & )
    elif [ -n "$effort" ]; then
      ( nohup "$bridge" --upstream "$up" --port "$port" --effort "$effort" >>"$log" 2>&1 & )
    else
      ( nohup "$bridge" --upstream "$up" --port "$port" >>"$log" 2>&1 & )
    fi
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      sleep 0.1
      health="$(curl -sf -m 1 "http://127.0.0.1:$port/health" 2>/dev/null)" && break
    done
    [ -n "$health" ] || { echo "✗ claude-bridge 在 $port 端口没起来 —— 看日志 $log" >&2; return 1; }
  fi
  printf '%s' "$health"
}

_outcrop_launch() {
  local name="" type="" label="" dir="" model="" small="" base="" keyenv="" auth="token"
  local provider="" upstream="" port="" authfile="" effort="" ctx="" skip="0"
  local k v a prev="" want key="" health models hp re envs ctxsrc="" kt=""
  local menu="" rest p1="" p2="" p3="" np=0 c ctxmax=0 ctxgpt=0

  while [ $# -gt 0 ]; do
    [ "$1" = "--" ] && { shift; break; }
    k="${1%%=*}"; v="${1#*=}"
    case "$k" in
      name) name="$v" ;; type) type="$v" ;; label) label="$v" ;; dir) dir="$v" ;;
      model) model="$v" ;; small) small="$v" ;; base) base="$v" ;; keyenv) keyenv="$v" ;;
      auth) auth="$v" ;; provider) provider="$v" ;; upstream) upstream="$v" ;; port) port="$v" ;;
      authfile) authfile="$v" ;; effort) effort="$v" ;; ctx) ctx="$v" ;; skip) skip="$v" ;;
      menu) menu="$v" ;;
    esac
    shift
  done

  command -v claude >/dev/null 2>&1 || { echo "✗ 找不到 claude 命令 —— 先装 Claude Code"; return 1; }
  # --context max：等拿到模型表再按最大窗口算
  [ "$ctx" = "max" ] && { ctxmax=1; ctx=""; }

  # 局域网入口：第一个参数是 IP（可带 -- 前缀和端口）就换掉 base 里的主机，剩下的照常透传
  if [ "$type" = "local" ]; then
    re='^(--)?[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?$'
    if [[ "${1:-}" =~ $re ]]; then
      hp="${1#--}"
      if [[ "$hp" != *:* ]]; then
        a="${base#*://}"; a="${a%%/*}"
        [[ "$a" == *:* ]] && hp="$hp:${a##*:}"
      fi
      base="http://$hp"; shift
    fi
  fi

  # 实际要用的模型：--model 优先于入口默认值
  want="$model"
  for a in "$@"; do
    [ "$prev" = "--model" ] && want="$a"
    prev="$a"
    [ "${a#--model=}" != "$a" ] && want="${a#--model=}"
  done

  if [ -n "$keyenv" ]; then
    eval "key=\"\${$keyenv:-}\""
    [ -n "$key" ] || { echo "✗ 没有密钥：环境变量 $keyenv 是空的 —— 设一下：outcrop-profile set-key $keyenv"; return 1; }
  fi

  envs=(CLAUDE_CONFIG_DIR="$dir")

  case "$type" in
    claude)
      [ -n "$model" ] && envs+=(ANTHROPIC_MODEL="$model")
      ;;

    anthropic)
      if [ "$auth" = "api-key" ]; then
        envs+=(ANTHROPIC_AUTH_TOKEN= ANTHROPIC_API_KEY="$key")
        # 端点只认 x-api-key，只能走 ANTHROPIC_API_KEY：Claude Code 第一次会问要不要用，默认是 No。
        # 它按 key 的后 20 位记答案；配置里还没有这段就提醒一句
        kt="$key"; [ "${#kt}" -gt 20 ] && kt="${kt:${#kt}-20}"
        grep -qF -- "\"$kt\"" "$dir/.claude.json" 2>/dev/null \
          || echo "  第一次启动 Claude Code 会问 \"Do you want to use this API key?\" —— 选 Yes（默认的 No 会让它改要你登录 Claude 账号）"
      else
        envs+=(ANTHROPIC_AUTH_TOKEN="$key" ANTHROPIC_API_KEY=)
      fi
      envs+=(ANTHROPIC_BASE_URL="$base" API_TIMEOUT_MS=3000000)
      # 智谱 / z.ai / opencode 都有 /v1/models：拿来解析 latest、核对模型、填 /model 菜单。
      # 密钥从 stdin 喂给 curl（-K -），不出现在 ps 里。拿不到不拦启动，只是这几样做不了。
      if [ "$auth" = "api-key" ]; then a="x-api-key: $key"; else a="Authorization: Bearer $key"; fi
      models="$(printf 'header = "%s"\n' "$a" | curl -sf -m 5 -K - -H 'anthropic-version: 2023-06-01' "${base%/}/v1/models" 2>/dev/null)" || models=""
      grep -q '"id":"' <<<"$models" || models=""
      _outcrop_resolve_latest || return 1
      if [ -z "$models" ]; then
        echo "  （${base%/}/v1/models 拿不到，模型没核对）"
      elif ! grep -q "\"id\":\"$want\"" <<<"$models"; then
        echo "  ⚠️  模型表里没有 ${want}，照样启动（端点可能认别名）—— 现有：$(_outcrop_ids_of "$models")"
      fi
      ;;

    openai)
      health="$(_outcrop_bridge_up "$port" "$upstream" "" "")" || return 1
      grep -qF "\"upstream\":\"$upstream\"" <<<"$health" \
        || { echo "✗ $port 端口上的 bridge 接的不是 ${upstream}：$health —— 换个端口（outcrop-profile add 时给 --port）"; return 1; }
      # 走 AUTH_TOKEN（Bearer）：ANTHROPIC_API_KEY 会让 Claude Code 弹「要不要用这个 key」，默认选项是 No；
      # bridge 两种头都认，原样转给上游
      envs+=(ANTHROPIC_BASE_URL="http://127.0.0.1:$port" ANTHROPIC_AUTH_TOKEN="$key" ANTHROPIC_API_KEY=
             OUTCROP_UPSTREAM="$upstream" API_TIMEOUT_MS=3000000)
      ;;

    chatgpt)
      health="$(_outcrop_bridge_up "$port" chatgpt "$authfile" "$effort")" || return 1
      grep -q '"upstream":"chatgpt"' <<<"$health" \
        || { echo "✗ $port 端口上的 bridge 不是 chatgpt 模式：$health —— 换个端口，或重跑 install.sh 换新版 bridge"; return 1; }
      # 两份凭据（个人 / 公司工作区）各占一个端口；端口上跑的必须是自己那份，否则花的是别人的额度
      a="${authfile:-$HOME/.config/claude-statusline/chatgpt-auth.json}"
      if grep -q '"auth_file"' <<<"$health"; then
        grep -qF "\"auth_file\":\"$a\"" <<<"$health" \
          || { echo "✗ $port 端口上的 bridge 用的不是这个入口的凭据（要 ${a}）：$health"; return 1; }
      elif [ -n "$authfile" ]; then
        echo "✗ $port 端口上的 bridge 是旧版，确认不了凭据文件 —— 运行 outcrop-update（会顺带重启 bridge），或等会话都结束后 pkill -f claude-bridge"; return 1
      fi
      grep -q '"logged_in":true' <<<"$health" \
        || { echo "✗ 还没登录 ChatGPT —— 先跑：outcrop-profile login $name"; return 1; }
      models="$(curl -sf -m 10 "http://127.0.0.1:$port/v1/models" 2>/dev/null)" \
        || { echo "✗ 取不到账号的模型表（登录过期或网络不通）—— 看日志 ~/.config/claude-statusline/cache/bridge-${port}.log，必要时 outcrop-profile login $name"; return 1; }
      _outcrop_resolve_latest || return 1
      grep -q "\"id\":\"$want\"" <<<"$models" \
        || { echo "✗ 账号模型表里没有 $want —— 现有：$(_outcrop_ids_of "$models")"; return 1; }
      if [ "$ctxmax" = 1 ]; then
        ctx="$(_outcrop_maxctx_of "$models" "$want")"; ctxsrc="账号模型表的最大窗口"
        grep -q '"max_context_length"' <<<"$models" \
          || ctxsrc="账号模型表的默认窗口；bridge 是旧版，没给最大窗口，运行 outcrop-update 换新版"
      elif [ -z "$ctx" ]; then
        ctxgpt=1; ctx="$(_outcrop_gptctx_of "$models" "$want")"; ctxsrc="ChatGPT 入口默认 500k"
        grep -q '"max_context_length"' <<<"$models" \
          || ctxsrc="账号模型表的默认窗口；bridge 是旧版，没给最大窗口，运行 outcrop-update 换新版"
      fi
      envs+=(ANTHROPIC_BASE_URL="http://127.0.0.1:$port" ANTHROPIC_AUTH_TOKEN=chatgpt ANTHROPIC_API_KEY=
             API_TIMEOUT_MS=3000000)   # 占位值，bridge 不看；AUTH_TOKEN 不会触发 key 确认框
      # 告诉状态栏这是 ChatGPT 订阅：地址是 127.0.0.1，不说的话会被当成本地模型
      [ -n "$provider" ] || provider=chatgpt
      ;;

    local)
      models="$(curl -sf -m 3 "$base/v1/models" 2>/dev/null)" \
        || { echo "✗ $base 上没有服务在跑（或 /v1/models 不通）—— 局域网的话确认 IP 和防火墙"; return 1; }
      _outcrop_resolve_latest || return 1
      for a in "$model" "$want"; do
        grep -q "\"id\":\"$a\"" <<<"$models" \
          || { echo "✗ $base 上没有模型 $a —— 现有：$(_outcrop_ids_of "$models")"; return 1; }
      done
      if [ "$ctxmax" = 1 ]; then ctx="$(_outcrop_maxctx_of "$models" "$want")"; ctxsrc="/v1/models 的最大窗口"
      elif [ -z "$ctx" ]; then ctx="$(_outcrop_ctx_of "$models" "$want")"; ctxsrc="/v1/models"; fi
      # 本地模型长 prompt 的 prefill 可能超过默认 10 分钟；流式空闲超时也关掉
      envs+=(ANTHROPIC_BASE_URL="$base" ANTHROPIC_AUTH_TOKEN="${key:-local}" ANTHROPIC_API_KEY=
             API_TIMEOUT_MS=1800000 API_FORCE_IDLE_TIMEOUT=0)
      ;;

    *) echo "✗ 入口 $name 的类型 $type 不认识 —— outcrop 版本不一致？重跑 install.sh"; return 1 ;;
  esac

  # 第三方模型：/model 菜单的几格都换成这个入口的模型，否则选到 Fable / 后台任务找 Haiku 都会撞上对方没有的模型。
  #   Opus = 入口默认；Sonnet / Fable / 自定义一格 = 菜单模型（--menu，chatgpt 没配就取账号模型表前几个）；
  #   Haiku = 后台小任务（--small-model）。名字和说明也换掉，菜单里不会一排同名。
  if [ "$type" != "claude" ]; then
    if [ "$menu" = "none" ]; then rest=""
    elif [ -n "$menu" ]; then rest="$menu"
    # 自动取：ChatGPT 和 GLM 系（智谱 / z.ai）的模型表就是「这个账号在这个端点能用的」。
    # opencode 的表混着它所有端点、各家的模型（gpt、grok 在 Anthropic 端点上用不了），不能自动取
    elif [ "$type" = "chatgpt" ] || [ "$provider" = "glm" ]; then rest="$(_outcrop_ranked "$models" | tr '\n' ',')"
    else rest=""
    fi
    while [ -n "$rest" ] && [ "$np" -lt 3 ]; do
      a="${rest%%,*}"
      if [ "$a" = "$rest" ]; then rest=""; else rest="${rest#*,}"; fi
      [ -n "$a" ] && [ "$a" != "$model" ] && [ "$a" != "$small" ] || continue
      # 有模型表（chatgpt / local）就核对，账号或服务上没有的跳过，免得菜单里放一个选了就报错的
      if [ -n "$models" ] && ! grep -q "\"id\":\"$a\"" <<<"$models"; then
        echo "  ⚠️  菜单模型 $a 不在模型表里，跳过"; continue
      fi
      np=$((np + 1))
      case "$np" in 1) p1="$a" ;; 2) p2="$a" ;; 3) p3="$a" ;; esac
    done
    envs+=(ANTHROPIC_MODEL="$model" CLAUDE_CODE_SUBAGENT_MODEL="$model"
           ANTHROPIC_DEFAULT_OPUS_MODEL="$model"
           ANTHROPIC_DEFAULT_OPUS_MODEL_NAME="$(_outcrop_name_of "$models" "$model")"
           ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION="$(_outcrop_desc_of "$models" "$model" 入口默认)"
           ANTHROPIC_DEFAULT_SONNET_MODEL="${p1:-$model}"
           ANTHROPIC_DEFAULT_SONNET_MODEL_NAME="$(_outcrop_name_of "$models" "${p1:-$model}")"
           ANTHROPIC_DEFAULT_SONNET_MODEL_DESCRIPTION="$(_outcrop_desc_of "$models" "${p1:-$model}" "$([ -n "$p1" ] && echo 菜单模型 || echo 入口默认)")"
           ANTHROPIC_DEFAULT_FABLE_MODEL="${p2:-$model}"
           ANTHROPIC_DEFAULT_FABLE_MODEL_NAME="$(_outcrop_name_of "$models" "${p2:-$model}")"
           ANTHROPIC_DEFAULT_FABLE_MODEL_DESCRIPTION="$(_outcrop_desc_of "$models" "${p2:-$model}" "$([ -n "$p2" ] && echo 菜单模型 || echo 入口默认)")"
           ANTHROPIC_DEFAULT_HAIKU_MODEL="${small:-$model}"
           ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME="$(_outcrop_name_of "$models" "${small:-$model}")"
           ANTHROPIC_DEFAULT_HAIKU_MODEL_DESCRIPTION="$(_outcrop_desc_of "$models" "${small:-$model}" 后台小任务)")
    [ -n "$p3" ] && envs+=(ANTHROPIC_CUSTOM_MODEL_OPTION="$p3"
           ANTHROPIC_CUSTOM_MODEL_OPTION_NAME="$(_outcrop_name_of "$models" "$p3")"
           ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION="$(_outcrop_desc_of "$models" "$p3" 菜单模型)")
    # 上下文窗口是整个会话一个值：对话里能切到的模型取最小的，切过去不会超窗。--context 写死的不动。
    if [ "$ctxsrc" != "" ] && [ -n "$ctx" ] && [ "$ctxsrc" != "入口配置" ]; then
      for a in "$p1" "$p2" "$p3"; do
        [ -n "$a" ] || continue
        if [ "$ctxmax" = 1 ]; then c="$(_outcrop_maxctx_of "$models" "$a")"
        elif [ "$ctxgpt" = 1 ]; then c="$(_outcrop_gptctx_of "$models" "$a")"
        else c="$(_outcrop_ctx_of "$models" "$a")"; fi
        if [ -n "$c" ] && [ "$c" -lt "$ctx" ]; then
          ctx="$c"
          case "$ctxsrc" in *最小值*) ;; *) ctxsrc="${ctxsrc}，取菜单里各模型的最小值" ;; esac
        fi
      done
    fi
  fi
  [ -n "$provider" ] && envs+=(OUTCROP_PROVIDER="$provider")
  if [ -n "$ctx" ]; then
    envs+=(CLAUDE_CODE_MAX_CONTEXT_TOKENS="$ctx")
    [ -z "$ctxsrc" ] && ctxsrc="入口配置"
  fi

  mkdir -p "$dir"
  _outcrop_banner "$label"
  [ -n "$ctx" ] && echo "  上下文窗口 ${ctx}（来自${ctxsrc}）"
  if [ "$skip" = "1" ]; then
    env "${envs[@]}" claude --dangerously-skip-permissions "$@"
  else
    env "${envs[@]}" claude "$@"
  fi
}
