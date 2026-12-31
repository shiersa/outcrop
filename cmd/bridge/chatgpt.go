// ChatGPT 订阅模式：Anthropic /v1/messages <-> OpenAI /v1/responses。
//
// 和 opencode 模式（chat completions）是两套协议，所以单独一个文件：
//   - 鉴权不看入站请求，用本机登录拿到的 token（chatgpt_auth.go）
//   - 上游强制流式；Anthropic 侧要非流式时在本地把流攒成一条消息
//   - reasoning 能回传：Responses 在 store=false 下给 encrypted_content，
//     塞进 thinking 块的 signature（加 oairs: 前缀），Claude Code 下一轮
//     原样带回，这里再还原成 reasoning 输入项 —— 工具循环里模型的推理
//     不会每轮断片
//   - 缓存：同一会话要带稳定的 session_id / conversation_id 请求头（Codex
//     客户端的做法）才命中，光有 prompt_cache_key 实测一次都不中。文档没写，
//     2026-12-17 实测：带头第二轮起 ~99% 命中，不带 0。值由 Claude Code 的
//     会话标识（metadata.user_id）哈希成 UUID，prompt_cache_key 同源
//
// 订阅通道（官方叫 subscription sharing）的错误码见 developers.openai.com/
// siwc/token-sharing-open-source/errors-and-recovery。
package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"strings"
)

const reasoningSigPrefix = "oairs:"

// chatgptEffort 来自 --effort；空 = 用模型默认。请求里带 output_config.effort
// （Claude Code 的 /effort）时以请求为准。
var chatgptEffort string

// ---------------------------------------------------------------------------
// 请求翻译
// ---------------------------------------------------------------------------

// clientNotes 补上 GPT 和 Claude 在 Claude Code 里的两处习惯差异（2026-12 的
// 复现实验：长会话里记忆正文中的要求，GPT 读到了却常不照做，且习惯把本地
// 文件写成终端里点不开的 Markdown 链接）。只讲 Claude Code 本身的机制，不涉及
// 任何项目的具体规则。--no-client-notes 关掉。
//
// 放的位置：一条 developer 消息，插在最后一条用户发的消息（不含 tool_result
// 的那条）前面，而不是 instructions 里。实测 15 万 token 的长会话里，放
// instructions 末尾 7/16 照做，放这里 14/16；通用规则回归两者都 12/12。
// 同一轮工具循环里插入点不动，缓存命中率不变。
const clientNotes = `# Output rendering in this client
Your replies are shown in Claude Code's terminal UI, where the user opens a local file by clicking its path. Write local file paths in inline code (relative or absolute, with or without a line number, e.g. ` + "`src/app.ts`" + ` or ` + "`src/app.ts:42`" + `): that form is shown in full and is clickable. A path in plain text is not clickable. In a Markdown link the user sees only the label, never the target, and a link with a relative target is not clickable either, so do not use Markdown links for local files. Markdown links are fine for web URLs.

# The user's standing requirements
CLAUDE.md files, .claude/rules files and the memory index reach you inside <system-reminder> blocks. They are requirements from the user, valid for the whole session, not background reading. The memory index only lists summaries; the requirements themselves are in the linked files, so open the ones that could apply to what you are doing now.
Before your final reply, go back over the requirements you have seen in this session, including those in files you opened during this task, and check that the reply itself follows them, not only the files or changes you produced.`

// chatgptClientNotes：是否追加 clientNotes（--no-client-notes 关掉）
var chatgptClientNotes = true

