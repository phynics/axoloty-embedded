# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Exercise the duplex capture on a private pseudo-terminal only."""
import os, pty, subprocess, sys, select, re, time, termios, json

if len(sys.argv) > 1:
    # The driver invokes this script as fake esptool against our own slave.
    assert sys.argv[1:4] == ["--chip","esp32c6","--port"]
    assert sys.argv[4].startswith("/dev/pts/")
    fd = os.open(sys.argv[4],os.O_RDWR | os.O_NOCTTY)
    attrs = termios.tcgetattr(fd)
    attrs[6][termios.VMIN] = 0
    termios.tcsetattr(fd,termios.TCSANOW,attrs)
    os.write(fd,b"fake boot command\n")
    sys.exit(0)

master, slave = pty.openpty()
program = """
import assert from 'node:assert/strict';
const rig = process.env.RIG;
const {arm} = await import(rig+'/tty.mjs');
const {createSensor} = await import(rig+'/serial.mjs');
const {drainSerial} = await import(rig+'/../../serial-tools.mjs');
const {hostMilliseconds:now} = await import(rig+'/../capture.mjs');
const events = [], log = (name,row) => events.push({name,row});
const sensor = createSensor({emit:log});
const close = await arm({port:process.argv[1],esp:process.argv[2],drainSerial,sensor,now,log,
 booted:()=>events.some(e=>e.row.kind==='boot'),check:()=>{},fault:r=>assert.fail(r)});
await new Promise(r=>setTimeout(r,2100));
close();
assert.ok(!JSON.stringify(events).includes('wifi'));
const pongs = events.filter(e=>e.row.event==='sensor-pong');
assert.ok(pongs.length>=2 && pongs.every(e=>e.row.sentAt<=e.row.at));
console.log('PTY pongs',pongs.length);
"""
here = os.path.dirname(os.path.abspath(__file__))
p = subprocess.Popen(["node","--input-type=module","-e",program,os.ttyname(slave),__file__],
                     env=dict(os.environ,RIG=here))
try:
    assert select.select([master],[],[],5)[0]
    assert os.read(master,200) == b"fake boot command\n"
    assert not select.select([master],[],[],.65)[0], "ping before boot"
    with open(os.path.join(here,"fixtures","probe-serial.txt"),"rb") as f:
        boot = f.readline()
    os.write(master, b"I wifi: unrelated\r\n"+boot[:20])
    time.sleep(.01)
    os.write(master,boot[20:])
    stamp = json.loads(boot)["atUs"]
    for _ in range(3):
        assert select.select([master],[],[],2)[0]
        line = os.read(master,100)
        assert re.fullmatch(rb"\?[0-9a-f]{8}\n",line), line
        if _ == 0:
            assert not select.select([master],[],[],.55)[0], "second ping with no reply"
        stamp += 500000
        os.write(master,b"!"+line[1:-1]+b","+str(stamp).encode()+b"\r\n")
    assert p.wait(timeout=4)==0
finally:
    if p.poll() is None:
        p.terminate()
        p.wait()
    os.close(master)
    os.close(slave)
