# fwkit 接口说明（给豆包等智能体用）

程序目录里的 `fwkitd.exe` 是一个本地 HTTP 接口服务，让智能体直接读写解包后的固件目录、管理 APK、改 build.prop、跑规则、打包镜像。

- 只绑 `127.0.0.1`，外网访问不到，不需要授权。
- 默认端口 `8765`：`fwkitd.exe`；换端口 `fwkitd.exe --port 8766`；要口令 `fwkitd.exe --token 你的口令`（调用时加请求头 `X-Fwkit-Token: 你的口令`）。
- 请求体都是 JSON（`Content-Type: application/json`），返回也是 JSON，`ok` 为 `true/false`，失败带 `error`。
- 路径安全：`/fs/*`、`/apk/*`、`/prop/*` 只能操作 `root` 目录里面的文件，越界会报「路径越界」。
- 改文件默认先备份到 `root\_backup\<时间戳>\`，出问题从那儿拿回来。

机器可读的接口描述在 `GET http://127.0.0.1:8765/openapi.json`，可以直接导入成工具。

## 常用调用

先确认服务在跑：

```bash
curl http://127.0.0.1:8765/health
```

识别固件是什么封装（rk / allwinner / amlogic / mstar / ext4 / sparse / erofs / super / zip…）：

```bash
curl -X POST http://127.0.0.1:8765/info -H "Content-Type: application/json" \
  -d '{"image":"D:\\fw\\box.img"}'
```

解包到 `box.img.dump`（不传 `out` 就是镜像同目录的 `<镜像名>.dump`）：

```bash
curl -X POST http://127.0.0.1:8765/unpack -H "Content-Type: application/json" \
  -d '{"image":"D:\\fw\\box.img"}'
```

看解出来的目录，读一个文件，改一个文件：

```bash
curl -X POST http://127.0.0.1:8765/fs/list -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","path":"system\\system"}'

curl -X POST http://127.0.0.1:8765/fs/read -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","path":"system\\system\\build.prop"}'

curl -X POST http://127.0.0.1:8765/fs/write -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","path":"system\\system\\build.prop","content":"ro.product.model=MyBox\n"}'
```

删文件、删 APK（都会先备份；`paths` / `apks` 可以传数组，也可以只传一个字符串）：

```bash
curl -X POST http://127.0.0.1:8765/fs/delete -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","paths":["system\\system\\app\\Ad\\Ad.apk"]}'

curl -X POST http://127.0.0.1:8765/apk/list -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump"}'

curl -X POST http://127.0.0.1:8765/apk/delete -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","apks":"Ad.apk"}'
```

加 APK（自动放到 `system\system\app\<名>\`）：

```bash
curl -X POST http://127.0.0.1:8765/apk/add -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","file":"D:\\apk\\TVLauncher.apk"}'
```

改 build.prop 的单个键（比整文件写更安全，保存前留 `.bak`）：

```bash
curl -X POST http://127.0.0.1:8765/prop/set -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","path":"system\\system\\build.prop","key":"ro.product.model","value":"MyBox"}'
```

按规则清理 / 追加 / 处理 service，`apply=false` 只预览不落盘：

```bash
curl -X POST http://127.0.0.1:8765/rules -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","apply":false}'

curl -X POST http://127.0.0.1:8765/rules -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","apply":true,"skipAppend":true}'
```

打包成镜像（`chip` 默认 `raw`，原机是 RK / 全志 / 晶晨封装就传 `rk` / `aw` / `aml`）：

```bash
curl -X POST http://127.0.0.1:8765/pack -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump","out":"D:\\fw\\box_new.img","chip":"raw"}'
```

`out` 以 `.zip` 结尾时走整包流程：分区目录自动打成 img（可选 `"datbr":true` 转 `*.new.dat.br`），生成 updater-script，压成 zip，再自动做 testkey 整包签名（`"sign":false` 可关）。返回里 `sign` 字段就是签名结果：

```json
{"ok":true,"out":"D:\\fw\\box_new.zip","sign":"ok","signedSizeBytes":35739}
```

## PCDN 与后门

`/check` 既能查固件文件（不必先解包），也能查已解包目录。判定以条目名为准：能列目录的格式直接看条目，晶晨分段包先拆开再逐个分区查（稀疏分区自动转 raw）；字节搜索只作参考，避免把加密内容里的随机字符串误判成 PCDN。

```bash
curl -X POST http://127.0.0.1:8765/check -H "Content-Type: application/json" \
  -d '{"image":"D:\\fw\\box.img"}'

