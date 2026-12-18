#!/bin/sh
# Claude Code hook (Stop, Notification) -> Ledge notch alert.
# Reads the hook's JSON from stdin, hands it to Ledge in the background and exits
# at once, so it never slows Claude Code down. Does nothing if Ledge isn't running.
input=$(cat)
/usr/bin/osascript -l JavaScript - "$input" "${__CFBundleIdentifier:-}" "${TERM_PROGRAM:-}" >/dev/null 2>&1 <<'JS' &
function run(argv) {
  ObjC.import("Foundation");
  var msg = JSON.stringify({ payload: argv[0], bundle: argv[1], term: argv[2] });
  $.NSDistributedNotificationCenter.defaultCenter
    .postNotificationNameObjectUserInfoDeliverImmediately("local.ledge.claude", msg, $(), true);
}
JS
exit 0
