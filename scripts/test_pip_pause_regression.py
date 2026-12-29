#!/usr/bin/env python3
"""果多 PiP 入口自动暂停回归：进窗不暂停、回全屏自动续播。"""
from pathlib import Path
import sys
root = Path(__file__).resolve().parents[1]
pip = (root/"HongGuo/Player/DYPictureInPicture.swift").read_text()
ep = (root/"HongGuo/Player/HGEpisodePlayer.swift").read_text()
feed = (root/"HongGuo/UI/HGFeedView.swift").read_text()
fail = 0
def check(ok, msg):
    global fail
    print(("PASS " if ok else "FAIL ") + msg); fail += 0 if ok else 1

keeps = pip.split("var keepsPlaybackOnExit",1)[1][:500]
keeps_code = "\n".join(l for l in keeps.splitlines() if not l.strip().startswith("//"))
check("isPictureInPicturePossible" not in keeps_code, "keepsPlaybackOnExit 不查瞬时 possible，退后台不误暂停")
check("self.enabled = false" in pip and "\n                enabled = false" not in pip,
      "attach 开关关写 self.enabled（参数同名赋值是编译错误）")
check("wasPlayingBeforePiP = p.rate > 0" in pip, "attach 空闲时捕获进窗前播放状态")
will = pip.split("pictureInPictureControllerWillStart",1)[1][:700]
check("wasPlayingBeforePiP = true" in will and "wasPlayingBeforePiP = (controller" not in will,
      "willStart 只增不减，不冲掉已捕获的在放状态")
did = pip.split("pictureInPictureControllerDidStart",1)[1][:1600]
check("playImmediately(atRate: rateBeforePiP)" in did, "didStart 入口被暂停立刻续播")
check("pip 入口被暂停，续播" in did, "didStart 后 0.5 秒复查续播")
check("timeIntervalSince(t) < 0.8" in pip, "入口 0.8 秒内暂停不 latch userPausedInPiP")
check("guard enabled, !active, !starting, !detached" in pip, "didEnterBackground 已开窗不挂暂停 fallback")
check("!self.pip.detached else { return }" in ep, "pipFallback 不暂停 detached 小窗")
check("self.pip.wasPlayingBeforePiP || !self.userPaused" in ep, "回全屏按进窗前状态续播，不被 userPaused latch")
check("self.userPaused = false" in ep.split("pip.onRestore = ",1)[1][:700], "onRestore 清 userPaused")
check("isCurrent: false" in feed, "推荐预热页不接自动 PiP")
begin = pip.split("func beginDetached()",1)[1].split("return true",1)[0]
begin_code = "\n".join(l for l in begin.splitlines() if not l.strip().startswith("//"))
check("installKeeperIfNeeded()" not in begin_code, "beginDetached 不在开窗过渡前换画面层父视图")
check("setAutomaticStartSuspended(true)" in ep and "setAutomaticStartSuspended(false)" in ep,
      "挂起会话关自动 PiP、转正恢复")
check("for tick in 0..<8" in pip, "自动开窗慢时 fallback 多等，不抢先暂停")
print(f"checks failed={fail}")
sys.exit(1 if fail else 0)
