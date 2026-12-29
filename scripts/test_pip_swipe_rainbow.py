#!/usr/bin/env python3
"""果多四件：滑动返回自动 PiP / PiP 消失声音还在 / PiP 开关默认开 / 七彩逐字渐变（借鉴 DYKiller）。"""
from pathlib import Path
import sys
root = Path(__file__).resolve().parents[1]
pip = (root/"HongGuo/Player/DYPictureInPicture.swift").read_text()
ep = (root/"HongGuo/Player/HGEpisodePlayer.swift").read_text()
screen = (root/"HongGuo/Player/HGPlayerScreen.swift").read_text()
feed = (root/"HongGuo/UI/HGFeedView.swift").read_text()
dm = (root/"HongGuo/Player/DYDanmakuEngine.swift").read_text()
side = (root/"HongGuo/Player/HGSideDanmaku.swift").read_text()
console = (root/"HongGuo/Player/HGConsolePane.swift").read_text()
fail = 0
def check(ok, msg):
    global fail
    print(("PASS " if ok else "FAIL ") + msg); fail += 0 if ok else 1

# 1 滑动返回自动 PiP
check("swipeBackToMain()" in screen and "session.beginSwipeBackPiP()" in screen, "边缘右滑/双指右滑先开 PiP 再返回")
check("beginSwipeBackPiP()" in feed, "推荐页返回主界面也开 PiP")
check("func beginDetached()" in pip and "installKeeperIfNeeded()" in pip, "detached + 画面层 keeper 保活")
check("onRestoreRequest" in ep and "HGRootRouter.shared.player = self.request" in ep, "点小窗回全屏重新打开播放页（同会话）")
# 2 PiP 消失声音还在
check("if (active || starting || detached), self.layer != nil, self.layer !== layer {" in pip,
      "小窗开着换画面层不 invalidate 旧控制器")
check("self.invalidate()\n        }\n    }\n\n    /// 系统已经接手" not in pip and "不 invalidate" in pip,
      "启动超时不 invalidate 把窗停掉")
check("isPictureInPictureActive == true" in pip, "窗已开但回调没到时同步状态")
hide = ep.split("func hide() {",1)[1][:700]
check("pip.active || pip.starting || pip.detached" in hide and "installKeeperIfNeeded" in hide,
      "hide() 小窗中不暂停不排 stop")
check("guard !pip.active, !pip.starting, !pip.detached else { return }" in ep, "suspend() 小窗中不挂起")
check(screen.count("pip?.starting != true, pip?.detached != true") >= 2, "后台摘画面层守卫含 starting/detached")
check("onDetachedClosed" in pip and "self.stop()" in ep, "关小窗/开窗失败真正停会话，不留声音")
check("pip.teardown()" in ep, "会话 stop 停小窗撤 keeper")
# 3 开关默认开
check('enabledKey = "hg.pip.enabled.v1"' in pip and "object(forKey: enabledKey) == nil" in pip, "PiP 开关默认开持久化")
check("画中画开" in screen and "setUserEnabled" in screen, "更多按钮改开关")
check("画中画开" in console and "setUserEnabled" in console, "控制台按钮改开关")
check("guard Self.userEnabled, supported, wantsPlay" in pip, "开关关时滑动返回不进 PiP")
# 开关显示关就能关：取消重试/循环复查/同步旧会话/willStart 竞态停窗
check("fallbackTask?.cancel(); fallbackTask = nil" in pip and "applyUserEnabled" in pip, "关开关取消开窗重试清状态")
check("guard Self.userEnabled else { self.starting = false; return }" in pip, "重试循环每轮复查开关")
check("liveInstances" in pip and "for ref in Self.liveInstances" in pip, "关开关同步所有存活旧会话")
check("显示关：系统自动开窗与关开关竞态时立刻停掉" in pip, "willStart 竞态立刻停窗")
# 4 七彩逐字渐变
for hexv in ["#FF0000","#FF8000","#FFFF00","#00FF00","#00FFFF","#0000FF","#800080"]:
    check(hexv in dm, f"DYKiller 七彩色序 {hexv}")
check("七彩渐变" in dm and "七彩随机" not in dm and "randomElement" not in dm, "七彩随机改七彩渐变")
check("UIColor(patternImage: image)" in dm and "drawLinearGradient" in dm, "渐变图案色填字逐字变色")
check("foregroundColor(width: size.width" in dm, "横飞弹幕按整条宽度铺渐变")
check("foregroundColor(width:" in side, "侧边气泡弹幕也渐变")
print(f"checks failed={fail}")
sys.exit(1 if fail else 0)
