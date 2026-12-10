import http.client
import json
from pathlib import Path
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from bridge import AppError, Bridge, handler
from desktop import DesktopController, validate


class DesktopTests(unittest.TestCase):
    def setUp(self):
        self.now=10
        self.calls=[]
        self.state={"pid":100,"window":101,"x":0,"y":0,"width":800,"height":600,"imageWidth":800,"imageHeight":600,"treeHash":"example"}
        def runner(payload):
            self.calls.append(payload)
            if payload["operation"]=="observe": return {"status":"observed","state":dict(self.state),"imageWidth":800,"imageHeight":600,"image":{"mimeType":"image/jpeg","data":"test-image"},"accessibility":[]}
            return {"status":"performed","message":"Observe again; task completion is not confirmed."}
        self.controller=DesktopController(runner,lambda:self.now)
    def observe(self,app="wechat"):
        return self.controller.call("mac_desktop_observe",{"app":app})["observation_id"]
    def action(self,token,**patch):
        return {"app":"wechat","request_id":"desktop-action-001","observation_id":token,"action":"click","x":100,"y":200,**patch}
    def test_unknown_apps_and_arbitrary_code_are_rejected(self):
        for args in ({"app":"Terminal"},{"app":"wechat","script":"do shell script"},{"app":"com.tencent.xinWeChat"}):
            with self.assertRaises(ValueError): self.controller.call("mac_desktop_observe",args)
        self.assertEqual([],self.calls)
    def test_observation_metadata_is_not_model_controlled(self):
        token=self.observe()
        with self.assertRaises(ValueError): self.controller.call("mac_desktop_act",self.action(token,expected={"window":999}))
        result=self.controller.call("mac_desktop_act",self.action(token))
        self.assertEqual("performed",result["status"])
        self.assertEqual(self.state,self.calls[-1]["expected"])
    def test_observation_is_single_use(self):
        token=self.observe()
        self.controller.call("mac_desktop_act",self.action(token))
        result=self.controller.call("mac_desktop_act",self.action(token,request_id="another-action"))
        self.assertEqual("refused",result["status"])
        self.assertEqual(2,len(self.calls))
    def test_expired_observation_never_dispatches(self):
        token=self.observe();self.now+=31
        self.assertEqual("refused",self.controller.call("mac_desktop_act",self.action(token))["status"])
        self.assertEqual(1,len(self.calls))
    def test_observation_cannot_target_a_different_app(self):
        token=self.observe()
        self.assertEqual("refused",self.controller.call("mac_desktop_act",self.action(token,app="zoom"))["status"])
        self.assertEqual(1,len(self.calls))
    def test_new_observation_invalidates_old_one(self):
        previous=self.observe();latest=self.observe()
        self.assertEqual("refused",self.controller.call("mac_desktop_act",self.action(previous))["status"])
        self.assertEqual("performed",self.controller.call("mac_desktop_act",self.action(latest))["status"])
    def test_edge_outside_image_never_dispatches(self):
        for patch in ({"x":800},{"y":600}):
            token=self.observe();count=len(self.calls)
            self.assertEqual("refused",self.controller.call("mac_desktop_act",self.action(token,**patch))["status"])
            self.assertEqual(count,len(self.calls))
    def test_coordinate_validation(self):
        for patch in ({"x":-1},{"x":True},{"y":float("nan")},{"y":float("inf")}):
            with self.assertRaises(ValueError): validate("mac_desktop_act",self.action("observation",**patch))
    def test_unsafe_keys_and_control_text_are_rejected(self):
        base={"app":"wechat","request_id":"desktop-action-001","observation_id":"example"}
        for key in ("command-space","command-tab","command-q","delete_all"):
            with self.assertRaises(ValueError): validate("mac_desktop_act",{**base,"action":"key","key":key})
        for text in ("hello\nSend", "\t", "x"*2001, "password\x00"):
            with self.assertRaises(ValueError): validate("mac_desktop_act",{**base,"action":"type","text":text})
        validate("mac_desktop_act",{**base,"action":"type","text":"你好，明天见"})
    def test_moved_window_refusal_is_preserved(self):
        token=self.observe()
        self.controller.runner=lambda _: {"status":"refused","message":"The window moved. Observe again."}
        self.assertEqual("refused",self.controller.call("mac_desktop_act",self.action(token))["status"])
    def test_write_gating_and_receipt_prevent_reexecution(self):
        with tempfile.TemporaryDirectory() as directory:
            bridge=Bridge(Path(directory),"test-token",False)
            bridge.desktop=self.controller
            names=[tool["name"] for tool in bridge.tools()]
            self.assertIn("mac_desktop_observe",names)
            self.assertNotIn("mac_desktop_act",names)
            token=self.observe()
            with self.assertRaises(AppError): bridge.call("mac_desktop_act",self.action(token))
            bridge.allow_writes=True
            first=bridge.call("mac_desktop_act",self.action(token))
            self.assertEqual(first,bridge.call("mac_desktop_act",self.action(token)))
            self.assertEqual(2,len(self.calls))
    def test_mcp_observation_has_an_actual_image_content_block(self):
        with tempfile.TemporaryDirectory() as directory:
            bridge=Bridge(Path(directory),"test-token",True)
            bridge.desktop=self.controller
            server=ThreadingHTTPServer(("127.0.0.1",0),handler(bridge))
            thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
            try:
                connection=http.client.HTTPConnection("127.0.0.1",server.server_port)
                body={"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"mac_desktop_observe","arguments":{"app":"wechat"}}}
                connection.request("POST","/mcp",json.dumps(body),{"Authorization":"Bearer test-token","Content-Type":"application/json"})
                result=json.loads(connection.getresponse().read())["result"]
                self.assertFalse(result["isError"])
                self.assertEqual("image",result["content"][1]["type"])
                self.assertEqual("image/jpeg",result["content"][1]["mimeType"])
                metadata=json.loads(result["content"][0]["text"])
                self.assertIn("observation_id",metadata)
                self.assertNotIn("state",metadata)
                connection.close()
            finally: server.shutdown();server.server_close();thread.join()


if __name__=="__main__": unittest.main()
