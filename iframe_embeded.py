"""Python inference API for the Flutter waste camera."""

import json
import logging
import os
import socket
import threading
import time
from pathlib import Path

import cv2
import numpy as np
import torch
from flask import Flask, Response, jsonify, request
from flask_cors import CORS
from ultralytics import YOLO

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s",
)
logger = logging.getLogger("binthere.arduino")

# Written by build_dataset.py: detailed class name -> bin
BIN_BY_CLASS = json.loads(
    (Path(__file__).parent / "bin_by_class.json").read_text()
)

MODEL_PATH = Path(os.getenv(
    "WASTE_DETECTION_MODEL",
    "runs/detect/waste_detailed-8/weights/best.pt",
))
DEVICE = os.getenv("WASTE_DEVICE")
if DEVICE is None:
    DEVICE = "0" if torch.cuda.is_available() else "cpu"
CONFIDENCE = float(os.getenv("WASTE_CONFIDENCE", "0.35"))
IMAGE_SIZE = int(os.getenv("WASTE_IMAGE_SIZE", "512"))
ARDUINO_PORT = os.getenv("WASTE_ARDUINO_PORT")
ARDUINO_BAUD = int(os.getenv("WASTE_ARDUINO_BAUD", "9600"))
SERVO_CONFIDENCE = float(os.getenv("WASTE_SERVO_CONFIDENCE", "0.60"))
SERVO_CONFIRM_FRAMES = int(os.getenv("WASTE_SERVO_CONFIRM_FRAMES", "1"))
SERVO_COOLDOWN_SECONDS = float(os.getenv("WASTE_SERVO_COOLDOWN", "0"))
SERVO_CLOSE_SECONDS = float(os.getenv("WASTE_SERVO_CLOSE_SECONDS", "5.0"))
SERVO_COMMAND_BY_BIN = {
    "biodegradable": "BIO",
    "non_biodegradable": "NONBIO",
    "residual_special_waste": "RESIDUAL",
}
PORT = int(os.getenv("WASTE_PORT", os.getenv("PORT", "5000")))
SSL_CERT = os.getenv("SSL_CERT")  # optional: real cert (e.g. from mkcert)
SSL_KEY = os.getenv("SSL_KEY")

