// parity_messages.dart - soloMessages 逐字节验证（对应 C++ soloMessages）。
//
// 覆盖上游 v0.21 的工具结果图片语义：
//   - tool 消息里的图片拆成独立 user 消息
//   - 图片消息带 tool_call_id / tool_name 来源标注
//   - 并行工具结果先发完再补图片
//   - tool 文本为空时补 "Images follow."
//
// 用法：dart run tool/parity_messages.dart
import 'dart:convert';
import 'dart:io';

import '../lib/core/upstream.dart';

var _passes = 0;
var _failures = 0;

void check(String label, bool ok, [String detail = '']) {
  if (ok) {
    _passes++;
  } else {
    _failures++;
    print('FAIL $label $detail');
  }
}

void checkJson(String label, Object? actual, Object? expected) {
  final a = jsonEncode(actual);
  final e = jsonEncode(expected);
  check(label, a == e, '\n  actual  : $a\n  expected: $e');
}

ChatMessage textMsg(String role, String text) =>
    ChatMessage(role: role, content: text);

ChatMessage imageMsg(String role, String text, List<String> urls) {
  final m = ChatMessage(role: role);
  if (text.isNotEmpty) {
    m.content = text;
    m.parts.add(MessagePart.text(text));
  }
  for (final u in urls) {
    m.parts.add(MessagePart.image(u));
  }
  return m;
}