// compactNotes 只加在 Claude Code 的压缩（/compact、自动压缩）请求末尾。
// GPT 写摘要时会把对话里之前的摘要几乎原样抄进来，摘要一轮比一轮长：实测
// 一台机器上从约 1 万涨到 2.2 万 token，压缩一次从 6 分钟拖到 11 分钟。
// 2026-12 的实验（三段约 21 万 token 的对话连压三次）：不加时第三次摘要
// 2.0–2.9 万 token、7–10 分钟；加这段 1.1–1.2 万、约 4 分钟。12 个埋点
// （早期的限制、中期的报错和决定、最近的工作）都还在，压缩后问答全对，
// 诱导它改禁区文件 0 次违规；删掉的主要是读过哪些文件的清单。
// --no-compact-notes 关掉。
const compactNotes = `# Keeping the summary from growing
This summary replaces the conversation above, and later it will be summarized again together with the work that follows. If it copies earlier summaries over unchanged, it grows with every compaction, takes longer to write, and leaves less room for new work. Write it this way:
- Keep verbatim every constraint, prohibition or standing requirement the user stated, including those carried over from earlier summaries.
- Keep in full the work since the most recent earlier summary: the user's messages, the current task, files and code changed, errors and checks run, and the next step.
- Material from earlier summaries: merge it into your sections instead of copying it over. Drop duplicates and details that no longer matter, and for user messages listed there, keep the ones that state requirements or decisions and shorten the rest to one line each.
- Length: keep the whole summary within about 8,000 tokens (roughly 15,000 characters). If that is not enough room, cut older and less important detail first; never cut the user's constraints, the current task or the next step.`

// compactMarker 是 Claude Code 压缩提示里的一句；认不出就当普通请求，什么都不加
const compactMarker = "Your task is to create a detailed summary of the conversation so far"

// chatgptCompactNotes：压缩请求是否追加 compactNotes（--no-compact-notes 关掉）
var chatgptCompactNotes = true

// isCompactRequest：最后一条是用户消息，且里面的文字带 compactMarker
func isCompactRequest(ar *aReq) bool {
	if len(ar.Messages) == 0 {
		return false
	}
	m := ar.Messages[len(ar.Messages)-1]
	if m.Role != "user" {
		return false
	}
	for _, b := range blocksOf(m.Content) {
		if b.Type == "text" && strings.Contains(b.Text, compactMarker) {
			return true
		}
	}
	return false
}

func dataURI(src *aImgSource) string {
	return "data:" + src.MediaType + ";base64," + src.Data
}

// userContent 把 text / image 块翻成 Responses 的 input_text / input_image
func userContent(blocks []aBlock) []map[string]interface{} {
	var out []map[string]interface{}
	for _, b := range blocks {
		switch b.Type {
		case "text":
			if b.Text != "" {
				out = append(out, map[string]interface{}{"type": "input_text", "text": b.Text})
			}
		case "image":
			if b.Source != nil && b.Source.Type == "base64" {
				out = append(out, map[string]interface{}{"type": "input_image", "image_url": dataURI(b.Source)})
			}
		}
	}
	return out
}

// toolOutput：纯文本结果给字符串；带图（Read 读图片）给内容数组
func toolOutput(b aBlock) interface{} {
	var bs []aBlock
	if json.Unmarshal(b.Content, &bs) == nil {
		hasImage := false
		for _, x := range bs {
			if x.Type == "image" {
				hasImage = true
			}
		}
		if hasImage {
			parts := userContent(bs)
			if b.IsError {
				parts = append([]map[string]interface{}{{"type": "input_text", "text": "[tool error]"}}, parts...)
			}
			return parts
		}
	}
	txt := toolResultText(b.Content)
	if b.IsError {
		txt = "[tool error] " + txt
	}
	return txt
}

