# SpektraLab · 本机并行开发

在 macOS 上用 Python 3.9+ 和系统工具运行。一个主会话启动一次，所有工作目录共享返回的绝对路径。普通构建无需 PRD 或常驻服务。

## 独立使用

将 [swarm.py](swarm.py)、[swarm.resources.json](swarm.resources.json)、[swarm_dashboard.py](swarm_dashboard.py) 和 [swarm.html](swarm.html) 放在同一目录即可使用队列、看板与离线回放。调度器依赖 Python 标准库及 macOS 自带的 `sysctl`、`vm_stat` 和 `pmset`。这四个文件可在其他项目中直接运行，启动时把下方的 `RUNNER` 换成实际路径。若要运行本目录的单元测试，还需 `swarm_selftest.py` 和 `check_health.py`。只有 `final` 需要 SpektraLab 的集成目录和已构建的 Debug 应用。

同一 macOS 用户下的不同项目和会话共用一个重任务锁。只有接入 `run` 的命令参与排队。各会话的任务和资源记录分开保存，看板显示当前会话的任务以及跨会话的持锁者和等候者。请把 `.swarm-runs/` 加入使用项目的忽略列表，公开代码时排除原始记录和内嵌数据的回放页面。

## 启动

在仓库根目录执行。每次输入交付时间，格式为 `YYYY-MM-DDTHH:MM`，可附带时区偏移。默认使用本机时区，跨午夜写明次日日期。没有固定交付钟点。配置默认在交付前 40 分钟停止开发。

```bash
RUNNER="$PWD/app/SpektraLab/tools/gate/swarm.py"
read -r DELIVERY
if SESSION=$(python3 "$RUNNER" start --deliver-by "$DELIVERY" --slots 4); then
    export SPK_SWARM_SESSION="$SESSION"
    python3 "$RUNNER" status
    python3 "$RUNNER" dashboard
fi
```

上述命令采用动态登记。若有预先排好的任务，将 `PLAN` 设为下述任务 JSON 的绝对路径，在 `start` 参数中加入 `--plan "$PLAN"`。可选 `--profile FILE`、`--mode interactive`、`--output-dir DIR`。默认用 [swarm.resources.json](swarm.resources.json) 和启动目录下的 `.swarm-runs/`。长期记录放在独立于可回收 worktree 的目录。启动时复制配置并保存 SHA-256，修改配置在下轮生效。无法读取必要的主机信息时不派发重任务。

```json
{
  "tasks": [
    {"id":"A1", "lane":"A", "title":"图库接口", "agent":"library_scope"},
    {"id":"C1", "lane":"C", "title":"组合规则", "agent":"output_scope"},
    {"id":"A2", "lane":"A", "title":"批量组合", "agent":"library_scope", "after":["A1","C1"]}
  ]
}
```

任务 ID 唯一。启动时检查依赖缺失和环。依赖全部完成才能领取。主会话按实际可用席位安排 agent，调度器只管理主动登记的任务。每人同时一项，每线最多一名开发、一名审阅。审阅用 `--role review`，不能领构建锁。不要让子 agent 再派人。

## 执行

看板在前台运行。另开终端，将 `RUNNER` 设为脚本的绝对路径，用 `export SPK_SWARM_SESSION="..."` 传入启动时打印的会话 JSON 路径。独立项目可以先用 `python3 "$RUNNER" run --minutes 1 -- /usr/bin/true` 验证调度和退出状态。在对应 worktree 登记，记录中会显示路径。只有领取成功才开始工作。下方以调度器自测演示命令，实际使用时按任务选择对应检查。每轮更新进度，切换任务前上报完成或交接。不要把密钥、原片信息或用户数据写入备注。

```bash
python3 "$RUNNER" claim A A1 --agent library_scope --minutes 25
export SPK_SWARM_TASK=A1
python3 "$RUNNER" progress A1 "接口已接通，等待窄测试"
# 在目标 worktree 的 app/SpektraLab 下
if python3 "$RUNNER" run --minutes 5 -- python3 tools/gate.py selftest --only swarm_selftest; then
    python3 "$RUNNER" done A1 "交付范围、证据和待验项"
    unset SPK_SWARM_TASK
fi
```

