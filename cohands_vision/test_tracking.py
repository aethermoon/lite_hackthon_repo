import unittest
from unittest.mock import patch
import numpy as np
from tracking import Tracker, gray, locate, Live
from concurrent.futures import ThreadPoolExecutor

class TrackingTests(unittest.TestCase):
    def setUp(self):
        self.frame = np.zeros((480,640,3), np.uint8)
        self.points = np.array([[160,200],[240,200],[360,200]])
        rng = np.random.default_rng(8)
        for x,y in self.points:
            self.frame[y-15:y+15,x-15:x+15] = rng.integers(0,256,(30,30,3))
        self.norm = self.points/[640,480]

    def test_motion_loss(self):
        t = Tracker(gray(self.frame), self.norm)
        for i in range(9):
            f = self.frame.copy()
            f[:,:300] = 0
            for x in (160,240):
                f[:,x+20*i-15:x+20*i+15] = self.frame[:,x-15:x+15]
            t.follow(gray(f))
            msg = t.render(f,i)[1]
            self.assertIn("向右" if i<8 else "保持", msg)
        self.assertIn("收爪", t.render(f,9)[1])
        with self.assertRaises(ValueError):
            t.follow(gray(f*0))

    @patch("tracking.analyze",return_value='{"tips":[[250,417],[375,417]],"target":[563,417]}')
    def test_live(self, api):
        live=Live()
        with ThreadPoolExecutor(1) as pool:
            def step():
                return live.update(pool, (), "积木", self.frame, 3)[1]
            self.assertIn("暂停", step())
            live.pending.result()
            self.assertIn("向右", step())
            self.assertEqual(api.call_count,1)
        for invalid in ["null", "{}", '{"tips":[[2,3],[3,4]],"target":[1001,0]}']:
            api.return_value=invalid
            with self.assertRaises(ValueError):
                locate((), "积木", self.frame)

    def test_directions(self):
        t = Tracker(gray(self.frame), self.norm)
        for point,word in [((100,200),"向左"),((200,100),"向上"),((200,300),"向下"),((300,200),"向右")]:
            t.points[2] = point
            self.assertIn(word,t.render(self.frame,0)[1])

    @patch("camera.discover", return_value=({"模拟": ("demo", "")}, "测试"))
    @patch("tracking.analyze",return_value="null")
    def test_switch(self, api, discover):
        from streamlit.testing.v1 import AppTest
        app=AppTest.from_file("app.py", default_timeout=10).run()
        app.checkbox[0].check().run()
        next(x for x in app.text_input if x.label=="操作任务").set_value("圆片").run()
        app.toggle(key="live_toggle").set_value(True).run()
        self.assertFalse(app.exception)
        with self.assertRaises(ValueError):
            app.session_state["tracking"].pending.result()
        app.run()
        app.toggle(key="live_toggle").set_value(False).run()
        self.assertFalse(app.exception)
        self.assertNotIn("tracking",app.session_state)
        self.assertEqual(api.call_count,1)
