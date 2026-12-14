# Tolino Shine 4（E60P74）移植记录

本文件记录第四台参考实现：德国 Tolino 的 Shine 4（型号 E60P74），一台已经
root 的 Android 8.1 电子墨水阅读器。目标只有一个：**把亮屏阅读的耗电从
12 %/h 压到 4 %/h 量级**，且不牺牲翻页手感、不破坏电源键睡眠。

> 前提：设备已 root（Magisk），可以用 `su` 改写 `/sys/power/state`。本移植
> 不修改系统分区，全部逻辑在 KOReader 侧和 `platform/native/` 脚本里。

## 设备

| 项 | 值 |
| --- | --- |
| 型号 | Tolino Shine 4，`E60P74`（设备树 `sun8iw15p1-E60P74-A0.dts`） |
| SoC | Allwinner sun8iw15 / B300，Linux 4.9 下游内核 |
| 系统 | Android 8.1，已 root（Magisk），无 Google 服务 |
| 屏幕 | 1072×1448 竖向电子墨水，EBC 直显（sunxi `disp`/`eink` 复合） |
| 前光 | `aw99703-bl_FL1` / `FL2`，亮度 0..2047，单色温双通道 |
| 触摸 | FocalTech FT 系列（`fts_ts`，i2c `0-0038`） |
| 电源灯 | `/sys/class/leds/on_led`，设备树带 `retain-state-suspended` |
| 看门狗 | `/sys/class/watchdog/watchdog0`，`timeout=16`、`nowayout=1` |
| 电池 | `charge_full = 1167000 µAh`（约 1167 mAh） |
| 内存 | 869 MB 可用，1 GB 物理 |
| KOReader | v2026.07.1，包名 `com.nativeko26`（与旧包可并行安装） |

> **2026-12-12 最终状态：页间 STR 保留（3.6 s）、走开 15 分钟进真挂起、
> 页间路径永不回退 `freeze`。**
>
> 早期“读着读着卡死”（翻页不回、点屏无反应，按电源键或插拔充电器才补执行
> 翻页）的根因不是 STR 本身，而是面板 XON 时序：vendor 库在每次刷新后
> 3.15 s 才把 XON 拉低（dmesg `daymode XON OFF after 3150000 us` →
> `_hrtint_xon_off() : XON=0`），而墨水屏 PMIC `jd9930`（i2c `1-0018`）在
> XON 仍高时直接拒绝挂起（`waiting for XON off timing ,please retry suspend
> later !!!`），一次被拒要付约 1 s 的 dpm 往返。旧代码随后回退 `freeze`，
> 而 `freeze`（suspend-to-idle）既不切电源域、也没有触摸唤醒路径，于是画面
> 停住、点屏无效，只能靠电源键或插拔充电器把它拽出来。
>
> 现在的处理：入睡前按“距最后一次面板刷新”的时间补足到 3.5 s
> （`panel_settle_time()`，上限 2.5 s，下限 90 ms），仍失败则 300 ms × 3
> 重试，**页间路径绝不回退 `freeze`**——被拒就当这次不睡。实机口径：
> 连续阅读的 5 次小睡 `request mem` → `resumed state=mem` 全部一次成功，
> `refused` 为 0。
>
> **2026-12-14 补：一次点屏跳 2–3 页的根因与修法。**
> 唤醒后“只保留一下点击、其余丢掉”的守卫，窗口写成了
> `time.now() + 0.30`；但 `time.now()` 是 fts（`FTS_PRECISION = 1e6`），
> 实际窗口只有 0.3 微秒，等于不存在（同批的 2 s 日志窗、5 s 探针窗同样
> 失效，所以那三条守卫日志和探针一直是 0 次）。
> 于是 `panel_settle_time()` 那 3.5 s `usleep` 期间堆进 evdev 队列的点击，
> 醒来后被逐个当真，一次点屏就翻好几页——这正是“快要入睡时点屏”才复现
> 的原因。修法两条：窗口一律用 `time.s()` 构造（0.30 s）；tap 计数改为
> **上升沿**（无接触→有接触）而非按帧，否则一次点击里的第二个 move 帧就
> 会被当成第二次 tap，把整个手势吞掉（表现为唤醒后第一次点屏完全无效）。
> 实测：每次唤醒恰好一条 `post-standby waking tap kept`，无重复丢弃、
> 无 `refused`。

## 结论先行

| 场景 | 电流 | 折算 |
| --- | --- | --- |
| 清醒静止（原生会话，无翻页） | 143 mA | 12.3 %/h |
| STR 睡眠（`mem`） | 14.3 mA | 1.2 %/h |
| **页间 AUTOSTANDBY 生效后的纯阅读** | **44.6 mA（推算）** | **约 3.8 %/h** |

