# 识曲服务与控制器

状态 `Implemented` · Stage 1 Wave 1+2 · 关联变更为本仓库识曲引擎、控制器、识曲页与单测

## 背景与真实场景

用户从搜索或首页入口发起识曲，应用按需申请麦克风权限，采集前台环境声音并展示实时电平。
识别请求使用酷狗后端 `/audio/match`，命中后展示候选歌曲，等待用户确认点播或加入下一首。
识别期间若已有歌曲播放，播放器临时暂停，取消、无命中或识别失败后恢复原有播放意图。

## 范围与 Non-Goals

Stage 1 提供可插拔 `AudioCaptureSource` 与 `SongRecognitionProvider`，主力实现是 Android/macOS
原生前台麦克风采集和严格 8000 Hz、16-bit signed LE、单声道 raw PCM 上传。采集先缓存 5 秒
发起第一轮识别，未命中继续到 10 秒再发第二轮，所有 PCM 只保留在内存且上限 160,000 bytes。
`PlayerController` 提供识曲临停与恢复接口，`SongRecognitionController` 输出识曲页绑定的状态、电平、低音量提示、候选和错误信息。
Stage 1 Wave 2 已接入 `song_recognition_page.dart`，提供首页与搜索双入口、识别结果展示、确认点播和取消/错误反馈。
`/audio/match` 的 `timeoffset` 按 64ms 指纹帧换算并校准为候选歌曲的匹配位置。

隐私红线包括按需申权、纯内存缓冲、不落盘、不输出音频字节或凭据日志，识曲历史默认关闭。
Stage 2 再考虑系统内录、哼唱识别、Windows/Linux 采集和可开关识曲历史。

## 升级与存储兼容

本功能不新增本地存储、数据库字段或迁移。识别 PCM、候选和错误只存在当前控制器生命周期，
应用重启后不恢复识曲状态，取消和销毁都会释放采集流并清理内存引用。

## 接口与文件所有权

| 规则与文件 | 唯一修改方 | 调用方及输入输出 | 失败、取消、重启后的状态 |
| --- | --- | --- | --- |
| 采集通道与模型 | `song_recognition_service.dart` | 原生 Method/EventChannel 与控制器 | 权限、平台或采集错误转为明确状态 |
| `/audio/match` 上传 | `ApiClient`、`KugouAudioMatchProvider` | 160,000 bytes 内存 PCM 到候选列表 | 非 200、超时或错误码不展示为命中 |
| 识曲状态机 | `song_recognition_controller.dart` | Wave 2 UI 读取 ChangeNotifier | 代次取消旧请求，结束时恢复临停播放 |
| 临停协同 | `player_controller.dart` | 识曲控制器调用内部临停接口 | 不覆盖用户主动暂停、切歌和播放意图 |

## 可观察验收

| 入口与前置数据 | 操作与命中分支 | 可观察副作用及应保留项 | 能抓住回归的测试或实测步骤 |
| --- | --- | --- | --- |
| 有权限且正在播放 | 采集 5 秒命中 | 首轮停止采集，候选进入 `matched`，原曲不自动恢复 | provider 与控制器首轮命中测试 |
| 有权限且首轮空列表 | 继续采集到 10 秒并再请求 | 二轮命中或 `noMatch`，旧曲按原意恢复 | 两轮状态机测试 |
| 无权限或平台不支持 | 启动识曲 | 分别进入 `permissionDenied` 或 `unsupported` | 权限与支持性测试 |
| 静音、取消或过期响应 | 停止或重开识曲 | 静音不上传，取消释放麦克风，旧响应不能回写 | 静音、取消、代次回归测试 |

实现验收包括 multipart 字段名 `file`、文件名 `sample.pcm`、类型 `application/octet-stream`，
以及响应外层状态、错误码、候选字段、封面 URL、时长和版本后缀的精确映射。
