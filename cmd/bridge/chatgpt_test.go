package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestConvertToResponses(t *testing.T) {
	defer func(v bool) { chatgptClientNotes = v }(chatgptClientNotes)
	chatgptClientNotes = false
	raw := `{
	  "model": "gpt-6.3-astra", "max_tokens": 1000, "temperature": 0.5,
	  "system": [{"type":"text","text":"sys A"},{"type":"text","text":"sys B"}],
	  "metadata": {"user_id": "u1"},
	  "tools": [{"name":"Bash","description":"run","input_schema":{"type":"object"}}],
	  "tool_choice": {"type":"any","disable_parallel_tool_use":true},
	  "messages": [
	    {"role":"user","content":"hi"},
	    {"role":"assistant","content":[
	      {"type":"thinking","thinking":"plan","signature":"oairs:ENC"},
	      {"type":"thinking","thinking":"claude's","signature":"anthropic-sig"},
	      {"type":"text","text":"ok "},
	      {"type":"tool_use","id":"call_1","name":"Bash","input":{"command":"ls"}}
	    ]},
	    {"role":"user","content":[
	      {"type":"tool_result","tool_use_id":"call_1","content":"a.txt","is_error":true},
	      {"type":"text","text":"next"}
	    ]}
	  ]
	}`
	var ar aReq
	if err := json.Unmarshal([]byte(raw), &ar); err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(convertToResponses(&ar))
	var out struct {
		Instructions   string                   `json:"instructions"`
		Input          []map[string]interface{} `json:"input"`
		MaxOutput      int                      `json:"max_output_tokens"`
		Temperature    *float64                 `json:"temperature"`
		ToolChoice     interface{}              `json:"tool_choice"`
		Parallel       *bool                    `json:"parallel_tool_calls"`
		Stream         bool                     `json:"stream"`
		Store          *bool                    `json:"store"`
		PromptCacheKey string                   `json:"prompt_cache_key"`
		Tools          []map[string]interface{} `json:"tools"`
	}
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatal(err)
	}
	if out.Instructions != "sys A\n\nsys B" {
		t.Errorf("instructions = %q", out.Instructions)
	}
	if out.MaxOutput != 1000 || out.Temperature != nil || !out.Stream || out.Store == nil || *out.Store {
		t.Errorf("参数映射不对: %s", b)
	}
	if out.ToolChoice != "required" || out.Parallel == nil || *out.Parallel {
		t.Errorf("tool_choice 映射不对: %v %v", out.ToolChoice, out.Parallel)
	}
	if len(out.PromptCacheKey) != 36 {
		t.Errorf("prompt_cache_key 应是 UUID: %q", out.PromptCacheKey)
	}
	if out.Tools[0]["name"] != "Bash" || out.Tools[0]["type"] != "function" {
		t.Errorf("tools: %v", out.Tools)
	}

	// 期望顺序：user hi / reasoning(只有我们自己的) / assistant 文本 / function_call /
	// function_call_output / user next
	var kinds []string
	for _, it := range out.Input {
		k, _ := it["type"].(string)
		if k == "" {
			k = it["role"].(string)
		}
		kinds = append(kinds, k)
	}
	want := "user,reasoning,assistant,function_call,function_call_output,user"
	if got := strings.Join(kinds, ","); got != want {
		t.Fatalf("input 顺序 = %s，想要 %s", got, want)
	}
	if out.Input[1]["encrypted_content"] != "ENC" {
		t.Errorf("reasoning 没还原: %v", out.Input[1])
	}
	if out.Input[3]["call_id"] != "call_1" || out.Input[3]["arguments"] != `{"command":"ls"}` {
		t.Errorf("function_call: %v", out.Input[3])
	}
	if out.Input[4]["output"] != "[tool error] a.txt" {
		t.Errorf("function_call_output: %v", out.Input[4])
	}
}

const sampleStream = `event: response.created
data: {"type":"response.created","response":{"id":"resp_1"}}

data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"rs_1"}}

data: {"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":0,"delta":"think A"}

data: {"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":1,"delta":"think B"}

data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_1","encrypted_content":"ENC"}}

data: {"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"msg_1"}}

data: {"type":"response.output_text.delta","output_index":1,"delta":"Hel"}

data: {"type":"response.output_text.delta","output_index":1,"delta":"lo"}

data: {"type":"response.output_item.done","output_index":1,"item":{"type":"message"}}

data: {"type":"response.output_item.added","output_index":2,"item":{"type":"function_call","call_id":"call_9","name":"Bash"}}

data: {"type":"response.function_call_arguments.delta","output_index":2,"delta":"{\"command\":"}

data: {"type":"response.function_call_arguments.delta","output_index":2,"delta":"\"ls\"}"}

data: {"type":"response.output_item.done","output_index":2,"item":{"type":"function_call","arguments":"{\"command\":\"ls\"}"}}

data: {"type":"response.completed","response":{"id":"resp_1","usage":{"input_tokens":100,"output_tokens":7,"input_tokens_details":{"cached_tokens":80,"cache_write_tokens":5}}}}

`

func TestPumpResponsesCollect(t *testing.T) {
	k := &collectSink{}
	pumpResponses(strings.NewReader(sampleStream), k)
	if k.errMsg != "" {
		t.Fatal(k.errMsg)
	}
	if k.id != "resp_1" || k.stop != "tool_use" {
		t.Errorf("id=%q stop=%q", k.id, k.stop)
	}
	if len(k.blocks) != 3 {
		t.Fatalf("blocks = %v", k.blocks)
	}
	if k.blocks[0]["thinking"] != "think A\n\nthink B" || k.blocks[0]["signature"] != "oairs:ENC" {
		t.Errorf("thinking 块: %v", k.blocks[0])
	}
	if k.blocks[1]["text"] != "Hello" {
		t.Errorf("text 块: %v", k.blocks[1])
	}
	in, _ := json.Marshal(k.blocks[2]["input"])
	if k.blocks[2]["id"] != "call_9" || string(in) != `{"command":"ls"}` {
		t.Errorf("tool_use 块: %v input=%s（参数不能因 done 里的全文重复）", k.blocks[2], in)
	}
	u := k.usage
	if u["input_tokens"] != 15 || u["cache_read_input_tokens"] != 80 || u["cache_creation_input_tokens"] != 5 || u["output_tokens"] != 7 {
		t.Errorf("usage = %v", u)
	}
}

func TestPumpResponsesErrors(t *testing.T) {
	k := &collectSink{}
	pumpResponses(strings.NewReader(`data: {"type":"response.created","response":{"id":"r"}}`+"\n\n"), k)
	if k.errSt != 502 || !strings.Contains(k.errMsg, "中断") {
		t.Errorf("截断的流应报中断: %d %q", k.errSt, k.errMsg)
	}

	k = &collectSink{}
	pumpResponses(strings.NewReader(`data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"x"}}}`+"\n\n"), k)
	if k.errSt != 429 || !strings.Contains(k.errMsg, "额度") {
		t.Errorf("额度用完: %d %q", k.errSt, k.errMsg)
	}

	k = &collectSink{}
	pumpResponses(strings.NewReader(`data: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}`+"\n\n"), k)
	if k.stop != "max_tokens" {
		t.Errorf("incomplete stop = %q", k.stop)
	}
}