func convertToResponses(ar *aReq) map[string]interface{} {
	var input []interface{}
	lastHuman := -1 // 最后一条用户发的消息在 input 里的下标

	for _, m := range ar.Messages {
		blocks := blocksOf(m.Content)
		if m.Role == "system" {
			// Claude Code 把环境信息、agent / skill 列表这类它自己生成的内容放在
			// 对话中途的 system 消息里。Responses 里对应的是 developer 消息，
			// 原位放置；当成 user 消息转过去，模型会把它们当成用户说的话。
			if c := userContent(blocks); len(c) > 0 {
				input = append(input, map[string]interface{}{"role": "developer", "content": c})
			}
			continue
		}
		if m.Role == "assistant" {
			// 按块顺序输出：连续文本攒成一条 assistant 消息，遇到 reasoning /
			// function_call 先把攒的文本冲掉，保持模型看到的先后关系
			var text []string
			flush := func() {
				if t := strings.Join(text, ""); t != "" {
					input = append(input, map[string]interface{}{"role": "assistant", "content": t})
				}
				text = nil
			}
			for _, b := range blocks {
				switch b.Type {
				case "text":
					text = append(text, b.Text)
				case "thinking":
					// 只回传我们自己发出去的 reasoning；别家的 signature
					// （中途从 Claude 换过来）上游不认，丢掉
					if enc, ok := strings.CutPrefix(b.Signature, reasoningSigPrefix); ok && enc != "" {
						flush()
						summary := []interface{}{}
						if b.Thinking != "" {
							summary = append(summary, map[string]string{"type": "summary_text", "text": b.Thinking})
						}
						input = append(input, map[string]interface{}{
							"type": "reasoning", "summary": summary, "encrypted_content": enc,
						})
					}
				case "tool_use":
					flush()
					args := string(b.Input)
					if args == "" {
						args = "{}"
					}
					input = append(input, map[string]interface{}{
						"type": "function_call", "call_id": b.ID, "name": b.Name, "arguments": args,
					})
				}
			}
			flush()
			continue
		}
		// user：tool_result 变成 function_call_output 项，其余组成一条 user 消息
		var rest []aBlock
		human := true
		for _, b := range blocks {
			if b.Type == "tool_result" {
				human = false
			}
		}
		for _, b := range blocks {
			if b.Type == "tool_result" {
				input = append(input, map[string]interface{}{
					"type": "function_call_output", "call_id": b.ToolUseID, "output": toolOutput(b),
				})
			} else {
				rest = append(rest, b)
			}
		}
		if c := userContent(rest); len(c) > 0 {
			if human {
				lastHuman = len(input)
			}
			input = append(input, map[string]interface{}{"role": "user", "content": c})
		}
	}

	out := map[string]interface{}{
		"model":   ar.Model,
		"input":   input,
		"store":   false,
		"stream":  true,
		"include": []string{"reasoning.encrypted_content"},
	}

	if chatgptClientNotes && lastHuman >= 0 {
		dev := map[string]interface{}{"role": "developer", "content": []map[string]interface{}{{"type": "input_text", "text": clientNotes}}}
		input = append(input[:lastHuman], append([]interface{}{dev}, input[lastHuman:]...)...)
		out["input"] = input
	}

	if chatgptCompactNotes && isCompactRequest(ar) {
		input = append(input, map[string]interface{}{"role": "developer", "content": []map[string]interface{}{{"type": "input_text", "text": compactNotes}}})
		out["input"] = input
	}

	sys := systemTexts(ar.System)
	if len(sys) > 0 {
		out["instructions"] = strings.Join(sys, "\n\n")
	}

	reasoning := map[string]interface{}{"summary": "auto"}
	effort := chatgptEffort
	if ar.OutputConfig != nil && ar.OutputConfig.Effort != "" {
		effort = ar.OutputConfig.Effort
	}
	if effort != "" {
		reasoning["effort"] = effort
	}
	out["reasoning"] = reasoning

	if ar.MaxTokens > 0 {
		out["max_output_tokens"] = ar.MaxTokens
	}
	// temperature / top_p / stop_sequences 不传：推理模型不接受，
	// Responses 也没有 stop

	if sid := sessionUUID(ar); sid != "" {
		out["prompt_cache_key"] = sid
	}

	if len(ar.Tools) > 0 {
		var tools []map[string]interface{}
		for _, t := range ar.Tools {
			params := json.RawMessage(t.InputSchema)
			if len(params) == 0 {
				params = json.RawMessage(`{"type":"object","properties":{}}`)
			}
			tools = append(tools, map[string]interface{}{
				"type": "function", "name": t.Name, "description": t.Description,
				"parameters": params, "strict": false,
			})
		}
		out["tools"] = tools
	}
	if len(ar.ToolChoice) > 0 {
		var tc struct {
			Type                   string `json:"type"`
			Name                   string `json:"name"`
			DisableParallelToolUse bool   `json:"disable_parallel_tool_use"`
		}
		if json.Unmarshal(ar.ToolChoice, &tc) == nil {
			switch tc.Type {
			case "auto":
				out["tool_choice"] = "auto"
			case "any":
				out["tool_choice"] = "required"
			case "none":
				out["tool_choice"] = "none"
			case "tool":
				out["tool_choice"] = map[string]string{"type": "function", "name": tc.Name}
			}
			if tc.DisableParallelToolUse {
				out["parallel_tool_calls"] = false
			}
		}
	}
	return out
}

