#!/usr/bin/env bash
# Day-to-day commands for waste_segregation. Run ./setup.sh once first.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

SERVER_PORT="${SERVER_PORT:-5000}"
HTTPS="${HTTPS:-0}"
FQBN="${FQBN:-arduino:avr:uno}"   # change for other boards
DEVICE="${DEVICE:-linux}"         # Flutter device: linux, chrome, or a phone id

usage() {
  cat <<'USAGE'
Usage: ./run.sh <command>

  --build --android  build and install the release app on one connected phone

  server            start the Python analysis API                         [default]
  camera            run Python/OpenCV camera preview with live predictions
  dataset [--replace]  build detection_dataset/ from public/ and annotations
  train [--replace]    build the detection dataset, then train YOLO
  report               plot annotation counts without training
  test <images...>  run object detection on image files
  app               run the Flutter WebView shell on a device
  all               start the Python API; check Arduino if a board is connected
  arduino compile   compile the sketch
  arduino upload    compile and upload (auto-detects the port)
  arduino monitor   serial monitor at 9600 baud
  help              show this message

Environment overrides:
  PORT=/dev/ttyACM0   Arduino serial port
  FQBN=arduino:avr:uno   Arduino board
  DEVICE=chrome       Flutter device
  BRAIN_URL=http://127.0.0.1:5000   Flutter API URL
  APP_URL=https://host/app/         Web app URL for the Flutter shell
  SERVER_PORT=5000    Python analysis API port
  WASTE_DEVICE=cpu    YOLO inference device (auto-selects CUDA or CPU by default)
  HTTPS=1             enable HTTPS for the Python API (required for camera on phones)
  WASTE_ARDUINO_PORT=/dev/ttyUSB0   Arduino port for `all`
USAGE
}

use_venv() {
  if [[ ! -f .venv/bin/activate ]]; then
    echo "No .venv found. Run ./setup.sh first." >&2
    exit 1
  fi
  # shellcheck disable=SC1091
  source .venv/bin/activate
}

host_ip() {
  local addr
  addr="$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}' || true)"
  echo "${addr:-localhost}"
}

brain_url() {
  if [[ -n "${BRAIN_URL:-}" ]]; then
    printf '%s' "$BRAIN_URL"
  else
    printf 'http://%s:%s' "$(host_ip)" "$SERVER_PORT"
  fi
}

find_port() {
  if [[ -n "${PORT:-}" ]]; then
    echo "$PORT"
    return 0
  fi
  local p
  for p in /dev/ttyACM* /dev/ttyUSB*; do
    if [[ -e "$p" ]]; then
      echo "$p"
      return 0
    fi
  done
  echo "No Arduino serial port found. Check 'arduino-cli board list'; use PORT=<device> for Arduino commands or WASTE_ARDUINO_PORT=<device> with 'all'." >&2
  return 1
}

if [[ "${1:-}" == "--build" ]]; then
  shift
  case "${1:-}" in
    --android|--andriod)
      cmd=build_android
      shift
      ;;
    *)
      echo "Usage: ./run.sh --build --android" >&2
      exit 1
      ;;
  esac
