#!/usr/bin/env bash
# Bluetooth audio health check for the PX13 — same spirit as check-audio.sh:
# every failure mode below degraded audio SILENTLY at least once (no error in
# any log, music just plays worse than it could).
#
#   bash check-bt-audio.sh        # prints OK/WARN per check, exits 1 on any FAIL
#
# Read-only: never reconnects a device, never switches profile, never restarts
# PipeWire/Bluetooth. Diagnoses what IS, nothing else.
#
# Verified against: PipeWire 1.6.12 + BlueZ 5.88, Sony WF-1000XM6 (LDAC) and
# Sennheiser MOMENTUM 3 (aptX) on 2026-12-12 — the codec decoder against real
# transport captures; the full live run of this script on an active stream is
# still pending (device was out of range when it was written).
set -u
RC=0

ok()   { printf '  OK   %s\n' "$1"; }
warn() { printf '  WARN %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; RC=1; }
info() { printf '  ---- %s\n' "$1"; }

command -v pactl  >/dev/null || { echo "pactl not found"; exit 1; }
command -v busctl >/dev/null || { echo "busctl not found"; exit 1; }

# --- codec identity table (PipeWire spa/plugins/bluez5/a2dp-codec-caps.h) ---
# vendor codecs carry company id + codec id in the negotiated Configuration;
# standard ones are identified by the single-byte A2DP codec type.
codec_name() { # $1=codec-type byte, $2=vendor u32, $3=codec_id u16
  case "$1" in
    0)   echo "SBC" ;;
    2)   echo "AAC" ;;
    255) case "$2/$3" in
           301/170)  echo "LDAC" ;;          # 0x12D / 0x00AA
           79/1)     echo "aptX" ;;          # 0x04F / 0x0001
           215/36)   echo "aptX HD" ;;       # 0x0D7 / 0x0024
           10/2|215/2) echo "aptX LL" ;;     # 0x00A|0x0D7 / 0x0002
           10/*)     echo "vendor 0x$(printf %x "$2")" ;;
           *)        echo "vendor 0x$(printf %x "$2")/0x$(printf %x "$3")" ;;
         esac ;;
    *)   echo "codec-type $1" ;;
  esac
}

# LDAC frequency bits (a2dp-codec-caps.h:190-195). Over classic A2DP only
# 44.1-96 appear; 176.4/192 exist in the header for LE Audio and are decoded
# here so an unexpected byte never looks like a known-good rate.
ldac_freq() {
  case "$1" in
    32) echo "44.1kHz" ;; 16) echo "48kHz" ;; 8) echo "88.2kHz" ;; 4) echo "96kHz" ;;
    2)  echo "176.4kHz" ;; 1) echo "192kHz" ;;
    *)  echo "?($1)" ;;
  esac
}
# LDAC channel modes: 0x01=stereo 0x02=dual 0x04=mono
ldac_chan() {
  case "$1" in
    1) echo "stereo" ;; 2) echo "dual" ;; 4) echo "mono" ;;
    *) echo "?($1)" ;;
  esac
}

echo "Bluetooth audio — $(date '+%F %T')"
echo

CARDS=$(pactl list cards short 2>/dev/null | awk '$2 ~ /^bluez_card/ {print $2}')
if [ -z "$CARDS" ]; then
  info "no Bluetooth card visible to PipeWire (adapter off? device off?)"
  exit 0
fi

for CARD in $CARDS; do
  NAME=$(pactl list cards 2>/dev/null | sed -n "/$CARD/,/^$/p" \
         | sed -n 's/.*bluez_card\.\([0-9a-f_]*\).*/\1/p' | head -1)
  MAC=$(echo "$NAME" | tr '_' ':')
  DEVNAME=$(timeout 10 bluetoothctl info "$MAC" 2>/dev/null | sed -n 's/^\tName: //p' | head -1)
  [ -n "$DEVNAME" ] || DEVNAME="$MAC"
  echo "[$DEVNAME]"

  # --- 1. connected? -------------------------------------------------------
  CONN=$(timeout 10 bluetoothctl info "$MAC" 2>/dev/null | sed -n 's/^\tConnected: //p' | head -1)
  if [ "$CONN" != yes ]; then
    info "not connected — nothing to check"
    echo
    continue
  fi

  # --- 2. active profile ---------------------------------------------------
  PROF=$(pactl list cards 2>/dev/null | sed -n "/$CARD/,/^$/p" | sed -n 's/.*Active Profile: //p' | head -1)
  [ -n "$PROF" ] || { bad "active profile"; echo "           card has no active profile"; }

  # HFP (headset profile) steals the link from A2DP: music drops to phone-quality.
  case "$PROF" in
    headset-*)
      # pactl needs the EXACT profile name — list the card's a2dp profiles and
      # suggest the highest-priority one instead of a name that may not exist.
      BEST=$(pactl list cards 2>/dev/null | sed -n "/$CARD/,/^$/p" \
             | grep -oE 'a2dp-sink[a-z-]*' | head -1)
      bad "profile is HFP ($PROF) — music is impossible on this profile.
           Fix: pactl set-card-profile $CARD ${BEST:-<an a2dp-sink profile listed by: pactl list cards>}" ;;
    off)       bad "profile is off — sink exists but plays nothing" ;;
    a2dp-*)    ok "active profile: $PROF" ;;
    *)         warn "unknown profile: $PROF" ;;
  esac

  # --- 3. negotiated codec (what the A2DP link is ACTUALLY using) ----------
  # The transport lives under the remote SEP objects BlueZ created while the
  # device is connected (/org/bluez/hci0/dev_.../sepN/fdM). Find it and read
  # Codec + Configuration. NOTE: busctl prints byte arrays in DECIMAL, and the
  # first byte of Configuration is the struct length (strip it before decoding).
  SEPFOUND=0; ACTIVE=0
  # sort -u: each sepN matches twice from the tree output (its own line and the
  # line of its /fdM child) — without it every SEP is probed twice.
  for SEP in $(timeout 10 busctl tree org.bluez 2>/dev/null | grep -oE "/org/bluez/[^/[:space:]]+/dev_${NAME}/sep[0-9]+" | sort -u); do
    FD=$(timeout 10 busctl tree org.bluez 2>/dev/null | grep -oE "${SEP}/fd[0-9]+" | head -1)
    [ -n "$FD" ] || continue
    SEPFOUND=1
    ST=$(timeout 10 busctl get-property org.bluez "$FD" org.bluez.MediaTransport1 State 2>/dev/null | tr -d '"')
    [ "$ST" = active ] || continue
    ACTIVE=1
    CT=$(timeout 10 busctl get-property org.bluez "$FD" org.bluez.MediaTransport1 Codec 2>/dev/null | awk '{print $2}')
    CFG=$(timeout 10 busctl get-property org.bluez "$FD" org.bluez.MediaTransport1 Configuration 2>/dev/null | awk '{$1=""; print}')
    # busctl decimal bytes -> hex, dropping the leading length byte
    CFGHEX=$(echo "$CFG" | awk '{for(i=1;i<=NF;i++) printf "%02x ", $i; print ""}' | sed 's/^[0-9a-f][0-9a-f] //')
    # layout after the leading length byte:
    #   vendor codecs (type 255): company u32 LE, codec_id u16 LE, then codec-specific
    #   SBC/AAC: identified by the Codec property alone
    VENDOR=0; CODECID=0; FREQ=""; CHAN=""
    if [ "$CT" = "255" ]; then
      # CFGHEX starts at the vendor company id (leading length byte already stripped)
      VENDOR=$(echo "$CFGHEX" | awk '{print strtonum("0x"$1)+strtonum("0x"$2)*256+strtonum("0x"$3)*65536+strtonum("0x"$4)*16777216}')
      CODECID=$(echo "$CFGHEX" | awk '{print strtonum("0x"$5)+strtonum("0x"$6)*256}')
      FREQB=$(echo "$CFGHEX" | awk '{print $7}')
      CHANB=$(echo "$CFGHEX" | awk '{print $8}')
      # hex string -> decimal for the bitfield tables (0x10=16=48kHz etc.).
      # validate first: $((16#zz)) aborts the substitution, so the || fallback
      # below a failing arithmetic expansion would never run.
      if [[ "$FREQB" =~ ^[0-9a-f]{1,2}$ ]]; then FREQ=$(ldac_freq "$((16#$FREQB))"); else FREQ="?($FREQB)"; fi
      if [[ "$CHANB" =~ ^[0-9a-f]{1,2}$ ]]; then CHAN=$(ldac_chan "$((16#$CHANB))"); else CHAN="?($CHANB)"; fi
    fi
    CN=$(codec_name "$CT" "$VENDOR" "$CODECID")
    if [ "$CN" = LDAC ]; then
      ok "negotiated codec: LDAC @ $FREQ $CHAN (Configuration: $CFGHEX)"
      # LDAC in High Reliability mode is not offered at all; if we ARE on LDAC
      # the Sound Connect mode is right. Warn only about the rate.
      case "$FREQ" in
        48kHz) info "48 kHz LDAC = up to 990 kbps; for 96 kHz/Hi-Res files see README (bluez5.default.rate)" ;;
        96kHz) ok "96 kHz LDAC — Hi-Res wireless active" ;;
      esac
    elif [ "$CN" = SBC ] || [ "$CN" = AAC ]; then
      warn "negotiated codec: $CN — a higher-quality profile may be available"
      info "available: $(pactl list cards 2>/dev/null | sed -n "/$CARD/,/^$/p" | grep -oE 'codec [A-Za-z-]+' | sort -u | tr '\n' ' ')"
      info "if the device is a Sony headset, LDAC requires Sound Connect app ->"
      info "  Bluetooth Connection Quality -> Priority on Sound Quality, then RECONNECT"
    else
      info "negotiated codec: $CN"
    fi
    # SBC-XQ: negotiated 551 kbps in theory, but observed to error the sink
    # every ~30 s on this stack (2026-12, MOMENTUM 3). Not worth the crackle.
    # Negotiated SBC struct (after the leading length byte, in busctl DECIMAL):
    #   $2=[chan:4|freq:4] $3=[alloc:2|sub:2|block:4] $4=min_bitpool $5=max_bitpool
    # SBC-XQ = max bitpool >= 51 (53 typical at 48 kHz joint stereo).
    if [ "$CN" = SBC ]; then
      BP=$(echo "$CFG" | awk '{print $5}')
      if [ "${BP:-0}" -ge 51 ] 2>/dev/null; then
        warn "SBC-XQ active (max bitpool $BP) — observed unstable on this stack (sink errors ~30 s, 2026-12)"
      fi
    fi
    break
  done
  if [ "$SEPFOUND" != 1 ]; then
    info "no A2DP transport object under the device (nothing connected/playing)"
  elif [ "$ACTIVE" != 1 ]; then
    info "A2DP transport exists but is idle — play audio to negotiate the codec"
  fi

  # --- 4. transport errors in the last 10 minutes --------------------------
  ERRS=$(timeout 10 journalctl --user --since "-10 minutes" --no-pager 2>/dev/null \
         | grep -iE "Failure in Bluetooth audio transport|bluez.*error" | grep -c . )
  if [ "${ERRS:-0}" -gt 0 ]; then
    warn "$ERRS Bluetooth transport error(s) in the last 10 min (journal):"
    timeout 10 journalctl --user --since "-10 minutes" --no-pager 2>/dev/null \
      | grep -iE "Failure in Bluetooth audio transport|bluez.*error" | tail -3 | sed 's/^/           /'
  else
    ok "no transport errors in the last 10 min"
  fi
  echo
done

[ "$RC" = 0 ] && echo "Bluetooth audio OK." || echo "Something is off — see the lines above."
exit "$RC"
