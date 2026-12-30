#!/usr/bin/env python3
"""自动播放下一集静态检查：开关默认开、片尾统一切集、PiP 不拆 item。"""
import pathlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
player = (root/"HongGuo/Player/HGEpisodePlayer.swift").read_text()
mine = (root/"HongGuo/UI/HGMineView.swift").read_text()
checks = [
 ("key", 'hg.autoNextEpisode.v1' in player),
 ("default on", 'object(forKey: key) == nil' in player),
 ("settings toggle", '自动播放下一集' in mine and 'autoNextEpisode = true' in mine),
 ("end auto next", 'HGAutoNextEpisode.enabled' in player and 'self.next(auto: true)' in player),
 ("manual pause guard", '!self.userPaused, !self.suspended, !self.stopped' in player),
 ("sleep first", player.index('episodeEnded()') < player.index('HGAutoNextEpisode.enabled')),
 ("no next stops", '没有下一集：正常停止' in player),
 ("pip keep item", 'let inPiP = pip.active || pip.starting || pip.detached' in player),
 ("locked skip", 'autoAdvancePending, hasNext' in player),
 ("failed skip", 'autoAdvancePending, self.hasNext' in player),
 ("activate clears", 'autoAdvancePending = false\n        videoOutput' in player),
]
failed=[n for n,ok in checks if not ok]
for n,ok in checks: print(('PASS' if ok else 'FAIL'),n)
sys.exit(1 if failed else 0)
