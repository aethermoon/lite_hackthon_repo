# 左圆右方 · ROS 2 Jazzy

在仓库根目录操作。模拟和实机共用同一套工作区、[轨迹入口](../lite_ws/src/lite_move_controller/lite_move_controller/lib/lite_move_controller/run_circle_square.py) 和随发行版提供的预编译库。视觉助手独立运行，不会自动启动这些脚本。

## 编译与验证

Ubuntu 24.04 上可使用 [ros2-bootstrap.sh](../tools/ros2-bootstrap.sh) 安装依赖并构建。脚本会更改系统软件源和依赖，已有环境可按根目录 README 单独使用 build.sh 和 check_build.sh。用 [ros2-verify.sh](../tools/ros2-verify.sh) 检查环境。未打包本机 ROS 域配置、密钥或标定数据。

## 模拟硬件

使用与实机和 VR 隔离的 ROS 域，确认没有其他控制程序运行。通过 [RViz 演示](../tools/demo-mock-rviz.sh) 查看双臂轨迹，或使用 [无界面模拟验证](../tools/verify-mock-sim.sh)。模拟结果不能替代实机验收。

## 实机

先阅读[原仓库实机说明](../README.md#在实机上运行左圆右方)和 [预检脚本](../tools/hw-preflight.sh)。[CAN 工具](../tools/can_up.sh) 支持指定多个接口，须按实际接线确认左右臂映射。[实机启动脚本](../tools/hw-bringup.sh) 会驱动机械臂。仅限现场人员确认工作区净空、急停可用、标定无误且 VR 遥操作已退出后使用。
