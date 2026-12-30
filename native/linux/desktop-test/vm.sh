#!/usr/bin/env bash
# One KVM guest for real desktop sessions: boot it, run commands in it, look at its screen
# and click on it. Nothing here touches the host desktop or the host Bluetooth adapter.
#
#   vm.sh up                 boot (first boot seeds the user through cloud-init)
#   vm.sh ssh [command...]   run a command in the guest as the test user
#   vm.sh push SRC DST       copy a file into the guest
#   vm.sh shot FILE.png      capture the guest's screen
#   vm.sh click X Y [right]  click at a pixel of that capture
#   vm.sh move X Y           move the pointer there
#   vm.sh record FILE.mp4    record the screen until FILE.mp4.stop exists, then write the video
#   vm.sh key KEY...         press keys together (QEMU key names: ret, esc, meta_l, ...)
#   vm.sh down               power off
set -euo pipefail

DIR="${BLEDROP_VM_DIR:-$HOME/.cache/bledrop-desktop-test}"
NAME="${BLEDROP_VM:-debian13}"
BASE="$DIR/$NAME.qcow2"
DISK="$DIR/$NAME-run.qcow2"
QMP="$DIR/$NAME.qmp"
# A monitor of its own for the recorder, so it never waits behind a click.
QMP_REC="$DIR/$NAME-rec.qmp"
PIDFILE="$DIR/$NAME.pid"
KEY="$DIR/id_vm"
SSH_PORT="${BLEDROP_VM_SSH_PORT:-2222}"
SEED_PORT="${BLEDROP_VM_SEED_PORT:-8793}"
USER_NAME=tester
WIDTH=1280
HEIGHT=800

ssh_opts=(-i "$KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=5)

qmp() {
  python3 - "$QMP" "$@" <<'PY'
import json, socket, sys
sock = socket.socket(socket.AF_UNIX)
sock.connect(sys.argv[1])
stream = sock.makefile("rw")
def call(command):
    stream.write(json.dumps(command) + "\n")
    stream.flush()
    while True:
        reply = json.loads(stream.readline())
        if "return" in reply or "error" in reply:
            return reply
json.loads(stream.readline())
call({"execute": "qmp_capabilities"})
for raw in sys.argv[2:]:
    reply = call(json.loads(raw))
    if "error" in reply:
        sys.exit(str(reply["error"]))
PY
}

running() { [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }

up() {
  running && return 0
  [[ -f "$BASE" ]] || { echo "missing $BASE" >&2; exit 1; }
  [[ -f "$KEY" ]] || ssh-keygen -q -t ed25519 -N "" -f "$KEY" -C bledrop-vm
  [[ -f "$DISK" ]] || { qemu-img create -q -f qcow2 -b "$BASE" -F qcow2 "$DISK" 40G; }
  mkdir -p "$DIR/seed"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$NAME" "$NAME" >"$DIR/seed/meta-data"
  cat >"$DIR/seed/user-data" <<EOF
#cloud-config
users:
  - name: $USER_NAME
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: false
    plain_text_passwd: $USER_NAME
    ssh_authorized_keys:
      - $(cat "$KEY.pub")
ssh_pwauth: false
EOF
  (cd "$DIR/seed" && exec python3 -m http.server --bind 127.0.0.1 "$SEED_PORT" >/dev/null 2>&1) &
  local seed=$!
  qemu-system-x86_64 -enable-kvm -cpu host -smp 4 -m 6G \
    -drive "file=$DISK,if=virtio,discard=unmap" \
    -nic "user,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
    -smbios "type=1,serial=ds=nocloud;s=http://10.0.2.2:$SEED_PORT/" \
    -vga none -device "VGA,vgamem_mb=32,xres=$WIDTH,yres=$HEIGHT" -device qemu-xhci -device usb-tablet -device usb-kbd \
    -display none -qmp "unix:$QMP,server,nowait" -qmp "unix:$QMP_REC,server,nowait" -pidfile "$PIDFILE" -daemonize
  for _ in $(seq 1 90); do
    if ssh "${ssh_opts[@]}" "$USER_NAME@127.0.0.1" true 2>/dev/null; then
      kill "$seed" 2>/dev/null || true
      return 0
    fi
    sleep 2
  done
  kill "$seed" 2>/dev/null || true
  echo "guest did not answer on ssh" >&2
  exit 1
}

screen_size() {
  local tmp
  tmp="$(mktemp --suffix=.ppm)"
  qmp "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$tmp\"}}"
  magick identify -format '%w %h' "$tmp"
  rm -f "$tmp"
}

# The tablet reports absolute positions on a 0..32767 scale of the screen.
pointer_at() {
  local ax=$(( $1 * 32767 / $3 )) ay=$(( $2 * 32767 / $4 ))
  echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"abs\",\"data\":{\"axis\":\"x\",\"value\":$ax}},{\"type\":\"abs\",\"data\":{\"axis\":\"y\",\"value\":$ay}}]}}"
}

case "${1:-}" in
  up) up ;;
  ssh) shift; ssh "${ssh_opts[@]}" "$USER_NAME@127.0.0.1" "$@" ;;
  push) scp -q -i "$KEY" -P "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -r "$2" "$USER_NAME@127.0.0.1:$3" ;;
  shot)
    out="$(realpath -m "$2")"
    qmp "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$out.ppm\"}}"
    magick "$out.ppm" "$out" && rm -f "$out.ppm"
    ;;
  click)
    button="${4:-left}"
    read -r w h <<<"$(screen_size)"
    press() { echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":$1,\"button\":\"$button\"}}]}}"; }
    qmp "$(pointer_at "$2" "$3" "$w" "$h")"; sleep 0.3; qmp "$(press true)"; sleep 0.1; qmp "$(press false)"
    ;;
  record)
    out="$(realpath -m "$2")"
    frames="$(mktemp -d "$DIR/frames.XXXXXX")"
    rm -f "$out.stop"
    python3 - "$QMP_REC" "$frames" "$out.stop" <<'PY'
