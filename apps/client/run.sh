#!/bin/sh
# Runs the client on the device (SP_PLATFORM, scripts/platform.sh): launches it with its stdout on
# devicectl's console and waits for it to exit. The launcher gets the on-device JIT helper attached for the
# one prepare stop (spjit.m; it needs the device's pairing record and a loopback VPN on, as the companion sets
# up), so nothing on the Mac debugs it. Prints the launcher's JIT lines as they come, and its message if
# the helper couldn't do its part (the device shows the same).
# Output: work/clienttest$SP_SUFFIX/console.txt, each line prefixed with seconds since run.sh started.
# SP_FLAVOR (scripts/flavor.sh) picks which game the launcher runs (its client in Library/spgames:
# seed-client.sh, the companion's Play, or the device's own install, which a game with no client gets first,
# its screen with no Back); it's remembered in
# work/clienttest/last-flavor for the other scripts. Arguments are passed to the client; with none, the
# flavor's Battle.net ones (SP_ARGS; grab-token.sh prints the ones Battle.net used).
# SP_SCALE=1 or 2 sets the AppKit shim's backing scale, over the device's Settings > Display (a dev
# override; unset, the setting decides: Automatic is 2 on an iPhone, 1 elsewhere). SP_FPS_CAP=0 or
# 15..240 overrides Settings > Display > Frame Rate (0 for Unlimited), SP_THERMAL_SAVER=0 or 1
# overrides Thermal Saver, and SP_PERF_HUD=0 or 1 overrides Performance Overlay (iOS/iPadOS).
# SP_INPUT_LOG_MAX sets
# how many input events the AppKit shim logs (default 60, 0 for no cap), and setting it at all logs every
# key with what it types, which the default leaves out: use made-up text on such a run, never a password.
# SP_PATCH_SERVICE replaces the patch check's service (sppatch.m) for tests: a base URL, or a path in the
# app's home directory holding <product>/versions files (copy one in with devicectl; a <product>/cdns there
# is optional). SP_PATCH_CELLULAR=1 has it treat the network as cellular (it asks before its download), and
# SP_PATCH_CHOOSE=<a button's title> presses that button on its screen (Update, Play Anyway).
# SP_PATCH_DRILL is the patch drill (sppatch.m): `binds` shows the newer-build screen for the current
# build, as one that binds; a symbol (_NSApp) is withheld from the check, so it says the patch needs a
# Slashplayed update.
# SP_REGION_COUNTRY=<ISO country> and SP_REGION_LANGUAGES=<BCP 47,...> stand in for the device's region and
# preferred languages, which decide a game the device installs (launcher.m's sp_game_region_now).
# SP_LOADING_DRILL=loading or a percent 0-100 keeps the loading screen up over the game (the AppKit shim's
# sploading.m), showing "Loading…" or the data setup's progress at that percent, for screenshots.
# SP_QUIT_DRILL=<seconds> has the client quit that long after its event loop starts, as Exit Game does (the AppKit
# shim's spevent.m): the app should open again on the start screen (spjit.m's sp_relaunch).
# SP_VPN_NO_LOCALDEVVPN=1 has the VPN wait (spvpn.m) act as if LocalDevVPN weren't installed: the screen for
# another loopback VPN, which it doesn't open. Turn the VPN off first, or there's no wait to see.
# SP_VPN_NO_TUNNEL=1 has it act as if the app had no loopback VPN of its own (a free team's app): it neither
# turns on PlugIns/SPTunnel.appex nor shows its screen.
# SP_SCENE_CONNECT_LATE=1 holds the scene's connect until the client has set its layer (the AppKit shim's
# spwindow.m), as a launch held until the headset is put on can do; the game must still come on screen.
# SP_PROFILES_DRILL=1 has the launcher install every Documents/spprofiles/*.mobileprovision through the JIT
# helper's misagent before it attaches (copy them in with devicectl), or list the app's profiles with none
# there (launcher.m's profiles_drill). SP_RENEW=now has the launcher renew the app's profiles from Apple with the
# device's Apple token (push-apple-token.sh) however long they have left, SP_RENEW=off never (spapple.m's
# sp_profiles_renew; it otherwise renews in their last 5 days).
# SP_FETCH_INDEXES=0 leaves the CDN indexes to the game (launcher.m, spindexes.m), to time a start without them.
# SP_SKIP_INTRO=1 starts the game without its intro movie or Retail's Screen Narrator question (launcher.m
# skip_intro), for runs nobody watches. It sets them in the device's Config.wtf, so they stay skipped there.
# SP_START=1 launches without naming a game, as the home screen does, so the start screen shows (spstart.m)
# and the game is the one tapped there (with the arguments last saved for it, not SP_ARGS); the follow below
# starts at once, so tap soon. SP_START_DRILL=<state> (the start screen's drill) opens it with the Settings
# sheet showing that state (spstart.m lists them; `settings` is the sheet as it opens), and returns once
# it's launched, with no console (screenshot it with devicectl device capture screenshot; the launcher's
# lines are in Documents/spconsole.log, pull-logs.sh). SP_START_TEXT_SIZE=<XS…XXXL, AX1…AX5> sets the start
# screen's Dynamic Type size.
# SP_GPU_DUMP=<seconds> has the Metal shim (shims/metal/spgpudump.m) write down what two whole frames ask of the
# GPU, that often (1: every 60 s), with GPU times (SP_GPU_DUMP=60,notimes: without; 60,split: of each dispatch in a
# short compute encoder too); scripts/gpudump.py reads them.
# SP_DEPTH_DRAW=0 stops the Metal shim (shims/metal/spdepthdraw.m) drawing a whole depth copy in the pass that loads it,
# instead of copying it first, as it does on iPhone and iPad; 1: on, on the headset too, with more in the log; ab: on and off in turn, with both's GPU time in the log (scripts/depthdraw.py).
# SP_COLOR_DRAW=0 stops it (shims/metal/spcolordraw.m) drawing a pass straight into the copy the next pass reads, instead
# of copying it there; 1 and ab as for SP_DEPTH_DRAW, ab for only one at a time.
# SP_HITCH_STACKS=<ms> has the AppKit shim (shims/appkit/sphitch.m) log what the main thread was doing in each
# frame longer than that (1: 80 ms, at least 50), as "hitch:" records with stacks in Documents/spconsole.log.
# SP_THREAD_REPORT=<seconds> has the AppKit shim (shims/appkit/spthreads.m) log per-thread CPU, fast-core share,
# context switches and wakeups, the unnamed threads' dispatch queues, and stacks of the busiest non-main threads
# every N s (1: 30 s, 5..600 s).
# SP_MAIN_SAMPLES=<n> (with SP_THREAD_REPORT on; 1: 60, max 240) takes n jittered samples of the main thread
# across each report interval and summarizes where it ran, waited, and spent its clock/instructions/energy.
# SP_MEMORY_TAGS=<seconds> has the AppKit shim (shims/system/spmemtags.h) log once, that long after the game's first
# frame (1: 240 s), how much memory it has of each kind; <seconds>,malloc: and how much of malloc's is in use.
# SP_POWER_METER=<seconds> has the launcher (apps/client/sppower.m) log the whole device's power once a stats window
# ("power:" lines), from the battery's gauge, read that often through the helper (1: 10 s, 5..60 s).
# SP_WAIT_REPORT=1 has the launcher bind the client's __ulock_wait and __ulock_wake to counting ones
# (shims/system/spwait.h), and logs a "waits:" line a stats window: how often its threads sleep and wake, and the cost.
# SP_STAY_CONNECTED=awake has the AppKit shim (shims/appkit/spstay.m, an experiment, iPad and iPhone) keep the game
# running for up to 5 minutes while another app is in front, by playing silence; "away:" lines say how it went.
# SP_CLOCK_TRIAL=1, 2, or 3 has the AppKit shim (spclock.m, a measuring tool) put the client's worker pool, that and the
# main thread, or all but the audio threads, on the slow cores in every other stats window, beginning with that one; use
# it with SP_MAIN_QOS=1.
# SP_POOL_CORES=1 has the AppKit shim (sppool.m, an experiment) keep the client's worker pool on the slow cores while a
# frame rate cap holds.
# SP_MAIN_QOS=1 has the launcher (spmainqos.h, an experiment) keep the main thread in the user-interactive class, which
# the client's own priority call takes it out of; "guest: qos:" lines say so.
set -e
cd "$(dirname "$0")"
. ../../scripts/platform.sh
OUT=../../work/clienttest$SP_SUFFIX
sp_need SP_BUNDLE_ID
sp_need_device
BUNDLE_ID=$SP_BUNDLE_ID
. ../../scripts/flavor.sh
[ -n "$SP_START_DRILL" ] && SP_START=1
if [ "$SP_START" = 1 ]; then
  [ -n "$SP_START_DRILL" ] && export DEVICECTL_CHILD_SP_START_DRILL=$SP_START_DRILL
  [ -n "$SP_START_TEXT_SIZE" ] && export DEVICECTL_CHILD_SP_START_TEXT_SIZE=$SP_START_TEXT_SIZE
