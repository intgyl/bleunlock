<div align="center">

# bleunlock
根据 BLE 设备信号强弱自动锁定 / 解锁 macOS

</div>

## 功能特性

- **常驻低抖动扫描**：单进程常驻 `CoreBluetooth` 扫描器，默认启用 **Active Mode**（连接后每 2 秒主动读取 RSSI）并在超时或断开时自动无缝回退持续被动扫描，同时过滤无效 RSSI（如 `127`）与多信道突发重复包。
- **抗误锁平滑滤波**：采用 5 点滑动中值滤波 + 滞回区间（默认解锁 `-60 dBm` / 锁屏 `-80 dBm`）+ 弱信号持续超时（10 秒）与无信号超时（60 秒），减少近距离信号波动导致的误锁。
- **三态边沿触发 + 离线闲置兜底**：
  - 仅在设备从“在场”变为“离开”时触发一次锁屏，避免离线手动解锁后被反复立即重锁；
  - 离线手动解锁后进入 `AWAY_MANUAL` 态：**短时间离线**时设备一回到近处即自动恢复 BLE 离座快锁；**长时间离线**时由 macOS 键鼠闲置时间（`HIDIdleTime`）兜底，用户离座无操作满阈值后仍会自动锁屏（默认尊重视频/会议防休眠断言）。
- **脚本零明文密码**：支持将登录密码加密存入 **macOS 钥匙串（Keychain）**，或开启 `wake_only` 仅亮屏模式（完全不存密码，配合 Touch ID / Apple Watch 使用）。
- **轻量静默运行**：单实例 PID 锁防多开，默认不落盘日志文件；需要排错时可前台运行查看实时状态。

## 工作状态流转

```mermaid
%%{init: {"flowchart": {"curve": "stepAfter"}}}%%
flowchart TD
    P["PRESENT (设备在场 / BLE主控)"] -- "中值RSSI < -80 满10s 或 无信号满60s (锁屏一次)" --> AL["AWAY_LOCKED (离线已锁屏)"]
    AL -- "设备靠近: rawRSSI >= -60 (清滤波窗并自动解锁)" --> P
    AL -- "用户手动解锁" --> AM["AWAY_MANUAL (离线手动使用态)"]
    AM -- "短时离线恢复: rawRSSI >= -60 连续2次确认" --> P
    AM -- "长时离线离座: HIDIdleTime >= 180s (自动锁屏)" --> AL
```

---

## 使用说明

### 1. 安装依赖

```bash
brew install cliclick
```

如需运行 `scan_ble_device.py` 扫描周边设备 UUID，还需安装 Python 依赖 `bleak`：

```bash
pip3 install bleak
```

### 2. 扫描获取 BLE 设备 UUID

```bash
python3 scan_ble_device.py
```

示例输出：

```text
正在搜索附近的 BLE 设备...
发现 35 个设备:

名称 (Name)                      | UUID (Address)                       | 信号 (RSSI)
-------------------------------------------------------------------------------------
Unknown                        | xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx | -67 dBm
Redmi Buds 4 Pro               | xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx | -61 dBm
Unknown                        | xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx | -54 dBm
ESP32                          | xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx | -63 dBm
```

找到目标设备对应的 UUID（建议将设备靠近电脑观察 RSSI 变化以确认）。

### 3. 修改配置参数

编辑 `bleunlock.sh` 顶部配置区（也支持通过同名 `BLEUNLOCK_*` 环境变量覆盖）：

```bash
UUID="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"  # 替换为你的目标 BLE 设备 UUID
```

常用可调参数说明：

