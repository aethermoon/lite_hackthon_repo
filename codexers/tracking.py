import json
import time

import cv2
import numpy as np

from vision import analyze, jpeg


def locate(config, task, frame):
    raw = analyze(config, task, [jpeg(frame)], locate=True)
    try:
        data = json.loads(raw.strip().removeprefix("```json").removeprefix("```").removesuffix("```"))
        points = np.array([*data["tips"], data["target"]])
        if (points.shape != (3, 2) or points.dtype.kind not in "ifu"
                or not np.all((points >= 0) & (points <= 1000))
                or points.max() <= 1):
            raise ValueError
        return points / 1000
    except (ValueError, TypeError, KeyError):
        raise ValueError("未可靠定位两个爪尖和唯一目标，请保持可见并检查物体描述") from None


def gray(frame):
    return cv2.cvtColor(cv2.resize(frame, (640, round(640*frame.shape[0]/frame.shape[1]))),
                        cv2.COLOR_BGR2GRAY)


class Tracker:
    def __init__(self, image, points):
        h, w = image.shape
        self.points = np.rint(points * [w, h]).astype(int)
        self.templates = []
        self.aligned = None
        for x, y in self.points:
            patch = image[y-20:y+21, x-20:x+21]
            if patch.shape != (41, 41) or patch.std() < 6:
                raise ValueError("定位点靠近边缘或缺少纹理")
            self.templates.append(patch.copy())

    def follow(self, image, radius=35):
        h, w = image.shape
        for point, patch in zip(self.points, self.templates):
            x, y = point
            l, t = max(0, x-radius-20), max(0, y-radius-20)
            crop = image[t:y+radius+21, l:x+radius+21]
            scores = cv2.matchTemplate(crop, patch, cv2.TM_CCOEFF_NORMED)
            _, best, _, (a, b) = cv2.minMaxLoc(scores)
            scores[max(0,b-10):b+11, max(0,a-10):a+11] = -1
            if best < .72 or scores.max() > best - .045:
                raise ValueError("位置不确定，请暂停并保持爪尖和目标可见")
            point[:] = l+a+20, t+b+20
        if np.linalg.norm(self.points[0]-self.points[1]) < 14:
            raise ValueError("两爪尖过近或重叠，请人工检查")

    def render(self, frame, now):
        out = cv2.resize(frame, (640, round(640*frame.shape[0]/frame.shape[1])))
        a, b, target = self.points
        center = (a+b)//2
        cv2.line(out, a, b, (255,200,40), 2)
        for p in (a,b,center):
            cv2.circle(out, p, 5, (255,200,40), -1)
        cv2.circle(out, target, 13, (60,240,100), 2)
        dx, dy = target-center
        if max(abs(dx),abs(dy)) <= 13:
            if self.aligned is None:
                self.aligned = now
            msg = ("保持对齐" if now-self.aligned < .6 else
                   "画面对齐 · 人工确认高度合适、物体在两指间后再收爪")
        else:
            self.aligned = None
            cv2.arrowedLine(out, center, target, (0,210,255), 3)
            msg = ("向右" if dx > 0 else "向左") if abs(dx) >= abs(dy) else ("向下" if dy > 0 else "向上")
            msg += "微调" if max(abs(dx),abs(dy)) < 45 else "移动"
        return out, msg


class Live:
    def __init__(self):
        self.pending = self.tracker = None
        self.next = self.stamp = 0
        self.status = "等待定位"
        self.errors = 0

    def update(self, pool, config, task, frame, interval):
        now = time.monotonic()
        image = gray(frame)
        if self.pending and self.pending.done():
            future, self.pending = self.pending, None
            try:
                points = future.result()
                if now-self.sent > 12 or image.shape != self.anchor.shape:
                    raise ValueError("定位结果已过期")
                self.tracker = Tracker(self.anchor, points)
                self.tracker.follow(image, 90)
                self.stamp = self.sent
                self.errors = 0
            except Exception as exc:
                self.tracker = None
                self.errors += 1
                self.status = str(exc) if type(exc) is ValueError else "视觉接口异常，请检查配置"
        if self.tracker:
            try:
                if now-self.stamp > 15:
                    raise ValueError("等待模型重新定位")
                self.tracker.follow(image)
            except ValueError as exc:
                self.tracker = None
                self.status = str(exc)
        if self.errors >= 3:
            return frame, "已暂停请求 · " + self.status + "，请关闭后重新开启"
        if not self.pending and now >= self.next:
            self.anchor, self.sent, self.next = image, now, now+interval
            self.pending = pool.submit(locate, config, task, frame)
        if self.tracker:
            return self.tracker.render(frame, now)
        return frame, "暂停移动 · " + self.status
