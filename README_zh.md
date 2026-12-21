# Webbit

[![CI](https://github.com/z23cc/webbit/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/z23cc/webbit/actions/workflows/ci.yml)
[![Mooncakes](https://img.shields.io/badge/mooncakes-z23cc%2Fwebbit%400.6.0-blue)](https://mooncakes.io/docs/z23cc/webbit)
[![License](https://img.shields.io/badge/license-Apache--2.0-green)](LICENSE)

[English](README.md) | **简体中文**

Webbit 是一个面向 **MoonBit 的 Agent-First Web 框架**。只需定义一次操作契约（`OpSpec`），即可同时通过 HTTP 与 Model Context Protocol（MCP）对外暴露——两个入口复用同一套校验、鉴权策略与业务处理逻辑。

- **编写服务**：用 `OpSpec` 描述操作契约，用 `bind` 绑定策略与处理器，并在启动前通过 `verify(strict=true)` 校验声明与示例请求。
- **调用服务**：在发起写操作前先发现可用工具与重放规则；结构化错误会明确指出哪个字段失败以及下一步该如何恢复。

[快速开始](#快速开始) ·
[编写第一个操作](packages/webbit/README.mbt.md#author-one-operation) ·
[持久化项目模板](https://github.com/z23cc/webbit-starter) ·
[Coding Agent Skill](skills/webbit/SKILL.md) ·
[运行 Issues 示例](#运行-issues-示例应用) ·
[接入客户端](#接入客户端)

## 为什么选择 Webbit

- **一份契约，多端输出**：单个 `OpSpec` 同步驱动 REST HTTP、MCP（Streamable HTTP + STDIO）、OpenAPI 3.1、`/llms.txt` 以及零 JS SSR / WebMCP HTML 表单，共享同一套 Schema、权限策略与处理器。
- **为会重试的 Agent 设计的写安全**：支持跨传输幂等重放（`replay=Required` / `Optional`）、重放前资源级 ACL 校验（`authorize`）、显式 `OutcomeUnknown` 结果未知语义，以及 `reconcile_ops` 对账恢复提示。
- **机器可恢复错误与渐进式发现**：结构化 `Fault` 统一携带 RFC 6901 `pointer`、`retryable`、`hint` 与 `suggested_ops`；渐进式 MCP 发现（`webbit_list_toolsets` / `webbit_describe_op`）避免大型工具目录撑爆 Agent 上下文。
- **零第三方依赖核心**：`z23cc/webbit` 不依赖任何第三方库、不含任何 `extern "js"`，可纯净编译至 `native`、`js` 与 `wasm-gc`。
- **启动前默认失败封闭校验**：`verify(strict=true)` 在监听端口之前验证路由冲突、路径/查询往返、默认值、示例数据与 `/llms.txt` 体积预算。

## 快速开始

需要 MoonBit `1.0-rc2` 工具链。

### 方式一：克隆生产级 Starter 模板（推荐）

如果需要一个直接消费 Mooncakes `0.6.0`、开箱即用的完整项目（内置 NUL 安全的原子 SQLite `IdempotencyStore`、重放前 ACL 撤权、`RuntimeObserver`、`serve_graceful` 以及 `SIGKILL`/`SIGTERM` CI 验收），建议直接从 [`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter) 起步：

```sh
git clone https://github.com/z23cc/webbit-starter
cd webbit-starter
moon test --target native
```

### 方式二：添加到已有 MoonBit 模块

```sh
moon add z23cc/webbit@0.6.0
moon add z23cc/webbit_native@0.6.0
# 可选：实验性浏览器 JS WebMCP 桥接模块
moon add z23cc/webbit_browser@0.1.3
```

随后可按核心文档中的 [Author one operation](packages/webbit/README.mbt.md#author-one-operation) 或 [Try a keyed write](packages/webbit/README.mbt.md#try-a-keyed-write) 编写第一个操作。

### 方式三：交给 Coding Agent 编写

直接让 Claude Code、Codex、Cursor 或其他 Coding Agent 阅读 [`skills/webbit/SKILL.md`](skills/webbit/SKILL.md)（[`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter) 中亦已内置）。该 Skill 经过多轮隔离盲测验证，提供 `0.6.0` 的标准包结构、Schema 写法、幂等模式与完整校验流程，帮助 Agent 一次生成可编译通过的服务代码。

## 一个操作，两种客户端

在 [Issues 示例](examples/issues) 中，下面两次调用都会命中[同一个重命名处理器](examples/issues/server/service.mbt)：

| 客户端 | 操作 | 输入 |
| --- | --- | --- |
| HTTP | `PATCH /issues/ISS-2` | `{"title":"Review the release","expected_revision":1}` |
| MCP | `issues_rename` | `{"id":"ISS-2","title":"Review the release","expected_revision":1}` |

两个客户端都必须用 `expected_revision` 提交读取时的版本号。版本过期时，服务返回 `409 revision_conflict`。请先读取最新 Issue，确认变更后再提交。[工作台表单](examples/issues/workbench_ui/results.mbt) 把版本号放在表单 action 中，用 `render_op_form(..., skip_fields=...)` 省略对应控件。契约通过 `revision_pointer="/expected_revision"` 指明版本字段。写入结果不确定时，客户端可以用 `issues_list` 核对。

<details>
<summary>查看 MoonBit 操作定义及其 HTTP / MCP / WebMCP 绑定</summary>

[共享 Issues 契约](examples/issues/issues_api_spec/issues_spec.mbt) 定义了完整的 Schema 与示例数据：

```moonbit
pub fn rename_issue_spec() -> @wb.OpSpec[
  RenameIssueInput,
  IssueView,
  IssueError,
] {
  @wb.OpSpec::new(
    name="issues_rename",
    toolset="issues",
    summary="Rename an existing issue",
    effect=Mutating,
    idempotent=false,
    input=rename_issue_input_schema(),
    output=issue_view_schema(),
    http=@wb.HttpBind::new(Patch, "/issues/{id}"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::named("issues_rename", title="Rename issue"),
    input_samples=[
      { id: "ISS-1", title: "Updated issue title", expected_revision: 1, },
    ],
    output_samples=[
      {
        id: "ISS-1",
        title: "Updated issue title",
        status: Open,
        tags: ["mcp"],
        revision: 2,
      },
    ],
    error_samples=[
      TitleTaken(title="Taken"),
      NotFound(id="ISS-999"),
      RevisionConflict(id="ISS-1", expected=1, actual=2),
    ],
    reconcile_ops=["issues_list"],
    revision_pointer="/expected_revision",
  )
}
```

</details>

### 跨传输安全重试写入

如果 HTTP 响应在网络中丢失，Agent 可以直接通过 MCP 重试，而不会将 Issue 版本号递增两次。发起写入**之前**，应使用实际调用者的身份先检查该操作的重放契约：

| 客户端 | 发现重放能力的位置 | 传递幂等键的位置 |
| --- | --- | --- |
| HTTP | `/openapi.json` 中的 `x-webbit-replay` | `Idempotency-Key` 请求头 |
| 直连 MCP | `tools/list` 中的 `_meta.webbit_replay` | `params._meta.idempotencyKey` |
| 渐进式 MCP | [`call` 或 `full` 描述](packages/webbit/README.mbt.md#progressive-mcp-discovery) 中的 `replay` | `webbit_call_op` 内与 `tool_name` 同级的 `params.arguments.idempotency_key` |

当 `available` 为 `true` 时，为首次写入生成唯一幂等键；重试时保持相同的 tenant、subject、operation、key 与参数。例如在全新启动的 Issues 服务中，携带 `rename-42` 的 `PATCH` 请求会把 `ISS-2` 从版本 `1` 推进到 `2`；随后通过该服务的 `/mcp` 端点用相同键与原始 `expected_revision=1` 重试 `issues_rename`，会直接返回已保存的版本 `2`（乐观锁版本检查仅在新执行时运行）。

两次传输必须共享同一个仍保留该回执的存储（内存示例在重启后会清空历史）。若收到 `idempotency.outcome_unknown` 或结果可能已过期，务必先[对账确认状态](packages/webbit/README.mbt.md#recovering-a-keyed-write)再决定是否重试。

当 `replay=Required` 的处理器被中断时，其租约占位会保留直至确认最终结果；默认的 `Optional` 策略在普通取消时会尝试释放占位。若处理器可能在出错或取消前就已经提交了外部副作用，必须在同一事务中落盘持久化业务回执，详见 [SQLite ledger 示例](examples/ledger/README.md)。

### 从错误中自动恢复

如果目标标题已被其他 Issue 占用，Agent 可以调用 `issues_list` 检查现有标题并更换新标题。HTTP 错误响应与 MCP 工具结果中的 `_meta.webbit_fault` 携带完全一致的恢复字段：

```json
{
  "status": 409,
  "code": "title_taken",
  "pointer": "/title",
  "retryable": false,
  "hint": "Choose another title or inspect existing titles via issues_list.",
  "suggested_ops": ["issues_list"]
}
```

## 体验带幂等键的写操作

核心文档中的 [stock 示例](packages/webbit/README.mbt.md#try-a-keyed-write) 演示了一次完整的幂等扣减：初始库存 5 件，先后通过 HTTP、MCP HTTP 与 MCP STDIO 扣减 2 件，三条链路均返回剩余 3 件，且实际写计数始终为 `1`。

- 在 `@wb.record` 中按构造函数参数顺序声明字段，每个字段经校验后按序传参；如需具名字段句柄，可使用 `@wb.object`。
- 扣减操作采用 `replay=Required`，已鉴权但缺键的请求会在执行业务前被直接拦截；Issues 示例使用默认的 `replay=Optional`，不带键的写入彼此独立执行。详见 [Choosing a write contract](packages/webbit/README.mbt.md#choosing-a-write-contract)（解释了它与 `idempotent=true` 的区别）。

<details>
<summary>在本地仓库离线解压候选包体验 stock 示例</summary>

在已克隆本仓库的目录下，可使用 Python 3 和 `unzip` 将自包含的 stock 示例与本地候选归档解压到临时工作区运行：

```sh
moon check --target native
python3 scripts/verify_packages.py
demo=$(mktemp -d)
unzip -q _build/candidates/z23cc-webbit-0.6.0.zip -d "$demo/webbit"
unzip -q _build/stock-example.zip -d "$demo"
(cd "$demo" && moon test --target native stock/server)
echo "$demo/stock"
```

修改 `stock/stock_api_spec/take.mbt` 可调整契约，修改 `stock/server/app.mbt` 可调整处理逻辑。

</details>

### 跨进程重启保留写回执

如需直接基于公网 Mooncakes `0.6.0`、带 NUL 安全原子 SQLite `IdempotencyStore`、重放前资源级 ACL 撤权、`RuntimeObserver`、`serve_graceful` 与 `SIGKILL`/`SIGTERM` 验收的项目模板，请直接使用 **[`z23cc/webbit-starter`](https://github.com/z23cc/webbit-starter)**。

本仓库内也内置了 [SQLite ledger 示例](examples/ledger)，将库存扣减与幂等回执放在同一数据库事务中提交。安装 SQLite 开发库并通过 `python3 scripts/verify_packages.py` 构建本地候选归档后，运行 `sh examples/ledger/check.sh` 即可验证：两个 HTTP 进程并发争抢同一笔扣减，随后新启动的 MCP STDIO 进程直接从磁盘重放原始扣减结果。

## 运行 Issues 示例应用

### 零端口跨传输回放测试

在仓库根目录运行下面这条[进程内 `TestHarness` 测试](examples/issues/server/issues_testkit_wbtest.mbt)，无需监听端口即可验证 HTTP 创建、MCP HTTP 与 MCP STDIO 跨传输重试且仅写入一次：

```sh
moon test --target native examples/issues/server/issues_testkit_wbtest.mbt
```

### HTTP 与浏览器工作台

```sh
moon build --target js
moon run --target native examples/issues/cmd/main -- \
  --http --addr 127.0.0.1:0 \
  --web-asset _build/js/debug/build/z23cc/issues_example/cmd/web/web.js
```

端口 `0` 由操作系统自动分配空闲端口。打开终端打印的 URL，点击 **Demo Editor** 登录，按 `closed` 过滤并选中 **ISS-2**，重命名后刷新页面：选中状态与筛选条件都会保留，且版本号只递增一次。即使浏览器禁用 JavaScript，所有表单依然可用。

同一个服务端还同时提供 `/llms.txt`、OpenAPI 3.1（`/openapi.json`）、Streamable HTTP MCP（`/mcp`）以及导出进度的 SSE 流。服务发现输出会根据当前调用者的权限与挂载配置动态裁剪：启用认证器后，匿名访问仅引导登录，不会泄露受限操作。

<details>
<summary>验证浏览器表单与实验性 WebMCP</summary>

- 登录前页面不展示私有 Issue；登录后发起新搜索会清空选中状态（即使只匹配到一条结果）。
- 禁用 JavaScript 时提交过短标题会看到内联校验错误（`422`）；合法创建会返回重定向（`303`）。敏感字段 `audit_token` 密码框在报错回填时保持为空，并从 WebMCP 中排除。
- 在支持 WebMCP 的浏览器中，先以 `status=closed` 调用 `issues_list`，再以 `{"id":"ISS-2"}` 调用 `issues_select`，提交 `issues_rename` 后可用 `issues_ui_summary` 比对页面中的 `visible_ids`、`selected_id` 与 `selected_revision`；重新搜索后旧的重命名表单会自动消失。

</details>

### MCP over STDIO

如需对接本地 MCP 客户端，在仓库根目录构建并启动编译产物（每个进程拥有独立内存数据，stdin/stdout 传输 JSON-RPC，诊断日志输出到 stderr）：

```sh
moon build --target native
_build/native/debug/build/z23cc/issues_example/cmd/main/main.exe \
  --stdio --subject local-agent --scopes issues:read,issues:write
```

默认配置下 `tools/list` 会在一次往返中返回全部 7 个工具。附加 `--progressive-threshold 0` 即可体验渐进式发现：先调用 `webbit_list_toolsets`，再向 `webbit_describe_op` 传入 `{"toolset":"issues","detail":"call"}` 仅获取该分组的入参与重放规则；大型分组可先用 [`summary` 筛选](packages/webbit/README.mbt.md#progressive-mcp-discovery)。

## 接入客户端

**MoonBit 客户端**可以直接复用服务端的 `OpSpec`。[op_binding](https://github.com/z23cc/op_binding) 管理表单草稿、版本冲突和幂等重试，并可将字段绑定到 [NativeBit](https://github.com/z23cc/nativebit) Signal 控件。[macOS Issues 示例](https://github.com/z23cc/op_binding/tree/main/examples/macos_issues) 会启动本仓库的 Issues 服务。

**TypeScript 客户端**可以从应用注册的操作导出 Contract IR。它保留仅通过 MCP 暴露的操作、完整输入结构、`writeOnly` 字段、版本指针和用于核对写入结果的查询。安装 MoonBit 和 Bun 后，在本仓库根目录生成 TaskDesk 的类型和操作描述符。

```sh
mkdir -p _build/client
moon run --target native examples/issues/cmd/contract_ir -- taskdesk > _build/client/taskdesk.ir.json
bun run tools/webbit-tsgen/cli.ts _build/client/taskdesk.ir.json -o _build/client/taskdesk.ts
```

把 `taskdesk` 换成 `issues` 即可导出 Issues 契约。生成文件提供 `Input<N>`、`Output<N>` 和 `FaultCode<N>` 等类型，网络请求由客户端发送。详见 [webbit-tsgen](tools/webbit-tsgen/README.md) 和 [NativeBit TSX 接入指南](https://github.com/z23cc/nativebit/tree/main/tools/nb-tsx)。

## 模块一览

| 模块 | 版本 | 支持目标 | 定位 |
| --- | --- | --- | --- |
| [`z23cc/webbit`](packages/webbit/README.mbt.md) | `0.6.0` | `native`、`js`、`wasm-gc` | 零第三方依赖、零 `extern "js"` 核心（`@wb` 门面导出 schema、spec、policy、HTTP、MCP、HTML；独立 [`testkit`](packages/webbit/testkit)）。 |
| [`z23cc/webbit_native`](packages/webbit-native/README.mbt.md) | `0.6.0` | `native` | 基于 `moonbitlang/async` 的 HTTP/1.1 与 MCP STDIO 运行时，提供 [`RuntimeObserver`](packages/webbit-native/README.mbt.md#runtime-observability)、[启动检查](packages/webbit-native/README.mbt.md#startup-checks)、[超时与 `serve_graceful`](packages/webbit-native/README.mbt.md#http-time-limits-and-shutdown) 及 [stock 监听示例](packages/webbit-native/README.mbt.md#serve-the-keyed-stock-example)。 |
| [`z23cc/webbit_browser`](packages/webbit-browser/README.mbt.md) | `0.1.3` | `js`（核心逻辑三目标可移植） | 独立演进的实验性 `0.x` W3C WebMCP 与渐进增强浏览器桥接模块，与核心 API 冻结解耦。 |

[Issues 示例](examples/issues) 作为仓库内顶层独立模块（`z23cc/issues_example`）维护，不会随 `webbit_native` 归档发布。使用 registry 依赖构建应用时，请勿在工作区中混入本地未发布的副本。

## 0.6.x 兼容性说明

请保持 `z23cc/webbit` 与 `z23cc/webbit_native` 版本一致。在 `0.6.x` 系列内，补丁版本保持已文档化的操作与宿主 API 兼容（涵盖 `TestHarness`、HTTP/MCP 绑定、`RuntimeObserver`、`serve_graceful`、自定义幂等存储、公开 trait 实现以及对 `BeginReplay` 的穷尽匹配）。破坏性变更会放在新的次版本中并提供迁移指南。`z23cc/webbit_browser` 为独立实验性 `0.x` 模块。

从 `0.5.x` 升级至 `0.6.0` 源码兼容，唯一例外是只读的 `OpMeta` 与 `OpSpec` 各新增了一个字段，不带 `..` 的穷尽式模式匹配需要跟着改。用 `Policy::public_with` 或 `bind(..., authorize=...)` 绑定的 `Public` 操作，现在会在标准故障目录里发布 `auth.unauthorized` 与 `auth.forbidden`——这两条路径都仍然可以拒绝调用方；只用 `Policy::public_unit()` 的操作则一条都不发布。本版新增了纯三目标的 `Contract IR` 导出（`render_contract_ir`、`contract_ir_version`），完整保留包括仅 MCP 绑定在内的全部已注册操作，并为 `OpSpec::new` 增加了可选的 `revision_pointer`；`App::verify` 会以 `verify.invalid_revision_pointer` 校验该指针，拒绝穿过或指向 `writeOnly` 字段的指针，以及含裸 `~` 的指针。详见 [0.5 迁移至 0.6 指南](packages/webbit/README.mbt.md#migrating-from-05-to-06) 与 [0.4 迁移至 0.5 指南](packages/webbit/README.mbt.md#migrating-from-04-to-05)。

[API 基线](scripts/fixtures/api/README.md) 按目标与包记录了所有打包公开声明的校验和（`0.6.sha256`，同时保留 `0.1`–`0.5` 历史基线）；`z23cc/webbit_browser` 通过独立 `.mbti` 快照校验。升级生产应用时，请务必留意[已保留幂等键的兼容规则](packages/webbit/README.mbt.md#upgrading-an-operation-with-retained-keys)（[ledger 校验](examples/ledger/README.md#build-and-verify) 会用候选版本回放旧版回执，若历史回执无法解码将返回 `internal.output_contract` 且不修改原记录）。

## 验证本地构建

在仓库根目录使用 CI 工具链（`moonc v1.0.0-rc2+ca74ebe6d`）、Python 3、Node.js 和 Bun（CI 使用 1.4.5）运行以下检查。

```sh
moon build --target native
moon build --target js
python3 scripts/verify_subprocess.py
node scripts/verify_workbench.mjs _build/js/debug/build/z23cc/issues_example/cmd/web/web.js
python3 scripts/verify_packages.py
python3 -B scripts/verify_listener.py
sh examples/ledger/check.sh
bun run tools/webbit-tsgen/verify.ts
```

这些检查覆盖 HTTP 与 STDIO 子进程、模拟 WebMCP 宿主、本地归档及公开接口、SQLite 历史回执回放和 TypeScript 契约生成。请先运行 `verify_packages.py` 生成本地归档，监听器和账本测试都会使用这些归档。整个过程不会发布任何包。

完整的三目标校验流程见 [AGENTS.md](AGENTS.md)，开源许可协议见 [LICENSE](LICENSE)（Apache-2.0）。
