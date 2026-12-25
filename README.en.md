<p align="center">
  <img src="Assets/AppIcon.svg" width="94" alt="Duplix app icon">
</p>

<h1 align="center">Duplix</h1>

<p align="center">
  <a href="README.md">简体中文</a> · <a href="README.en.md">English</a> · <a href="README.zh-Hant.md">繁體中文</a> · <a href="README.ja.md">日本語</a> · <a href="README.ko.md">한국어</a>
</p>

<p align="center"><strong>Tell AI what you want to do and let it operate your computer.</strong></p>
<p align="center">macOS 14+ · Rust core + Swift 6 · <a href="LICENSE">Apache 2.0</a></p>

Duplix is an open-source desktop assistant for macOS. Press <kbd>⌃</kbd> + <kbd>⌥</kbd> + <kbd>D</kbd> to bring up the floating bar and type a task. Duplix can read the current window, click controls, enter text, and gather information across apps. With a real-time model, you can also speak your instructions or change them mid-task. Press <kbd>Esc</kbd> twice to stop.

[Quick start](#quick-start) · [Choose a model](#choose-a-model) · [Data and privacy](docs/privacy.md) · [Troubleshooting](docs/troubleshooting.md) · [Contributing](CONTRIBUTING.md)

![A user asks for the time and place in a notice. The result card shows Saturday at 15:00 in the second-floor reading room.](docs/assets/duplix-demo.gif)

*The demo uses the Duplix floating bar and result card with a fictional notice and response.*

Duplix 0.5.0 uses an [embedded Rust runtime](crates/duplix-runtime/src/lib.rs). Run `cargo test --locked` to check decisions, commits, protocol handling, and recovery. The [development acceptance report](spec/08-acceptance.md) describes what was tested at that stage. The desktop client uses native macOS interfaces for the UI, permissions, and input. See [Architecture](docs/architecture.md).

## Try these prompts

| Task | What to say |
| --- | --- |
| Read a webpage | “Summarize the eligibility requirements on this page in three bullets and highlight the deadline.” |
| Find a file | “Find the latest PDF in Downloads. Give me just the filename.” |
| Work across apps | “Copy the title and URL of this webpage into a new note.” |
| Change course | “Wait, keep only this week’s entries.” (You can say this aloud with a real-time model.) |

> **Before you start** — Duplix sends screenshots and details of the active interface to your chosen model provider and lets the model use your mouse and keyboard. Close sensitive windows, watch for notifications, and supervise the task. Models can make mistakes. Press **Esc** twice to stop.

## Quick start

### 1. Install or build from source

[Download the Duplix 0.5.0 universal DMG](https://github.com/Eliseowzy/Duplix/releases/download/v0.5.0/Duplix-0.5.0-universal.dmg) · [Release notes and checksums](https://github.com/Eliseowzy/Duplix/releases/tag/v0.5.0)

Duplix supports Apple silicon and Intel Macs running macOS 14 or later. Quit any older version, open the DMG, and drag Duplix to Applications. If upgrading from 0.4.0, review and save your model settings again and check permissions. Run only one version at a time.

**Build from source**

You need macOS 14 or later, Xcode with the Swift 6 toolchain, and stable Rust with Cargo. The first build fetches dependencies according to `Cargo.lock`. Building and testing locally require no API key. Add one when connecting a model. Download and extract the source or clone the repository, then run these commands in the directory containing `Package.swift`.

```sh
./build.sh .build/app
open .build/app/Duplix.app
```

The floating bar appears at the top of the screen. If you can’t see it, click the Duplix menu bar icon.

### 2. Connect a model

Right-click the bar and choose Model Settings (模型设置). Select a provider, enter your API key, and click Test Connection (测试连接). When you see 文字往返成功, the text round trip succeeded. Click Save (保存). The test sends synthetic text only and does not read your desktop. Your provider may charge for both tests and tasks.

### 3. Grant permissions and try a task

In System Settings → Privacy & Security, enable Accessibility and Screen Recording for Duplix, then quit and reopen the app. You can also right-click the bar to go directly to a missing permission. Microphone access is needed only for voice input.

Open a text window containing just this fictional notice.

> The Star Bay book club meets on Saturday at 3 pm in the second-floor reading room. Please bring a book.

Type **“Extract the time and place from this notice. Just answer, without clicking or typing.”** in the bar and press Return. On first use or after changing the provider or destination host, check the recipient, model ID, and data scope in the consent panel. Choose Agree and Start (同意并开始). Look for Saturday at 15:00 and the second-floor reading room in the reply. If the connection test succeeds but tasks fail, see [Troubleshooting](docs/troubleshooting.md).

## Choose a model

| Provider | Text and screenshots | Voice commands and updates | Connection |
| --- | --- | --- | --- |
| Gemini Live (default) | Yes | Yes | Real-time |
| Qwen Omni Realtime | Yes | Yes | Real-time |
| OpenAI Realtime | Yes | Yes | Real-time |
| OpenAI Responses | Yes | No | One request per turn, `gpt-5.4-mini` by default |
| OpenAI-compatible | Yes | No | Model discovery, adjustable reasoning effort, Chat Completions and Responses APIs |
| DeepSeek | Yes | No | One request per turn, adjustable reasoning effort |

This table describes Duplix integrations. Model availability depends on your account and provider. See [Model IDs, regions, and API keys](docs/configuration.md).

## Take control at any time

| Action | How |
| --- | --- |
| Show the panel | Press `⌃⌥D`. Press again to hide a focused, idle panel. During a task, the shortcut brings it to the front. |
| Start by voice | With a real-time model and an empty bar, click the microphone. Duplix sends your request when you finish speaking. Continuous voice mode resumes listening after each reply. |
| Add text | Click the bar during a task, type your changes, and press Return. Actions pause while you type. Esc cancels the edit. All models support this. |
| Add voice instructions | With a real-time model, click the microphone, speak, and click again to finish recording. Changes apply at the next step. |
| Answer a question | Type a reply or click Allow (允许) or Deny (不允许). Click Stop Task (停止任务) to end the entire task. |
| Approve a local action | Check the app, control, and action. Choose Allow Once (仅允许这一次) or Deny and Stop (拒绝并停止). Saying “allow” in chat cannot approve a local action. |
| Take over and resume | Click pause on the right of the bar, or click or scroll outside the floating window. When done, click resume. Duplix checks the latest screen and continues. You can also enter new instructions and press Return to resume. |
| Stop | Press `Esc` twice or click stop. Moving the mouse alone gives you back control of the pointer. |
| Set a time limit | While idle, right-click the bar and choose Task Duration (单次任务时长). The default is 10 minutes. You can choose 5 or 20 minutes instead. |

Pauses count toward the time limit. You can resume only the current task. Hiding the panel, locking the screen, timing out, or stopping ends the task. If some input events went through and the outcome is unclear, check the target app first.

Duplix usually opens tabs, switches windows, searches, and edits drafts directly. It assesses risk using the current app and control and pauses for confirmation when it detects actions such as sending, paying, deleting, or granting access. It can miss risks, so supervise the entire task.

Run history is off by default. Enabling it stores screenshots and action logs locally. Turning it off still allows task data to reach the model. Read [what gets sent, how to delete history, and how to revoke consent](docs/privacy.md).

## Development and contributions

Run `./scripts/lint.sh` from the repository root for static checks, unit tests, and probe compilation. No model key is required. Issues, documentation improvements, and code contributions in Chinese are welcome.

- [Architecture and source guide](docs/architecture.md) · [Development, testing, and packaging](docs/development.md)
- [Contributing](CONTRIBUTING.md) · [Report a security issue](SECURITY.md) · [Changelog](CHANGELOG.md)

## License

Duplix is licensed under the [Apache License 2.0](LICENSE). The app includes the full license at `Duplix.app/Contents/Resources/LICENSE`.