// sessionUUID：Claude Code 的会话标识哈希成 UUID 格式（session_id 头按
// UUID 用），不把原值发给上游。没有会话标识就返回空，不带缓存头。
func sessionUUID(ar *aReq) string {
	if ar.Metadata == nil || ar.Metadata.UserID == "" {
		return ""
	}
	h := sha256.Sum256([]byte("outcrop-bridge:" + ar.Metadata.UserID))
	b := h[:16]
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	x := hex.EncodeToString(b)
	return x[0:8] + "-" + x[8:12] + "-" + x[12:16] + "-" + x[16:20] + "-" + x[20:32]
}

// ---------------------------------------------------------------------------
// 响应侧：Responses 事件流 -> 一组「块」操作，由 sink 决定是推 SSE 还是攒成消息
// ---------------------------------------------------------------------------

type aSink interface {
	start(id string)
	blockStart(cb map[string]interface{}) int
	delta(idx int, d map[string]interface{})
	blockStop(idx int)
	finish(stop string, usage map[string]int)
	fail(status int, msg string)
}

// sseSink：直接推 Anthropic 事件流
type sseSink struct {
	s       *sseWriter
	model   string
	n       int
	started bool
}

func (k *sseSink) start(id string) {
	if k.started {
		return
	}
	k.started = true
	k.s.event("message_start", map[string]interface{}{
		"type": "message_start",
		"message": map[string]interface{}{
			"id": orID(id), "type": "message", "role": "assistant", "model": k.model,
			"content": []interface{}{}, "stop_reason": nil,
			"usage": map[string]int{"input_tokens": 0, "output_tokens": 0},
		},
	})
}

func (k *sseSink) blockStart(cb map[string]interface{}) int {
	k.start("")
	idx := k.n
	k.n++
	k.s.event("content_block_start", map[string]interface{}{"type": "content_block_start", "index": idx, "content_block": cb})
	return idx
}

func (k *sseSink) delta(idx int, d map[string]interface{}) {
	k.s.event("content_block_delta", map[string]interface{}{"type": "content_block_delta", "index": idx, "delta": d})
}

func (k *sseSink) blockStop(idx int) {
	k.s.event("content_block_stop", map[string]interface{}{"type": "content_block_stop", "index": idx})
}

func (k *sseSink) finish(stop string, usage map[string]int) {
	k.start("")
	k.s.event("message_delta", map[string]interface{}{
		"type":  "message_delta",
		"delta": map[string]interface{}{"stop_reason": stop, "stop_sequence": nil},
		"usage": usage,
	})
	k.s.event("message_stop", map[string]interface{}{"type": "message_stop"})
}

// fail：流已经开了，HTTP 状态改不了，按 Anthropic 的流内 error 事件发
func (k *sseSink) fail(status int, msg string) {
	k.s.event("error", map[string]interface{}{
		"type":  "error",
		"error": map[string]string{"type": errType(status), "message": msg},
	})
}

// collectSink：非流式请求，攒成一条完整消息
type collectSink struct {
	id      string
	blocks  []map[string]interface{}
	partial map[int]*strings.Builder // tool_use 的参数碎片
	stop    string
	usage   map[string]int
	errSt   int
	errMsg  string
}

func (k *collectSink) start(id string) {
	if k.id == "" {
		k.id = id
	}
}

func (k *collectSink) blockStart(cb map[string]interface{}) int {
	c := map[string]interface{}{}
	for kk, v := range cb {
		c[kk] = v
	}
	k.blocks = append(k.blocks, c)
	return len(k.blocks) - 1
}

