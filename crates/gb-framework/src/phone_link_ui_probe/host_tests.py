#!/usr/bin/env python3
"""Owner binding of the actual Java collector, against tracked public-API stubs.

tests/android_phone_link_ui_probe.py covers traversal and reporting for the
original tablet. This covers other installations, where Android assigns a
different main user and target UID. No device or Google code runs.
"""
import ast
import pathlib
import subprocess
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
STUBS = HERE.parents[3] / "tests/android_terminal_ui_observer.py"
HARNESS = r'''package org.googlebook.port.phonelinkui;
import android.app.*;import android.os.*;import org.json.*;
public class OwnerHarness {
 static JSONObject run(int uid,String user,String target,boolean starts){
  Instrumentation.reset();android.os.Process.uid=uid;
  Instrumentation.target.users.unlocked=false; // Stop after binding; no UI poll.
  Bundle b=new Bundle();if(user!=null)b.putString("expected_user",user);if(target!=null)b.putString("expected_target_uid",target);
  PhoneLinkUiProbe p=new PhoneLinkUiProbe();p.onCreate(b);
  if(Instrumentation.starts!=(starts?1:0))throw new AssertionError(uid+"/"+user+"/"+target);
  if(starts)p.onStart();
  if(Instrumentation.finishes!=1||Instrumentation.automationCalls!=0)throw new AssertionError("lifecycle");
  return Instrumentation.resultObject;
 }
 static void bound(int uid,String user,String target,int expected){
  JSONObject r=run(uid,user,target,true);
  if(!r.get("status").equals("user_locked")||!r.get("android_user").equals(uid/100000)||!r.get("expected_target_uid").equals(expected))throw new AssertionError(r.toString());
 }
 static void refused(int uid,String user,String target){
  JSONObject r=run(uid,user,target,false);
  if(!r.get("status").equals("arguments_refused")||!r.get("expected_target_uid").equals(0))throw new AssertionError(r.toString());
 }
 public static void main(String[] a){
  bound(1010245,"10","1010131",1010131);
  bound(1110001,"11","1110131",1110131);
  bound(1110001,"11",null,1110128);       // Original tablet's callers.
  refused(1010245,"10",null);             // The pin is not a general default.
  refused(1010245,"10","1110128");        // Another user's instance.
  refused(1010245,"10","1001000");        // System UID, not an app.
  refused(1010245,"11",null);             // Launched for a different user.
  refused(1010245,"10","");
  refused(1010245,"10","01010131");
  refused(1010245,"10","99999999999");
  refused(10245,"0","10131");             // HSUM user 0 is never the owner.
 }
}'''


class OwnerBinding(unittest.TestCase):
    def test_collector_binds_only_the_resolved_main_user_and_target(self):
        tree = ast.parse(STUBS.read_text())
        sources = next(
            ast.literal_eval(n.value) for n in tree.body
            if isinstance(n, ast.Assign) and getattr(n.targets[0], "id", None) == "SOURCES")
        sources = {k: v for k, v in sources.items() if "terminaluiobserver/" not in k}

        def extend(name, old, new):
            self.assertIn(old, sources[name])
            sources[name] = sources[name].replace(old, new)

        extend("android/content/Context.java", "port.terminaluiobserver", "port.phonelinkui")
        extend("android/graphics/Rect.java", "public int width()",
               "public int height(){return bottom-top;}public int width()")
        extend("android/view/accessibility/AccessibilityNodeInfo.java", "public int getChildCount()",
               "public CharSequence getContentDescription(){return null;}"
               "public boolean isVisibleToUser(){return true;}public int getChildCount()")
        sources["org/googlebook/port/phonelinkui/OwnerHarness.java"] = HARNESS
        with tempfile.TemporaryDirectory(prefix="gb-phone-owner-") as tmp:
            base = pathlib.Path(tmp)
            paths = [str(HERE / "PhoneLinkUiProbe.java")]
            for name, text in sources.items():
                path = base / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")
                paths.append(str(path))
            subprocess.run(["javac", "-encoding", "UTF-8", "-d", tmp, *paths], check=True, timeout=60)
            subprocess.run(["java", "-cp", tmp, "org.googlebook.port.phonelinkui.OwnerHarness"],
                           check=True, timeout=30)


if __name__ == "__main__":
    unittest.main()