void main() {
  // 1. 纯文本
  final plain = soloMessages([
    textMsg('system', 'you are helpful'),
    textMsg('user', 'hello'),
  ]);
  checkJson('纯文本', plain, [
    {
      'role': 'system',
      'content': [
        {'type': 'text', 'text': 'you are helpful'}
      ]
    },
    {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': 'hello'}
      ]
    },
  ]);

  // 2. developer → system
  final dev = soloMessages([textMsg('developer', 'dev rules')]);
  checkJson('developer 映射为 system', dev, [
    {
      'role': 'system',
      'content': [
        {'type': 'text', 'text': 'dev rules'}
      ]
    },
  ]);

  // 3. 空消息 → 空 user 占位
  final empty = soloMessages([]);
  checkJson('空输入占位', empty, [
    {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': ''}
      ]
    },
  ]);

  // 4. 工具调用（assistant tool_calls）
  final withTools = soloMessages([
    ChatMessage(role: 'assistant')
      ..toolCalls = [
        ToolCall(id: 'call_1', name: 'read_file', arguments: '{"path":"a"}'),
        ToolCall(id: '', name: 'skipped-empty-id', arguments: '{}'),
        ToolCall(id: 'call_skip', name: '', arguments: '{}'),
      ],
  ]);
  // 注意：name 为空的条目被剔除；id 为空但有 name 的保留并生成 id
  final toolCalls = withTools.first['tool_calls'] as List;
  check('工具调用保留 2 条', toolCalls.length == 2, '${toolCalls.length}');
  check('第一条 id 原样',
      (toolCalls[0] as Map)['id'] == 'call_1');
  final genId = (toolCalls[1] as Map)['id'] as String;
  check('空 id 已生成 call_ 前缀', genId.startsWith('call_'), genId);
  check('无名条目被剔除',
      (toolCalls as List).every((t) => ((t as Map)['function_call'] as Map)['name'] != ''));

  // 5. 工具结果图片（上游 v0.21 核心）
  final withImage = soloMessages([
    ChatMessage(role: 'assistant')
      ..toolCalls = [
        ToolCall(id: 'call_img', name: 'screenshot', arguments: '{}'),
      ],
    imageMsg('tool', '', ['https://example.com/shot.png'])
      ..toolCallId = 'call_img'
      ..toolName = 'screenshot',
  ]);
  checkJson('工具结果图片拆成 user 消息', withImage, [
    {
      'role': 'assistant',
      'content': <Object>[],
      'tool_calls': [
        {
          'id': 'call_img',
          'type': 'function',
          'function_call': {'name': 'screenshot', 'arguments': '{}'}
        }
      ]
    },
    {
      'role': 'tool',
      'tool_call_id': 'call_img',
      'name': 'screenshot',
      'content': [
        {'type': 'text', 'text': 'Images follow.'}
      ]
    },
    {
      'role': 'user',
      'content': [
        {
          'type': 'text',
          'text':
              'Tool result image: {"tool_call_id":"call_img","tool_name":"screenshot"}'
        },
        {
          'type': 'image_url',
          'image_url': {'url': 'https://example.com/shot.png'}
        }
      ]
    },
  ]);

  // 6. 工具结果含文本 + 图片
  final textAndImage = soloMessages([
    ChatMessage(role: 'assistant')
      ..toolCalls = [ToolCall(id: 'c2', name: 'shot', arguments: '{}')],
    imageMsg('tool', 'result text', ['https://example.com/a.png'])
      ..toolCallId = 'c2'
      ..toolName = 'shot',
  ]);
  checkJson('文本+图片', textAndImage, [
    {
      'role': 'assistant',
      'content': <Object>[],
      'tool_calls': [
        {
          'id': 'c2',
          'type': 'function',
          'function_call': {'name': 'shot', 'arguments': '{}'}
        }
      ]
    },
    {
      'role': 'tool',
      'tool_call_id': 'c2',
      'name': 'shot',
      'content': [
        {'type': 'text', 'text': 'result text'}
      ]
    },
    {
      'role': 'user',
      'content': [
        {
          'type': 'text',
          'text':
              'Tool result image: {"tool_call_id":"c2","tool_name":"shot"}'
        },
        {
          'type': 'image_url',
          'image_url': {'url': 'https://example.com/a.png'}
        }
      ]
    },
  ]);

  // 7. 并行工具：两个 tool 结果连续，图片在两者之后
  final parallel = soloMessages([
    ChatMessage(role: 'assistant')
      ..toolCalls = [
        ToolCall(id: 'p1', name: 'a', arguments: '{}'),
        ToolCall(id: 'p2', name: 'b', arguments: '{}'),
      ],
    imageMsg('tool', 'one', ['https://example.com/1.png'])
      ..toolCallId = 'p1'
      ..toolName = 'a',
    imageMsg('tool', 'two', ['https://example.com/2.png'])
      ..toolCallId = 'p2'
      ..toolName = 'b',
    textMsg('user', 'next'),
  ]);
  final roles = parallel.map((m) => m['role']).toList();
  check('并行工具消息顺序', roles.join(',') == 'assistant,tool,tool,user,user,user',
      roles.join(','));
  // 前两条 tool 消息必须相邻（调用/结果配对）
  check('两个 tool 消息相邻', roles[1] == 'tool' && roles[2] == 'tool');

  // 8. 工具结果无 name 时用 toolNames 回填
  final nameBackfill = soloMessages([
    ChatMessage(role: 'assistant')
      ..toolCalls = [ToolCall(id: 'nb', name: 'from_history', arguments: '{}')],
    imageMsg('tool', '', ['https://example.com/n.png'])..toolCallId = 'nb',
  ]);
  final label = ((nameBackfill.last['content'] as List).first as Map)['text'] as String;
  check('name 回填自 toolNames', label.contains('"tool_name":"from_history"'), label);

  // 9. opencode 标签消毒
  final sanitized = soloMessages([
    textMsg('user', '<opencode_tool_call>x</opencode_tool_call>')
  ]);
  final text = (((sanitized.first['content'] as List).first as Map)['text']) as String;
  check('标签消毒', text.contains('<tool_invoke>'), text);
  check('无残留 opencode 标签', !text.contains('opencode_tool_call'), text);

  // 10. 图片 URL 透传（不转 base64）
  final passthrough = soloMessages([
    imageMsg('user', 'see', ['data:image/png;base64,AAAA']),
  ]);
  final parts = passthrough.first['content'] as List;
  check('图片 part 数量', parts.length == 2, '${parts.length}');
  check('图片 URL 原样透传',
      ((parts[1] as Map)['image_url'] as Map)['url'] == 'data:image/png;base64,AAAA');

  print('\n通过 $_passes 项，失败 $_failures 项');
  if (_failures > 0) exit(1);
}

