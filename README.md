# fwkit v0.0.1 —— 电视盒子固件处理工具

安卓电视盒子的固件清理 / 追加 / 解包 / 打包工具，带图形界面，本地运行，不联网、不需要授权。

问题反馈 Q群：**708144970**

## 安装

双击 `Setup.exe`，默认装到 `%LOCALAPPDATA%\Programs\fwkit`（不需要管理员权限），会自动创建
桌面快捷方式和开始菜单项。卸载在「设置 → 应用 → fwkit v0.0.1」或开始菜单里，卸载会同时清掉快捷方式和注册表项。

不想安装也可以：把 `Setup.exe` 用 7-Zip 右键解压出来，整个文件夹拷到哪都能跑。

## 界面怎么用

窗口从上到下三行：

1. **镜像路径**：把固件拖进窗口，或者点「选择镜像」。**拖进来就会自动解包**到同一目录的 `<镜像名>.dump`，解包目录那栏自动填好。这一栏是下拉框，会记住最近用过的 8 条路径。
2. **解包目录**：解包后的目录；打包时这栏要改成新的镜像文件名，例如 `D:\out\new.img`。
3. 按钮：

| 按钮 | 作用 |
| --- | --- |
| 选择镜像 | 挑一个固件镜像文件，并自动解包 |
| 解包镜像 | 按格式自动挑工具解到「解包目录」，空着会自动填 `<镜像名>.dump` |
| 选择目录 | 挑一个已解包的固件目录填进「镜像路径」 |
| 打包镜像 | 把改好的目录回封成镜像（命令行 `-Chip` 可选 rk / aw / aml / raw，不给就按目录特征推断） |
| 编辑文件规则 | 打开 `rules\文件规则.txt` |
| 编辑服务规则 | 打开 `rules\服务规则.txt` |
| 浏览固件 | 用资源管理器打开解包目录，直接看/替换文件 |
| APK管理 | 列出固件里所有 apk，可勾选删除（先备份到 `_backup`）或放入新 apk |
| 选择桌面APP | 从 `dev\desktop` 里挑一个桌面 APK 装进 `system\system\app`，可选自动清理其他桌面 |
| 修改固件 | 一次改 build.prop 的机型/品牌/安卓版本/SDK/密度/语言/时区等常用字段，写入前留 `.bak` |
| 编辑配置 | 打包方式（raw/rk/aw/aml）、打包后是否 testkey 签名、一键处理是否默认备份 |
| 编辑build.prop | 找到目录里所有 build.prop，选一个改，保存前自动留 `build.prop.bak` |
| 一键处理 | 弹出任务列表，勾选后按「清理后门 → 去除 PCDN → 规则处理 → 打包」串起来跑 |
| 更多选项▾ | 识别固件 / 规则预览 / 去除 PCDN / 清理后门 / 打开程序·规则·备份目录 / 检查更新 / 关于 |
| 日志清屏 | 清空日志区 |

日志按 `[时:分:秒]` 逐行打时间戳，标题行蓝色、删除项褐色、追加项绿色、报错红色。

## PCDN 检查与去除

固件里只要出现 `pcdn` 字样（文件或目录名），就算命中，不看大小写。

- **自动检查，不用点按钮**：拖进固件、点「解包镜像」时，先查原包（能列目录的格式直接比对条目名），解完再查一遍目录，两次结果都写进日志；打包前还会再撞一次，没清干净就中止、不产出镜像。命令行 `fwkit-cli.exe check <固件|目录>`、接口 `POST /check` 保留，给智能体调用。
- **去除 PCDN**：主界面不再单独放按钮，走「一键处理」勾「清理 PCDN 文件」，或「更多选项▾ → 去除 PCDN」。命中的条目（父目录也命中就只处理最外层）整块挪到 `_backup\<时间戳>\PCDN清理\`，同时把 `*.rc` 里引用 pcdn 的行前面加 `# [fwkit] ` 注释掉，避免开机卡在起不来的服务上。日志汇总「删除 N 项 / 失败 N 项 / 注释 rc 引用 N 处」。
- **打包拦截**：命中就中止、不产出镜像，日志列路径。确实是原厂自带、必须保留的，把路径片段写进 `rules\pcdn_allow.txt`（一行一个，`#` 注释）才放行。
- **内容基线**：解包时自动记一份文件清单（存在 `%LOCALAPPDATA%\fwkit\baseline`），打包时对比并打印「新增 / 改动 / 删除」数量与新增文件名，多出东西一眼能看见。