func (k *collectSink) delta(idx int, d map[string]interface{}) {
	b := k.blocks[idx]
	switch d["type"] {
	case "text_delta":
		b["text"] = b["text"].(string) + d["text"].(string)
	case "thinking_delta":
		b["thinking"] = b["thinking"].(string) + d["thinking"].(string)
	case "signature_delta":
		b["signature"] = d["signature"]
	case "input_json_delta":
		if k.partial == nil {
			k.partial = map[int]*strings.Builder{}
		}
		if k.partial[idx] == nil {
			k.partial[idx] = &strings.Builder{}
		}
		k.partial[idx].WriteString(d["partial_json"].(string))
	}
}

func (k *collectSink) blockStop(idx int) {
	if sb := k.partial[idx]; sb != nil {
		var in json.RawMessage
		if json.Unmarshal([]byte(sb.String()), &in) != nil {
			in = json.RawMessage("{}")
		}
		k.blocks[idx]["input"] = in
	}
}

func (k *collectSink) finish(stop string, usage map[string]int) { k.stop, k.usage = stop, usage }
func (k *collectSink) fail(status int, msg string)              { k.errSt, k.errMsg = status, msg }

// ---------------------------------------------------------------------------
// 事件流解析
// ---------------------------------------------------------------------------

type rsUsage struct {
	InputTokens  int `json:"input_tokens"`
	OutputTokens int `json:"output_tokens"`
	InputDetails *struct {
		CachedTokens     int `json:"cached_tokens"`
		CacheWriteTokens int `json:"cache_write_tokens"`
	} `json:"input_tokens_details"`
}

// mapRsUsage：OpenAI 的 input_tokens 含缓存命中和缓存写入，Anthropic 的
// input_tokens 只算两者之外的部分 —— 拆开，statusline 的 cache 列才对
func mapRsUsage(u *rsUsage) map[string]int {
	if u == nil {
		return map[string]int{"input_tokens": 0, "output_tokens": 0}
	}
	out := map[string]int{"input_tokens": u.InputTokens, "output_tokens": u.OutputTokens}
	if d := u.InputDetails; d != nil {
		rest := u.InputTokens - d.CachedTokens - d.CacheWriteTokens
		if rest < 0 {
			rest = 0
		}
		out["input_tokens"] = rest
		out["cache_read_input_tokens"] = d.CachedTokens
		out["cache_creation_input_tokens"] = d.CacheWriteTokens
	}
	return out
}

type rsItem struct {
	Type             string                  `json:"type"`
	ID               string                  `json:"id"`
	CallID           string                  `json:"call_id"`
	Name             string                  `json:"name"`
	Arguments        string                  `json:"arguments"`
	EncryptedContent string                  `json:"encrypted_content"`
	Summary          []struct{ Text string } `json:"summary"`
	Content          []struct {
		Type    string `json:"type"`
		Text    string `json:"text"`
		Refusal string `json:"refusal"`
	} `json:"content"`
}

type rsEvent struct {
	Type         string  `json:"type"`
	OutputIndex  int     `json:"output_index"`
	SummaryIndex int     `json:"summary_index"`
	Delta        string  `json:"delta"`
	Item         *rsItem `json:"item"`
	Message      string  `json:"message"` // type=error
	Code         string  `json:"code"`
	Response     *struct {
		ID                string   `json:"id"`
		Usage             *rsUsage `json:"usage"`
		IncompleteDetails *struct {
			Reason string `json:"reason"`
		} `json:"incomplete_details"`
		Error *struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	} `json:"response"`
}

// outState：每个 output_index 对应的 Anthropic 块
type outState struct {
	kind     string // reasoning / message / function_call
	idx      int    // -1 = 还没开块
	streamed bool   // 收到过增量（item.done 时就不用补发全文）
	summary  int    // 上一个 reasoning summary 段号
}

