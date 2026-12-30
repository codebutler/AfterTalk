#!/usr/bin/env python3
"""Explore only (temporary): boot System 7.5.5 and record what is there."""
import subprocess, sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from live_mac import *

aft = sys.argv[1]; work = Path("/tmp/aft-live"); work.mkdir(exist_ok=True)
shots = work / "shots"; share = work / "share"; prints = work / "prints"
share.mkdir(exist_ok=True); prints.mkdir(exist_ok=True)
(share / "Hello.txt").write_text("hello from aftertalk\r")
(share / "Payload.bin").write_bytes(os.urandom(300000))
net = Network(); net.__enter__()
servers = []
mac = Mac("system-7.5.5", net, work, Path("/tmp/aft-assets"), shots, 71)
try:
    mac.prepare()
    print(subprocess.run(f"file {mac.disk}; ls -l {mac.disk}; hmount {mac.disk}; hls -la; hls -la ':System Folder:Startup Items'; hls -la ':System Folder:Extensions'; hls -la ':System Folder:Control Panels'; hls -la ':System Folder:Apple Menu Items'; humount", shell=True, capture_output=True, encoding='mac_roman').stdout)
    # AppleTalk active on the printer port
    x = bytearray(256)
    x[0x0c:0x10] = b"NuMc"; x[0x01] = 0x80
    x[0x10:0x20] = bytes([0xa8,0,0,0x21,0xcc,0x0a,0xcc,0x0a,0,0,0,0,0,2,0x63,0]); x[0x08:0x0c] = bytes([0x13,0x88,0,0xcc]); x[0x77] = 1
    x[0xe0:0xe4] = bytes([0, 0xf1, 0, 0x0a])
    (mac.dir / ".basilisk_ii_xpram").write_bytes(x)
    subprocess.run("ls -la /usr/share/BasiliskII; BasiliskII --help | head -40", shell=True)
    servers.append(Server("afp", [aft, "--log-level", "debug", "afp", "serve", "--name", "AfterTalk", "--volume", f"{share}:AfterTalk Shared", "--interface", net.add_host_port("aftfs")], work/"afp.log"))
    servers.append(Server("print", [aft, "--log-level", "debug", "print", "--interface", net.add_host_port("aftpr"), "serve", "--no-pdf", "--output-dir", str(prints)], work/"print.log"))
    dump = subprocess.Popen(["tcpdump", "-i", net.bridge, "-w", str(work/"net.pcap"), "-U"], stderr=subprocess.DEVNULL)
    mac.boot(); 
    for i in range(6):
        time.sleep(8); mac.screenshot(f"boot{i}")
    mac.drag((18, 10), (48, 106)); time.sleep(4); mac.screenshot("chooser")
    mac.click(150, 104); time.sleep(3); mac.screenshot("appleshare")
    mac.key("Return"); time.sleep(5); mac.screenshot("list")
    mac.click(380, 110); time.sleep(1); mac.key("Return"); time.sleep(5); mac.screenshot("login")
    mac.key("Return"); time.sleep(5); mac.screenshot("volumes")
    mac.key("Return"); time.sleep(5); mac.screenshot("mounted")
finally:
    subprocess.run(f"ls -la {mac.dir}; cat {mac.dir}/*.log; ip -br link; tail -c 3000 {work}/afp.log; tail -c 1500 {work}/print.log; tcpdump -nr {work}/net.pcap 2>/dev/null | head -60; hexdump -C {mac.dir}/.basilisk_ii_xpram | head -20", shell=True)
    mac.stop()
    for s in servers: s.stop()
    print_screenshots(sorted(shots.glob("*.png")))
