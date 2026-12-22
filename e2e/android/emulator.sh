#!/usr/bin/env bash
# emulator.sh <folder>: runs an emulator of vigil's in the foreground, under the pid this script was started as, until
# it is ended: what starts it ends it, and nothing here looks for one that runs already. Android is built and tested
# on Linux: a headless google_apis image of the host's own architecture, under KVM.
#
# <folder> is an empty one of the run's own, which its caller deletes after. The run's AVD is made in it: of emulators
# that start at once on one newly made AVD, even -read-only, one ends or all do, as each writes the AVD's first disk
# images. The emulator writes the console port it took, whose adb serial is emulator-<port>, into
# <folder>/avd/running/pid_<pid>.ini, and tells the adb server at ANDROID_ADB_SERVER_PORT (5037 where that is unset)
# of itself. No -port is given: it then binds the first free pair of ports itself, and two that start at once cannot
# take one pair, as the kernel gives it to one of them.
#
# The Android end-to-end test starts it by VigilHarness's withEmulator, which gives it the folder and an adb server of
# the run's own and ends both. By hand, `e2e/android/emulator.sh "$(mktemp -d)"`, and Ctrl-C ends it.
set -euo pipefail

# refuse <found> <wanted> <fix>
refuse() {
  printf 'e2e/android/emulator.sh: found %s; wanted %s; fix: %s\n' "$1" "$2" "$3" >&2
  exit 1
}

[[ $# == 1 && -d "$1" ]] ||
  refuse "the words \"$*\"" "one, an empty folder of the run's own" "e2e/android/emulator.sh \"\$(mktemp -d)\""
folder=$(realpath "$1")
sdk="${ANDROID_HOME:-$HOME/Android/sdk}"
avd=vigil-api34
machine=$(uname -m)
case "$machine" in
  x86_64) abi=x86_64 ;;
  aarch64 | arm64) abi=arm64-v8a ;;
  *)
    refuse "a machine of the architecture $machine" "x86_64, aarch64 or arm64, which Android has a system image for" \
      "run this on a machine of one of those"
    ;;
esac
image="system-images;android-34;google_apis;$abi"

[[ -e /dev/kvm ]] ||
  refuse "no /dev/kvm" "the KVM device, which the emulator runs under" \
    "run this where KVM is, its processor's virtualization turned on in the firmware"
# GitHub's machine keeps KVM from the account the gate runs as
if [[ "${GITHUB_ACTIONS:-}" == true && ! -w /dev/kvm ]]; then
  echo "opening /dev/kvm to every account of this GitHub machine" >&2
  sudo chmod 0666 /dev/kvm
fi
if [[ ! -w /dev/kvm ]]; then
  account=$(id -un)
  refuse "a /dev/kvm that $account may not write" "one it may, as the emulator runs under KVM" \
    "sudo usermod -aG kvm $account, then log in anew"
fi
# sdk_tool <sdkmanager or avdmanager> <its words>...
sdk_tool() {
  local tool="$sdk/cmdline-tools/latest/bin/$1"
  shift
  [[ -x "$tool" ]] ||
    refuse "no program $tool" "Android's command-line tools there, for $*" \
      "unzip them (developer.android.com/studio#command-line-tools-only) as $sdk/cmdline-tools/latest"
  echo "$tool $*" >&2
  "$tool" "$@" >&2 ||
    refuse "exit status $? of $tool $*" "0" "what it wrote above says why"
}
# an Android SDK may come without the emulator, as that of GitHub's machine does
[[ -x "$sdk/emulator/emulator" ]] || sdk_tool sdkmanager emulator
[[ -d "$sdk/system-images/android-34/google_apis/$abi" ]] || sdk_tool sdkmanager "$image"
# both tools read the first; the emulator writes its port under the second
export ANDROID_AVD_HOME="$folder/avds" XDG_RUNTIME_DIR="$folder"
[[ ! -e "$ANDROID_AVD_HOME" ]] ||
  refuse "$ANDROID_AVD_HOME, made by an earlier run" "an empty folder of this run's own" \
    "e2e/android/emulator.sh \"\$(mktemp -d)\""
mkdir "$ANDROID_AVD_HOME"
sdk_tool avdmanager create avd -n "$avd" -k "$image" -d pixel_6 <<<no

echo "starting $avd at the first free pair of ports" >&2
exec "$sdk/emulator/emulator" -avd "$avd" -read-only -no-window -no-audio -no-boot-anim -no-snapshot \
  -memory 3072 -cores 4
