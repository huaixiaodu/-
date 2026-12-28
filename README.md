# AMapNoBanner —— 高德地图导航顶部转向提示条去除（巨魔注入）

目标：去掉高德地图 iOS 版（已验证 16.20.0）导航界面顶部的转向提示框（「← 390米 东四环中路辅路」）。

## 静态分析结论（对 16.20.0 解密主程序的逆向结果）

- 顶部转向条**不是普通 UIView**：高德的导航 UI 走自研 Horus/vmap 引擎（`mapSurface + vmap DSL`）
  + WCP widget 体系渲染，大部分元素是引擎纹理。
- 转向数据链：`amap::tbt` 引擎 → `GuideBridge::onShowNaviManeuver(ManeuverInfoEvent)` → ObjC 层。
- 显隐总闸门（已定位，可挂钩）：
  - `-[state displayPropertyWithWidgetType:shouldShow:]` → 返回 `WCPNaviWidgetDisplayProperty`（唯一 ivar `isHidden`）
  - `-[WCPBaseWidgetControl isVisibleFromConfig:state:]`（widget 配置携带 `viewId` / `viewName` / `widgetConfigType`）
  - `-[WCPBaseWidgetControl showMapWidgetType:animation:widgetRect:]` / `hideMapWidgetType:animation:`
- `WCPNaviManeuverCard` 是 CarPlay 仪表盘的转向卡模型（`mapTemplate` 系），**不是**手机上的顶部条。

## 两段式工作流

- **阶段1 探针**：导航中**三指同时触屏**（或摇一摇）→ 剪贴板 + 沙盒 `tmp/amapnobanner_dump.txt`：
  1. 屏幕顶部区域所有 UIView（含文字，如"390米"）——判定顶部条是否为原生视图；
  2. `widget display calls` 日志——每个 widget 的 `type / viewName / show` 调用记录，
     顶部条对应的 `viewName` 或 `type` 就在里面。
- **阶段2 隐藏**（三个开关，均在 `AMapNoBanner.m` 顶部配置区，填好后重新编译注入）：
  - `kHideViewKeywords`：探针发现顶部条是 UIView 时，填类名片段；
  - `kHideWidgetViewNames`：按 viewName 从 `isVisibleFromConfig:` 层面直接判 NO（最干净）；
  - `kHideWidgetTypes`：按 widgetType 强制 `displayProperty` 返回值 `isHidden=YES`。

## 文件

| 文件 | 作用 |
|---|---|
| `AMapNoBanner.m` | dylib 源码 v2（全部逻辑，配置都在文件顶部） |
| `build.sh` | Mac 本地编译脚本（只需 Xcode CLT，不需要 Theos） |
| `.github/workflows/build.yml` | 无 Mac 时：推 GitHub → Actions 自动编译 → 下载 artifact |
| `work/` | 静态分析脚本与产物（scan_macho / class_super / imp_addr2 / disasm 等） |

## 使用步骤

1. **出 dylib**：Mac 跑 `./build.sh`；或推 GitHub 用 Actions 下载 `AMapNoBanner.dylib`。
2. **注入**：TrollFools（巨魔注入器）→ 高德地图 → 注入插件 → 选 dylib（签名自动处理）。
3. **探针**：开始一次驾车导航，画面出现后**三指同时按屏幕**（或摇一摇）。
4. 把剪贴板内容发回来：
   - 若 `VIEW` 行里有含"390米"/路名的 → 抄它的类名填 `kHideViewKeywords`；
   - 若顶部区域没有 VIEW 行 → 顶部条是引擎纹理，在 `VIS/DISP` 日志里找导航开始后
     持续 `show=1` 的 widget，抄其 `viewName` 填 `kHideWidgetViewNames`（或 type 填 `kHideWidgetTypes`）。
5. 重新编译注入 → 导航验证顶部条消失。若界面异常，说明目标选宽了，换更精确的标识重来。

## 说明与限制

- **高德更新后**：App Store 更新会覆盖注入，需要重新注入；大版本更新重跑一次探针即可。
- **误伤保护**：A 路径只隐藏「类名命中 + top ≤ 160pt + 高度 ≤ 180pt」的视图；
  B 路径按 viewName/type 精确匹配，不会误伤其他 widget。
- **TrollStore 版本要求**：iOS 14.0 – 16.6.1（及 17.0 beta）；已在用巨魔则忽略。
- 注入会改变 App 签名，个别网络功能可能出现校验提示；属注入类工具的通用情况。
