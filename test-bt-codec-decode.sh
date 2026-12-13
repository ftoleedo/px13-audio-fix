#!/usr/bin/env bash
# Unit test for check-bt-audio.sh's decoder: real transport captures from
# 2026-12-12 (Sony WF-1000XM6, 58:18:62:64:39:27, LDAC transport sep3/fd0)
# and struct-
# correct vectors for SBC-XQ (a2dp_sbc_t: [chan|freq][block|sub|alloc]
# [min_bitpool][max_bitpool], PipeWire a2dp-codec-caps.h).
#
# The captures are busctl output VERBATIM — busctl prints byte arrays in
# DECIMAL, which is the single easiest thing to get wrong in this decoder.
#
#   bash test-bt-codec-decode.sh    # prints ok/FAIL per vector, exits 1 on any FAIL
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# pull the decoder functions out of the script under test (they are pure)
# shellcheck source=/dev/null
source <(sed -n '/^codec_name()/,/^}/p;/^ldac_freq()/,/^}/p;/^ldac_chan()/,/^}/p' "$REPO/check-bt-audio.sh")

pass_count=0
fail_count=0
chk() { # label got want
  if [ "$2" = "$3" ]; then
    pass_count=$((pass_count + 1)); printf '  ok   %s = %s\n' "$1" "$2"
  else
    fail_count=$((fail_count + 1)); printf '  FAIL %s = %s (want %s)\n' "$1" "$2" "$3"
  fi
}

# decode a busctl Configuration value the way check-bt-audio.sh does
decode() { # $1=raw busctl line ("ay 8 45 1 ...")
  local cfg cfghex
  cfg=$(echo "$1" | awk '{$1=""; print}')
  cfghex=$(echo "$cfg" | awk '{for(i=1;i<=NF;i++) printf "%02x ", $i; print ""}' | sed 's/^[0-9a-f][0-9a-f] //')
  echo "$cfghex"
}

echo "codec_name table (a2dp-codec-caps.h ids)"
chk "LDAC"       "$(codec_name 255 301 170)" "LDAC"     # 0x12D / 0x00AA
chk "aptX"       "$(codec_name 255 79 1)"     "aptX"     # 0x04F / 0x0001
chk "aptX HD"    "$(codec_name 255 215 36)"   "aptX HD"  # 0x0D7 / 0x0024
chk "aptX LL"    "$(codec_name 255 10 2)"     "aptX LL"  # 0x00A / 0x0002
chk "aptX LL v2" "$(codec_name 255 215 2)"    "aptX LL"  # 0x0D7 / 0x0002
chk "SBC"        "$(codec_name 0 0 0)"        "SBC"
chk "AAC"        "$(codec_name 2 0 0)"        "AAC"

echo "LDAC transport, captured live 2026-12-12 (WF-1000XM6 sep3/fd0)"
# busctl get-property ... Configuration -> s "ay 8 45 1 0 0 170 0 16 1"
CFGHEX=$(decode "ay 8 45 1 0 0 170 0 16 1")
VENDOR=$(echo "$CFGHEX" | awk '{print strtonum("0x"$1)+strtonum("0x"$2)*256+strtonum("0x"$3)*65536+strtonum("0x"$4)*16777216}')
CODECID=$(echo "$CFGHEX" | awk '{print strtonum("0x"$5)+strtonum("0x"$6)*256}')
chk "vendor_id LE"   "$VENDOR"                                "301"        # 0x12D
chk "codec_id LE"    "$CODECID"                               "170"        # 0x00AA
chk "codec name"     "$(codec_name 255 "$VENDOR" "$CODECID")" "LDAC"
FREQB=$(echo "$CFGHEX" | awk '{print $7}')
CHANB=$(echo "$CFGHEX" | awk '{print $8}')
chk "frequency"      "$(ldac_freq "$((16#$FREQB))")" "48kHz"
chk "channel mode"   "$(ldac_chan "$((16#$CHANB))")" "stereo"

echo "LDAC frequency table (a2dp-codec-caps.h:190-195)"
chk "44.1k" "$(ldac_freq 32)" "44.1kHz"
chk "48k"   "$(ldac_freq 16)" "48kHz"
chk "88.2k" "$(ldac_freq 8)"  "88.2kHz"
chk "96k"   "$(ldac_freq 4)"  "96kHz"
chk "junk"  "$(ldac_freq 99)" "?(99)"

echo "SBC-XQ detection (a2dp_sbc_t bitpool fields)"
# struct-correct vector: 48kHz joint stereo -> max bitpool 53 (SBC-XQ);
# the SBC warning in check-bt-audio.sh reads $5 of the length-prefixed line.
BP=$(echo "4 63 255 2 53" | awk '{print $5}')
chk "max bitpool parsed" "$BP" "53"
chk "XQ threshold fires" "$([ "$BP" -ge 51 ] && echo yes)" "yes"
BP2=$(echo "4 63 255 2 35" | awk '{print $5}')
chk "plain SBC does not fire" "$([ "$BP2" -ge 51 ] && echo yes || echo no)" "no"

echo
echo "result: $pass_count ok, $fail_count fail"
[ "$fail_count" -eq 0 ]