- 在未设环境变量时可逐次传入 `--session FILE`（子命令之前）和 `run --task A1`。主会话执行集成命令前清除 `SPK_SWARM_TASK`。未指定任务的命令记在 coordinator 名下。
- `run --baseline --minutes 8 -- bash tools/build_engine_mac.sh` 用于首次冷构建，成功后才开放逐级扩容。只对已确认的纯 CPU 窄测试使用 `run --cpu-only`。不复用不同工作目录的二进制或通过记录。引擎脚本仍完整重建。每个 worktree 自用 DerivedData、测试输出和夹具副本。
- 受管环境自动接入 gate、引擎、run、snapshot、tour 和 stock_perf。直接调用 xcodebuild 必须用 `run -- xcodebuild …`，在外部 SDK 根目录用 `run -- bash build.sh test`。未接入的命令、旧 worktree 与其他用户进程不受约束。不要在受管命令中再调用 run 或派生后台任务。
- 每位 macOS 用户跨仓库共用 `/private/tmp/spektralab-swarm-<uid>/.spektralab-tests.lock`。按请求时间排队，内层步骤继承。锁覆盖整个受管命令，仅串行化，不跳过重复测试。长任务应传预计分钟数，默认 5 分钟，排队及拿锁后都复查。退出码 3 表示未完成。请仅运行能安全中止的构建和测试，勿包装部署、迁移或写图库操作。
- 夜间默认预留 2 核和 8 GiB，交互档预留 12 GiB。4 席含主会话时最多 3 名子 agent，7 席以上夜间最多 6 名。健康窗口每 60 秒增加一名。主机普通档编译最多 4，纯 CPU 测试最多 2，混合、GPU、GUI 单项运行。参照 JSON 中的预算核算，CPU 预留不绑定具体硬件核心。
- 每次准入、受管运行中以及 watch 期间采样。默认间隔 15 秒。系统已用 swap 达 12 GB 降载，15 GB 暂停。还检查换出增量、热状态、内存压力与磁盘。恢复需要两个健康窗口。降载影响下一次准入，已启动编译器不动态改线程。暂停和超时仅中止本轮受管进程组。系统 swap 可能在采样间隔内超限。不会退出其他应用、清缓存或调整 VPN。网络异常由主会话暂停派发。

## 选择检查

工作目录内按改动选最小检查。可一并运行的自测用 `gate.py selftest --only id1,id2` 合并排队。检查范围扩大前先看 `gate.py change --plan --changed <base>`。计划只列出范围，不产生通过记录。涉及多个组件的检查由一人在集成版本上运行。保留版本、实际参数、夹具、结果和未覆盖项。命令名相同也可能对应不同的语言、缩放比例或输入。不要只按名称去重。

## 截止与交接

主会话只纳入明确标为 done 的改动。按本轮需要在截止前生成工程、构建 Debug 或完成定向验证。调度器只登记状态，未完成改动保留在原工作目录。选取 Git 变更和管理子会话由主会话负责。

`watch` 可在独立终端等到截止并自动冻结，期间不占重任务锁。提前交接时先等本轮命令结束，完成登记或用 `defer A1 "剩余问题和位置"` 记下未完成项，再执行下列命令。

```bash
python3 "$RUNNER" freeze
python3 "$RUNNER" handoff > "$SPK_SWARM_SESSION.md"
python3 "$RUNNER" report > "$SPK_SWARM_SESSION.html"
```

冻结会顺延未完成任务并停止派发，仍在运行的开发命令可能被中止。冻结后的阶段名为 `final`，此时不会自动运行测试。本地提交和获批的本地主线合并可以使用已有的定向验证结果。

只有明确安排全量检查时，才由一人在集成工作树的 `app/SpektraLab` 目录执行 `python3 "$RUNNER" final`。这条命令会冻结任务并执行一次 `gate.py full --jobs 1`。需预先构建集成 Debug 应用。默认预留 40 分钟，达到交付时间仍未结束的检查记为未完成。正式发布时在开发会话之外执行获批的 `gate.py release`，它已包含 `full`。同一版本无需再单独执行一轮 `full`。计时检查安排在系统空闲时进行。

## 看板与记录

`dashboard` 只监听 `127.0.0.1`，默认端口 8765，冲突时传 `--port 0`。打开打印的地址。页面每两秒读取一次，显示主线、依赖、任务、agent、当前系统锁与等候者、资源采样和命令耗时。可点依赖跳到前置任务。Ctrl-C 结束看板。浏览器没有执行命令或覆盖任务的接口。

- 原始 `session-*.json` 原子更新，含任务、状态、进度历史、命令、资源趋势和最终结果。旁边的 JSONL 记录运行采样。只有原始文件用于继续调度。
- “下载 JSON”保存当前快照，包含当时观测的主机锁。直接打开 [swarm.html](swarm.html) 可选择原始 JSON 或下载的快照离线回看。也可用 report 输出包含 JSON 的独立 HTML。离线回看不重新探测机器。
- 存档包含工作路径、任务名、备注与主机参数。仅保存在本机。磁盘占用按启动卷空闲量变化估算，其他应用的写入也会计入。SDK 或构建目录位于其他磁盘时需另核容量。
