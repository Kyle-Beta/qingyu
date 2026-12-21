# AI 任务提醒

打开轻屿，按 **⌃⌥D → 实时 → 管理 → AI 提醒**。先点「模拟 Codex 等待审批」验证显示效果，再点「管理 → 清除待处理和异常提示」。模拟不会发起命令或批准请求。

## 临时试用 Claude Code

点「复制 Claude 单次启动命令」，在希望使用的终端目录粘贴、检查并回车。它通过 `claude --settings` 给本次会话添加提醒，退出后即失效。已有长期配置时无需重复添加。

## Codex 快速接入

在「AI 提醒」点「新建 Codex 提醒配置…」，核对弹窗中的配置路径后点击「新建配置」。只会在该路径尚无 hooks.json 且父目录存在时写入。重新启动 Codex，在 `/hooks` 中核对并信任提醒命令。若你的终端单独指定了 CODEX_HOME，请核对弹窗路径，路径不同时选择下方手动合并。

如果独立安装的 codex 命令提示 ENOENT，且 ChatGPT 应用包含可用的 CLI，也可以在终端使用以下路径启动。

```sh
/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex
```

## 长期使用

1. 选择「复制 Codex 配置」或「复制 Claude 配置」。保持应用安装路径不变。
2. Codex CLI 默认使用 `~/.codex/hooks.json`，自定义 CODEX_HOME 时使用 `$CODEX_HOME/hooks.json`。Claude Code 使用 `~/.claude/settings.json`。先备份已有文件。文件不存在时可新建并粘贴完整内容。文件已存在时请只合并顶层 `hooks` 中的事件，已有同名事件应把新条目追加到数组中。保留原配置，避免重复添加。复制配置本身不会修改这两个文件。
3. 重启对应的 CLI。Codex 中用 `/hooks` 查看来源和命令，按需信任新钩子。组织策略或旧版工具可能不支持部分事件。请使用支持这些事件的版本。
4. 停用时移除配置中调用 `island-ai-hook` 的条目，然后重启 CLI。

## 提醒范围

- 两款工具通过 PermissionRequest 提示等待审批，Stop 表示本轮结束。Claude Code 还支持 AskUserQuestion、部分 MCP 输入请求以及 StopFailure。Codex 的普通对话提问没有专门的输入事件。
- 仍需在原终端确认、回答或拒绝。有会话标识时，各会话独立更新。缺少标识时按终端设备或工具归并，可能合并同一来源的提醒。工具完成、下一轮结束或中断后会更新状态。部分拒绝或取消操作不会马上产生后续事件，可手动清除。
- `island codex` 等终端包装函数记录进程起止。若要获取轮次或等待事件，需单独接入上述钩子。轻屿运行期间才能收到消息。
- 辅助进程从输入中提取 session_id，使用短摘要关联会话。本机分布式通知传递工具名、状态、摘要、来源应用进程号和终端设备名，不传递对话、工具参数或输出。脚本返回空 JSON，不批准或阻止调用。请始终以原终端的实际请求为准。
- 点「定位标签」尝试按终端设备名切回 Terminal 或 iTerm2 标签，可能需要允许 macOS 自动化。无法定位标签时尝试激活来源应用。

官方参考见 [Codex 钩子](https://developers.openai.com/codex/hooks)、[Claude Code 钩子](https://code.claude.com/docs/en/hooks) 和 [Claude Code CLI 参数](https://code.claude.com/docs/en/cli-reference)。