else
  cmd="${1:-server}"
  if [[ $# -gt 0 ]]; then shift; fi
fi

case "$cmd" in
  build_android)
    if [[ -z "${JAVA_HOME:-}" && -x /usr/lib/jvm/java-17-openjdk/bin/java ]]; then
      export JAVA_HOME=/usr/lib/jvm/java-17-openjdk
      export PATH="$JAVA_HOME/bin:$PATH"
    fi
    (
      cd flutter
      # Flutter's Android build leaves Gradle daemons resident after it exits.
      # Stop them on success or failure so the build does not keep several GB
      # of memory allocated for a later build.
      trap './android/gradlew --stop >/dev/null 2>&1 || true' EXIT
      flutter pub get
      flutter build apk --release -t lib/main.dart
    )
    apk="flutter/build/app/outputs/flutter-apk/app-release.apk"
    if [[ ! -f "$apk" ]]; then
      echo "Android APK was not produced at $apk." >&2
      exit 1
    fi

    android_device="${ANDROID_DEVICE:-}"
    if [[ -z "$android_device" ]]; then
      mapfile -t android_devices < <(
        adb devices | awk 'NR > 1 && $2 == "device" && $1 !~ /^emulator-/ { print $1 }'
      )
      if [[ ${#android_devices[@]} -ne 1 ]]; then
        echo "Connect one Android phone or set ANDROID_DEVICE=<device-id>." >&2
        exit 1
      fi
      android_device="${android_devices[0]}"
    fi
    adb -s "$android_device" install -r "$apk"
    echo "BinThere installed on Android device $android_device."
    ;;
  server)
    use_venv
    scheme=http
    if [[ "$HTTPS" != "0" ]]; then
      scheme=https
    fi
    echo "Python analysis API: ${scheme}://$(host_ip):${SERVER_PORT}"
    exec env HTTPS="$HTTPS" SSL_CERT="${SSL_CERT:-/tmp/binthere-cert.pem}" \
      SSL_KEY="${SSL_KEY:-/tmp/binthere-key.pem}" WASTE_PORT="$SERVER_PORT" python iframe_embeded.py
    ;;
  camera)
    use_venv
    exec python camera.py "$@"
    ;;
  dataset)
    use_venv
    exec python build_dataset.py "$@"
    ;;
  train)
    use_venv
    python build_dataset.py "$@"
    exec python train_detection.py
    ;;
  report)
    use_venv
    exec python dataset_report.py "$@"
    ;;
  test)
    use_venv
    exec python test.py "$@"
    ;;
  app)
    cd flutter
    exec env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0=/opt/flutter \
      flutter run -d "$DEVICE" -t lib/main.dart --dart-define=APP_URL="${APP_URL:-$(brain_url)/app/}" "$@"
    ;;
  all)
    use_venv
    arduino_port="${WASTE_ARDUINO_PORT:-${PORT:-}}"
    if [[ -z "$arduino_port" ]]; then
      for candidate in /dev/ttyACM* /dev/ttyUSB*; do
        if [[ -e "$candidate" ]]; then
          arduino_port="$candidate"
          break
        fi
      done
    fi
    if [[ -n "$arduino_port" ]]; then
      if ! python -c 'import serial' >/dev/null 2>&1; then
        echo "pyserial is missing from .venv. Run ./setup.sh or .venv/bin/pip install pyserial." >&2
        exit 1
      fi
      python - "$arduino_port" <<'PY'
import sys
import time

import serial

port = serial.Serial(sys.argv[1], 9600, timeout=0.25, write_timeout=1)
try:
    # Opening an Uno serial port resets it; wait for its setup() to finish.
    time.sleep(2)
    port.reset_input_buffer()
    port.write(b"PING\n")
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        if port.readline().decode("ascii", errors="ignore").strip() == "PONG":
            print(f"Arduino response: PONG ({sys.argv[1]})")
            break
    else:
        raise SystemExit(f"Arduino at {sys.argv[1]} did not reply to PING")
finally:
    port.close()
PY
      echo "Using Arduino at $arduino_port"
      export WASTE_ARDUINO_PORT="$arduino_port"
    else
      unset WASTE_ARDUINO_PORT
      echo "No Arduino board detected; starting the API without servo control."
    fi
    exec env HTTPS="$HTTPS" SSL_CERT="${SSL_CERT:-/tmp/binthere-cert.pem}" \
      SSL_KEY="${SSL_KEY:-/tmp/binthere-key.pem}" WASTE_PORT="$SERVER_PORT" python iframe_embeded.py
    ;;
  arduino)
    sub="${1:-upload}"
    case "$sub" in
      compile)
        arduino-cli compile --fqbn "$FQBN" arduino
        ;;
      upload)
        port="$(find_port)"
        arduino-cli compile --fqbn "$FQBN" arduino
        arduino-cli upload -p "$port" --fqbn "$FQBN" arduino
        ;;
      monitor)
        port="$(find_port)"
        exec arduino-cli monitor -p "$port" -c baudrate=9600
        ;;
      *)
        usage
        exit 1
        ;;
    esac
    ;;
  help|-h|--help)
    usage
    ;;
  *)
    echo "Unknown command: $cmd" >&2
    usage
    exit 1
    ;;
esac
