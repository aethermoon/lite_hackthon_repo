import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from streamlit.testing.v1 import AppTest
from camera import decode, demo
from vision import jpeg


class Tests(unittest.TestCase):
    def test_forbidden(self):
        from vision import api_error
        for code, hint in [("AllocationQuota.FreeTierOnly", "免费额度"),
                           ("Arrearage", "欠费"), ("AccessDenied", "权限")]:
            response = SimpleNamespace(status_code=403, json=lambda: {
                "error": {"code": code, "message": "sk-private"}})
            result = api_error(response)
            self.assertIn(hint, result)
            self.assertIn(code, result)
            self.assertNotIn("sk-private", result)

    def test_decode(self):
        msg = SimpleNamespace(height=1, width=1, encoding="rgb8", step=4, data=bytes([1,2,3,0]))
        self.assertEqual(decode(msg).tolist(), [[[3,2,1]]])
        self.assertEqual(decode(SimpleNamespace(data=jpeg(demo()))).shape, demo().shape)

    @patch("camera.discover", return_value=({"模拟": ("demo", "")}, "测试"))
    @patch("vision.requests.post")
    def test_flow(self, post, discover):
        post.return_value.status_code = 200
        post.return_value.json.return_value = {"choices":[{"message":{"content":"模拟结果"}}]}
        app = AppTest.from_file("app.py", default_timeout=10).run()
        def click(name):
            next(b for b in app.button if name in b.label).click().run()
            time.sleep(.1)
            app.run()
            assert not app.exception
        assert not app.exception
        assert not post.called
        app.checkbox[0].check().run()
        next(x for x in app.text_input if x.label=="操作任务").set_value("移动红色圆片").run()
        click("识别当前")
        self.assertEqual(app.session_state["scene"], "模拟结果")
        click("记录操作")
        self.assertEqual(app.session_state["guide"], "模拟结果")
        next(x for x in app.toggle if "模拟移动" in x.label).set_value(True).run()
        click("拍摄操作")
        self.assertEqual(app.session_state["verdict"], "模拟结果")
        content = post.call_args.kwargs["json"]["messages"][1]["content"]
        self.assertEqual(len(content), 3)
        self.assertNotEqual(content[1], content[2])