else
  [ $# = 0 ] && set -- $SP_ARGS
  mkdir -p ../../work/clienttest && echo $SP_FLAVOR > ../../work/clienttest/last-flavor
  export DEVICECTL_CHILD_SP_LAUNCH_FLAVOR=$SP_FLAVOR
fi
[ -n "$SP_SCALE" ] && export DEVICECTL_CHILD_SP_SCALE=$SP_SCALE
[ -n "$SP_FPS_CAP" ] && export DEVICECTL_CHILD_SP_FPS_CAP=$SP_FPS_CAP
[ -n "$SP_THERMAL_SAVER" ] && export DEVICECTL_CHILD_SP_THERMAL_SAVER=$SP_THERMAL_SAVER
[ -n "$SP_PERF_HUD" ] && export DEVICECTL_CHILD_SP_PERF_HUD=$SP_PERF_HUD
[ -n "$SP_CHORD_MS" ] && export DEVICECTL_CHILD_SP_CHORD_MS=$SP_CHORD_MS
[ -n "$SP_NET_TUNE" ] && export DEVICECTL_CHILD_SP_NET_TUNE=$SP_NET_TUNE
[ -n "$SP_NET_CELLULAR_ONLY" ] && export DEVICECTL_CHILD_SP_NET_CELLULAR_ONLY=$SP_NET_CELLULAR_ONLY
[ -n "$SP_NET_BULK_HOSTS" ] && export DEVICECTL_CHILD_SP_NET_BULK_HOSTS=$SP_NET_BULK_HOSTS
[ -n "$SP_HOVER_BLIT" ] && export DEVICECTL_CHILD_SP_HOVER_BLIT=$SP_HOVER_BLIT
[ -n "$SP_GPU_DUMP" ] && export DEVICECTL_CHILD_SP_GPU_DUMP=$SP_GPU_DUMP
[ -n "$SP_DEPTH_DRAW" ] && export DEVICECTL_CHILD_SP_DEPTH_DRAW=$SP_DEPTH_DRAW
[ -n "$SP_COLOR_DRAW" ] && export DEVICECTL_CHILD_SP_COLOR_DRAW=$SP_COLOR_DRAW
[ -n "$SP_HITCH_STACKS" ] && export DEVICECTL_CHILD_SP_HITCH_STACKS=$SP_HITCH_STACKS
[ -n "$SP_THREAD_REPORT" ] && export DEVICECTL_CHILD_SP_THREAD_REPORT=$SP_THREAD_REPORT
[ -n "$SP_MAIN_SAMPLES" ] && export DEVICECTL_CHILD_SP_MAIN_SAMPLES=$SP_MAIN_SAMPLES
[ -n "$SP_MEMORY_TAGS" ] && export DEVICECTL_CHILD_SP_MEMORY_TAGS=$SP_MEMORY_TAGS
[ -n "$SP_POWER_METER" ] && export DEVICECTL_CHILD_SP_POWER_METER=$SP_POWER_METER
[ -n "$SP_WAIT_REPORT" ] && export DEVICECTL_CHILD_SP_WAIT_REPORT=$SP_WAIT_REPORT
[ -n "$SP_STAY_CONNECTED" ] && export DEVICECTL_CHILD_SP_STAY_CONNECTED=$SP_STAY_CONNECTED
[ -n "$SP_AUDIO_DIAG" ] && export DEVICECTL_CHILD_SP_AUDIO_DIAG=$SP_AUDIO_DIAG
[ -n "$SP_AUDIO_RATE" ] && export DEVICECTL_CHILD_SP_AUDIO_RATE=$SP_AUDIO_RATE
[ -n "$SP_AUDIO_BUFFER_FRAMES" ] && export DEVICECTL_CHILD_SP_AUDIO_BUFFER_FRAMES=$SP_AUDIO_BUFFER_FRAMES
[ -n "$SP_CLOCK_TRIAL" ] && export DEVICECTL_CHILD_SP_CLOCK_TRIAL=$SP_CLOCK_TRIAL
[ -n "$SP_POOL_CORES" ] && export DEVICECTL_CHILD_SP_POOL_CORES=$SP_POOL_CORES
[ -n "$SP_MAIN_QOS" ] && export DEVICECTL_CHILD_SP_MAIN_QOS=$SP_MAIN_QOS
[ -n "$SP_QOS_SHAPE" ] && export DEVICECTL_CHILD_SP_QOS_SHAPE=$SP_QOS_SHAPE
[ -n "$SP_QOS_OBSERVE" ] && export DEVICECTL_CHILD_SP_QOS_OBSERVE=$SP_QOS_OBSERVE
[ -n "$SP_INPUT_LOG_MAX" ] && export DEVICECTL_CHILD_SP_INPUT_LOG_MAX=$SP_INPUT_LOG_MAX
[ -n "$SP_PATCH_SERVICE" ] && export DEVICECTL_CHILD_SP_PATCH_SERVICE=$SP_PATCH_SERVICE
[ -n "$SP_PATCH_CELLULAR" ] && export DEVICECTL_CHILD_SP_PATCH_CELLULAR=$SP_PATCH_CELLULAR
[ -n "$SP_PATCH_CHOOSE" ] && export DEVICECTL_CHILD_SP_PATCH_CHOOSE=$SP_PATCH_CHOOSE
[ -n "$SP_PATCH_DRILL" ] && export DEVICECTL_CHILD_SP_PATCH_DRILL=$SP_PATCH_DRILL
[ -n "$SP_REGION_COUNTRY" ] && export DEVICECTL_CHILD_SP_REGION_COUNTRY=$SP_REGION_COUNTRY
[ -n "$SP_REGION_LANGUAGES" ] && export DEVICECTL_CHILD_SP_REGION_LANGUAGES=$SP_REGION_LANGUAGES
[ -n "$SP_LOADING_DRILL" ] && export DEVICECTL_CHILD_SP_LOADING_DRILL=$SP_LOADING_DRILL
[ -n "$SP_PROFILES_DRILL" ] && export DEVICECTL_CHILD_SP_PROFILES_DRILL=$SP_PROFILES_DRILL
[ -n "$SP_RENEW" ] && export DEVICECTL_CHILD_SP_RENEW=$SP_RENEW
[ -n "$SP_FETCH_INDEXES" ] && export DEVICECTL_CHILD_SP_FETCH_INDEXES=$SP_FETCH_INDEXES
[ -n "$SP_SKIP_INTRO" ] && export DEVICECTL_CHILD_SP_SKIP_INTRO=$SP_SKIP_INTRO
[ -n "$SP_VPN_NO_LOCALDEVVPN" ] && export DEVICECTL_CHILD_SP_VPN_NO_LOCALDEVVPN=$SP_VPN_NO_LOCALDEVVPN
[ -n "$SP_VPN_NO_TUNNEL" ] && export DEVICECTL_CHILD_SP_VPN_NO_TUNNEL=$SP_VPN_NO_TUNNEL
[ -n "$SP_SCENE_CONNECT_LATE" ] && export DEVICECTL_CHILD_SP_SCENE_CONNECT_LATE=$SP_SCENE_CONNECT_LATE
[ -n "$SP_QUIT_DRILL" ] && export DEVICECTL_CHILD_SP_QUIT_DRILL=$SP_QUIT_DRILL
if [ -n "$SP_START_DRILL" ]; then
  xcrun devicectl device process launch --device "$SP_DEVICE" --terminate-existing -- $BUNDLE_ID "$@"
  echo "start screen drill $SP_START_DRILL launched: screenshot with xcrun devicectl device capture screenshot --device $SP_DEVICE"
  exit 0
fi
T0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
stamp() { perl -MTime::HiRes=time -ne 'BEGIN { $| = 1 } printf "%7.2f %s", time - '$T0', $_'; }
xcrun devicectl device process launch --device "$SP_DEVICE" --terminate-existing --console \
  -- $BUNDLE_ID "$@" 2>&1 | stamp > $OUT/console.txt &
CONSOLE=$!
# Follow the launch to the end of the prepare (ClientLauncher.swift reads the same lines): 180 s covers a
# disk image mount, which the helper does when the device has none.
for i in $(seq 900); do
  grep -q -e '\[sp:launch\] guest: detached' -e "\[sp:launch\] can't prepare" $OUT/console.txt && break
  kill -0 $CONSOLE 2>/dev/null || break
  sleep 0.2
done
grep -E '\[sp:launch\] (jit:|vpn:|can.t prepare|guest:)|ERROR' $OUT/console.txt || true
grep -q '\[sp:launch\] guest: detached' $OUT/console.txt || { echo "the client wasn't prepared (log: $OUT/console.txt)"; kill $CONSOLE 2>/dev/null; exit 1; }
wait $CONSOLE || true
cat $OUT/console.txt
