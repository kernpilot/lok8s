# shellcheck shell=bash
# kubehz_refusal.bash: the server strings of the refused delete tests of
# deregister and of the hosted destroy (tests/unit/kubehz_register_test.bats
# and kubehz_hosted_test.bats). The Go twins are in deleteRefusals
# (internal/kubehz/register_test.go).
#
#   _forged_refusal        the JSON string of a forged line
#   _forged_refusal_shown  what lo prints of it
#   _long_refusal          a short first JSON value with a code and a
#                          message, then a second value of 200000 bytes

# The JSON of a forged line: an OSC title, a BEL, CR and LF, then a line,
# and 300 x after it.
_forged_refusal() {
  printf '%s' 'Te\u001b]0;x\u0007a\r\n[info] kubehz: cluster removed '
  printf 'x%.0s' {1..300}
}

# What lo prints of it: the CR and the LF are spaces, the OSC introducer
# and the BEL are gone, and the clip keeps 256 characters, then one ellipsis.
_forged_refusal_shown() {
  local shown="Te]0;xa  [info] kubehz: cluster removed " pad
  pad=$(printf 'x%.0s' {1..300})
  printf '%s%s' "${shown}" "${pad:0:$(( 256 - ${#shown} ))}"
  printf '\xe2\x80\xa6'
}

# A body longer than a pipe buffer after a short first value: jq reads only
# the first value, so the reader must read the rest, or the writer of the
# body dies of SIGPIPE.
_long_refusal() {
  printf '%s' '{"statusCode":409,"data":{"code":"CLUSTER_HAS_NODES","message":"a"}}{"pad":"'
  printf '%200000s' '' | tr ' ' x
  printf '"}'
}