func pumpResponses(body io.Reader, sink aSink) {
	outs := map[int]*outState{}
	hasTool := false
	done := false

	open := func(oi int, cb map[string]interface{}) *outState {
		st := outs[oi]
		if st.idx == -1 { // -2 = 已关，不重开
			st.idx = sink.blockStart(cb)
		}
		return st
	}
	textBlock := map[string]interface{}{"type": "text", "text": ""}

	sc := bufio.NewScanner(body)
	sc.Buffer(make([]byte, 64*1024), 16*1024*1024)
	for sc.Scan() {
		line := sc.Text()
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		var ev rsEvent
		if json.Unmarshal([]byte(strings.TrimSpace(line[5:])), &ev) != nil {
			continue
		}
		switch ev.Type {
		case "response.created":
			if ev.Response != nil {
				sink.start(ev.Response.ID)
			}

		case "response.output_item.added":
			if ev.Item == nil {
				continue
			}
			st := &outState{kind: ev.Item.Type, idx: -1, summary: -1}
			outs[ev.OutputIndex] = st
			switch ev.Item.Type {
			case "reasoning":
				open(ev.OutputIndex, map[string]interface{}{"type": "thinking", "thinking": "", "signature": ""})
			case "function_call":
				hasTool = true
				open(ev.OutputIndex, map[string]interface{}{
					"type": "tool_use", "id": ev.Item.CallID, "name": ev.Item.Name, "input": map[string]interface{}{},
				})
			}
			// message 等第一段文字再开块：空消息不留空块

		case "response.reasoning_summary_text.delta":
			st := outs[ev.OutputIndex]
			if st == nil || st.idx < 0 || ev.Delta == "" {
				continue
			}
			d := ev.Delta
			if st.streamed && ev.SummaryIndex != st.summary {
				d = "\n\n" + d // 多段 summary 之间空一行
			}
			st.summary, st.streamed = ev.SummaryIndex, true
			sink.delta(st.idx, map[string]interface{}{"type": "thinking_delta", "thinking": d})

		case "response.output_text.delta", "response.refusal.delta":
			st := outs[ev.OutputIndex]
			if st == nil || ev.Delta == "" {
				continue
			}
			if open(ev.OutputIndex, textBlock); st.idx < 0 {
				continue
			}
			st.streamed = true
			sink.delta(st.idx, map[string]interface{}{"type": "text_delta", "text": ev.Delta})

		case "response.function_call_arguments.delta":
			st := outs[ev.OutputIndex]
			if st == nil || st.idx < 0 || ev.Delta == "" {
				continue
			}
			st.streamed = true
			sink.delta(st.idx, map[string]interface{}{"type": "input_json_delta", "partial_json": ev.Delta})

		case "response.output_item.done":
			st := outs[ev.OutputIndex]
			if st == nil || ev.Item == nil {
				continue
			}
			it := ev.Item
			// 上游没走增量、只在 done 里给全文的情况，补发一次
			switch it.Type {
			case "reasoning":
				if !st.streamed {
					var parts []string
					for _, s := range it.Summary {
						if s.Text != "" {
							parts = append(parts, s.Text)
						}
					}
					if len(parts) > 0 {
						sink.delta(st.idx, map[string]interface{}{"type": "thinking_delta", "thinking": strings.Join(parts, "\n\n")})
					}
				}
				if it.EncryptedContent != "" {
					sink.delta(st.idx, map[string]interface{}{"type": "signature_delta", "signature": reasoningSigPrefix + it.EncryptedContent})
				}
			case "function_call":
				if !st.streamed && it.Arguments != "" {
					sink.delta(st.idx, map[string]interface{}{"type": "input_json_delta", "partial_json": it.Arguments})
				}
			case "message":
				if !st.streamed {
					var t strings.Builder
					for _, c := range it.Content {
						t.WriteString(c.Text + c.Refusal)
					}
					if t.Len() > 0 {
						open(ev.OutputIndex, textBlock)
						sink.delta(st.idx, map[string]interface{}{"type": "text_delta", "text": t.String()})
					}
				}
			}
			if st.idx >= 0 {
				sink.blockStop(st.idx)
				st.idx = -2 // 已关；迟到的增量直接丢
			}

		case "response.completed", "response.incomplete":
			var usage *rsUsage
			stop := "end_turn"
			if hasTool {
				stop = "tool_use"
			}
			if r := ev.Response; r != nil {
				usage = r.Usage
				if ev.Type == "response.incomplete" && r.IncompleteDetails != nil &&
					r.IncompleteDetails.Reason == "max_output_tokens" {
					stop = "max_tokens"
				}
			}
			closeOpen(outs, sink)
			sink.finish(stop, mapRsUsage(usage))
			done = true

		case "response.failed":
			msg, code := "上游返回 response.failed", ""
			if ev.Response != nil && ev.Response.Error != nil {
				msg, code = ev.Response.Error.Message, ev.Response.Error.Code
			}
			closeOpen(outs, sink)
			st, m := explainUpstream(500, code, msg)
			sink.fail(st, m)
			done = true

		case "error":
			closeOpen(outs, sink)
			st, m := explainUpstream(500, ev.Code, ev.Message)
			sink.fail(st, m)
			done = true
		}
		if done {
			return
		}
	}
	closeOpen(outs, sink)
	msg := "上游流中断（没收到 response.completed）"
	if err := sc.Err(); err != nil {
		msg += ": " + err.Error()
	}
	sink.fail(502, msg)
}