curl -X POST http://127.0.0.1:8765/check -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump"}'
```

返回 `clean`（是否干净）、`exitCode`、`log`（命中的路径逐条列出）。

去除 PCDN（命中项先备份到 `_backup\<时间戳>\PCDN清理\`，`noBackup:true` 直接删；init 脚本里对它的引用会注释掉）：

```bash
curl -X POST http://127.0.0.1:8765/purge -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump"}'
```

清理后门 / 伪装投放包（按 `rules\backdoor_rules.txt`，同样先备份到 `_backup\<时间戳>\后门清理\`）：

```bash
curl -X POST http://127.0.0.1:8765/clean -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.img.dump"}'
```

两个接口都返回 `ok / exitCode / backupDir / log`。若命中项在分区镜像内部（如 `system.PARTITION`），`purge` 会拒绝执行并说明需要先单独解出分区文件系统，不会去重建分区。

## 改包：往里放文件、改文本、改名、建目录

解包得到 dump 后，智能体可以直接改包，无需手工拷文件。全部以 `root`（dump 目录）为界，路径用相对路径，`..` 越界会被拒；默认先备份到 `root\_backup\<时间戳>\`。

```bash
# 1. 把本机任意文件放进固件（不经过 base64，适合几十 MB 的 apk / 分区镜像）
curl -X POST http://127.0.0.1:8765/fs/import -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.dump","path":"system/app/Foo/Foo.apk","source":"D:\\apk\\Foo.apk"}'

# 2. 文本替换（build.prop、init*.rc、config 之类；find 必须命中，返回替换次数）
curl -X POST http://127.0.0.1:8765/fs/patch -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.dump","path":"system/build.prop","find":"ro.sf.lcd_density=320","replace":"ro.sf.lcd_density=240"}'

# 3. 改名 / 移动
curl -X POST http://127.0.0.1:8765/fs/move -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.dump","from":"system/priv-app/Old.apk","to":"system/priv-app/New.apk"}'

# 4. 建目录
curl -X POST http://127.0.0.1:8765/fs/mkdir -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.dump","path":"system/etc/fwkit"}'
```

`import` 返回 `size`，`patch` 返回 `changed`（0 表示原文没找到、文件未动）。加 `"backup":false` 可跳过备份。写文本、写 base64、删文件仍用 `/fs/write`、`/fs/delete`。改完 dump 再调 `/pack` 出镜像。

## 全流程：一个接口跑完

`/onekey` 等价于界面上的「一键处理」：备份原镜像 → 清理后门 → 去除 PCDN → 规则处理 → 打包，每步都有独立结果。

```bash
curl -X POST http://127.0.0.1:8765/onekey -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.dump","out":"D:\\fw\\box_new.img","chip":"raw"}'
```

返回 `ok`（全部步骤是否都成功）、`steps[]`（每步 `step / ok / log`）、`out`、`sign`、`backupDir`、`imageBackup`。
开关：`backupImage`、`clean`、`purge`、`rules`、`pack` 都可单独关掉（默认全开）；`out` 不填会自动生成 `<原名>_repacked_<时间>.<扩展名>`。
`chip` 不填或填 `raw` 时按目录特征自动判断（有 `image.cfg` + `*.PARTITION` 就是晶晨回包），所以晶晨包不必手动指定芯片。

## 其他与界面一一对应的接口

```bash
# 批量改 build.prop（等价「修改固件」对话框）
curl -X POST http://127.0.0.1:8765/prop/tweak -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.dump","props":{"ro.product.model":"X1","ro.sf.lcd_density":"240"}}'