## 后门 / 伪装投放包清理

规则在 `rules\backdoor_rules.txt`：一行一个「路径尾巴」，不分大小写，按结尾匹配，所以写 `system/bin/hulk` 时 `system/bin/hulk` 和 `system/system/bin/hulk` 都算命中；支持 `*` 通配（默认带 `system/framework/oat/*/sm.art`）。

- **什么时候扫**：解包时会顺带扫一遍（日志里逐条列「后门：路径（字节数）」），打包前再扫一次，但只提醒不拦截——这类文件名有时是原厂自带的，删不删由你定。
- **怎么删**：「一键处理」第一项「清理后门 / 伪装投放包」，或「更多选项▾ → 清理后门」。删除前整棵搬到 `_backup\<时间戳>\后门清理\`，`*.rc` 里引用这些文件的 service 行自动加 `# [fwkit] ` 注释，免得开机被反复拉起。
- **命令行 / 接口**：`fwkit-cli.exe clean <已解包目录>`、`POST /clean`（`noBackup:true` 直接删不备份）。
- **遇到新样本**：直接在 `backdoor_rules.txt` 里加一行路径尾巴，下次就认得。

## 改固件的四种方式

1. **直接改文件**：点「浏览固件」打开解包目录，丢 apk 进 `app`、改 `etc` 里的配置，改完点「打包镜像」。
2. **APK管理**：列表里勾掉不要的（跑量、推广、预装），或「添加 APK」把本地 apk 放进 `system\system\app\<名字>\`。
3. **修改固件**：点「修改固件」，机型、品牌、设备代号、系统显示版本、安卓版本、SDK、屏幕密度、语言地区、时区、可调试一次填完，写入目录里所有 build.prop（只改你填了值的项），原文件留 `.bak`。
4. **规则批量改**：常用清理项写进 `rules\文件规则.txt`，服务写进 `服务规则.txt`，点「一键处理」。

## 打包与整包签名

「打包镜像」的输出名写 `.img` 就是分区镜像，写 `.zip` 就走整包：

1. 目录里的 `system`、`vendor`、`product`、`system_ext`、`odm` 逐个打成 img（也可以直接放现成的 `*.img`，那就沿用）；
2. 生成 `META-INF\com\google\android\updater-script`（想带原厂 update-binary，把原固件的 `META-INF` 放进 `<解包目录>\_ota`，会整体带过去）；
3. 压成 zip；
4. 自动做 testkey 整包签名：先备份成 `<输出名>.zip.bak`，再写 `META-INF\MANIFEST.MF`、`CERT.SF`、`CERT.RSA`（SHA-1），最后自校验，日志打「整包签名校验通过 (testkey)」。

签名证书是程序目录的 `testkey.pfx`（口令 `fwkit`，CN=fwkit testkey，RSA-2048，有效期到 2099）。换 key 直接覆盖同名文件即可；「编辑配置」里可以关掉签名。

## 一键处理

点「一键处理」会弹出任务列表，逐项勾：

- 清理后门 / 伪装投放包（读 `backdoor_rules.txt`）
- 清理 PCDN 文件（含 init 脚本里的引用）
- 清理文件（读 `文件规则.txt` 的 `[清理]`）
- 追加文件 / 补 `fs_config`、`file_contexts` 权限
- 清理 / 添加 service（读 `服务规则.txt`）
- 处理前备份原镜像（复制到 `_backup_image\时间戳\`）
- 处理完成后自动打包镜像（输出名可在弹窗里改，默认 `<镜像名>_repacked_<时间>.img`）

确定后按顺序执行：清理后门 → 去除 PCDN → 规则处理 → 打包，全程日志可见；删除的文件进 `<解包目录>\_backup\时间戳\`，镜像进 `_backup_image\`，都能原样拿回来。

## 规则文件

`rules\文件规则.txt`：

```
[清理]
/app/TVLauncher        # 按路径结尾匹配，system、vendor 都适配
bin/airship-agent      # 不写分区也行
hulk                   # 只写名字 = 所有目录里找同名项
/app/*_signed          # 支持通配符，* 只在单层目录内生效

[追加]
.\syncfiles\ARMv8=/system          # 来源=固件内路径，目录按 MD5 只复制有变化的
D:\my\build.prop=/system/build.prop
```

`rules\服务规则.txt`：

```
[清理]
audio                  # 删掉所有 rc 里的 service audio 块
                       # 没列出的 service，可执行文件不存在也会被删

[添加]
service mysvc /system/bin/sh /system/bin/myscript.sh
    class main
    user root
    oneshot
```

追加位置按顺序找第一个存在的 `init.rc`：`system/system` → `boot` → `system/etc/init/hw` →
`system/core/rootdir` → `system`；都没有就落到 `system/etc/init/blank_screen.rc`。
同名 service / 同条件 on 块会自动跳过。

## 安全设计

- 预览模式永远不改文件，只有「执行处理」才动手；
- 删除前整份备份到 `_backup\时间戳\`，目录结构原样保留，可直接拷回；
- 追加按 MD5 比对，没变的不重写；
- `_backup` 目录本身不会被规则扫到。

## 目录结构

```
fwkit\
├─ fwkit.exe            图形界面主程序
├─ fwkit-cli.exe        命令行版（可拖镜像/目录到图标上）
├─ fwkit.ps1            实际逻辑，可单独用 pwsh 跑
├─ rules\               规则文件
├─ bin\                 打包工具链（7z、simg2img、make_ext4fs、AFPTool、RKImageMaker、
│                       AmlImagePack、imgRePacker、erofs、lpunpack…）
├─ uninstall.exe        卸载程序
└─ README.md
```

图形界面版也支持命令行参数，可以直接自动化：

```powershell
fwkit.exe -Action info   -Image D:\box\system.img
fwkit.exe -Action unpack -Image D:\box\update.img -Out D:\box\unpack
fwkit.exe -Action rules  -Root  D:\box\unpack            # 预览
fwkit.exe -Action rules  -Root  D:\box\unpack -Apply     # 执行
fwkit.exe -Action pack   -Root  D:\box\unpack -Out D:\box\new.img
```

## 已验证 / 未验证

已实测：ext4 镜像识别 → 7z 解包 → 规则处理 → `make_ext4fs` 回包；sparse 镜像识别 →
`simg2img` 转 raw → 解包 → 回包；规则引擎的删除、备份、MD5 增量追加、`init.rc` service 增删、
`fs_config` / `file_contexts` 补写；安装与卸载流程。

未在真机固件上验证：瑞芯微 `AFPTool` / `RKImageMaker` 整包回封、全志 `imgRePacker` 整包回封、
晶晨 `AmlImagePack` 整包回封、晨星 MStar（只有 GUI 版工具）、super 分区回包。

第一次上手建议拿不怕刷坏的机器跑：识别 → 解包 → 规则预览 → 执行 → 打包，确认 `_backup` 里有东西再刷。

## 支持的固件格式

识别靠文件头特征，不看扩展名：

| 固件 | 特征 | 处理方式 |
| --- | --- | --- |
| ext4 分区镜像 | offset 1080 处有 `53 EF` | 7z 解包 / `make_ext4fs` 回包 |
| sparse 稀疏镜像 | `3A FF 26 ED`（两种字节序都认） | `simg2img` 转 raw 再解 / `img2simg` 回包 |
| erofs 镜像 | offset 1024 处 `E2 E1 F5 E0` | `extract.erofs` 解 / `mkfs.erofs` 回包 |
| super 动态分区 | 头部含 `lpmake` | `lpunpack` 拆分区 |
| 晶晨 Amlogic 烧录包 | `AML` 前缀，或头部带 `0x27B51956` 魔数（旧版分段包） | `AmlImagePack` 解 / 回包（驱动 `aml_sdc_burn.ini` 或 `image.cfg`） |
| 全志 Allwinner 线刷包 | `IMAGEWTY` | 7z 解 / `imgRePacker` 回包 |
| 瑞芯微 RKFW / RKAF | `RKFW` / `RKAF` 前缀 | `AFPTool` + `RKImageMaker` 解 / 回包 |
| 晨星 MStar | `MStar` / `MBOOT` 前缀 | 按内部镜像逐个处理 |
| OTA 升级包 | zip（PK 头） | 7z 解到目录，再按里面的镜像走 |

## 接口（给豆包等智能体用）

`fwkitd.exe` 是本地 HTTP 接口服务，只绑 `127.0.0.1`，默认端口 8765：

```powershell
fwkitd.exe                          # 默认 8765
fwkitd.exe --port 8766 --token 口令  # 换端口、加鉴权（请求头 X-Fwkit-Token）
```

端点：`/health`、`/openapi.json`、`/info`、`/unpack`、`/rules`、`/pack`、`/check`、`/purge`、`/clean`、`/onekey`、
`/fs/list|read|write|delete|import|move|mkdir|patch`、`/apk/list|add|delete`、`/prop/list|get|set|tweak`、
`/config/get|set`、`/desktop/list|set`、`/rules/files|get|set`、`/backup`、`/sign`、`/jobs`（长任务提交与轮询）、
`/update/check|apply`。完整参数和 curl 示例见 `docs\API.md`，机器可读描述见 `docs\openapi.json`。

界面上能做的，接口都能做：`/onekey` 是「一键处理」全流程（备份→清后门→去 PCDN→规则→打包），
`/prop/tweak` 对应「修改固件」，`/config/*` 对应「编辑配置」，`/desktop/*` 对应「选择桌面APP」，
`/rules/*` 对应规则文件编辑，`/backup`、`/sign` 对应备份与签名。智能体不必看界面就能走完全流程。

智能体能真的改包：`/fs/import` 把本机任意文件（apk、二进制、分区镜像）直接放进 dump，不经 base64；
`/fs/patch` 做文本查找替换；`/fs/move` 改名移动；`/fs/mkdir` 建目录；`/fs/delete` 删条目。全部限制在 dump 目录内，
默认先备份到 `_backup\时间戳\`，改完再 `/pack` 出镜像。

**界面里的入口**：「更多选项▾ → 本地接口（给智能体用）…」。里面能改端口、设令牌（可一键随机）、勾「打开 fwkit 时自动开启」，
点「开启接口」就起 `fwkitd.exe`，点「复制接入说明」拿到的是一段可以直接粘给智能体的话（含地址、令牌、常用接口与 PowerShell 示例）。
关掉主程序会把接口一起关掉。端口被别的程序（或上次没退干净的 fwkitd）占住时，会自动往后顺延 8766、8767…并写回配置，日志里显示实际端口，不会再出现「本地接口没开起来」。

给智能体的最小提示词：

```text
本机已运行 fwkit 的本地接口：http://127.0.0.1:8765/ ，请求头 X-Fwkit-Token: <令牌>
先 GET /openapi.json 读接口清单。常用：/info 识别、/unpack 解包、/check 查 PCDN 与后门、
/clean 清后门、/purge 去 PCDN、/rules 按规则处理、/pack 打包；
改包用 /fs/import 放文件、/fs/patch 文本替换、/fs/move 改名、/fs/mkdir 建目录、/fs/delete 删条目；
/onekey 一条命令走完全流程，/prop/tweak 改机型参数，/desktop/set 换桌面，/rules/set 改清理规则；
长任务用 /jobs 提交再轮询。
```

## 热更新

程序目录里两个文件决定更新行为：

- `version.txt`：当前版本，界面标题和 `/health` 都读它，不用改代码。
- `update.url`：清单地址，**只读第一条不以 `#` 开头的行**，支持 `https://`、`file://` 和本机路径。

清单 `update.json`：

```json
{
  "version": "v0.02",
  "notes": "这一版改了什么",
  "files": [
    { "path": "fwkit.exe",  "url": "fwkit.exe",  "sha256": "…64位小写…" },
    { "path": "rules\\文件规则.txt", "url": "rules/文件规则.txt", "sha256": "…" }
  ],
  "delete": [ "旧文件相对路径" ]
}
```

点「更多选项▾ → 检查更新…」，或调 `POST /update/check`、`POST /update/apply`。流程：比对版本 →
下载到 `%TEMP%\fwkit-update\` → 逐个校验 SHA256 → 启动 `updater.ps1` → 主程序退出 → 备份被覆盖的文件到
`_backup_update\时间戳\` → 覆盖 → 按需重开程序。日志在 `%TEMP%\fwkit-update\update-*.log`。

换机器、换服务器只要改 `update.url` 一行，程序本身不用重发。

## 版本记录

- **v0.0.1**（2026-12-04）：首个安装版。拖入镜像自动解包到 `<镜像名>.dump`；新增「浏览固件 / APK管理 /
  编辑build.prop / 一键处理」整套改固件流程；新增「选择桌面APP」「修改固件」「编辑配置」；
  打包支持输出 `.zip`（整包，可选 `*.new.dat.br`）并自动做 testkey 整包签名；界面按「镜像路径 / 解包目录 + 两行按钮 + 带时间戳日志」的布局；
  路径栏改成会记忆历史的下拉框；规则预览与执行汇总分开统计；命令行支持 `fwkit-cli.exe info <固件>` 简写；
  新增 `fwkitd.exe` 本地接口与 `docs\API.md`；新增热更新（`version.txt` + `update.url` + `updater.ps1`）。
  同一版后续修正：脚本改存 UTF-8 BOM（修 Windows PowerShell 5.1 下的解析乱码）；关于对话框不再显示程序目录；新增 PCDN 检查原包（`check`）、一键去除（`purge`）、打包拦截与内容基线对比。
  再修正：检查原包改成解包时自动跑（界面不再单设按钮）；判定改为「能列条目名就按条目名」，晶晨分段包先拆开再逐个分区查（sparse 分区自动转 raw 再列），字节搜索只作参考，避免把加密/压缩内容里的随机字符串误报成 PCDN；旧版晶晨烧录包（`0x27B51956`）能正确识别与解包，1 GB 级镜像识别加检查合计约 15 秒。
  同一版再加：新增后门 / 伪装投放包清理（`clean`、`POST /clean`，规则走 `rules\backdoor_rules.txt`，删除前备份并把 rc 里的引用注释掉）；主界面去掉「去除PCDN」按钮，改由「一键处理」和「更多选项▾」进入。

## 重新编译

源码里用了 `out var`、`using 声明` 这类 C# 8 语法，必须用 Roslyn 版 csc（.NET Framework 自带的 csc 只支持 C# 5，会编译报错）：

```powershell
# 取 Roslyn 编译器（NuGet 包 Microsoft.Net.Compilers.Toolset 里的 csc.exe，解压直接用）
$csc = "$env:TEMP\roslyn\tasks\net472\csc.exe"

# 图形界面
& $csc /langversion:latest /target:winexe /optimize+ /win32icon:fwkit.ico `
  /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Web.Extensions.dll `
  /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll /r:System.Security.dll `
  /out:fwkit.exe FwkitGui.cs DesktopApps.cs FwkitExtras.cs ZipSigner.cs UpdateCore.cs

# 本地接口服务
& $csc /langversion:latest /target:exe /optimize+ /win32icon:fwkit.ico `
  /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Web.Extensions.dll /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll /r:System.Security.dll `
  /out:fwkitd.exe FwkitDaemon.cs ZipSigner.cs UpdateCore.cs

# 命令行版（内嵌 fwkit.ps1）
& $csc /langversion:latest /target:exe /optimize+ /win32icon:fwkit.ico `
  /out:fwkit-cli.exe /resource:fwkit.ps1 fwkit_launcher.cs

# 安装包（内嵌 fwkit.zip）
& $csc /langversion:latest /target:winexe /optimize+ /win32icon:fwkit.ico `
  /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.IO.Compression.dll `
  /r:System.IO.Compression.FileSystem.dll /out:Setup.exe /resource:fwkit.zip,fwkit.zip Setup.cs
```

签名证书 `testkey.pfx`（口令 `fwkit`）随机一起装；发布清单用 `tools\make-update.ps1` 重签，私钥 `sign_private_key.xml` 只留本机，别提交。