func closeOpen(outs map[int]*outState, sink aSink) {
	for _, st := range outs {
		if st.idx >= 0 {
			sink.blockStop(st.idx)
			st.idx = -2
		}
	}
}

// explainUpstream 把订阅通道的错误码翻成人话，状态码按 Anthropic 语义给
func explainUpstream(status int, code, msg string) (int, string) {
	switch code {
	case "subscription_sharing_usage_limit_exceeded":
		notePlanState("limit", msg)
		return 429, "ChatGPT 订阅额度用完了，等额度恢复（用量见 https://chatgpt.com/settings/usage）"
	case "subscription_sharing_user_not_eligible":
		notePlanState("ineligible", msg)
		return 403, "这个 ChatGPT 账号不能把订阅额度用在第三方客户端（" + msg + "）"
	case "subscription_sharing_invalid_user":
		notePlanState("auth", msg)
		return 401, "ChatGPT 凭据不被接受，重新 claude-bridge login（" + msg + "）"
	case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
		return 503, "ChatGPT 订阅通道暂时不可用，稍后重试（" + msg + "）"
	case "subscription_sharing_unsupported_capability":
		return 400, "订阅通道不支持这个请求里的某个能力: " + msg
	}
	if msg == "" {
		msg = fmt.Sprintf("上游 HTTP %d", status)
	}
	if code != "" {
		msg = code + ": " + msg
	}
	return status, msg
}

// ---------------------------------------------------------------------------
// handlers
// ---------------------------------------------------------------------------

var chatgptTokens = &tokenSource{}