页间 AUTOSTANDBY 的实测口径：连续纯阅读 55.4 分钟，62 个 STR 周期，全部
`resumed state=mem`、0 次失败；其中睡眠 42.4 分钟、清醒 11.8 分钟，占空比
76.4 %，平均每一页 11.4 s 清醒、约 41 s 睡眠，频率 67 次/小时。44.6 mA 是
按占空比和上面两行实测电流推算的，**不是拔线电流表读数**（见“已知限制”）。

同时被否决的路线：`DISP_BLANK`（只关显示子系统、不进 STR）实测 167 mA，
比清醒还高。根因是 DE 300 MHz 时钟被 EINK 的写回格式转换器独立持有
（`drivers/video/sunxi/disp2/disp/de/disp_format_convert.c:81`
`disp_de_clk_enable`，`SUPPORT_WB` 打开且 edma 被 `__eink_clk_enable` 永久
使能），用户态没有可关的 sysfs 节点。所以 sunxi 上“省电”这件事实质上只能
是整机 STR。

## 两种睡眠

移植后设备有两种互相独立的入睡方式，按用途区分：

| | 电源键 / 走开 | 页间（阅读中） |
| --- | --- | --- |
| 触发 | 按电源键，或 **15 分钟无任何触摸**（`Device:standby` 里按墙钟判定） | 停手约 3.6 s |
| 状态 | `echo mem > /sys/power/state` | 同左，但**触摸控制器保持工作** |
| 屏保 | 有（内置封面屏保） | 无（画面保持，醒来还在原页） |
| 前光 | 熄灭（`PowerD:beforeSuspend`） | 保持点亮 |
| 触摸能否唤醒 | **不能**（硬约束：`a503` 深度睡眠 + rebind） | 能（依靠内核 `fts_ts` 的 gpio 唤醒） |
| 唤醒后 | 走完整 `_resumeUI` + 一次整屏刷新 | 直接回到阅读，**不额外重绘**（见“已知限制”） |

电源键路径沿用上游 NativeKO 的“真挂起”：入睡前向触摸控制器写 `a503` 让它
深度睡眠，醒来再 `unbind` → GPIO38 复位脉冲 → `bind`（`M.resume`），并重开
evdev fd。页间路径（`touch_wake=true`）**跳过**这两步——控制器从未被深度
睡眠，内核自己的 `resume_early` 已经把触控恢复好，再复位反而会丢掉唤醒的那
半个 down 事件，表现为“第一次点击没反应”。

## 关键实现点

1. **`Device:standby()`（`frontend/device/native/device.lua`）**
   只在 `_power_state == "awake"`、窗口栈恰好一层、且该层是 `ReaderView`
   （有 `.document`）时入睡。菜单、对话框、文件管理器里一律跳过并回 0，
   让 AutoSuspend 几秒后再判断——这也是为什么停在菜单页时 `suspend.log`
   会长时间没有新记录，属预期行为。

2. **超时从菜单来，不写死**：`auto_standby_timeout_seconds`（3.6 s，页间）
   与 `auto_suspend_timeout_seconds`（15 min = 900 s，走开）都直接读
   `settings.reader.lua`，即「设置 → 设备 → Autostandby / Autosuspend」；
   把它设成 0 就关掉对应那一种。

3. **走开判定放在 `standby` 里，不用 AutoSuspend 的定时器**：那个定时器走
   单调钟（`time.now()`），而 3.6 s 小睡期间单调钟不走，所以“15 分钟”永远
   到不了。改为每次准备入睡前用墙钟 `os.time() - _last_input_at` 判断，
   到点就 `nextTick(onPowerEvent, "Suspend")` 交给电源键那条完整路径。
   走开路径的 mem 若三次都失败并回退 `freeze`，因为此时触摸已经 `a503`
   深睡、本来就要电源键唤醒，所以仍可接受。

4. **入睡前等 XON 窗口**：`panel_settle_time()` 钩住 `UIManager._repaint`
   记录最后一帧时间（钩子在 `Device:setEventHandlers` 里就装上，否则会话
   第一次小睡没有时间戳、只补 90 ms，必然被 PMIC 拒一次），写
   `/sys/power/state` 前补足到 3.5 s。fts 时间是定点数，3.15 s 用
   `time.s(3) + time.ms(500)` 拼，不要直接传 3.15。

4. **`UIManager:suspend()` 必须自己接**（`Device:setEventHandlers` 覆写）：
   通用实现的 `Suspend` 事件只调 `powerd:beforeSuspend()`（调暗前光），从不
   调驱动；不覆写的话 AutoSuspend 的定时挂起“看起来跑了、其实没睡”。