| 参数 | 默认值 | 说明 |
| :--- | :---: | :--- |
| `UNLOCK_MODE` | `auto` | `auto`：从 macOS Keychain 读取密码自动解锁；`wake_only`：仅点亮屏幕，不存也不输密码 |
| `PASSIVE_ONLY` | `0` | `0`：默认主动读 RSSI + 自动回退被动扫描；`1`：强制纯被动扫描（蓝牙热点/外设受干扰时可开启） |
| `UNLOCK_RSSI` | `-60` | 触发解锁/回归的信号强度阈值（dBm） |
| `LOCK_RSSI` | `-80` | 触发离开计时的平滑信号阈值（dBm，建议与解锁阈值保持约 20 dB 滞回） |
| `UNLOCK_CONFIRM_COUNT` | `1` | 锁屏态自动解锁所需连续达到 `UNLOCK_RSSI` 的次数（常路过电脑怕误解锁可改为 `2`） |
| `REARM_CONFIRM_COUNT` | `2` | 离线手动解锁后，重新切回 BLE 离座锁屏所需的连续近场确认次数 |
| `PROXIMITY_TIMEOUT` | `10` | 平滑 RSSI 持续低于 `LOCK_RSSI` 触发锁屏的秒数 |
| `SIGNAL_TIMEOUT` | `60` | 持续收不到任何有效信号触发锁屏的秒数 |
| `MANUAL_IDLE_TIMEOUT` | `180` | 离线手动解锁后，键鼠无操作自动锁屏秒数（设 `0` 可关闭闲置兜底） |
| `RESPECT_DISPLAY_ASSERTION` | `1` | `1`：离线手动使用期间若检测到看视频/会议防休眠断言（`PreventUserIdleDisplaySleep`）则暂缓闲置锁屏 |
| `TYPING_GRACE_SEC` | `5` | 正在输入键鼠时的短时防抽风锁屏宽限秒数（设 `0` 严格按 BLE 触发） |

### 4. 配置解锁密码（脚本无明文）

- **方式一：使用 macOS 钥匙串（自动解锁，推荐）**

  ```bash
  chmod +x bleunlock.sh
  ./bleunlock.sh --set-password
  ```

  按终端提示输入 macOS 登录密码即可加密存入系统登录钥匙串（不经过命令历史与进程参数）。如需删除已存密码，运行 `./bleunlock.sh --delete-password`。

- **方式二：不存密码（仅亮屏唤醒）**

  将 `bleunlock.sh` 中的 `UNLOCK_MODE` 设为 `wake_only`（或启动时传入 `BLEUNLOCK_UNLOCK_MODE=wake_only`），走近电脑时仅自动唤醒屏幕，由 Touch ID 或 Apple Watch 解锁。

### 5. 设置系统权限

1. **辅助功能**：`系统设置` -> `隐私与安全性` -> `辅助功能`，添加运行本脚本所使用的终端应用（自动输入密码时必需）。
2. **蓝牙权限**：首次启动会请求蓝牙访问权限，选择允许。
3. **锁屏密码设置**：`系统设置` -> `锁定屏幕` -> 将“屏幕保护程序开始或显示器关闭后需要密码”设为**立即**（因锁屏通过启动 `ScreenSaverEngine` 实现）。

### 6. 运行与常用命令

```bash
./bleunlock.sh start          # 后台启动（直接执行 ./bleunlock.sh 等价）
./bleunlock.sh status         # 查看运行状态与 Keychain 配置状态
./bleunlock.sh stop           # 停止后台进程
./bleunlock.sh restart        # 重启后台进程
./bleunlock.sh --foreground   # 前台运行并实时输出日志（可配合 BLEUNLOCK_DEBUG=1 调试）
```

> 默认不保存日志文件。如需临时落盘排查，可指定环境变量启动：`BLEUNLOCK_LOG_FILE=/path/to/bleunlock.log ./bleunlock.sh start`。

---

## 注意事项

- 如果 `ble_scanner_tool` 无法在当前 macOS 版本或芯片架构上执行，可重新编译：
  ```bash
  ./build.sh
  ```
- 若目标设备使用周期性轮换的随机 BLE MAC 地址且未被 macOS 蓝牙栈解析为固定 UUID（例如部分未配对的 Android 设备），UUID 可能会随时间变化导致无法持续追踪。
- 如果开启默认主动连接模式时与其他蓝牙外设（如蓝牙热点、无线键鼠/耳机）出现干扰，可将 `PASSIVE_ONLY=1` 切换为纯被动扫描模式。
