import weakref
import glob
import os
import subprocess
import threading
import time
from pathlib import Path

import cv2
import numpy as np


def discover():
    sources = {}
    status = ""
    try:
        result = subprocess.run(["ros2", "topic", "list", "-t", "--no-daemon",
                                 "--spin-time", "1.5"], capture_output=True,
                                text=True, timeout=7, check=True)
        for line in result.stdout.splitlines():
            for kind in ("Image", "CompressedImage"):
                if "sensor_msgs/msg/" + kind in line:
                    topic = line.split()[0]
                    sources[f"ROS 2 · {topic} ({kind})"] = kind, topic
        if not sources:
            status = "当前未发现 ROS 2 图像话题"
    except (OSError, subprocess.SubprocessError) as exc:
        status = f"ROS 2 扫描失败 {exc}"
    for dev in sorted(glob.glob("/dev/video[0-9]*")):
        path = Path("/sys/class/video4linux") / Path(dev).name
        try:
            if (path / "index").read_text().strip() != "0":
                continue
            name = (path / "name").read_text().strip()
        except OSError:
            name = "V4L2"
        sources[f"{dev} · {name}"] = "USB", dev
    sources["模拟桌面 · 本地测试"] = "demo", ""
    return sources, status


def decode(msg):
    if not hasattr(msg, "encoding"):
        return cv2.imdecode(np.frombuffer(msg.data, np.uint8), cv2.IMREAD_COLOR)
    channels = {"rgb8": 3, "bgr8": 3, "mono8": 1, "rgba8": 4, "bgra8": 4}
    enc = msg.encoding.lower()
    if enc not in channels:
        raise ValueError("暂不支持图像编码 " + enc)
    n = channels[enc]
    rows = np.frombuffer(msg.data, np.uint8).reshape(msg.height, msg.step)
    frame = rows[:, :msg.width*n].reshape(msg.height, msg.width, n)
    if enc == "bgr8":
        return frame.copy()
    return cv2.cvtColor(frame, {"rgb8": cv2.COLOR_RGB2BGR, "mono8": cv2.COLOR_GRAY2BGR,
                                "bgra8": cv2.COLOR_BGRA2BGR, "rgba8": cv2.COLOR_RGBA2BGR}[enc])


def demo(moved=False):
    frame = np.full((450, 800, 3), (205, 220, 235), np.uint8)
    cv2.rectangle(frame, (470, 120), (720, 360), (198, 92, 32), -1)
    cv2.circle(frame, (590 if moved else 170, 240), 54, (38, 45, 210), -1)
    return frame


class _Capture:
    def __init__(self, source):
        self.kind, self.name = source
        self.frame = None
        self.error = ""
        self.stop = threading.Event()
        self.touch = time.monotonic()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def active(self):
        return not self.stop.is_set() and time.monotonic() - self.touch < 15

    def put(self, frame):
        if frame is None:
            raise RuntimeError("无法读取画面")
        self.frame = time.monotonic(), frame

    def run(self):
        try:
            if self.kind != "USB":
                self.ros()
                return
            check = subprocess.run(["fuser", self.name], capture_output=True)
            if check.returncode != 1 or check.stderr:
                raise RuntimeError("设备已占用或无法确认空闲，请使用 ROS 图像话题")
            cap = cv2.VideoCapture(self.name, cv2.CAP_V4L2)
            try:
                while self.active():
                    ok, frame = cap.read()
                    self.put(frame if ok else None)
            finally:
                cap.release()
        except Exception as exc:
            self.error = str(exc)

    def ros(self):
        import rclpy
        from rclpy.executors import SingleThreadedExecutor
        from rclpy.qos import qos_profile_sensor_data
        from sensor_msgs.msg import Image, CompressedImage
        context = rclpy.context.Context()
        context.init(args=[])
        node = rclpy.create_node(f"cohands_view_{os.getpid()}_{id(self)}", context=context,
                                 start_parameter_services=False, enable_rosout=False)
        executor = SingleThreadedExecutor(context=context)
        try:
            node.create_subscription(Image if self.kind == "Image" else CompressedImage,
                                     self.name, lambda m: self.put(decode(m)), qos_profile_sensor_data)
            executor.add_node(node)
            while self.active():
                executor.spin_once(timeout_sec=0.15)
        finally:
            executor.shutdown()
            node.destroy_node()
            context.shutdown()

    def read(self):
        self.touch = time.monotonic()
        if self.error or not self.thread.is_alive():
            raise RuntimeError(self.error or "连接已释放，请重新连接")
        item = self.frame
        if not item or self.touch - item[0] > 2:
            raise RuntimeError("正在等待新画面")
        return item[1]


# Each browser session owns a lease. Only the capture thread opens the device.
_lock = threading.Lock()
_streams = {}


class Camera:
    def __init__(self, source):
        self.source = source
        self.closed = False
        self.touch = time.monotonic()
        with _lock:
            stream = _streams.get(source)
            if not stream or not stream.thread.is_alive() or stream.stop.is_set():
                if stream:
                    stream.thread.join(timeout=1)
                stream = _Capture(source)
                stream.clients = weakref.WeakSet()
                _streams[source] = stream
            self.stream = stream
            stream.clients.add(self)

    @property
    def frame(self):
        return self.stream.frame

    def read(self):
        if self.closed:
            raise RuntimeError("预览已断开，请重新连接")
        self.touch = time.monotonic()
        return self.stream.read()

    def close(self):
        with _lock:
            self.closed = True
            stream = self.stream
            stream.clients.discard(self)
            if not any(time.monotonic()-c.touch < 15 for c in stream.clients):
                stream.stop.set()
                stream.thread.join(timeout=1)
                if _streams.get(self.source) is stream and not stream.thread.is_alive():
                    del _streams[self.source]