5. **单位陷阱**：`ui/time.lua` 的 `time.now()` 是 fts 时间戳（每秒 1e6 刻度），
   拿它跟“秒”相减会永远溢出。本移植的闲置计时、触摸打点、唤醒重置三处
   统一用 `os.time()`（整秒）。

6. **屏保菜单**：`readermenu.lua` 与 `filemanagermenu.lua` 都用
   `Device:supportsScreensaver()` 做门控，通用设备返回 `false`、Kindle 返回
   `true`。本移植在 `native/device.lua` 里返回 `true`，菜单里的“屏保”才
   出现（不是 Android 版与 Kindle 版的固件差异）。当前配置
   `screensaver_type = "cover"`、`screensaver_show_message = false`。

7. **电源灯常灭**：`on_led` 带 `retain-state-suspended`，睡眠期间内核不会
   覆盖它，启动时写一次 `0` 即可永久熄灭。

8. **Wi-Fi 拆除只在真的连着时做**：每次入睡都跑一遍
   `session.sh … wifi-suspend` 会带上一个无条件的 `sleep 1`，在每秒翻一页
   的节奏下等于白白多花 1 s 清醒时间。改为先读
   `/sys/class/net/<iface>/operstate`，只有非 `down` 才拆。`wifi_keep_on_suspend`
   为 `false` 的 profile 下这是净收益。

9. **WLAN 的 SDIO 主机要解绑**：本机 mmc 编号与控制器不对应——`mmc0`→`sdc0`
   (eMMC)、`mmc1`→`sdc2`（空 SD 槽）、`mmc2`→**`sdc1`（WLAN 的 SDIO 主机）**。
   不开 Wi-Fi 时卡已断电（`rf-ctrl/power_state=0`），但 `sdc1` 仍留在 PM 列表
   里，每次唤醒都要枚举一张不通电的卡：`resume of devices complete after
   1058.507 msecs`，其中 806 ms 全花在 mmc2 的 `error -110 during resume`。
   把主机解绑（`echo sdc1 > /sys/bus/platform/drivers/sunxi-mmc/unbind`）后
   唤醒降到 **24.5 / 20.3 ms**。解绑由 `wifi_unload()` 末尾做，`wifi_load()`
   开头按“控制器存在但没被驱动接管”重新 bind，所以手动解绑不会让 Wi-Fi
   起不来；`wifi_host_unbind()` 有护栏：`moal` 还在就拒绝拆（拆了会
   `Fail to read mp_regs` 楔死）。

   顺带把 `moal` 长期 `refcnt=1`、`rmmod` 报 `Try again` 的老问题解决了：
   持有引用的是 SDIO 函数驱动（本机叫 `wlan_sdio`，不是脚本里原本硬编码的
   `bcmsdh_sdmmc`），从每张卡的 `uevent` 读 `DRIVER=` 通用解绑后 refcnt 归 0。

10. **诊断开关**：`/sdcard/koreader26/diag` 存在时才写详细日志（`idle check`、
   `standby skipped`、锁释放、wakeup_sources 转储等），每 60 秒复查一次，
   可热开关。无条件写的只有每个周期两行（`request mem` / `resumed state=mem`）
   和失败/报错，且 `suspend.log` 有 256 KiB 滚动上限。

## 会话与打包

- 会话启动（固定）：

  ```sh
  export KO_HOME=/data/data/com.nativeko26/files/ko
  export KO_NATIVE_PROFILE_ID=shine4-26
  sh /data/data/com.nativeko26/files/native/start-session.sh shine4-26
  ```

  停会话：`kill -15 $(pidof koreader-native26)`，兜底 `-9`。

- `KO_NATIVE_NO_STOP=1`（`session.sh --no-stop`）时不停 Android 框架：
  cgroup 迁移、`oom_score_adj=-1000`、不拆 Wi-Fi、不回收框架的
  `PowerManagerService.*` / `KeyEvents` 唤醒锁。Shine 4 上两种模式都能跑，
  `--no-stop` 用于保留系统的 Wi-Fi/蓝牙栈。

- APK：`platform/android/nativeko26/build26.sh`，复用
  `platform/android/nativeko/build.sh` 的全部参数化能力（`PKG` / `APP_LABEL` /
  `APK_OUT` / `ASSET_VERSION` / `NATIVE_BIN_NAME` / `OVERLAY` / `STAGE_TARBALL`），
  产物 `NativeKO26.apk`，包名 `com.nativeko26`，启动器名
  `koreader-native26`（`profile.paths.native_bin`），保证 `pidof` 不会打到
  另一套安装。