APP_PAGE = r"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
  <meta name="theme-color" content="#101713">
  <title>BinThere</title>
  <style>
    *{box-sizing:border-box}html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#080b09;color:#fff;font:15px system-ui,sans-serif}
    #camera,#boxes{position:absolute;inset:0;width:100%;height:100%}#camera{object-fit:contain;background:#080b09}#boxes{pointer-events:none}
    .shade{position:absolute;inset:0;pointer-events:none;background:linear-gradient(#0007,transparent 24%,transparent 55%,#000c)}
    header{position:absolute;left:50%;width:min(900px,100%);transform:translateX(-50%);padding:0 16px}
    header{top:env(safe-area-inset-top,0);height:60px;display:flex;align-items:center;gap:10px}.brand{font-weight:800;font-size:18px}.spacer{flex:1}
    .pill,.arduino,.result{background:#101713dd;border:1px solid #ffffff24;backdrop-filter:blur(12px)}
    .pill{border-radius:24px;padding:7px 11px;font-size:10px;font-weight:800;letter-spacing:.5px}.dot{display:inline-block;width:8px;height:8px;border-radius:50%;background:#f5ae43;margin-right:6px}.green{background:#72e39b}.red{background:#ff7777}
    button{color:white;background:#ffffff18;border:1px solid #ffffff40;border-radius:14px;padding:11px 15px;font:inherit;font-weight:700;cursor:pointer}button:disabled{opacity:.4}
    .bottom-ui{position:absolute;left:50%;bottom:env(safe-area-inset-bottom,0);transform:translateX(-50%);width:min(900px,100%);padding:0 16px;display:flex;flex-direction:column;gap:8px}
    .result,.arduino,footer{position:relative;left:auto;bottom:auto;transform:none;width:100%}
    .result{border-radius:20px;padding:15px 18px;display:flex;align-items:center;gap:12px}.result strong{display:block;font-size:18px}.muted{color:#ffffffaa;font-size:12px;margin-top:4px}.spinner{width:18px;height:18px;border:2px solid #ffffff55;border-top-color:#fff;border-radius:50%;animation:spin .8s linear infinite}@keyframes spin{to{transform:rotate(360deg)}}
    .arduino{border-radius:16px;padding:10px 12px}.arduino-head{display:flex;align-items:center;gap:8px;font-size:12px;font-weight:800}.arduino-head .spacer{flex:1}.last{font-size:10px;color:#ffffffaa;margin-top:5px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.bins{display:flex;gap:6px;margin-top:8px}.bin{flex:1;min-width:0;background:#0005;border-radius:9px;padding:6px 8px}.bin b{display:block;font-size:9px;color:#ffffff88}.bin span{display:block;font-size:10px;font-weight:800;margin-top:3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    footer{height:68px;display:flex;align-items:center;gap:10px}.toast{position:absolute;top:75px;left:50%;transform:translate(-50%,-12px);opacity:0;transition:.2s;background:#202720f2;border:1px solid #ffffff30;border-radius:14px;padding:11px 16px;max-width:calc(100% - 28px);font-size:13px;pointer-events:none}.toast.show{opacity:1;transform:translate(-50%,0)}
    .error{color:#ffc06b}.hidden{display:none!important}.permission{position:absolute;inset:0;display:grid;place-content:center;text-align:center;padding:24px;gap:12px;background:#080b09eF}.permission p{max-width:420px;color:#ffffffbd}.permission button{justify-self:center;background:#327a50}
    @media(max-height:600px){.bottom-ui{gap:5px}.result{padding:10px 14px}.arduino{padding:7px 10px}.bin{padding:4px 6px}footer{height:54px}button{padding:8px 11px}}
  </style>
</head>
<body>
  <video id="camera" autoplay playsinline muted></video><canvas id="boxes"></canvas><div class="shade"></div>
  <header><span style="color:#75d79c">♻</span><span class="brand">BinThere</span><span class="spacer"></span><span class="pill"><i id="pythonDot" class="dot"></i><span id="pythonState">CONNECTING</span></span><button id="settings" title="Camera and server status">⚙</button></header>
  <div class="bottom-ui">
    <section class="result"><div><strong id="resultTitle">Starting camera…</strong><div id="resultSubtitle" class="muted">Waiting for camera permission</div></div><span class="spacer"></span><span id="spinner" class="spinner"></span></section>
    <section class="arduino"><div class="arduino-head"><span>▣</span><span>Arduino signal</span><span class="spacer"></span><span id="arduinoState">CHECKING</span></div><div id="arduinoLast" class="last">Checking serial connection…</div><div class="bins"><div class="bin"><b>BIO</b><span id="bioState">UNKNOWN</span></div><div class="bin"><b>NONBIO</b><span id="nonbioState">UNKNOWN</span></div><div class="bin"><b>RESIDUAL</b><span id="residualState">UNKNOWN</span></div></div></section>
    <footer><button id="pause">Pause scan</button><button id="switch">Switch camera</button><span class="spacer"></span><button id="retry" class="hidden">Retry camera</button></footer>
  </div>
  <div id="toast" class="toast"></div>
  <div id="permission" class="permission hidden"><strong id="cameraError">Camera access is needed to scan waste.</strong><p>Allow camera access for this page, then retry. Camera access requires HTTPS or localhost.</p><button id="permissionRetry">Start camera</button></div>
<script>
const video=document.querySelector('#camera'),canvas=document.querySelector('#boxes'),ctx=canvas.getContext('2d');
const el=id=>document.getElementById(id);let stream=null,paused=false,busy=false,facing='environment',lastAction=null,lastError=null,hasArduinoStatus=false,toastTimer=null;
function toast(message,error=false){const node=el('toast');node.textContent=message;node.classList.toggle('error',error);node.classList.add('show');clearTimeout(toastTimer);toastTimer=setTimeout(()=>node.classList.remove('show'),3200)}
function resizeCanvas(){const dpr=window.devicePixelRatio||1;canvas.width=Math.round(innerWidth*dpr);canvas.height=Math.round(innerHeight*dpr);ctx.setTransform(dpr,0,0,dpr,0,0);drawBoxes(window.currentDetections||[])}
function drawBoxes(items){window.currentDetections=items;ctx.clearRect(0,0,innerWidth,innerHeight);if(!video.videoWidth||!video.videoHeight)return;const scale=Math.min(innerWidth/video.videoWidth,innerHeight/video.videoHeight),ox=(innerWidth-video.videoWidth*scale)/2,oy=(innerHeight-video.videoHeight*scale)/2;for(const d of items){if(!Array.isArray(d.box)||d.box.length!==4)continue;const [x1,y1,x2,y2]=d.box.map(Number),x=ox+x1*scale,y=oy+y1*scale,w=(x2-x1)*scale,h=(y2-y1)*scale,color=d.bin==='biodegradable'?'#54c982':d.bin==='residual_special_waste'?'#e59b4a':'#55a6d2';ctx.strokeStyle=color;ctx.lineWidth=3;ctx.strokeRect(x,y,w,h);const label=`${(d.bin||d.label||'waste').replaceAll('_',' ')} ${Math.round(d.conf*100)}%`;ctx.font='bold 13px system-ui';const tw=ctx.measureText(label).width+14;ctx.fillStyle=color;ctx.fillRect(x,Math.max(0,y-25),tw,24);ctx.fillStyle='#fff';ctx.fillText(label,x+7,Math.max(17,y-8))}}
async function startCamera(){try{if(stream)stream.getTracks().forEach(t=>t.stop());stream=await navigator.mediaDevices.getUserMedia({audio:false,video:{facingMode:{ideal:facing},width:{ideal:640},height:{ideal:480}}});video.srcObject=stream;await video.play();el('permission').classList.add('hidden');el('resultTitle').textContent='Looking for waste…';el('resultSubtitle').textContent='Camera ready · Python analysis';scheduleAnalysis(0)}catch(e){el('permission').classList.remove('hidden');el('cameraError').textContent=e.name==='NotAllowedError'?'Camera permission was denied. Allow camera access and try again.':`Could not start camera: ${e.message}`;el('resultTitle').textContent='Camera unavailable';el('resultSubtitle').textContent=e.message;el('spinner').classList.add('hidden')}}
function scheduleAnalysis(delay=175){setTimeout(analyze,delay)}
async function analyze(){if(paused||busy||!stream||!video.videoWidth){scheduleAnalysis(300);return}busy=true;el('spinner').classList.remove('hidden');el('pythonState').textContent='ANALYZING';try{const ratio=Math.min(1,512/video.videoWidth),w=Math.round(video.videoWidth*ratio),h=Math.round(video.videoHeight*ratio),frame=document.createElement('canvas');frame.width=w;frame.height=h;frame.getContext('2d').drawImage(video,0,0,w,h);const blob=await new Promise(resolve=>frame.toBlob(resolve,'image/jpeg',.72));if(!blob)throw Error('Could not encode camera frame');const controller=new AbortController(),timeout=setTimeout(()=>controller.abort(),30000);let response;try{response=await fetch('/predict',{method:'POST',headers:{'Content-Type':'image/jpeg'},body:blob,signal:controller.signal})}finally{clearTimeout(timeout)}if(!response.ok)throw Error(`Detector returned HTTP ${response.status}`);const data=await response.json();drawBoxes(data.detections||[]);const top=(data.detections||[])[0];el('resultTitle').textContent=top?({biodegradable:'Biodegradable',non_biodegradable:'Non-biodegradable',residual_special_waste:'Residual'}[top.bin]||top.label):'No waste item detected';el('resultSubtitle').textContent=top?`${(top.type||top.label).replaceAll('_',' ')} · ${Math.round(top.conf*100)}% confidence · ${data.detections.length} item(s)`:'Show a waste item to the camera.';el('pythonState').textContent='PYTHON ONLINE';el('pythonDot').className='dot green'}catch(e){el('pythonState').textContent='PYTHON OFFLINE';el('pythonDot').className='dot red';el('resultTitle').textContent='Detector not connected';el('resultSubtitle').textContent=e.name==='AbortError'?'Detector request timed out.':e.message}finally{busy=false;el('spinner').classList.add('hidden');scheduleAnalysis(175)}}
function binState(value){if(!value)return'UNKNOWN';if(value.pending)return'SENDING';return value.acknowledged_state==='OPEN'?'OPEN ACK':value.acknowledged_state==='CLOSED'?'CLOSE ACK':'UNKNOWN'}
async function pollArduino(){try{const response=await fetch('/api/arduino/status',{cache:'no-store'});if(!response.ok)throw Error(`Status returned HTTP ${response.status}`);const s=await response.json();const connected=s.connected===true;el('arduinoState').textContent=connected?'CONNECTED':'NO SIGNAL';el('arduinoState').className=connected?'green':'error';const bins=s.bins||{};el('bioState').textContent=binState(bins.biodegradable);el('nonbioState').textContent=binState(bins.non_biodegradable);el('residualState').textContent=binState(bins.residual_special_waste);const error=s.last_error;el('arduinoLast').textContent=error|| (s.last_action?`Last signal: ${s.last_action}${s.port?` · ${s.port}`:''}`:s.port?`Signal ready · ${s.port}`:'Waiting for first Arduino signal');el('arduinoLast').classList.toggle('error',!!error);if(hasArduinoStatus){if(s.last_action&&s.last_action!==lastAction)toast(`Arduino acknowledged ${s.last_action}`);else if(error&&error!==lastError)toast(`Arduino signal error: ${error}`,true);else if(connected&&!window.lastArduinoConnected)toast('Arduino signal connected')}lastAction=s.last_action||null;lastError=error||null;window.lastArduinoConnected=connected;hasArduinoStatus=true}catch(e){el('arduinoState').textContent='STATUS OFFLINE';el('arduinoState').className='error';el('arduinoLast').textContent=e.message;el('arduinoLast').classList.add('error')}}
el('pause').onclick=()=>{paused=!paused;el('pause').textContent=paused?'Resume scan':'Pause scan'};el('switch').onclick=()=>{facing=facing==='environment'?'user':'environment';startCamera()};el('retry').onclick=startCamera;el('permissionRetry').onclick=startCamera;el('settings').onclick=()=>toast('Camera runs on this device; Arduino status refreshes automatically.');window.addEventListener('resize',resizeCanvas);video.addEventListener('loadedmetadata',resizeCanvas);resizeCanvas();startCamera();pollArduino();setInterval(pollArduino,1000);
</script>
</body>
</html>"""

SHELL_PAGE = r"""<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><title>BinThere</title><style>html,body,iframe{margin:0;width:100%;height:100%;border:0;background:#101713}header{height:48px;background:#1b211d;color:white;font:700 16px system-ui;display:flex;align-items:center;justify-content:center}iframe{height:calc(100% - 48px)}</style></head><body><header>BinThere</header><iframe src="/app/" allow="camera; fullscreen" title="BinThere camera app"></iframe></body></html>"""

if not MODEL_PATH.is_file():
    raise SystemExit(
        f"Detection weights not found: {MODEL_PATH}. "
        "Set WASTE_DETECTION_MODEL to the path of your trained detection weights."
    )

app = Flask(__name__)
CORS(app)
model = YOLO(str(MODEL_PATH))
model_lock = threading.Lock()  # Flask is threaded; keep inference one-at-a-time
arduino_lock = threading.Lock()
trigger_lock = threading.Lock()
arduino_serial = None
arduino_status = {
    "connected": False,
    "pending": False,
    "last_action": None,
    "last_error": None,
}


def find_arduino_port():
    """Use an explicit port override or discover one USB serial board."""
    if ARDUINO_PORT:
        return ARDUINO_PORT

    try:
        from serial.tools import list_ports
    except ImportError:
        arduino_status["last_error"] = "pyserial is not installed"
        return None

    candidates = []
    for port in list_ports.comports():
        description = " ".join(filter(None, (
            port.description,
            port.manufacturer,
            port.product,
        ))).lower()
        if port.device.startswith(("/dev/ttyACM", "/dev/ttyUSB")) or any(
            token in description for token in (
                "arduino", "usb serial", "ch340", "ch341", "cp210", "ftdi", "usb-serial"
            )
        ):
            candidates.append(port.device)

    if not candidates:
        arduino_status["last_error"] = (
            "No Arduino-compatible USB serial device found. Check "
            "'ls -l /dev/ttyACM* /dev/ttyUSB*'; in WSL 2 attach the board with "
            "usbipd, or set WASTE_ARDUINO_PORT to its exact /dev/ttyACM* or "
            "/dev/ttyUSB* path."
        )
        return None
    if len(candidates) > 1:
        arduino_status["last_error"] = (
            f"Multiple Arduino-compatible devices found ({', '.join(candidates)}); "
            "set WASTE_ARDUINO_PORT to the intended device."
        )
        return None
    return candidates[0]
servo_triggers = {
    bin_name: {
        "confirmations": 0,
        "latched": False,
        "pending": False,
        "pending_command": None,
        "detected": False,
        "close_timer": None,
        "close_due": False,
        "acknowledged_state": "UNKNOWN",
        "last_acknowledged_action": None,
        "last_attempt": 0.0,
    }
    for bin_name in SERVO_COMMAND_BY_BIN
}

state = {"label": "unsure", "conf": 0.0, "bin": None, "detections": []}


def send_arduino_command(command, bin_name):
    """Send one newline-terminated command to the USB-connected Uno."""
    global arduino_serial
    port = find_arduino_port()
    if not port:
        logger.error(
            "Arduino serial link unavailable: %s",
            arduino_status.get("last_error", "no compatible port found"),
        )
        arduino_status.update(
            connected=False,
            pending=False,
        )
        with trigger_lock:
            trigger = servo_triggers[bin_name]
            trigger["pending"] = False
            trigger["pending_command"] = None
            trigger["acknowledged_state"] = "UNKNOWN"
        return False

    arduino_status["pending"] = True
    try:
        import serial

        with arduino_lock:
            if arduino_serial is None or not arduino_serial.is_open:
                logger.info("Opening Arduino serial port %s at %s baud", port, ARDUINO_BAUD)
                arduino_serial = serial.Serial(
                    port,
                    ARDUINO_BAUD,
                    timeout=0.25,
                    write_timeout=1,
                )
                # Opening a USB serial port resets many Uno-compatible boards.
                time.sleep(2)
                arduino_serial.reset_input_buffer()

            logger.info("Arduino TX %s (%s)", command, port)
            arduino_serial.write(f"{command}\n".encode("ascii"))
            arduino_serial.flush()
            expected_reply = f"OK:{command}"
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                reply = arduino_serial.readline().decode("ascii", errors="ignore").strip()
                if reply == expected_reply:
                    logger.info("Arduino signal OK: %s acknowledged %s", port, command)
                    arduino_status.update(
                        connected=True,
                        port=port,
                        pending=False,
                        last_action=command,
                        last_error=None,
                    )
                    with trigger_lock:
                        trigger = servo_triggers[bin_name]
                        trigger["latched"] = command.startswith("OPEN:")
                        trigger["acknowledged_state"] = (
                            "OPEN" if command.startswith("OPEN:") else "CLOSED"
                        )
                        trigger["last_acknowledged_action"] = command
                        trigger["pending"] = False
                        trigger["pending_command"] = None
                        if command.startswith("CLOSE:"):
                            trigger["close_due"] = False
                        schedule_close = False
                        close_now = False
                        if command.startswith("OPEN:") and not trigger["detected"]:
                            if trigger["close_due"]:
                                trigger["close_due"] = False
                                close_now = True
                            else:
                                schedule_close = True
                        reopen = (
                            command.startswith("CLOSE:")
                            and trigger["detected"]
                        )
                        if reopen:
                            trigger["pending"] = True
                            trigger["pending_command"] = f"OPEN:{SERVO_COMMAND_BY_BIN[bin_name]}"
                            trigger["last_attempt"] = time.monotonic()
                        if close_now:
                            trigger["pending"] = True
                            trigger["pending_command"] = f"CLOSE:{SERVO_COMMAND_BY_BIN[bin_name]}"
                    if schedule_close:
                        schedule_servo_close(bin_name)
                    if close_now:
                        _start_arduino_command(
                            f"CLOSE:{SERVO_COMMAND_BY_BIN[bin_name]}",
                            bin_name,
                        )
                    if reopen:
                        _start_arduino_command(
                            f"OPEN:{SERVO_COMMAND_BY_BIN[bin_name]}",
                            bin_name,
                        )
                    return True
                if reply.startswith("ERR:"):
                    raise RuntimeError(f"Arduino replied {reply}")
                if reply.startswith("OK:"):
                    raise RuntimeError(
                        f"Arduino acknowledged {reply}, expected {expected_reply}"
                    )
            raise TimeoutError(f"Arduino did not acknowledge {command}")
    except Exception as error:
        logger.exception("Arduino serial command %s failed: %s", command, error)
        if arduino_serial is not None:
            try:
                arduino_serial.close()
            except Exception:
                pass
            arduino_serial = None
        arduino_status.update(
            connected=False,
            pending=False,
            last_error=str(error),
        )
        with trigger_lock:
            trigger = servo_triggers[bin_name]
            trigger["pending"] = False
            trigger["pending_command"] = None
            trigger["acknowledged_state"] = "UNKNOWN"
        return False


def _start_arduino_command(command, bin_name):
    thread = threading.Thread(
        target=send_arduino_command,
        args=(command, bin_name),
        daemon=True,
    )
    thread.start()


def _close_servo_after_absence(bin_name):
    command = f"CLOSE:{SERVO_COMMAND_BY_BIN[bin_name]}"
    with trigger_lock:
        trigger = servo_triggers[bin_name]
        trigger["close_timer"] = None
        if trigger["detected"]:
            trigger["close_due"] = False
            return
        if trigger["pending_command"] == f"OPEN:{SERVO_COMMAND_BY_BIN[bin_name]}":
            trigger["close_due"] = True
            return
        if not trigger["latched"] or trigger["pending"]:
            return
        trigger["pending"] = True
        trigger["pending_command"] = command
    logger.info(
        "Arduino %s has been below %.0f%% confidence for %.1f seconds; sending %s",
        bin_name,
        SERVO_CONFIDENCE * 100,
        SERVO_CLOSE_SECONDS,
        command,
    )
    _start_arduino_command(command, bin_name)


def schedule_servo_close(bin_name):
    with trigger_lock:
        trigger = servo_triggers[bin_name]
        if (
            trigger["detected"]
            or (
                not trigger["latched"]
                and trigger["pending_command"] != f"OPEN:{SERVO_COMMAND_BY_BIN[bin_name]}"
            )
            or trigger["pending_command"] == f"CLOSE:{SERVO_COMMAND_BY_BIN[bin_name]}"
            or trigger["close_timer"] is not None
        ):
            return
        timer = threading.Timer(
            SERVO_CLOSE_SECONDS,
            _close_servo_after_absence,
            args=(bin_name,),
        )
        timer.daemon = True
        trigger["close_timer"] = timer
    timer.start()


def check_arduino_connection():
    """Check the serial link at startup and keep the port open for commands."""
    global arduino_serial
    port = find_arduino_port()
    if not port:
        logger.warning(
            "Arduino not detected: %s Waste detection will run without lid control.",
            arduino_status.get("last_error", "no compatible port found"),
        )
        return

    ping_confirmed = False
    try:
        import serial

        with arduino_lock:
            logger.info("Checking Arduino signal on %s at %s baud", port, ARDUINO_BAUD)
            arduino_serial = serial.Serial(
                port,
                ARDUINO_BAUD,
                timeout=0.25,
                write_timeout=1,
            )
            # USB serial startup resets many Uno-compatible boards.
            time.sleep(2)
            arduino_serial.reset_input_buffer()
            arduino_serial.write(b"PING\n")
            arduino_serial.flush()
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                reply = arduino_serial.readline().decode("ascii", errors="ignore").strip()
                if reply == "PONG":
                    ping_confirmed = True
                    logger.info("Arduino signal OK: %s replied PONG", port)
                    break
            if not ping_confirmed:
                raise TimeoutError(f"Arduino on {port} did not reply to PING")

            arduino_status.update(
                connected=True,
                port=port,
                pending=True,
                last_error=None,
            )
            logger.info("Commanding all Arduino servos to configured closed angles with CLOSE:ALL (%s)", port)
            arduino_serial.write(b"CLOSE:ALL\n")
            arduino_serial.flush()
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                reply = arduino_serial.readline().decode("ascii", errors="ignore").strip()
                if reply == "OK:CLOSE:ALL":
                    arduino_status.update(
                        connected=True,
                        port=port,
                        pending=False,
                        last_action="CLOSE:ALL",
                        last_error=None,
                    )
                    with trigger_lock:
                        for trigger in servo_triggers.values():
                            close_timer = trigger["close_timer"]
                            if close_timer is not None:
                                close_timer.cancel()
                            trigger.update(
                                latched=False,
                                pending=False,
                                pending_command=None,
                                detected=False,
                                close_timer=None,
                                close_due=False,
                                acknowledged_state="CLOSED",
                                last_acknowledged_action="CLOSE:ALL",
                            )
                    logger.info(
                        "Arduino startup close command acknowledged on %s; "
                        "all lids commanded to their configured closed angles",
                        port,
                    )
                    return
                if reply.startswith("ERR:"):
                    raise RuntimeError(
                        f"Arduino replied {reply} to startup CLOSE:ALL; "
                        "servo positions are unconfirmed"
                    )
                if reply.startswith("OK:"):
                    raise RuntimeError(
                        f"Arduino acknowledged {reply}, expected OK:CLOSE:ALL"
                    )
            raise TimeoutError(
                f"Arduino on {port} did not acknowledge startup CLOSE:ALL; "
                "servo positions are unconfirmed"
            )
    except Exception as error:
        logger.exception("Arduino startup check or close command failed: %s", error)
        if arduino_serial is not None:
            try:
                arduino_serial.close()
            except Exception:
                pass
            arduino_serial = None
        arduino_status.update(
            connected=ping_confirmed,
            pending=False,
            port=port,
            last_error=str(error),
        )
        with trigger_lock:
            for trigger in servo_triggers.values():
                trigger["acknowledged_state"] = "UNKNOWN"
                trigger["last_acknowledged_action"] = None


def maybe_open_servo(detections):
    """Keep each lid open while its bin is detected; close after five clear seconds."""
    now = time.monotonic()
    detected_confidence = {
        bin_name: max(
            (item["conf"] for item in detections if item["bin"] == bin_name),
            default=0.0,
        )
        for bin_name in SERVO_COMMAND_BY_BIN
    }
    commands_to_send = []
    bins_to_close = []

    with trigger_lock:
        for bin_name, command in SERVO_COMMAND_BY_BIN.items():
            trigger = servo_triggers[bin_name]
            if detected_confidence[bin_name] >= SERVO_CONFIDENCE:
                trigger["confirmations"] = min(
                    trigger["confirmations"] + 1,
                    SERVO_CONFIRM_FRAMES,
                )
                trigger["detected"] = True
                trigger["close_due"] = False
                close_timer = trigger["close_timer"]
                if close_timer is not None:
                    close_timer.cancel()
                    trigger["close_timer"] = None
                closing = trigger["pending_command"] == f"CLOSE:{command}"
                if closing:
                    continue
            else:
                trigger["confirmations"] = 0
                trigger["detected"] = False
                if trigger["latched"] or trigger["pending_command"] == f"OPEN:{command}":
                    bins_to_close.append(bin_name)
                continue

            if (
                trigger["confirmations"] >= SERVO_CONFIRM_FRAMES
                and not trigger["latched"]
                and not trigger["pending"]
                and now - trigger["last_attempt"] >= SERVO_COOLDOWN_SECONDS
            ):
                trigger["last_attempt"] = now
                trigger["pending"] = True
                trigger["pending_command"] = f"OPEN:{command}"
                commands_to_send.append((bin_name, f"OPEN:{command}"))

    for bin_name in bins_to_close:
        schedule_servo_close(bin_name)
    for bin_name, command in commands_to_send:
        _start_arduino_command(command, bin_name)


def read_detections(result):
    detections = []
    if result.boxes is None:
        return detections

    for box in result.boxes:
        class_id = int(box.cls[0].item())
        label = result.names[class_id]
        conf = float(box.conf[0].item())
        x1, y1, x2, y2 = (int(round(value)) for value in box.xyxy[0].tolist())
        detections.append({
            "label": BIN_BY_CLASS.get(label) or label,
            "type": label,
            "conf": conf,
            "bin": BIN_BY_CLASS.get(label),
            "box": [x1, y1, x2, y2],
            "class_id": class_id,
        })
    detections.sort(key=lambda item: item["conf"], reverse=True)
    return detections


@app.route("/predict", methods=["POST"])
def predict():
    """Body: a JPEG frame. Returns detections in that frame's pixel coordinates."""
    data = np.frombuffer(request.get_data(), np.uint8)
    frame = cv2.imdecode(data, cv2.IMREAD_COLOR)
    if frame is None:
        return jsonify(error="could not decode image"), 400

    with model_lock:
        result = model.predict(
            frame,
            device=DEVICE,
            imgsz=IMAGE_SIZE,
            conf=CONFIDENCE,
            verbose=False,
        )[0]

    detections = read_detections(result)
    maybe_open_servo(detections)
    top = detections[0] if detections else None
    state.update(
        label=top["label"] if top else "unsure",
        conf=top["conf"] if top else 0.0,
        bin=top["bin"] if top else None,
        detections=detections,
    )
    height, width = frame.shape[:2]
    return jsonify({**state, "width": width, "height": height})


@app.route("/api/result")
def api_result():
    return jsonify(state)


@app.route("/api/arduino/status")
def api_arduino_status():
    return jsonify({
        **arduino_status,
        "configured": bool(ARDUINO_PORT),
        "auto_detect": not bool(ARDUINO_PORT),
        "port": arduino_status.get("port") or ARDUINO_PORT,
        "servo_threshold": SERVO_CONFIDENCE,
        "confirm_frames": SERVO_CONFIRM_FRAMES,
        "cooldown_seconds": SERVO_COOLDOWN_SECONDS,
        "close_after_seconds": SERVO_CLOSE_SECONDS,
        "bins": {
            bin_name: {
                "command": f"OPEN:{command}",
                "acknowledged_state": servo_triggers[bin_name][
                    "acknowledged_state"
                ],
                "last_acknowledged_action": servo_triggers[bin_name][
                    "last_acknowledged_action"
                ],
                "pending": servo_triggers[bin_name]["pending"],
                "confirmations": servo_triggers[bin_name]["confirmations"],
            }
            for bin_name, command in SERVO_COMMAND_BY_BIN.items()
        },
    })


@app.route("/")
def index():
    return jsonify({
        "service": "waste-detector",
        "camera": "Flutter",
        "analysis": "Python / YOLO",
        "health": "/health",
        "predict": "/predict",
        "arduino_status": "/api/arduino/status",
        "camera_app": "/app/",
        "iframe_shell": "/shell/",
    })


@app.route("/health")
def health():
    return jsonify({
        "status": "ok",
        "model": str(MODEL_PATH),
        "classes": model.names,
        "confidence": CONFIDENCE,
        "image_size": IMAGE_SIZE,
    })


@app.route("/app")
@app.route("/app/")
def camera_app():
    """Serve the HTML camera UI from the same origin as the inference API."""
    return Response(APP_PAGE, mimetype="text/html", headers={"Cache-Control": "no-store"})


@app.route("/shell/")
def iframe_shell():
    """Embed the HTML camera app in an iframe shell."""
    return Response(SHELL_PAGE, mimetype="text/html", headers={"Cache-Control": "no-store"})


def lan_ip():
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("10.255.255.255", 1))
            return s.getsockname()[0]
    except OSError:
        return "<laptop-ip>"


if __name__ == "__main__":
    use_https = os.getenv("HTTPS", "0") != "0"
    ssl_context = None
    if use_https:
        ssl_context = (SSL_CERT, SSL_KEY) if SSL_CERT and SSL_KEY else "adhoc"
    scheme = "https" if use_https else "http"
    print(f"\nPython inference API: {scheme}://{lan_ip()}:{PORT}")
    print(f"Health check:         {scheme}://{lan_ip()}:{PORT}/health")
    print(f"Camera web app:       {scheme}://{lan_ip()}:{PORT}/app/")
    print(f"Iframe shell:         {scheme}://{lan_ip()}:{PORT}/shell/\n")
    check_arduino_connection()
    app.run(host="0.0.0.0", port=PORT, threaded=True, ssl_context=ssl_context)