import hashlib, json, os, socket, sys, time
path, frames, stop = sys.argv[1], sys.argv[2], sys.argv[3]
s = socket.socket(socket.AF_UNIX)
s.connect(path)
f = s.makefile("rw")
def call(cmd):
    f.write(json.dumps(cmd) + "\n"); f.flush()
    while True:
        reply = json.loads(f.readline())
        if "return" in reply or "error" in reply:
            return reply
f.readline()
call({"execute": "qmp_capabilities"})
# Raw frames: compressing each one in QEMU falls behind on a detailed screen. Each
# frame is shown for as long as it lasted, but a screen that stands still is cut to
# IDLE seconds, so the video holds only what happens.
IDLE, step, n, last, still = 1.5, 1 / 5, 0, None, 0.0
index = open(f"{frames}/index.txt", "w")
while not os.path.exists(stop):
    began = time.monotonic()
    name = f"{frames}/{n:06d}.ppm"
    call({"execute": "screendump", "arguments": {"filename": name}})
    time.sleep(max(0.0, step - (time.monotonic() - began)))
    lasted = time.monotonic() - began
    frame = hashlib.md5(open(name, "rb").read()).digest()
    still = still + lasted if frame == last else 0.0
    last = frame
    if still > IDLE:
        os.remove(name)
        continue
    index.write(f"file '{name}'\nduration {lasted:.3f}\n")
    n += 1
PY
    ffmpeg -loglevel error -y -f concat -safe 0 -i "$frames/index.txt" \
      -vf "fps=10,pad=ceil(iw/2)*2:ceil(ih/2)*2" -c:v libx264 -pix_fmt yuv420p -crf 23 "$out"
    rm -rf "$frames" "$out.stop"
    ;;
  move)
    read -r w h <<<"$(screen_size)"
    qmp "$(pointer_at "$2" "$3" "$w" "$h")"
    ;;
  key)
    shift
    keys="$(printf '{"type":"qcode","data":"%s"},' "$@")"
    qmp "{\"execute\":\"send-key\",\"arguments\":{\"keys\":[${keys%,}]}}"
    ;;
  down)
    running || exit 0
    qmp '{"execute":"system_powerdown"}' || true
    for _ in $(seq 1 30); do running || exit 0; sleep 1; done
    kill "$(cat "$PIDFILE")"
    ;;
  *) sed -n '2,12p' "$0" >&2; exit 2 ;;
esac
