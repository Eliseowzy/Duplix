# 模型配置

[返回首页](../README.md) · [排查连接问题](troubleshooting.md)

## 第一次连接

1. 在菜单栏点 Duplix 图标，选择「模型设置…」。也可以右键悬浮输入条。
2. 在「模型连接」页点顶部的服务名称选择模型服务。先选地域和模型 ID，再填写 API Key。更换服务、地域或手动修改模型 ID 会清空临时密钥。
3. 检查面板显示的目标主机。点击「测试连接」，Duplix 会发送一条合成文本，不会抓取屏幕。服务商可能计费。
4. 出现「文字往返成功」后点击「保存」。切换到「任务记录」会保留模型配置草稿，关闭设置会放弃未保存的配置。文字测试通过后，还需通过一次实际任务确认视觉输入和工具调用可用。

## 内置配置

这些是[当前源码的预设值](../Sources/DuplixCore/Realtime.swift)，不代表服务商的完整模型目录。若预设不可用，请核对账户中已开通的模型及其协议。仅更改模型 ID 不会改变所用协议。

| 服务 | 预设模型 ID | 主机 | 特有设置 |
| --- | --- | --- | --- |
| Gemini Live | `gemini-4-live` | `generativelanguage.googleapis.com` | 初次启动默认选择 |
| Qwen Omni Realtime | `qwen3.8-omni-flash-realtime` | `dashscope.aliyuncs.com` 或 `dashscope-intl.aliyuncs.com` | 北京或新加坡，可填业务空间 |
| OpenAI Realtime | `gpt-realtime-2.1` | `api.openai.com` | 使用实时连接 |
| OpenAI Responses | `gpt-5.4-mini` | `api.openai.com` | 按轮发送文字和截图，支持工具调用 |
| OpenAI 兼容 | 手动填写 | 自定义接口地址 | 可选 Chat Completions 或 Responses API |
| DeepSeek | `deepseek-flash` | `api.deepseek.com` | 默认 `low`，也可选 `high`、`max`，仅接受文字指令和图像 |

Qwen 的业务空间留空时使用所选地域的共享端点。填写后主机变为 `<业务空间>.<地域>.maas.aliyuncs.com`。地域和密钥应匹配。模型 ID 应以字母或数字开头，后续可包含字母、数字、点、下划线和连字符，最多 120 个字符。

## 使用非实时 OpenAI 模型

在「模型服务」中选择「OpenAI Responses」，填写 OpenAI API Key，测试连接后保存。可以保留 [GPT-5.4 mini](https://developers.openai.com/api/docs/models/gpt-5.4-mini)，也可以填写支持 Responses API、图像输入和函数调用的其他模型 ID。两个 OpenAI 选项分别保存密钥，切换后需要重新确认桌面任务授权。

Duplix 通过 `POST /v1/responses` 发起请求。每轮会带上任务上下文、之前的工具调用和结果，以及保留的截图。请求设置 `store: false`，由客户端维护本次任务的上下文。等待回复期间不会补发画面，也不接收语音指令。

## 连接 OpenAI 兼容服务

在「模型服务」中选择「OpenAI 兼容」，再从「接口协议」选择 Chat Completions 或 Responses API。旧配置默认使用 Chat Completions。

1. 填写接口地址和 API Key，点「发现模型」。Duplix 只在点击发现或刷新时请求模型列表。例如，地址为 `https://example.com/gateway/v1` 时，请求为 `GET /gateway/v1/models`，不发送屏幕或对话。
2. 按名称或 ID 搜索，选择支持图像输入和工具调用的模型。如果服务只声明一种可用的原生协议，选择模型时会自动切换。网关没有提供列表时，可返回手动填写模型 ID，例如 `org/vision:latest`。
3. 在「思考强度」中选择档位。选「服务默认」时不会发送强度参数。网关提供的 `reasoning_levels` 与 `supported_reasoning_levels` 会合并去重。没有档位信息时显示常用选项，实际可用档位取决于服务。明确声明不支持推理的模型无法调节。
4. 测试连接，保存配置。更换模型、地址或协议会重置思考强度。发现模型时手动输入的密钥会保留给本次选择，钥匙串中其他模型的密钥不会自动复制过来。

| 输入的地址 | Chat Completions 请求路径 | Responses API 请求路径 |
| --- | --- | --- |
| `https://example.com` | `/v1/chat/completions` | `/v1/responses` |
| `https://example.com/gateway/v1` | `/gateway/v1/chat/completions` | `/gateway/v1/responses` |
| `http://127.0.0.1:1234/v1/chat/completions` | `/v1/chat/completions` | `/v1/responses` |

可以填写基础地址或完整接口地址。切换协议时，Duplix 自动替换路径末尾的 `/chat/completions` 或 `/responses`，保留模型 ID，清空输入框中的临时密钥。两种协议按实际地址分别保存密钥。首次切换后如需密钥，请重新填写。

远程地址需使用 HTTPS。仅 `localhost`、`127.0.0.1` 和 `[::1]` 可用 HTTP，且在没有已存密钥时可留空 API Key。地址会保存在本机设置中，请勿在其中填写密钥、账号或查询参数。修改地址会清空临时密钥。测试前请核对面板底部的请求地址。若地址显示不全，点按即可展开并复制完整地址。

兼容模式按完整接口地址区分桌面任务授权。更改协议、主机、端口或接口路径后，都需要重新确认。屏幕截图、操作结果和本次任务的历史消息会发往你指定的服务。

## 更换接收方

桌面任务授权按服务和接收主机保存。更换服务或切换到其他主机（如更换 Qwen 地域或业务空间）后，下次执行任务时需要重新确认。只切换同一服务和主机上的模型 ID 不会单独触发授权。旧版的通用授权不会沿用。

## 管理密钥

应用用系统钥匙串保存密钥，按服务端点和模型 ID 区分。切换模型后，即使服务商相同，也可能需要重新填写密钥。使用原配置时可将输入框留空，沿用已保存的密钥。

在「模型连接」页右上角点「…」可回退到上一版已核验配置，或选择「清除当前密钥」。两项操作都需要确认。清除密钥只删除当前配置对应的本机记录。若密钥泄露，还要在服务商控制台撤销。命令行联调从环境变量读取密钥，详见[开发与测试](development.md)。
