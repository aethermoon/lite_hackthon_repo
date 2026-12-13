import os
import glob
import time
from concurrent.futures import ThreadPoolExecutor

import streamlit as st

from camera import Camera, demo, discover
from vision import analyze, jpeg
from tracking import Live

st.set_page_config(page_title="CoHands AI · 视觉助手", layout="wide")
s = st.session_state
s.setdefault("pool", ThreadPoolExecutor(max_workers=1))
s.setdefault("camera", None)
s.setdefault("job", None)


def reset_live():
    live = s.pop("tracking", None)
    if live and live.pending:
        live.pending.cancel()


def clear():
    reset_live()
    for k in ("before", "after", "guide", "verdict", "scene", "failure"):
        s.pop(k, None)
    s.next_run = 0


def close():
    if s.camera:
        s.camera.close()
    s.camera = None
    clear()


def video_nodes():
    return sorted(glob.glob("/dev/video[0-9]*"))


@st.fragment(run_every=2)
def watch_usb():
    if video_nodes() != s.get("nodes"):
        st.warning("视频设备已变化。点击「重新扫描设备」更新来源，当前预览将断开。")


with st.sidebar:
    st.title("CoHands AI")
    busy = s.job is not None
    if st.button("重新扫描设备", disabled=busy) or "devices" not in s:
        close()
        s.nodes = video_nodes()
        s.devices, s.status = discover()
    s.setdefault("nodes", video_nodes())
    watch_usb()
    label = st.selectbox("图像来源", list(s.devices), on_change=close, disabled=busy)
    source = s.devices[label]
    usb = [name for name, item in s.devices.items() if item[0] == "USB"]
    if not usb:
        st.warning("Ubuntu 未发现 USB 视频输入，请检查相机数据线和供电。")
    elif all("ASUS" in name for name in usb):
        st.info("目前仅检测到 ASUS 摄像头。若头顶相机是另一台设备，请检查其连接。")
    else:
        st.caption(f"检测到 {len(usb)} 路 USB 视频输入")
    st.caption(s.status or "已发现 ROS 2 图像话题")
    simulated = source[0] == "demo"
    moved = simulated and st.toggle("模拟移动红色圆片")
    if not simulated:
        if source[0] == "USB":
            st.caption("USB 预览会占用设备。VR 需要该相机时请先断开。")
        if s.camera:
            st.button("断开预览", on_click=close)
        elif st.button("连接预览"):
            s.camera = Camera(source)
            st.rerun()
    st.divider()
    st.subheader("视觉模型")
    url = st.text_input("Chat Completions 完整地址", os.getenv("VISION_URL", "https://api.openai.com/v1/chat/completions"), disabled=busy)
    model = st.text_input("模型", os.getenv("VISION_MODEL", "gpt-4o-mini"), disabled=busy)
    key = st.text_input("API Key", type="password", disabled=busy) or os.getenv("VISION_KEY", "")
    config = (url.strip(), model.strip(), key.strip())
    if key.strip() and "api.openai.com" in url and model.strip().lower().startswith("qwen"):
        st.warning("当前仍是 OpenAI 地址，请先切换到百炼对应地域的接口。")
    if st.button("测试 API（仅发送模拟图，可能计费）", disabled=busy or not key.strip()):
        try:
            analyze(config, "仅回复 OK", [jpeg(demo())])
            st.success("视觉接口调用成功")
        except Exception as exc:
            st.error(str(exc) if type(exc) is ValueError else "接口连接或响应异常")
    consent = st.checkbox("允许向上述 API 发送任务和截图，可能产生费用")
    auto = st.toggle("每 10 秒自动识别场景", disabled=not consent) and consent
    st.caption("仅在本次会话中保留截图。请确认所选服务可信。")

st.title("机器人视觉助手")
st.caption("只读预览  /  方位以画面为准  /  VR 操作由人执行，模型判断需人工复核")
task = st.text_input("操作任务", placeholder="输入抓取物体，例如左侧的红色方块", disabled=busy, on_change=clear).strip()
left, right = st.columns([1.55, 1])


