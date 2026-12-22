#!/usr/bin/env bash
# emulator.sh <folder>: runs an emulator of vigil's in the foreground, under the pid this script was started as, until
# it is ended: what starts it ends it, and nothing here looks for one that runs already. Android is built and tested
# on Linux: a headless google_apis image of the host's own architecture, under KVM.
#
# <folder> is one of the run's own, which no earlier run of this script was given, and its caller deletes it after. What
# the emulator and its helpers write lies in it: the AVD, made for the run, with the disk images under avd-home, and
# what they would else write under the account's home and /tmp. The emulator writes the console port it took, whose adb
# serial is emulator-<port>, into <folder>/avd/running/pid_<pid>.ini, and tells the adb server at
# ANDROID_ADB_SERVER_PORT (5037 where that is unset) of itself. No -port is given: it takes the first pair of ports
# that it finds free. Runs share no AVD: of emulators started at once on one newly made AVD, even with -read-only, some
# were seen to end.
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
  refuse "the words \"$*\"" "one, a folder that exists and is the run's own" "e2e/android/emulator.sh \"\$(mktemp -d)\""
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
# end_tool: what a SIGTERM or a Ctrl-C does until the emulator runs in the script's place
end_tool() {
  local tools
  tools=$(jobs -pr)
  echo "e2e/android/emulator.sh: asked to end before the emulator ran: ending ${tools:-nothing, as no tool runs}" >&2
  [[ -z "$tools" ]] || kill "$tools"
  wait
  exit 143
}
trap end_tool TERM INT
# sdk_tool <sdkmanager or avdmanager> <its words>...
sdk_tool() {
  local tool="$sdk/cmdline-tools/latest/bin/$1"
  shift
  [[ -x "$tool" ]] ||
    refuse "no program $tool" "Android's command-line tools there, for $*" \
      "unzip them (developer.android.com/studio#command-line-tools-only) as $sdk/cmdline-tools/latest"
  echo "$tool $*" >&2
  # beside the script, which waits: bash runs a trap only once the command it runs itself has ended
  "$tool" "$@" <&0 >&2 &
  wait $! ||
    refuse "exit status $? of $tool $*" "0" "what it wrote above says why"
}
# an Android SDK may come without the emulator, as that of GitHub's machine does
[[ -x "$sdk/emulator/emulator" ]] || sdk_tool sdkmanager emulator
[[ -d "$sdk/system-images/android-34/google_apis/$abi" ]] || sdk_tool sdkmanager "$image"
# avdmanager makes the AVD under the first, where the emulator finds it; the emulator writes its port under the second.
# The others keep in the folder what would go to /tmp (crash records) and to the account's home (keys, the modem's
# memory, which is a file named for the port, and the shader cache). Every XDG_ and MESA_ variable of the account is
# unset, as some name a place for such files (caches, settings, logs): without them each lies under HOME
unset ANDROID_SDK_HOME ANDROID_PREFS_ROOT "${!XDG_@}" "${!MESA_@}"
export ANDROID_AVD_HOME="$folder/avd-home" XDG_RUNTIME_DIR="$folder" ANDROID_TMP="$folder" TMPDIR="$folder"
export HOME="$folder" ANDROID_USER_HOME="$folder/.android" ANDROID_EMULATOR_HOME="$folder/.android"
[[ ! -e "$ANDROID_AVD_HOME" ]] ||
  refuse "$ANDROID_AVD_HOME, made by an earlier run" "a folder that no run was given yet" \
    "e2e/android/emulator.sh \"\$(mktemp -d)\""
mkdir "$ANDROID_AVD_HOME"
sdk_tool avdmanager create avd -n "$avd" -k "$image" -d pixel_6 <<<no

echo "starting $avd in $folder, at the first free pair of ports, written to $folder/avd/running/pid_$$.ini" >&2
exec "$sdk/emulator/emulator" -avd "$avd" -no-window -no-audio -no-boot-anim -no-snapshot -memory 3072 -cores 4
