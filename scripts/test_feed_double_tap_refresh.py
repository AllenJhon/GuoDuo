#!/usr/bin/env python3
"""顶部「推荐」双击刷新静态检查：双击手势只挂推荐、真刷新清剧池重拉、切频道行为不变。"""
import pathlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
feed = (root/"HongGuo/UI/HGFeedView.swift").read_text()
checks = [
 ("double tap gesture", 'TapGesture(count: 2)' in feed),
 ("only recommend channel", 'if id == "16" && on { refreshFeed() }' in feed),
 ("single tap switch kept", 'guard id != model.channel else { return }' in feed and 'model.setChannel(id)' in feed),
 ("refresh stops sessions", 'private func refreshFeed()' in feed and 'session?.stop()' in feed.split('private func refreshFeed()',1)[1].split('private func leave()',1)[0]),
 ("model refresh", 'func refresh()' in feed and 'resetStream()' in feed),
 ("reset clears pools", 'forYouPool = []; forYouOffset = 0' in feed and 'pool = []; poolSeen = []' in feed),
 ("reset clears items", 'items = []; consumed = 0; error = nil' in feed),
 ("gen bump drops stale", 'gen += 1' in feed.split('private func resetStream()',1)[1].split('// MARK:',1)[0]),
 ("watched kept", 'watched = []' not in feed and 'watchedOrder = []' not in feed),
 ("channel switch reuses reset", feed.count('resetStream()') >= 3),
]
failed=[n for n,ok in checks if not ok]
for n,ok in checks: print(('PASS' if ok else 'FAIL'),n)
sys.exit(1 if failed else 0)
# rerun-2.3.2 build trigger
# rerun-2.3.2 build trigger 2
# rerun after danmaku brace fix