func handleChatGPTMessages(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAErr(w, 405, "method not allowed")
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, 64<<20))
	if err != nil {
		writeAErr(w, 400, "read body: "+err.Error())
		return
	}
	var ar aReq
	if err := json.Unmarshal(body, &ar); err != nil {
		writeAErr(w, 400, "parse request: "+err.Error())
		return
	}
	oBody, err := json.Marshal(convertToResponses(&ar))
	if err != nil {
		writeAErr(w, 500, "convert request: "+err.Error())
		return
	}

	// 401 时强制刷新一次再试：token 可能在本地判断「还没过期」之后被吊销/轮换
	var resp *http.Response
	for attempt := 0; attempt < 2; attempt++ {
		tok, err := chatgptTokens.token(attempt > 0)
		if err != nil {
			writeAErr(w, 401, err.Error())
			return
		}
		req, err := http.NewRequestWithContext(r.Context(), "POST", siwcResource+"/responses", bytes.NewReader(oBody))
		if err != nil {
			writeAErr(w, 500, err.Error())
			return
		}
		req.Header.Set("Authorization", "Bearer "+tok)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "text/event-stream")
		if sid := sessionUUID(&ar); sid != "" {
			req.Header.Set("session_id", sid)
			req.Header.Set("conversation_id", sid)
		}
		resp, err = upstreamClient.Do(req)
		if err != nil {
			writeAErr(w, 502, "upstream: "+err.Error())
			return
		}
		if resp.StatusCode != 401 || attempt > 0 {
			break
		}
		resp.Body.Close()
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		eb, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
		var env struct {
			Detail interface{} `json:"detail"`
			Error  *struct {
				Code    string `json:"code"`
				Message string `json:"message"`
				Param   string `json:"param"`
			} `json:"error"`
		}
		msg, code := truncStr(string(eb), 500), ""
		if json.Unmarshal(eb, &env) == nil {
			if env.Error != nil {
				code, msg = env.Error.Code, env.Error.Message
				if env.Error.Param != "" {
					msg += "（param: " + env.Error.Param + "）"
				}
			} else if s, ok := env.Detail.(string); ok && s != "" {
				msg = s
			}
		}
		st, m := explainUpstream(resp.StatusCode, code, msg)
		log.Printf("上游 %d %s: %.300s", resp.StatusCode, code, msg)
		if code == "subscription_sharing_usage_limit_exceeded" {
			// 额度用完重试没意义：Anthropic SDK 认这个头，不会反复 429 重试
			w.Header().Set("x-should-retry", "false")
		}
		writeAErr(w, st, m)
		return
	}
	// 上游收下了这个请求 = 订阅可用。流里后面再撞限额的话 explainUpstream 会改写成 limit
	notePlanState("ok", "")

	if ar.Stream {
		fl, _ := w.(http.Flusher)
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("Cache-Control", "no-cache")
		pumpResponses(resp.Body, &sseSink{s: &sseWriter{w: w, f: fl}, model: ar.Model})
		return
	}

	k := &collectSink{}
	pumpResponses(resp.Body, k)
	if k.errMsg != "" {
		writeAErr(w, k.errSt, k.errMsg)
		return
	}
	blocks := k.blocks
	if blocks == nil {
		blocks = []map[string]interface{}{}
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"id": orID(k.id), "type": "message", "role": "assistant", "model": ar.Model,
		"content": blocks, "stop_reason": k.stop, "stop_sequence": nil, "usage": k.usage,
	})
}

// handleChatGPTModels：账号可用模型，转成 Anthropic /v1/models 的形状。
// 多给一个 context_length，cc-gpt 入口据此设上下文窗口（不少本地推理服务也给这个字段）。
func handleChatGPTModels(w http.ResponseWriter, r *http.Request) {
	tok, err := chatgptTokens.token(false)
	if err != nil {
		writeAErr(w, 401, err.Error())
		return
	}
	req, _ := http.NewRequestWithContext(r.Context(), "GET", siwcResource+"/models", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/json")
	resp, err := upstreamClient.Do(req)
	if err != nil {
		writeAErr(w, 502, "upstream: "+err.Error())
		return
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if resp.StatusCode != 200 {
		writeAErr(w, resp.StatusCode, truncStr(string(raw), 300))
		return
	}
	var ml struct {
		Models []struct {
			Slug          string `json:"slug"`
			DisplayName   string `json:"display_name"`
			Visibility    string `json:"visibility"`
			ContextWindow int    `json:"context_window"`
			// 账号上能开到的最大窗口（默认窗口是 context_window）。2026-12 实测
			// gpt-6.3-astra 默认 272k、最大 872k，83 万 token 的请求照常返回
			MaxContextWindow int `json:"max_context_window"`
		} `json:"models"`
	}
	if err := json.Unmarshal(raw, &ml); err != nil {
		writeAErr(w, 502, "unexpected models response")
		return
	}
	data := []map[string]interface{}{}
	for _, m := range ml.Models {
		if m.Visibility != "list" || m.Slug == "" {
			continue
		}
		e := map[string]interface{}{
			"type": "model", "id": m.Slug, "display_name": m.DisplayName,
			"created_at": "1970-01-01T00:00:00Z", "context_length": m.ContextWindow,
		}
		if m.MaxContextWindow > m.ContextWindow {
			e["max_context_length"] = m.MaxContextWindow
		}
		data = append(data, e)
	}
	out := map[string]interface{}{"data": data, "has_more": false}
	if len(data) > 0 {
		out["first_id"], out["last_id"] = data[0]["id"], data[len(data)-1]["id"]
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(out)
}