def snapshot():
    return demo(moved) if simulated else s.camera.read()


def submit(kind):
    try:
        current = jpeg(snapshot())
        if kind == "guide":
            clear()
            s.before = current
        if kind == "verdict":
            s.after = current
            s.pop("verdict", None)
        frames = [s.before, current] if kind == "verdict" else [current]
        s.pop("failure", None)
        s.job = (kind, s.pool.submit(analyze, config, "" if kind == "scene" else task, frames))
        st.rerun(scope="app")
    except RuntimeError as exc:
        st.warning(str(exc))


connected = simulated or s.camera is not None
ready = connected and consent and bool(model.strip() and url.strip())


with right:
    st.subheader("实时抓取指导")
    enabled = ready and bool(task) and not busy
    if not enabled:
        s.live_toggle = False
    live = st.toggle("持续发送截图并跟踪爪尖", disabled=not enabled,
                     key="live_toggle", on_change=reset_live) and enabled
    if not enabled and not busy:
        st.caption("连接预览、填写操作任务并授权发送截图后可开启。")
    if live:
        auto = False
        interval = st.select_slider("模型定位最短间隔（秒）", [1, 2, 3, 5, 10], value=3)
        st.caption(f"每分钟最多约 {60//interval} 次付费请求。已暂停自动场景识别。")
        st.caption("蓝色为两爪尖及中点，绿色为目标。上下左右均指画面方向，无法判断实际高度。标记偏离时请停止操作。")
        if s.get("tracking_config") != config:
            reset_live()
            s.tracking_config = config
        if "tracking" not in s:
            s.tracking = Live()
    else:
        reset_live()
        s.pop("tracking_config", None)


@st.fragment(run_every=(0.08 if live else 0.12) if connected else None)
def preview():
    if not connected:
        st.info("在左侧连接图像来源，或选择模拟桌面。")
        return
    try:
        frame = snapshot()
        if live:
            if not simulated and time.monotonic() - s.camera.frame[0] > .45:
                raise RuntimeError("画面延迟，请暂停移动")
            frame, action = s.tracking.update(s.pool, config, task, frame, interval)
            st.subheader(action)
        st.image(frame, channels="BGR", width="stretch")
    except RuntimeError as exc:
        if live:
            reset_live()
            s.tracking = Live()
        st.warning(str(exc))


with left:
    preview()
    if st.button("识别当前场景", disabled=live or busy or not ready):
        submit("scene")
    if s.get("scene"):
        st.markdown(s.scene)
    if s.get("before"):
        a, b = st.columns(2)
        a.image(s.before, caption="操作前")
        if s.get("after"):
            b.image(s.after, caption="操作后")


@st.fragment(run_every=0.6 if busy or auto else None)
def monitor():
    if s.job:
        kind, future = s.job
        if not future.done():
            st.info("模型正在分析截图…")
            return
        s.job = None
        try:
            result = future.result()
            if connected:
                s[kind] = result
        except Exception as exc:
            s.failure = str(exc) if type(exc) is ValueError else "模型连接或响应异常，请检查接口及网络"
        s.next_run = time.monotonic() + 10
        st.rerun(scope="app")
    elif auto and ready and not s.get("failure") and time.monotonic() >= s.get("next_run", 0):
        submit("scene")


with right:
    st.subheader("VR 操作指导")
    if not consent:
        st.caption("配置视觉 API 并授权发送截图后可分析画面。")
    if st.button("记录操作前画面并生成指导", type="primary", disabled=live or busy or not ready or not task):
        submit("guide")
    if not live and s.get("guide"):
        st.markdown(s.guide)
    st.divider()
    st.subheader("任务验收")
    if st.button("拍摄操作后画面并对比", disabled=live or busy or not ready or not s.get("before")):
        submit("verdict")
    if s.get("verdict"):
        st.markdown(s.verdict)
    if s.get("failure"):
        st.error(s.failure + "。自动分析已暂停，可手动重试。")
    monitor()
    st.button("清空分析记录", on_click=clear, disabled=busy or live)
