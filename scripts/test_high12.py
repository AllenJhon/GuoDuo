#!/usr/bin/env python3
"""Static guards for the high-risk batch (12 items). Presence checks only."""
import pathlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
def src(p): return (root / p).read_text(errors="ignore")
checks = []
def ck(name, cond): checks.append((name, bool(cond)))

mc, off, img = src("HongGuo/Core/HGMediaCache.swift"), src("HongGuo/Core/HGOffline.swift"), src("HongGuo/Core/HGImageCache.swift")
st, core, ce = src("HongGuo/Core/HGStream.swift"), src("HongGuo/Core/HGCore.swift"), src("HongGuo/Core/HGCencDecryptor.swift")
feed, ep = src("HongGuo/UI/HGFeedView.swift"), src("HongGuo/Player/HGEpisodePlayer.swift")
dm, con = src("HongGuo/Player/DYDanmakuEngine.swift"), src("HongGuo/Player/HGConsolePane.swift")

ck("1 路径穿越 safeName+isContained", "safeName" in mc and "isContained" in mc and "isContained" in off)
ck("2 畸形MP4 深度/条目上限", "16" in ce and ("1_000_000" in ce or "1000000" in ce or "上限" in ce))
ck("3 取消竞态 代次令牌", ("generation" in mc or "代次" in mc) and "cancel" in st.lower())
ck("4 下载上限 流式/上限", ("CappedFetch" in st or "上限" in st) and "16" in img)
ck("5 pin上限", "pinAhead" in feed and "maxItems" in feed and "watchedLimit" in feed)
ck("6 图片毒化 解码后写盘", "image/" in img or "解码" in img)
ck("7 离线删除取消任务", "cancelJob" in off or "cancelJob" in mc)
ck("8 下标安全 currentEpisode", "currentEpisode" in ep)
ck("9 切清晰度代次", "qualityGen" in ep)
ck("10 远程命令主人", "remoteOwner" in ep)
ck("11 弹幕sync清队列", "func sync" in dm or "sync(items" in dm)
ck("12 热度有限性钳制", "isFinite" in con)
failed = 0
for n, ok in checks:
    print(("PASS " if ok else "FAIL ") + n)
    failed += 0 if ok else 1
print(f"checks failed={failed}")
sys.exit(1 if failed else 0)