# 打包设置（等价「编辑配置」）：chip = raw/rk/aw/aml
curl -X POST http://127.0.0.1:8765/config/set -H "Content-Type: application/json" \
  -d '{"chip":"raw","sign":true,"backupImage":true}'
curl http://127.0.0.1:8765/config/get

# 选择桌面 APP（等价「选择桌面APP」对话框）
curl -X POST http://127.0.0.1:8765/desktop/list -H "Content-Type: application/json" -d '{"root":"D:\\fw\\box.dump"}'
curl -X POST http://127.0.0.1:8765/desktop/set -H "Content-Type: application/json" \
  -d '{"root":"D:\\fw\\box.dump","apk":"dev\\desktop\\Launcher.apk","pkg":"com.x.launcher","cleanOthers":true}'

# 读写规则文件（文件规则 / 服务规则 / pcdn_allow / backdoor_rules）
curl -X POST http://127.0.0.1:8765/rules/files -H "Content-Type: application/json" -d '{}'
curl -X POST http://127.0.0.1:8765/rules/get  -H "Content-Type: application/json" -d '{"file":"backdoor_rules"}'
curl -X POST http://127.0.0.1:8765/rules/set  -H "Content-Type: application/json" \
  -d '{"file":"backdoor_rules","content":"system/bin/audio\nvendor/bin/wlanmux\n"}'

# 备份原镜像（自动落到镜像同目录 _backup_image\时间戳\）
curl -X POST http://127.0.0.1:8765/backup -H "Content-Type: application/json" -d '{"image":"D:\\fw\\box.img"}'

# 单独给 zip 整包签名（testkey）
curl -X POST http://127.0.0.1:8765/sign -H "Content-Type: application/json" -d '{"zip":"D:\\fw\\new.zip"}'
```

`rules/set` 会先把旧文件存成 `.bak`；`rules/files` 列出四个规则文件的路径与行数，用来确认智能体改的是哪份。
`desktop/set` 的 `cleanOthers:true` 会把其他桌面（Manifest 里带 `android.intent.category.HOME` 的）连同目录移到 `_backup\<时间戳>\桌面清理\`。

## 长任务：/jobs

解包、打包、跑规则可能要几分钟，HTTP 会超时，用任务队列：先提交拿 `jobId`，再轮询。

```bash
# 提交（task 里放的就是上面各接口的 JSON，另加 action）
curl -X POST http://127.0.0.1:8765/jobs -H "Content-Type: application/json" \
  -d '{"task":{"action":"unpack","image":"D:\\fw\\box.img"}}'
# -> {"ok":true,"jobId":"job0001-201530","poll":"/jobs/job0001-201530"}

# 轮询（state: queued / running / done / failed，log 是实时输出）
curl http://127.0.0.1:8765/jobs/job0001-201530
```

`GET /jobs` 列出所有任务。

## 热更新

- `POST /update/check`：比对程序目录 `version.txt` 与清单版本，返回 `current / latest / hasUpdate / notes / fileCount`。
- `POST /update/apply`：下载 → SHA256 校验 → 交给 `updater.ps1`（等进程退出、备份旧文件到 `_backup_update\<时间戳>\`、覆盖、可选重开界面）。接口服务会主动退出以完成替换，`restart` 控制替换后是否重开 `fwkit.exe`。

清单默认地址写在程序目录 `update.url` 第一行（支持 http(s)、`file://`、本地路径），也可以在请求里传 `manifest`。

```bash
curl -X POST http://127.0.0.1:8765/update/check -H "Content-Type: application/json" -d '{}'
```

## 智能体提示

- 顺序固定：`/info` 看是什么 → `/unpack`（或 `/jobs`）解包 → `/fs/*`、`/apk/*`、`/prop/*` 改 → `/pack` 打包。
- 改固件前先 `/rules` 预览（`apply:false`），确认命中项再 `apply:true`。
- 打包的 `chip` 要和原镜像一致，否则刷不进机器。
- 所有写操作都有备份，回滚就是去 `_backup` 里拷回来。