## 已知限制

- **3.8 %/h 是推算值**。设备常插 USB（`current_now` 是充电值），没有做过
  拔线电流表实测；14.3 mA / 143 mA 两个基线是实测的。
- **窜页概率约 2 %**：点击恰好落在“已写入 mem 但还没真正断点”的窗口里时，
  第一次点击可能只唤醒而不翻页，或连翻两页。缓解手段是入睡前等足 XON 窗口
  （3.5 s）、以及 0.30 s 的唤醒护栏（只保留第一个唤醒点击，丢掉紧随其后的
  重复）。日志里 `post-standby waking tap kept` / `duplicate tap dropped`
  长期为 0，说明这道护栏很少真正触发。
- **唤醒后不再补重绘**。旧代码在每次唤醒后烧一次 8×8 占位刷新，理由是
  “EBC 会吞掉第一帧”；源码与 dmesg 都否定了这个前提：
  `eink_update_image()` 在 `suspend_state` 非 0 时走 `__wrn`（永远打印）
  并 `return 0`，而本 boot 的 dmesg 里 `eink is suspend` 命中 0 次。
- **按电源键后约 6–8 s 才真正入睡**：屏保的整屏刷新阻塞事件循环，之后的
  1 s 延迟定时才发 `mem`。这段窗口内再按一次电源键等于取消挂起（走
  `from_suspend=false` 的关屏保路径）。
- **前光在页间 STR 期间是亮的**（进入 STR 不调 `PowerD:beforeSuspend`）。
  这是刻意的：点屏即醒需要面板状态不变。走开升级为真挂起时才会熄灭。
- 看门狗 `timeout=16` 且 `nowayout=1`，profile 里 `suspend_wait_timeout=8`，
  改这两个值要成对评估，错了会在 16 s 后重启。
- **Wi-Fi 打开时上游插件会自己推迟 standby**（`_schedule_standby` 的
  “wifi on → delay”分支），这不是本移植引入的行为；阅读时建议关 Wi-Fi。

## 本分支新增/改动的文件

| 路径 | 说明 |
| --- | --- |
| `platform/native/profiles/shine4/` | profile（Android 框架在跑的模式） |
| `platform/native/profiles/shine4-26/` | profile（`com.nativeko26` 并行包，启动器名 `koreader-native26`） |
| `base/ffi/framebuffer_sunxi.lua`、`framebuffer_ion.lua` | sunxi `disp`/`ion` 直显绑定 |
| `base/ffi/sunxi_kobo_h.lua`、`ion_kobo_h.lua` | 上面两个 `ffi.cdef` 的头声明 |
| `frontend/device/native/ko_compat.lua` | 2024/2026 两套 KOReader 设备 API 的兼容垫片 |
| `frontend/device/native/device.lua` | 双模 STR：`standby`、走开判定、`panel_settle_time`、`setEventHandlers`、`supportsScreensaver`、LED |
| `frontend/device/native/powerd.lua` | `beforeSuspend` / `afterResume` 的前光降档与恢复 |
| `frontend/device/native/suspend/android_wakeup_count.lua` | `touch_wake` 双模、XON 等待与 3 次重试、页间不回退 `freeze`、Wi-Fi 守卫、锁回收、日志滚动、diag |
| `platform/native/core/session.sh` | cgroup 迁移、`oom_score_adj`、`--no-stop`、`EXT_FONT_DIR`、`NATIVE_BIN`、`wifi-down` 条件卸载 |
| `platform/native/core/start-session.sh` | `--no-stop` 透传、`pwd` 兜底 |
| `platform/native/drivers/pm/android_wakeup_count.sh` | 框架停与不停两种模式下的锁/RTC 处理 |
| `platform/native/drivers/wifi/wpa_supplicant_android.sh` | iface 重命名、`wifi_power_node`、SDIO 函数驱动解绑与重试 rmmod、主机控制器 bind/unbind、`wifi_suspend` |
| `platform/native/tools/profilegen.py` | 新增 `wifi_power_node` / `wifi_scan_node` / `iface_renames` / `native_bin` 字段 |
| `platform/native-harness/run-native.sh` | `KO_NATIVE_NO_STOP` |
| `platform/android/nativeko/build.sh` | 包名/标签/产物/资产版本/启动器名/overlay/预置 tar 参数化 |
| `platform/android/nativeko/src/com/nativeko/MainActivity.java` | `ASSET_VERSION`、`sync`、并行包的启动器名兜底 |
| `platform/android/nativeko26/` | 并行包的构建脚本与 KO 树补丁 |
