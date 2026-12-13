# codexers 机器人视觉助手

## 双臂机器人技术路线

[![ROS 2 运动验证、VR 遥操作、视觉辅助与任务验收](roadmap.png)](roadmap.png)

[查看左圆右方编译与运行说明](CIRCLE_SQUARE.md)

## 安装与启动

在 Ubuntu 24.04、Python 3.12 和 ROS 2 Jazzy 环境开发。需要 python3-venv 和 psmisc 提供的 fuser。

```bash
# 从仓库根目录启动
cd codexers
./start.sh
```

打开 http://127.0.0.1:8501 。首次启动自动建立虚拟环境并安装依赖。下载慢时可运行 `PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple ./start.sh`。用 PORT 环境变量切换端口。前台运行时按 Ctrl+C 退出。

1. 优先选择 VR 已共享的 ROS 2 Image 或 CompressedImage 话题。与发布端使用相同的 ROS_DOMAIN_ID 和中间件环境，必要时重新扫描。支持 RGB8、BGR8、RGBA8、BGRA8、mono8 和常规 JPEG/PNG 压缩图。默认加载 Jazzy，其他版本请先在兼容的 Python 环境加载 ROS。
2. USB 列表显示各接口的首个视频节点。确认相机空闲再连接。fuser 只能检查当前可见的进程，无法保证后续没有其他程序争用。VR 要直接访问同一设备时请先断开。预览约每秒刷新 8 次。模拟桌面可用开关切换前后画面。
3. 设置兼容 OpenAI Chat Completions 的完整地址、支持多图输入的模型和密钥。可通过 VISION_URL、VISION_MODEL、VISION_KEY 提供默认值。本机服务可用 HTTP，远程需要 HTTPS。授权后手动识别或开启自动识别，每次成功分析结束约 10 秒后再取一帧，会消耗 API 额度。取消授权不会撤回已发出的请求。
4. 输入具体的可见目标，点击记录操作前画面，阅读指导，在独立 VR 系统中人工操作。保持视角一致，点击拍摄操作后画面。切换来源或编辑任务会清空记录。仅依据二维图像推断，遮挡、深度和抓取稳定性需要人工复核。应用不保存截图文件，外部服务的数据留存由该服务决定。
5. 运行 `.venv/bin/python -m unittest -v` 检查图像解码、模拟场景和模拟接口流程。测试不访问外部模型。

程序不发布机器人控制指令，不修改标定或 VR 项目。

## 实时抓取指导

在仓库根目录执行 `source tools/env.sh` 可沿用团队的 ROS 2 域设置。直接使用 USB 或模拟桌面时可跳过这步。视控模块独立运行，无需编译机器人控制包。

1. 选择彩色图像话题或 USB 彩色节点。D435i 测试机使用 /dev/video8，重新插拔后编号可能变化。同一服务内的多个页面可以共享预览。
2. 在操作任务中填写唯一目标，例如“蓝色盒子旁的红色方块”。模型需要支持图片输入和坐标定位。使用 DeepSeek 时可填写 `https://api.deepseek.com/chat/completions` 和 `deepseek-flash`，密钥在页面输入。请勿提交密钥和截图。
3. 授权后开启“持续发送截图并跟踪爪尖”。定位间隔默认 3 秒，等待响应时不会并发请求。关闭跟踪后停止发起新的定位请求。连续三次定位请求失败后需重新开启。
4. 蓝色标记两爪尖和中点，绿色标记目标。模型两次定位之间使用 OpenCV 模板匹配，页面刷新目标间隔为 80 毫秒，实际速度受硬件和网络影响。标记偏离或遮挡时暂停操作。画面上下方向不代表机械臂的升降方向。收爪前人工确认高度、间距及目标位置。

## 代码与测试

| 文件 | 职责 |
|---|---|
| app.py | 网页、会话及授权 |
| camera.py | ROS 2、USB 共享采集与模拟画面 |
| vision.py | 图片编码、模型请求与接口错误处理 |
| tracking.py | 爪尖定位、模板跟踪及方向提示 |
| test_app.py、test_tracking.py | 模拟接口、图像处理及界面流程测试 |

在本目录安装依赖后运行 `.venv/bin/python -m unittest -v`。模拟测试不验证实际模型定位精度。

## 双臂轨迹演示

[左圆右方 · ROS 2 编译、模拟验证与实机入口](CIRCLE_SQUARE.md)
