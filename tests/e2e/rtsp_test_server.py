#!/usr/bin/env python3
"""RTSP test camera for the end-to-end check: rtsp://<host>:8556/test.

Serves a live videotestsrc pattern as H.264 (640x360, 15 fps), encoded with
openh264enc from gstreamer1.0-plugins-bad, so no GPL plugins are needed.

Packages (the same names on Ubuntu 24.04 and Debian 12):
  python3-gi gir1.2-gst-rtsp-server-1.0 gstreamer1.0-plugins-base
  gstreamer1.0-plugins-good gstreamer1.0-plugins-bad
"""
import gi

gi.require_version("Gst", "1.0")
gi.require_version("GstRtspServer", "1.0")
from gi.repository import GLib, Gst, GstRtspServer  # noqa: E402

Gst.init(None)
server = GstRtspServer.RTSPServer()
server.set_service("8556")
factory = GstRtspServer.RTSPMediaFactory()
factory.set_launch(
    "( videotestsrc is-live=true pattern=ball "
    "! video/x-raw,format=I420,width=640,height=360,framerate=15/1 "
    "! openh264enc bitrate=800000 gop-size=30 "
    "! h264parse ! rtph264pay name=pay0 pt=96 config-interval=1 )"
)
factory.set_shared(True)
server.get_mount_points().add_factory("/test", factory)
server.attach(None)
print("RTSP test camera on rtsp://0.0.0.0:8556/test", flush=True)
GLib.MainLoop().run()
