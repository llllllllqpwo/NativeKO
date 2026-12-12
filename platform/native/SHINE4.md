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

> **2026-12-12 状态变更：页间 STR 与超时挂起已默认关闭。**
> 阅读中出现过页面卡死（翻页不回、触摸无反应，按电源键或插拔充电器后
> 才补执行翻页）。`suspend.log` 显示 `mem` 入睡频繁失败后回退 `freeze`，
> 而 `freeze` 没有触摸唤醒源：118 次 `request mem` 里 24 次走到
> `mem failed, trying freeze`，其中一次 freeze 醒来用了 140 秒。
> 因此 `canStandby = no`、`standby()` 与 RTC 后备闹钟删除，并一次性把
> `auto_standby_timeout_seconds` / `auto_suspend_timeout_seconds` 写成 0。
> 手动挂起（电源键 / 菜单）不受影响。下文第 3 节描述的是关闭前的实现，
> 保留作为重新启用时的设计依据。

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
| 触发 | 按电源键，或空闲到 Autosuspend 超时 | 停手约 4 s |
| 状态 | `echo mem > /sys/power/state` | 同左，但**触摸控制器保持工作** |
| 屏保 | 有（内置封面屏保） | 无（画面保持，醒来还在原页） |
| 前光 | 熄灭（`PowerD:beforeSuspend`） | 保持点亮 |
| 触摸能否唤醒 | **不能**（硬约束：`a503` 深度睡眠 + rebind） | 能（依靠内核 `fts_ts` 的 gpio 唤醒） |
| 唤醒后 | 走完整 `_resumeUI` | 直接回到阅读，补一次整屏重绘 |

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

2. **超时从菜单来，不写死**：`auto_standby_timeout_seconds`（4 s，页间）
   与 `auto_suspend_timeout_seconds`（5 min，走开）都直接读
   `settings.reader.lua`，即「设置 → 设备 → Autostandby / Autosuspend」。

3. **RTC 后备闹钟**：页间 STR 只能被输入结束，而 AutoSuspend 会按睡眠时长
   平移自己的定时器，走开时“5 分钟”永远到不了。所以 `standby` 入睡前按剩余
   时间武装 `rtc0/wakealarm`，醒来用 `os.time() >= alarm_at` 判定是闹钟叫的
   还是手指叫的；闹钟叫的则升级成带屏保的真挂起。已实机验证：闹钟确实能把
   SoC 从 STR 叫醒（日志 `standby backstop fired, escalating to suspend`）。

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

9. **诊断开关**：`/sdcard/koreader26/diag` 存在时才写详细日志（`idle check`、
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
  第一次点击可能只唤醒而不翻页，或连翻两页。缓解手段是入睡前 `usleep(90 ms)`
  稳定、唤醒后 `setDirty("all","ui") + forceRePaint()`、以及 0.30 s 的
  唤醒护栏（只保留第一个唤醒点击，丢掉紧随其后的重复）。日志里
  `post-standby waking tap kept` / `duplicate tap dropped` 长期为 0，说明
  这道护栏很少真正触发。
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
| `frontend/device/native/device.lua` | 双模 STR：`standby`、`_idleSuspendLimit`、RTC 后备、`setEventHandlers`、`supportsScreensaver`、LED |
| `frontend/device/native/powerd.lua` | `beforeSuspend` / `afterResume` 的前光降档与恢复 |
| `frontend/device/native/suspend/android_wakeup_count.lua` | `touch_wake` 双模、Wi-Fi 守卫、锁回收、日志滚动、diag |
| `platform/native/core/session.sh` | cgroup 迁移、`oom_score_adj`、`--no-stop`、`EXT_FONT_DIR`、`NATIVE_BIN` |
| `platform/native/core/start-session.sh` | `--no-stop` 透传、`pwd` 兜底 |
| `platform/native/drivers/pm/android_wakeup_count.sh` | 框架停与不停两种模式下的锁/RTC 处理 |
| `platform/native/drivers/wifi/wpa_supplicant_android.sh` | iface 重命名、`wifi_power_node`、`wifi_suspend` |
| `platform/native/tools/profilegen.py` | 新增 `wifi_power_node` / `wifi_scan_node` / `iface_renames` / `native_bin` 字段 |
| `platform/native-harness/run-native.sh` | `KO_NATIVE_NO_STOP` |
| `platform/android/nativeko/build.sh` | 包名/标签/产物/资产版本/启动器名/overlay/预置 tar 参数化 |
| `platform/android/nativeko/src/com/nativeko/MainActivity.java` | `ASSET_VERSION`、`sync`、并行包的启动器名兜底 |
| `platform/android/nativeko26/` | 并行包的构建脚本与 KO 树补丁 |
