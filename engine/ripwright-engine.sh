#!/bin/bash
# =============================================================================
# ripwright-engine.sh — movie or TV rip + encode
# =============================================================================
# Usage:
#   ./ripwright-engine.sh [disc_id]
#   ./ripwright-engine.sh --movie [disc_id]
#   ./ripwright-engine.sh --show "Show Name" --season 1 [--start 1] [--yes] [disc_id]
#
# A disc with one long feature is a movie, same as v2-4: one title, the
# HQ 1080p30 Surround preset, copy to the Movies folder (RIPWRIGHT_MOVIES_DIR).
#
# A disc with a group of similar-length titles is a show. Menus fall outside
# that group. A play-all that is about as long as every episode added together
# is skipped (sum-wins: ≈sum of the cluster beats the old "double" keep). A
# title about twice the median that is NOT ≈sum may still be kept as a possible
# double episode. The script prints the names it will write and waits, unless
# --yes is passed. New files go under the TV folder, e.g.:
#   $RIPWRIGHT_TV_DIR/Show Name/Season 01/Show Name - S01E01.mp4
# Existing files are skipped, not overwritten.
#
# v2-7 classification (kept):
#   - Menu floor, episode-median floor, dominant-feature movie override.
#   - --movie skips classify; decision line always printed.
#   - --show NAME --season N forces show mode (never auto-movie). Episode
#     plan clusters similar lengths first, then keeps that set (+ doubles /
#     near specials) and skips play-all / season-composite titles. When there
#     is no usable cluster (e.g. finale discs with 48m + 76m), all titles ≥
#     EPISODE_MIN stay candidates — unless the only candidate is a lone
#     feature-length title (ambiguous movie), which stops with a title table.
#
# v2-8 show pipeline:
#   - One MakeMKV rip at a time (drive bound).
#   - One HandBrake encode at a time (CPU bound).
#   - After each episode rips, it is queued for encode while the next title
#     rips. Encode + Movies/TV copy run in a background worker.
#   - At most MAX_PENDING_MKVS raw files wait for encode so disk stays bounded.
#   - Movies stay single-title serial (nothing useful to overlap).
#
# v2-9 fix:
#   - Encode worker reads the job FIFO on FD 4, not stdin. HandBrake/flatpak
#     were inheriting stdin=FIFO and consuming the next job line (title ripped
#     and queued, then silently skipped; raw mkv left in Temp).
#   - Child tools also get stdin from /dev/null as belt-and-suspenders.
#   - After the worker exits, refuse success if any queued raw mkv still exists.
#
# After each rip, the audio is measured across ALL tracks (max channels).
# Six or more → HQ 1080p30 Surround; fewer → Fast 1080p30 (stereo only, so a
# stereo show does not grow a fake surround track). Neither preset upscales.
# HandBrake presets default to audio track 1; we override with -a N (or N,N for
# Surround's dual encode) so the best multi-channel track is used, not the
# first stereo/commentary track MakeMKV often lists first.
#
# Encode accelerator (Lean 2): if NVENC H.264 is available, encode with
# nvenc_h264 CQ/preset overrides on top of the audio/subs from the stock
# preset; on missing GPU or failure, fall back to plain x264 presets.
# =============================================================================
set -euo pipefail

# ========================= CONFIG =========================
MIN_LENGTH_SECONDS=3600
RUNTIME_THRESHOLD_SECONDS=660
LONG_TITLE_WARN_SECONDS=14400
MIN_FREE_GB=100                # parallel show: up to two raw mkvs + one encode in flight
MENU_FLOOR_SECONDS=180         # logos/menus/trailers; real episodes start near ~3+ min
CLUSTER_RATIO=150              # 1.50x: same-length episodes, not a short extra and not a double
SHOW_PAIR_MAX_SECONDS=4500     # two titles under 75 min can be a show; two movie cuts are longer
EPISODE_MIN_SECONDS=600        # cluster median must be >= 10 min to count as episodes
SHORT_CLUSTER_MAX_SECONDS=900  # median under 15 min + a 60+ min title → movie (trailers)
# MakeMKV title indices are only stable if info + mkv use the SAME minlength.
# Default makemkvcon mkv minlength is 120; a lower info-only floor shifts title
# ids so the selected index can rip a short stub instead of the feature. Keep one constant.
MAKE_MKV_MINLENGTH="${RIPWRIGHT_MAKEMKV_MINLENGTH:-60}"
# Multi-cut family: long titles within this many seconds of the longest → prefer shortest (theatrical).
CUT_FAMILY_WINDOW_SECONDS=$((60 * 60))
# BD obfuscation: huge feature-length cluster → movie, not show.
OBFUSCATION_MIN_COUNT=20
# After obfuscation→movie: size-first pick; keep other-cuts warn short.
OBFUSCATION_OTHER_CUTS_MAX=5
# Post-rip sanity: raw must be close to the selected title's scanned duration.
RIP_DURATION_MIN_RATIO=85       # percent of expected; below → reject
RIP_DURATION_SLACK_SECONDS=300  # also reject if raw + slack < expected
RIP_MIN_BYTES_FEATURE=209715200 # 200MB floor when expected ≥ 60m (stub catch)
MAX_PENDING_MKVS=2             # raw episodes waiting on encode before the next rip waits
# Ripwright GUI may override these via environment:
BASE_DIR="${RIPWRIGHT_BASE_DIR:-$HOME/Videos/Ripwright}"
TEMP_DIR="$BASE_DIR/Temp"
COMPLETED_DIR="$BASE_DIR/Completed"
LOG_DIR="$BASE_DIR/logs"
# Internal name NAS_TARGET = Movies destination (legacy varname; never say NAS in UI).
NAS_TARGET="${RIPWRIGHT_MOVIES_DIR:-$HOME/Videos/Ripwright/Movies}"
TV_TARGET="${RIPWRIGHT_TV_DIR:-$HOME/Videos/Ripwright/TV}"
EJECT_WHEN_DONE="${RIPWRIGHT_EJECT_WHEN_DONE:-1}"
PRESET="HQ 1080p30 Surround"
STEREO_PRESET="Fast 1080p30"
# Lean 2: NVENC H.264 when available (CQ 17 / slow). Force CPU with RIPWRIGHT_FORCE_X264=1.
NVENC_CQ="${RIPWRIGHT_NVENC_CQ:-17}"
NVENC_ENC_PRESET="${RIPWRIGHT_NVENC_PRESET:-slow}"
_NVENC_OK=""
# =========================================================

SHOW_NAME=""
SEASON=""
START_EPISODE=1
ASSUME_YES=0
FORCE_MOVIE=0
DISC_ID=0

die() {
    printf '❌ %s\n' "$*" >&2
    exit 1
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --show)
                [[ $# -ge 2 ]] || die "--show needs a name"
                SHOW_NAME=$2
                shift 2
                ;;
            --season)
                [[ $# -ge 2 ]] || die "--season needs a number"
                SEASON=$2
                shift 2
                ;;
            --start)
                [[ $# -ge 2 ]] || die "--start needs an episode number"
                START_EPISODE=$2
                shift 2
                ;;
            --movie) FORCE_MOVIE=1; shift ;;
            --yes) ASSUME_YES=1; shift ;;
            --)
                shift
                break
                ;;
            *)
                if [[ "$1" =~ ^[0-9]+$ ]]; then
                    DISC_ID=$1
                    shift
                else
                    die "Unknown argument: $1"
                fi
                ;;
        esac
    done
    [[ "$SEASON" == "" || "$SEASON" =~ ^[0-9]+$ ]] || die "Season must be a number"
    [[ "$START_EPISODE" =~ ^[0-9]+$ ]] || die "Start episode must be a number"
    if ((FORCE_MOVIE == 1)) && [[ -n "$SHOW_NAME" || -n "$SEASON" ]]; then
        die "Use either --movie or --show, not both."
    fi
}

clean_title() {
    local name="$1"
    name=$(printf '%s' "$name" | tr -d '\000-\037' | tr '/' '-')
    name=$(printf '%s' "$name" | sed -E 's/[[:space:]]+/ /g; s/^ +//; s/ +$//; s/[. ]+$//')
    if [[ "$name" != *" "* && "$name" == *"_"* ]]; then
        name=${name//_/ }
    fi
    printf '%s' "$name"
}

is_junk_title() {
    local name="${1,,}"
    [[ -z "$name" || ${#name} -lt 4 ]] && return 0
    [[ "$name" =~ ^title[_[:space:]-]*[0-9]+$ ]] && return 0
    [[ "$name" == "unknown" || "$name" == "unknown disc" ]] && return 0
    return 1
}

# Prints "title_id seconds", shortest first. minimum 0 keeps every timed title.
titles_from_scan() {
    local scan_log="$1"
    local minimum="${2:-0}"
    local line t h m s duration
    while IFS= read -r line; do
        if [[ $line =~ ^TINFO:([0-9]+),9,0,\"([0-9]+):([0-9]+):([0-9]+)\" ]]; then
            t="${BASH_REMATCH[1]}"
            h="${BASH_REMATCH[2]}"
            m="${BASH_REMATCH[3]}"
            s="${BASH_REMATCH[4]}"
            duration=$((10#${h} * 3600 + 10#${m} * 60 + 10#${s}))
            if ((duration >= minimum)); then
                printf '%s %s\n' "$t" "$duration"
            fi
        fi
    done < "$scan_log" | sort -k2 -n
}

# One-pass title attrs for obfuscation size-first pick.
# Prints: id duration size_bytes segments chapters playlist
# Only titles with duration >= minimum. Missing size/segs/chapters → 0.
title_pick_attrs_from_scan() {
    local scan_log="$1"
    local minimum="${2:-0}"
    awk -v min="$minimum" '
    /^TINFO:/ {
        line = $0
        # TINFO:id,code,flags,"value"
        rest = substr(line, 7)
        split(rest, parts, ",")
        if (parts[1] == "" || parts[2] == "") next
        id = parts[1] + 0
        code = parts[2] + 0
        if (!match(line, /,"(.*)"$/)) next
        val = substr(line, RSTART + 2, RLENGTH - 3)
        seen[id] = 1
        if (code == 9) {
            n = split(val, t, ":")
            if (n == 3) {
                dur[id] = (t[1] + 0) * 3600 + (t[2] + 0) * 60 + (t[3] + 0)
            }
        } else if (code == 11) {
            size[id] = val + 0
        } else if (code == 25) {
            segs[id] = val + 0
        } else if (code == 8) {
            ch[id] = val + 0
        } else if (code == 16) {
            pl[id] = val
        }
    }
    END {
        for (id in seen) {
            d = dur[id] + 0
            if (d >= min) {
                printf "%d %d %d %d %d %s\n", id, d, size[id] + 0, segs[id] + 0, ch[id] + 0, pl[id]
            }
        }
    }
    ' "$scan_log"
}

# Human size for logs (bytes → GiB-ish MakeMKV style).
fmt_bytes_approx() {
    local b="${1:-0}"
    if ((b <= 0)); then
        printf '0'
        return
    fi
    awk -v b="$b" 'BEGIN {
        if (b >= 1073741824) printf "%.1f GB", b / 1073741824
        else if (b >= 1048576) printf "%.0f MB", b / 1048576
        else printf "%d B", b
    }'
}

disc_name_from_scan() {
    local scan_log="$1"
    grep -m1 -oP 'CINFO:0,0,"\K[^"]*' "$scan_log" || true
}

# Decide movie vs show from "id seconds" lines on stdin (already over the menu floor).
# Prints: mode movie|show|none
#         decision ...               (human-readable why)
#         episode ID SECONDS [double]
#         skip ID SECONDS reason
#         chosen ID SECONDS          (movie only)
classify_titles() {
    local -a ids=() durs=()
    local id dur
    while read -r id dur; do
        [[ -n "$id" ]] || continue
        ids+=("$id")
        durs+=("$dur")
    done

    if ((${#ids[@]} == 0)); then
        printf 'mode none\n'
        printf 'decision no titles above menu floor (%ss)\n' "$MENU_FLOOR_SECONDS"
        return 0
    fi

    local best_count=0 best_seed=-1 i j seed_dur ratio_num
    for i in "${!ids[@]}"; do
        seed_dur=${durs[$i]}
        ((seed_dur > 0)) || continue
        local count=0
        for j in "${!ids[@]}"; do
            ratio_num=$((durs[j] * 100 / seed_dur))
            if ((ratio_num >= 10000 / CLUSTER_RATIO && ratio_num <= CLUSTER_RATIO)); then
                count=$((count + 1))
            fi
        done
        if ((count > best_count)); then
            best_count=$count
            best_seed=$i
        fi
    done

    if ((best_seed < 0)); then
        printf 'mode none\n'
        printf 'decision no usable durations\n'
        return 0
    fi

    seed_dur=${durs[$best_seed]}
    local -a ep_ids=() ep_durs=()
    local -a other_ids=() other_durs=()
    for j in "${!ids[@]}"; do
        ratio_num=$((durs[j] * 100 / seed_dur))
        if ((ratio_num >= 10000 / CLUSTER_RATIO && ratio_num <= CLUSTER_RATIO)); then
            ep_ids+=("${ids[$j]}")
            ep_durs+=("${durs[$j]}")
        else
            other_ids+=("${ids[$j]}")
            other_durs+=("${durs[$j]}")
        fi
    done

    local sum=0 median
    for dur in "${ep_durs[@]}"; do
        sum=$((sum + dur))
    done
    # Median of the cluster. Odd count picks the middle after a duration sort.
    local -a by_dur=()
    mapfile -t by_dur < <(
        for k in "${!ep_ids[@]}"; do
            printf '%s %s\n' "${ep_durs[$k]}" "${ep_ids[$k]}"
        done | sort -n
    )
    median=${by_dur[$((${#by_dur[@]} / 2))]%% *}

    local longest_id="" longest=0
    for k in "${!ids[@]}"; do
        if ((durs[k] >= MIN_LENGTH_SECONDS && durs[k] > longest)); then
            longest=${durs[$k]}
            longest_id=${ids[$k]}
        fi
    done

    local is_show=0 reason=""
    # Cluster alone is not enough: median must look like real episodes, not trailers.
    if ((best_count >= 3 && median >= EPISODE_MIN_SECONDS)); then
        is_show=1
        reason="cluster of ${best_count} near $(fmt_duration "$median")"
    elif ((best_count >= 2 && median >= EPISODE_MIN_SECONDS && median < SHOW_PAIR_MAX_SECONDS)); then
        is_show=1
        reason="pair of ${best_count} near $(fmt_duration "$median") (under pair cap)"
    elif ((best_count >= 3 && median < EPISODE_MIN_SECONDS)); then
        reason="cluster of ${best_count} median $(fmt_duration "$median") below episode floor $(fmt_duration "$EPISODE_MIN_SECONDS")"
    elif ((best_count >= 2 && median < EPISODE_MIN_SECONDS)); then
        reason="pair median $(fmt_duration "$median") below episode floor"
    else
        reason="no episode-length cluster (best_count=${best_count} median=$(fmt_duration "$median"))"
    fi

    # Trailer-padded movie: short cluster + a real feature → movie, never show.
    if ((is_show == 1 && longest > 0 && median < SHORT_CLUSTER_MAX_SECONDS)); then
        is_show=0
        reason="dominant feature title ${longest_id} $(fmt_duration "$longest") beats short cluster median $(fmt_duration "$median")"
    fi

    # BD playlist obfuscation: dozens of near-identical feature-length titles
    # (e.g. n≈200 at ~2h) look like a season — force movie.
    if ((is_show == 1 && best_count >= OBFUSCATION_MIN_COUNT && median >= MIN_LENGTH_SECONDS)); then
        is_show=0
        reason="obfuscation: cluster of ${best_count} feature-length median $(fmt_duration "$median") → movie"
    fi

    local decision
    decision="cluster n=${best_count} median=$(fmt_duration "$median")"
    if [[ -n "$longest_id" ]]; then
        decision+=" | long=${longest_id} $(fmt_duration "$longest")"
    else
        decision+=" | long=none"
    fi
    if ((is_show == 1)); then
        decision+=" | decision=show (${reason})"
    else
        decision+=" | decision=movie (${reason})"
    fi

    if ((is_show == 0)); then
        printf 'mode movie\n'
        printf 'decision %s\n' "$decision"
        if [[ -n "$longest_id" ]]; then
            printf 'chosen %s %s\n' "$longest_id" "$longest"
        fi
        return 0
    fi

    printf 'mode show\n'
    printf 'decision %s\n' "$decision"
    # Disc order, not duration order.
    local -a ordered=()
    mapfile -t ordered < <(
        for k in "${!ep_ids[@]}"; do
            printf '%s %s\n' "${ep_ids[$k]}" "${ep_durs[$k]}"
        done | sort -n
    )
    local line eid edur
    for line in "${ordered[@]}"; do
        printf 'episode %s %s\n' "${line%% *}" "${line##* }"
    done

    for k in "${!other_ids[@]}"; do
        edur=${other_durs[$k]}
        eid=${other_ids[$k]}
        if ((median > 0 && edur * 100 >= median * 160 && edur * 100 <= median * 240)); then
            printf 'episode %s %s double\n' "$eid" "$edur"
        elif ((sum > 0 && edur * 100 >= sum * 80 && edur > median * 2)); then
            printf 'skip %s %s play-all\n' "$eid" "$edur"
        else
            printf 'skip %s %s extra\n' "$eid" "$edur"
        fi
    done
}

fmt_duration() {
    local s=$1
    printf '%d:%02d:%02d' $((s / 3600)) $(((s % 3600) / 60)) $((s % 60))
}

# Forced --show plan from "id seconds" lines on stdin (already over menu floor).
# Cluster similar episode lengths first, then skip play-all / season-composite
# titles. Prefer episode-shaped cluster medians (≈15–75m) over short
# featurette groups with a higher count. Sum-wins-over-double: if a non-cluster
# title is ≈ sum of the cluster (±20%), skip as play-all BEFORE the double keep
# — on 2-ep discs the play-all is ~2× median / ~sum, which used to land in the
# double band and get kept. Softened play-all floor is ≥ 2× median (was strict
# >). Keep doubles only when ~1.6–2.4× median and NOT ≈sum. Near specials ≤ ~3.5×
# and under play-all sum. No usable cluster → keep every title ≥ EPISODE_MIN
# (finale discs), except a lone ≥60m title with no companions (ambiguous movie)
# which refuses.
plan_show_forced() {
    local -a ids=() durs=()
    local id dur
    while read -r id dur; do
        [[ -n "$id" ]] || continue
        ids+=("$id")
        durs+=("$dur")
    done

    local -a cand_ids=() cand_durs=()
    local -a floor_ids=() floor_durs=()
    local k
    for k in "${!ids[@]}"; do
        if ((durs[k] >= EPISODE_MIN_SECONDS)); then
            cand_ids+=("${ids[$k]}")
            cand_durs+=("${durs[$k]}")
        else
            floor_ids+=("${ids[$k]}")
            floor_durs+=("${durs[$k]}")
        fi
    done

    if ((${#cand_ids[@]} == 0)); then
        printf 'mode show\n'
        printf 'decision forced --show | episodes=0 from titles ≥ %s | decision=show (forced --show, none above floor)\n' \
            "$(fmt_duration "$EPISODE_MIN_SECONDS")"
        for k in "${!floor_ids[@]}"; do
            printf 'skip %s %s under-episode-floor\n' "${floor_ids[$k]}" "${floor_durs[$k]}"
        done
        return 0
    fi

    # Best same-length cluster among episode-floor candidates.
    # Prefer episode-shaped medians (≈15–75m) over short featurette clusters
    # even when the short group has a higher count — otherwise extras win and
    # real episodes get skipped as play-all/composite.
    local best_count=0 best_seed=-1 best_median=0 best_episode_shaped=0 i j seed_dur ratio_num
    for i in "${!cand_ids[@]}"; do
        seed_dur=${cand_durs[$i]}
        ((seed_dur > 0)) || continue
        local count=0
        local -a seed_match_durs=()
        for j in "${!cand_ids[@]}"; do
            ratio_num=$((cand_durs[j] * 100 / seed_dur))
            if ((ratio_num >= 10000 / CLUSTER_RATIO && ratio_num <= CLUSTER_RATIO)); then
                count=$((count + 1))
                seed_match_durs+=("${cand_durs[$j]}")
            fi
        done
        ((count >= 2)) || continue
        local -a seed_sorted=()
        mapfile -t seed_sorted < <(printf '%s\n' "${seed_match_durs[@]}" | sort -n)
        local seed_median=${seed_sorted[$((${#seed_sorted[@]} / 2))]}
        local episode_shaped=0
        if ((seed_median >= SHORT_CLUSTER_MAX_SECONDS && seed_median < SHOW_PAIR_MAX_SECONDS)); then
            episode_shaped=1
        fi
        if ((episode_shaped > best_episode_shaped)) \
            || ((episode_shaped == best_episode_shaped && count > best_count)) \
            || ((episode_shaped == best_episode_shaped && count == best_count && seed_median > best_median)); then
            best_count=$count
            best_seed=$i
            best_median=$seed_median
            best_episode_shaped=$episode_shaped
        fi
    done

    local use_cluster=0 median=0 sum=0
    local -a ep_ids=() ep_flags=() skip_ids=() skip_durs=() skip_reasons=()
    local -a cluster_ids=() cluster_durs=()

    if ((best_seed >= 0)); then
        seed_dur=${cand_durs[$best_seed]}
        for j in "${!cand_ids[@]}"; do
            ratio_num=$((cand_durs[j] * 100 / seed_dur))
            if ((ratio_num >= 10000 / CLUSTER_RATIO && ratio_num <= CLUSTER_RATIO)); then
                cluster_ids+=("${cand_ids[$j]}")
                cluster_durs+=("${cand_durs[$j]}")
                sum=$((sum + cand_durs[j]))
            fi
        done
        local -a by_dur=()
        mapfile -t by_dur < <(
            for k in "${!cluster_ids[@]}"; do
                printf '%s %s\n' "${cluster_durs[$k]}" "${cluster_ids[$k]}"
            done | sort -n
        )
        median=${by_dur[$((${#by_dur[@]} / 2))]%% *}
        # Solid episode cluster: ≥3 any median, or a short pair under the movie-cut pair cap.
        if ((best_count >= 3 && median >= EPISODE_MIN_SECONDS)); then
            use_cluster=1
        elif ((best_count >= 2 && median >= EPISODE_MIN_SECONDS && median < SHOW_PAIR_MAX_SECONDS)); then
            use_cluster=1
        fi
    fi

    if ((use_cluster == 1)); then
        # Mark cluster membership for O(n) passes.
        local -A in_cluster=()
        for k in "${!cluster_ids[@]}"; do
            in_cluster["${cluster_ids[$k]}"]=1
        done
        for k in "${!cand_ids[@]}"; do
            id=${cand_ids[$k]}
            dur=${cand_durs[$k]}
            if [[ -n "${in_cluster[$id]:-}" ]]; then
                ep_ids+=("$id")
                ep_flags+=("")
                continue
            fi
            # Sum-wins-over-double: ≈sum of the episode cluster is a play-all /
            # season composite (2-ep discs: play-all ≈ 2× median ≈ sum, which used
            # to match the double band first and get kept).
            if ((sum > 0 && dur * 100 >= sum * 80 && dur * 100 <= sum * 120)); then
                skip_ids+=("$id")
                skip_durs+=("$dur")
                skip_reasons+=("play-all/composite")
                continue
            fi
            # Double episode band (same window as auto-classify) — only when not ≈sum.
            if ((median > 0 && dur * 100 >= median * 160 && dur * 100 <= median * 240)); then
                ep_ids+=("$id")
                ep_flags+=("double")
                continue
            fi
            # Play-all / season composite: ≥ 2× median and ~sum of the set,
            # or absurdly longer than the median alone (≥4×).
            if ((median > 0 && dur * 100 >= median * 200 && sum > 0 && dur * 100 >= sum * 80)); then
                skip_ids+=("$id")
                skip_durs+=("$dur")
                skip_reasons+=("play-all/composite")
                continue
            fi
            if ((median > 0 && dur >= median * 4)); then
                skip_ids+=("$id")
                skip_durs+=("$dur")
                skip_reasons+=("play-all/composite")
                continue
            fi
            # Near special: longer than the cluster but not play-all-sized.
            if ((median > 0 && dur > median && dur * 10 <= median * 35 && (sum == 0 || dur * 100 < sum * 80))); then
                ep_ids+=("$id")
                ep_flags+=("")
                continue
            fi
            # Shorter-than-cluster extras, odd outliers → skip (not a main ep).
            skip_ids+=("$id")
            skip_durs+=("$dur")
            if ((dur < median)); then
                skip_reasons+=("extra")
            else
                skip_reasons+=("outside-episode-cluster")
            fi
        done
    else
        # No tight cluster (finale / disparate lengths). Keep all ≥ floor unless the
        # only candidate is a lone feature-length title — likely a movie disc.
        local long_n=0
        for k in "${!cand_ids[@]}"; do
            if ((cand_durs[k] >= MIN_LENGTH_SECONDS)); then
                long_n=$((long_n + 1))
            fi
        done
        if ((${#cand_ids[@]} == 1 && long_n == 1)); then
            printf 'mode none\n'
            printf 'decision forced --show | ambiguous: lone title %s %s (≥ %sm) with no episode cluster — use --movie or check titles\n' \
                "${cand_ids[0]}" "$(fmt_duration "${cand_durs[0]}")" "$((MIN_LENGTH_SECONDS / 60))"
            printf 'skip %s %s ambiguous-lone-feature\n' "${cand_ids[0]}" "${cand_durs[0]}"
            for k in "${!floor_ids[@]}"; do
                printf 'skip %s %s under-episode-floor\n' "${floor_ids[$k]}" "${floor_durs[$k]}"
            done
            return 0
        fi
        for k in "${!cand_ids[@]}"; do
            ep_ids+=("${cand_ids[$k]}")
            ep_flags+=("")
        done
    fi

    for k in "${!floor_ids[@]}"; do
        skip_ids+=("${floor_ids[$k]}")
        skip_durs+=("${floor_durs[$k]}")
        skip_reasons+=("under-episode-floor")
    done

    local count=${#ep_ids[@]}
    printf 'mode show\n'
    if ((use_cluster == 1)); then
        printf 'decision forced --show | episodes=%s cluster n=%s median=%s | skipped play-all/composite/extra | decision=show (forced --show)\n' \
            "$count" "$best_count" "$(fmt_duration "$median")"
    else
        printf 'decision forced --show | episodes=%s from titles ≥ %s (no tight cluster) | decision=show (forced --show)\n' \
            "$count" "$(fmt_duration "$EPISODE_MIN_SECONDS")"
    fi

    # Disc order by title id; keep original ep_flags index through the sort.
    local -A dur_by_id=()
    for k in "${!ids[@]}"; do
        dur_by_id["${ids[$k]}"]=${durs[$k]}
    done
    local -a ordered=()
    mapfile -t ordered < <(
        for k in "${!ep_ids[@]}"; do
            printf '%s %s %s\n' "${ep_ids[$k]}" "${dur_by_id[${ep_ids[$k]}]}" "$k"
        done | sort -n
    )
    local line eid edur eidx eflag
    for line in "${ordered[@]}"; do
        [[ -n "$line" ]] || continue
        read -r eid edur eidx <<< "$line"
        eflag=${ep_flags[$eidx]:-}
        if [[ "$eflag" == "double" ]]; then
            printf 'episode %s %s double\n' "$eid" "$edur"
        else
            printf 'episode %s %s\n' "$eid" "$edur"
        fi
    done
    for k in "${!skip_ids[@]}"; do
        printf 'skip %s %s %s\n' "${skip_ids[$k]}" "${skip_durs[$k]}" "${skip_reasons[$k]}"
    done
}

episode_filename() {
    local show=$1 season=$2 episode=$3
    printf '%s - S%02dE%02d.mp4' "$show" "$season" "$episode"
}

refuse_if_apps_open() {
    local busy=()
    if pgrep -x ghb >/dev/null 2>&1; then
        busy+=("HandBrake")
    fi
    if pgrep -x makemkv >/dev/null 2>&1 || pgrep -x makemkvcon >/dev/null 2>&1; then
        busy+=("MakeMKV")
    fi
    if ((${#busy[@]} > 0)); then
        local joined verb="is"
        printf -v joined '%s and ' "${busy[@]}"
        joined=${joined% and }
        if ((${#busy[@]} > 1)); then
            verb="are"
        fi
        die "Refusing to start: ${joined} ${verb} already open. Close the open app first so this run cannot fight it."
    fi
}

release_lock() {
    rmdir "${BASE_DIR}/.rip.lock" 2>/dev/null || true
}

notify() {
    if command -v notify-send >/dev/null 2>&1; then
        notify-send "rip-disc" "$1" || true
    fi
}

rip_failed_in_log() {
    local log=$1
    grep -q "Failed to save title" "$log" 2>/dev/null && return 0
    grep -q "0 titles saved, 1 failed" "$log" 2>/dev/null && return 0
    return 1
}

# Duration of a media file in whole seconds (0 if unknown).
media_duration_seconds() {
    local file=$1
    local _mi _ff out ms
    if _mi=$(_resolve_bin mediainfo); then
        out=$("$_mi" --Inform='General;%Duration%' "$file" 2>/dev/null | head -n1 || true)
        out=${out%%.*}
        if [[ "$out" =~ ^[0-9]+$ ]] && ((out > 0)); then
            # mediainfo General;%Duration% is milliseconds
            printf '%s' "$((out / 1000))"
            return 0
        fi
    fi
    if _ff=$(_resolve_bin ffprobe); then
        out=$("$_ff" -v error -show_entries format=duration -of default=nokey=1:noprint_wrappers=1 "$file" 2>/dev/null | head -n1 || true)
        out=${out%%.*}
        if [[ "$out" =~ ^[0-9]+$ ]] && ((out > 0)); then
            printf '%s' "$out"
            return 0
        fi
    fi
    printf '0'
}

# After MakeMKV: reject stub/wrong-title rips before encode (T2 index-shift case).
# expected_seconds = scanned duration for the title id we asked to rip.
verify_rip_matches_expected() {
    local raw=$1 expected=$2
    local raw_dur size min_ok
    [[ -f "$raw" ]] || return 1
    raw_dur=$(media_duration_seconds "$raw")
    size=$(stat -c%s "$raw" 2>/dev/null || echo 0)
    echo "Rip check: raw $(fmt_duration "$raw_dur") · $(numfmt --to=iec-i --suffix=B "$size" 2>/dev/null || echo "${size}B") · expected $(fmt_duration "$expected")" >&2

    if ((expected >= MIN_LENGTH_SECONDS)); then
        if ((size < RIP_MIN_BYTES_FEATURE)); then
            echo "❌ Rip looks like a stub: file is only ${size} bytes (expected a ≥60m title). Wrong MakeMKV title index or bad read." >&2
            return 1
        fi
        if ((raw_dur <= 0)); then
            echo "⚠ Could not read raw Duration — size passed feature floor; continuing." >&2
            return 0
        fi
        min_ok=$((expected * RIP_DURATION_MIN_RATIO / 100))
        if ((raw_dur < min_ok)) || ((raw_dur + RIP_DURATION_SLACK_SECONDS < expected)); then
            echo "❌ Rip duration $(fmt_duration "$raw_dur") is far below selected title $(fmt_duration "$expected"). Not encoding (likely minlength/title-index mismatch)." >&2
            return 1
        fi
    elif ((expected > 0 && raw_dur > 0)); then
        min_ok=$((expected * RIP_DURATION_MIN_RATIO / 100))
        if ((raw_dur < min_ok)) || ((raw_dur + RIP_DURATION_SLACK_SECONDS < expected)); then
            echo "❌ Rip duration $(fmt_duration "$raw_dur") is far below selected title $(fmt_duration "$expected"). Not encoding." >&2
            return 1
        fi
    fi
    return 0
}

# Map layout / title strings to channel counts (ffprobe N/A, mediainfo blanks, etc.).
layout_to_channels() {
    local l="${1,,}"
    case "$l" in
        mono|1\.0) printf '1' ;;
        stereo|2\.0|lt/rt) printf '2' ;;
        2.1) printf '3' ;;
        3.0|3.0\(back\)) printf '3' ;;
        4.0|quad|4.0\(side\)|surround\ 4.0) printf '4' ;;
        5.0|5.0\(side\)) printf '5' ;;
        5.1|5.1\(side\)|5.1\(back\)|surround\ 5.1) printf '6' ;;
        6.1|6.1\(front\)|6.1\(back\)|6.1\(side\)) printf '7' ;;
        7.1|7.1\(wide\)|7.1\(side\)|7.1\(rear\)) printf '8' ;;
        *)
            # Title crumbs: "Surround 5.1", "5.1(side)", "7.1 Surround"
            if [[ "$l" =~ 7\.1 ]]; then printf '8'
            elif [[ "$l" =~ 6\.1 ]]; then printf '7'
            elif [[ "$l" =~ 5\.1 ]]; then printf '6'
            elif [[ "$l" =~ 5\.0 ]]; then printf '5'
            elif [[ "$l" =~ 4\.0 ]]; then printf '4'
            elif [[ "$l" =~ stereo|2\.0 ]]; then printf '2'
            else printf '0'
            fi
            ;;
    esac
}

_resolve_bin() {
    local name=$1 path
    if path=$(command -v "$name" 2>/dev/null); then
        printf '%s' "$path"
        return 0
    fi
    for path in "/usr/bin/$name" "/usr/local/bin/$name" "/bin/$name"; do
        if [[ -x "$path" ]]; then
            printf '%s' "$path"
            return 0
        fi
    done
    return 1
}

# Best audio track for HandBrake (1-based, same order as mediainfo/ffprobe audio list).
# Prefer most channels. On a tie, keep the first (MakeMKV usually lists DTS-HD MA
# before the lossy core). Run mediainfo first (more reliable on Nobara/Flatpak PATH),
# then ffprobe; keep the stronger of the two.
# Prints: channels<TAB>track<TAB>codec  (0/1/unknown if probe fails)
best_audio_track() {
    local file=$1
    local best_ch=0 best_track=1 best_codec="unknown"
    local track=0 ch layout codec br n title
    local probed=0 _ffprobe="" _mediainfo=""

    _consider() {
        # $1=channels $2=track $3=codec_label
        local n=$1 t=$2 c=$3
        ((n > 0)) || return 0
        probed=1
        if ((n > best_ch)); then
            best_ch=$n
            best_track=$t
            best_codec=$c
        fi
    }

    if _mediainfo=$(_resolve_bin mediainfo); then
        track=0
        # Channels, ChannelLayout, Title — any one can salvage a stream
        while IFS='|' read -r ch layout title; do
            track=$((track + 1))
            probed=1
            n=0
            if [[ "$ch" =~ ^[0-9]+$ ]]; then
                n=$ch
            else
                n=$(layout_to_channels "$layout")
                ((n > 0)) || n=$(layout_to_channels "$title")
            fi
            _consider "$n" "$track" "mediainfo"
        done < <(
            "$_mediainfo" --Inform='Audio;%Channels%|%ChannelLayout%|%Title%\n' "$file" 2>/dev/null || true
        )
    fi

    if _ffprobe=$(_resolve_bin ffprobe); then
        track=0
        while IFS=',' read -r ch layout codec br; do
            track=$((track + 1))
            probed=1
            n=0
            if [[ "$ch" =~ ^[0-9]+$ ]]; then
                n=$ch
            else
                n=$(layout_to_channels "$layout")
            fi
            codec=${codec:-ffprobe}
            # Only replace when better (or equal ch keeps earlier / mediainfo pick)
            if ((n > best_ch)); then
                best_ch=$n
                best_track=$track
                best_codec=$codec
            fi
        done < <(
            "$_ffprobe" -v error -select_streams a \
                -show_entries stream=channels,channel_layout,codec_name,bit_rate \
                -of csv=p=0 "$file" 2>/dev/null || true
        )
    elif ((best_ch == 0)); then
        echo "⚠ ffprobe not found in PATH — audio channels may be incomplete" >&2
    fi

    if ((best_ch == 0)); then
        if ((probed == 0)); then
            echo "⚠ Audio probe returned no streams — defaulting track 1 / 0ch (Fast path)" >&2
        else
            echo "⚠ Audio probe found streams but no channel counts — defaulting track 1 / 0ch (Fast path)" >&2
        fi
        printf '0\t1\tunknown'
        return 0
    fi
    printf '%s\t%s\t%s' "$best_ch" "$best_track" "$best_codec"
}

# Still used conceptually: max channels on any track.
audio_channels() {
    local info ch
    info=$(best_audio_track "$1")
    ch=${info%%$'\t'*}
    printf '%s' "${ch:-0}"
}

# Prints four lines: preset, channels, track (1-based), codec
preset_for_source() {
    local channels=0 track=1 codec="unknown"
    local info
    info=$(best_audio_track "$1")
    IFS=$'\t' read -r channels track codec <<<"$info" || true
    channels=${channels:-0}
    track=${track:-1}
    codec=${codec:-unknown}
    if ((channels >= 6)); then
        printf '%s\n%s\n%s\n%s' "$PRESET" "$channels" "$track" "$codec"
    else
        printf '%s\n%s\n%s\n%s' "$STEREO_PRESET" "$channels" "$track" "$codec"
    fi
}

nvenc_available() {
    if [[ "${RIPWRIGHT_FORCE_X264:-0}" == "1" ]]; then
        return 1
    fi
    if [[ -n "$_NVENC_OK" ]]; then
        (( _NVENC_OK == 1 ))
        return
    fi
    if flatpak run --command=HandBrakeCLI fr.handbrake.ghb \
        --encoder-preset-list nvenc_h264 >/dev/null 2>&1; then
        _NVENC_OK=1
    else
        _NVENC_OK=0
    fi
    (( _NVENC_OK == 1 ))
}

# Stamp MP4 Title to match our filename (LOCKED B · 2026-12-17). HandBrake has
# no clean "set Title" flag — --no-metadata strips disc/playlist junk, then
# ffmpeg remux sets title=basename. Chapters (--markers) stay on the file.
set_container_title() {
    local file=$1 want=$2
    local ffmpeg tmp rc=0
    [[ -f "$file" && -n "$want" ]] || return 0
    if ! ffmpeg=$(_resolve_bin ffmpeg); then
        echo "⚠ ffmpeg not found — Title left unset after --no-metadata. Install ffmpeg so Title matches the filename." >&2
        return 0
    fi
    tmp="${file}.titlefix.mp4"
    set +e
    "$ffmpeg" -hide_banner -loglevel error -y -i "$file" \
        -c copy -metadata title="$want" -movflags +faststart \
        "$tmp" </dev/null
    rc=$?
    set -e
    if ((rc != 0)) || [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"
        echo "⚠ Could not set Title metadata on $(basename "$file") (ffmpeg rc=$rc). File kept." >&2
        return 0
    fi
    mv -f "$tmp" "$file"
    echo "Title metadata: $want" >&2
}

# Run HandBrake; on success print output byte size to stdout. Progress and
# status go to stderr (job tee / GUI). HandBrake updates with CR — normalize
# to NL and emit Encoding… N% (same idea as MakeMKV PRGV → Ripping… N%).
encode_file() {
    local raw=$1 dest=$2 preset=$3
    local track=${4:-1}
    local audio_sel="$track"
    # Explicit AAC stereo + AC3 5.1 from the same best source track (stock HQ
    # Surround intent). Prevents NVENC+preset from emitting twin AAC 5.1 copies.
    local -a audio_extra=()
    local out_size hb_log rc=0 title_want
    hb_log="${dest%.mp4}.handbrake.log"
    title_want=$(basename "$dest")
    title_want=${title_want%.mp4}
    if [[ "$preset" == *Surround* ]]; then
        audio_sel="${track},${track}"
        audio_extra=(-E av_aac,ac3 -B 160,640 -6 stereo,5point1)
    fi

    hb_run() {
        local line pct last_pct=-1
        : >"$hb_log"
        set +e
        # stdout+stderr → CR→NL; keep full log; surface % on stderr for GUI
        # --no-metadata: drop disc/playlist Title (LOCKED B). Keep --markers.
        flatpak run --command=HandBrakeCLI fr.handbrake.ghb \
            -i "$raw" \
            -o "$dest" \
            --preset "$preset" \
            -a "$audio_sel" \
            "${audio_extra[@]}" \
            --markers \
            --no-metadata \
            --optimize \
            "$@" 2>&1 | tr '\r' '\n' | while IFS= read -r line || [[ -n "$line" ]]; do
                printf '%s\n' "$line" >>"$hb_log"
                if [[ "$line" =~ Encoding:.*[[:space:]]([0-9]{1,3})(\.[0-9]+)?[[:space:]]*% ]]; then
                    pct=${BASH_REMATCH[1]}
                    if ((pct != last_pct)); then
                        printf 'Encoding… %d%%\n' "$pct" >&2
                        last_pct=$pct
                    fi
                fi
            done
        rc=${PIPESTATUS[0]}
        set -e
        return "$rc"
    }

    if nvenc_available; then
        echo "Encode path: NVENC H.264 · CQ ${NVENC_CQ} · encoder-preset ${NVENC_ENC_PRESET} (audio/subs from '${preset}')" >&2
        if hb_run -e nvenc_h264 -q "$NVENC_CQ" --encoder-preset "$NVENC_ENC_PRESET"; then
            out_size=$(stat -c%s "$dest" 2>/dev/null || echo 0)
            if ((out_size >= 1000000)); then
                set_container_title "$dest" "$title_want"
                out_size=$(stat -c%s "$dest" 2>/dev/null || echo 0)
                printf '%s' "$out_size"
                return 0
            fi
        fi
        echo "⚠ NVENC encode failed or output too small; falling back to x264 preset '${preset}'" >&2
        rm -f "$dest"
    else
        echo "Encode path: x264 preset '${preset}' (NVENC not available)" >&2
    fi

    if ! hb_run; then
        rm -f "$dest"
        return 1
    fi
    out_size=$(stat -c%s "$dest" 2>/dev/null || echo 0)
    if ((out_size < 1000000)); then
        rm -f "$dest"
        return 1
    fi
    set_container_title "$dest" "$title_want"
    out_size=$(stat -c%s "$dest" 2>/dev/null || echo 0)
    printf '%s' "$out_size"
}

copy_and_remove() {
    local src=$1 dest_dir=$2
    local dest
    dest="$dest_dir/$(basename "$src")"
    if [[ -e "$dest" ]]; then
        echo "❌ Movies folder already has $dest. Local copy kept at $src"
        return 1
    fi
    local src_size dest_size free_kb need_kb
    src_size=$(stat -c%s "$src")
    free_kb=$(df -Pk "$dest_dir" | awk 'NR==2 {print $4}')
    need_kb=$(((src_size + 1023) / 1024 + 1048576))
    if ((free_kb < need_kb)); then
        echo "⚠ Not enough free space on $dest_dir. Keeping the local copy."
        return 1
    fi
    echo "Copying to $dest_dir..."
    if ! rsync -avh --progress "$src" "$dest_dir/"; then
        echo "❌ Copy failed. Local file kept: $src"
        return 1
    fi
    dest_size=$(stat -c%s "$dest" 2>/dev/null || echo 0)
    if [[ "$src_size" == "$dest_size" && "$src_size" != "0" ]]; then
        rm -f "$src"
        echo "✅ Copied and removed local copy: $dest"
        return 0
    fi
    echo "❌ Movies copy size does not match. Local file kept: $src"
    return 1
}

prompt_show_identity() {
    if [[ -n "$SHOW_NAME" && -n "$SEASON" ]]; then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        echo "This is a show disc. Re-run with --show \"Name\" --season N"
        echo "Add --yes only after the printed names look right."
        exit 2
    fi
    if [[ -z "$SHOW_NAME" ]]; then
        read -r -p "Show name: " SHOW_NAME
    fi
    if [[ -z "$SEASON" ]]; then
        read -r -p "Season number: " SEASON
    fi
    [[ -n "$SHOW_NAME" && "$SEASON" =~ ^[0-9]+$ ]] || die "Need a show name and a season number."
}

confirm_show() {
    if ((ASSUME_YES == 1)); then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        echo "Not ripping. Re-run with --yes if those names are right."
        exit 2
    fi
    local ans=""
    read -r -p "Rip these episodes? [y/N] " ans || true
    [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]] || die "Cancelled."
}

main() {
    local run_dir=""

    refuse_if_apps_open
    flatpak info com.makemkv.MakeMKV >/dev/null 2>&1 || die "MakeMKV Flatpak not found."
    flatpak info fr.handbrake.ghb >/dev/null 2>&1 || die "HandBrake Flatpak not found."
    command -v rsync >/dev/null 2>&1 || die "rsync is not installed."
    if ! command -v mediainfo >/dev/null 2>&1; then
        echo "⚠ mediainfo is not installed. Movie names will come from the disc label."
    fi
    [[ -b "/dev/sr${DISC_ID}" ]] || die "No optical drive at /dev/sr${DISC_ID}."

    mkdir -p "$TEMP_DIR" "$COMPLETED_DIR" "$LOG_DIR"
    if ! mkdir "$BASE_DIR/.rip.lock" 2>/dev/null; then
        die "Another rip looks active ($BASE_DIR/.rip.lock). If nothing is ripping, remove that folder and try again."
    fi
    trap release_lock EXIT

    run_dir=$(mktemp -d "$TEMP_DIR/run-XXXXXX")
    local log_file
    log_file="$LOG_DIR/rip-$(date +%Y%m%d_%H%M%S).log"
    exec > >(tee -a "$log_file") 2>&1
    echo "=== Disc ripping + encoding ==="
    echo "Log: $log_file"
    echo ""

    local avail_kb need_kb
    avail_kb=$(df -Pk "$TEMP_DIR" | awk 'NR==2 {print $4}')
    need_kb=$((MIN_FREE_GB * 1024 * 1024))
    if ((avail_kb < need_kb)); then
        die "Need ${MIN_FREE_GB}GB free in $TEMP_DIR before ripping. Have $((avail_kb / 1024 / 1024))GB."
    fi

    echo "Scanning disc ${DISC_ID}..."
    local scan_log="$run_dir/scan.log"
    if ! flatpak run --command=makemkvcon com.makemkv.MakeMKV \
        -r --cache=1024 --minlength="${MAKE_MKV_MINLENGTH}" info "disc:${DISC_ID}" >"$scan_log" 2>&1; then
        echo "❌ Scan failed. Last lines:"
        tail -n 20 "$scan_log" || true
        die "Scan log kept at $scan_log"
    fi
    echo "✅ Scan completed"
    echo ""

    # makemkvcon often exits 0 even when it never saw a drive / opened content.
    # Do not treat bare TCOUNT:0 as optical failure — that also happens when every
    # title is under --minlength (trailers-only / weird disc).
    if grep -Eqi 'can.?t find any usable optical drives' "$scan_log" \
        || { grep -Eqi 'Failed to open disc' "$scan_log" && grep -Eq '^TCOUNT:0$' "$scan_log"; }; then
        echo "❌ MakeMKV could not open the disc (no usable optical drive or Failed to open)."
        echo "   This is not a title-length / Force movie problem."
        echo "   Use Install Missing (loads SCSI generic sg if needed). If you were just"
        echo "   added to optical/cdrom, log out and back in, then Refresh Status."
        echo "   Scan log: $scan_log"
        tail -n 25 "$scan_log" || true
        die "MakeMKV did not see disc content (drive/sg/group). Scan log kept at $scan_log"
    fi

    local raw_name
    raw_name=$(disc_name_from_scan "$scan_log")
    if [[ -z "$raw_name" ]]; then
        raw_name=$(lsblk -no LABEL "/dev/sr${DISC_ID}" 2>/dev/null | head -n1 || true)
        raw_name=${raw_name%% }
    fi
    echo "Disc name: '${raw_name}'"
    if ((FORCE_MOVIE == 1)); then
        echo "Mode request: --movie (force movie)"
    elif [[ -n "$SHOW_NAME" && -n "$SEASON" ]]; then
        echo "Mode request: --show \"$SHOW_NAME\" --season $SEASON --start $START_EPISODE"
    else
        echo "Mode request: auto (classify)"
    fi

    local all_titles plan mode decision_line
    all_titles=$(titles_from_scan "$scan_log" "$MENU_FLOOR_SECONDS")
    if ((FORCE_MOVIE == 1)); then
        # Escape hatch: ignore show clustering; same pick as the movie path.
        local forced_id="" forced_dur=0 line tid tdur
        while read -r tid tdur; do
            [[ -n "$tid" ]] || continue
            if ((tdur >= MIN_LENGTH_SECONDS && tdur > forced_dur)); then
                forced_dur=$tdur
                forced_id=$tid
            fi
        done <<< "$all_titles"
        # Titles under the menu floor still count for --movie (e.g. feature only).
        if [[ -z "$forced_id" ]]; then
            while read -r tid tdur; do
                [[ -n "$tid" ]] || continue
                if ((tdur >= MIN_LENGTH_SECONDS && tdur > forced_dur)); then
                    forced_dur=$tdur
                    forced_id=$tid
                fi
            done < <(titles_from_scan "$scan_log" 0)
        fi
        plan="mode movie"$'\n'"decision forced --movie | long=${forced_id:-none} $(fmt_duration "${forced_dur:-0}") | decision=movie (--movie)"
        if [[ -n "$forced_id" ]]; then
            plan+=$'\n'"chosen ${forced_id} ${forced_dur}"
        fi
    elif [[ -n "$SHOW_NAME" && -n "$SEASON" ]]; then
        # Explicit show overrides auto-classify (disparate finale lengths, etc.).
        plan=$(printf '%s\n' "$all_titles" | plan_show_forced)
    else
        plan=$(printf '%s\n' "$all_titles" | classify_titles)
    fi
    mode=$(printf '%s\n' "$plan" | awk '$1=="mode"{print $2; exit}')
    decision_line=$(printf '%s\n' "$plan" | awk '$1=="decision"{sub(/^decision /,""); print; exit}')
    echo "Disc type: ${mode}"
    if [[ -n "$decision_line" ]]; then
        echo "Decision: ${decision_line}"
    fi
    echo ""

    if [[ "$mode" == "none" ]]; then
        echo "Titles on disc (id duration):"
        while read -r tid tdur; do
            [[ -n "$tid" ]] || continue
            printf '  title %s  %s\n' "$tid" "$(fmt_duration "$tdur")"
        done <<< "$all_titles"
        echo ""
        die "Forced --show could not pick episodes safely. Use Force movie / --movie, or adjust overrides after checking the title table."
    fi

    if [[ "$mode" == "show" ]]; then
        rip_show "$scan_log" "$run_dir" "$plan" "$raw_name"
    else
        rip_movie "$scan_log" "$run_dir" "$plan" "$raw_name"
    fi
}

rip_movie() {
    local scan_log=$1 run_dir=$2 plan=$3 raw_name=$4
    local sorted_titles chosen chosen_seconds cleaned final_file raw_file
    local decision_line obfuscation_pick=0
    decision_line=$(printf '%s\n' "$plan" | awk '$1=="decision"{sub(/^decision /,""); print; exit}')
    sorted_titles=$(titles_from_scan "$scan_log" "$MIN_LENGTH_SECONDS")
    if [[ -z "$sorted_titles" ]]; then
        if grep -Eqi 'can.?t find any usable optical drives' "$scan_log" \
            || { grep -Eqi 'Failed to open disc' "$scan_log" && grep -Eq '^TCOUNT:0$' "$scan_log"; }; then
            die "MakeMKV did not open the disc (not a 60-minute title issue). Try Install Missing / re-login after optical group, then Refresh."
        fi
        echo "❌ No title is at least $((MIN_LENGTH_SECONDS / 60)) minutes. Durations on the disc:"
        grep '^TINFO:.*,9,0,' "$scan_log" || true
        die "Nothing long enough to be the movie."
    fi
    local -a sorted=()
    mapfile -t sorted <<< "$sorted_titles"

    # Size-first when classify said obfuscation OR there are enough ≥60m titles
    # that theatrical-shortest would just grab a random twin (any BD clone-spam disc).
    # Normal multi-cut (few long titles, e.g. T2) stays theatrical-shortest below.
    if [[ "$decision_line" == *obfuscation* ]] || ((${#sorted[@]} >= OBFUSCATION_MIN_COUNT)); then
        obfuscation_pick=1
    fi

    if ((obfuscation_pick == 1)); then
        echo "Found ${#sorted[@]} long title(s) (obfuscation / large feature-length cluster — not listing every twin)"
        echo ""
        local attrs_sorted best_line best_size=0
        local tid tdur tsize tsegs tch tpl
        mapfile -t attrs_sorted < <(
            title_pick_attrs_from_scan "$scan_log" "$MIN_LENGTH_SECONDS" \
                | sort -k3,3nr -k4,4nr -k5,5nr
        )
        if ((${#attrs_sorted[@]} == 0)); then
            die "Obfuscation pick: no title attrs ≥ $((MIN_LENGTH_SECONDS / 60))m in scan."
        fi
        best_line="${attrs_sorted[0]}"
        # id duration size segments chapters playlist...
        read -r tid tdur tsize tsegs tch tpl <<< "$best_line"
        best_size=$tsize
        if ((best_size <= 0)); then
            echo "⚠ Obfuscation cluster but MakeMKV size (TINFO 11) missing — falling back to theatrical-shortest"
            obfuscation_pick=0
        else
            chosen="$tid"
            chosen_seconds="$tdur"
            echo "Obfuscation→movie: picking largest MakeMKV size (then segments, then chapters)"
            printf '  Chosen title %s → %s · %s · %s segs · %s chapters' \
                "$chosen" "$(fmt_duration "$chosen_seconds")" "$(fmt_bytes_approx "$tsize")" "$tsegs" "$tch"
            if [[ -n "$tpl" ]]; then
                printf ' · %s' "$tpl"
            fi
            printf '\n'
            echo "⚠ Other large titles (top $OBFUSCATION_OTHER_CUTS_MAX by size, not ripped):"
            local shown=0
            local line
            for line in "${attrs_sorted[@]}"; do
                read -r tid tdur tsize tsegs tch tpl <<< "$line"
                [[ "$tid" == "$chosen" ]] && continue
                ((tsize > 0)) || continue
                printf '   Title %s → %s · %s · %s segs' \
                    "$tid" "$(fmt_duration "$tdur")" "$(fmt_bytes_approx "$tsize")" "$tsegs"
                if [[ -n "$tpl" ]]; then
                    printf ' · %s' "$tpl"
                fi
                printf '\n'
                shown=$((shown + 1))
                if ((shown >= OBFUSCATION_OTHER_CUTS_MAX)); then
                    local remaining=$((${#attrs_sorted[@]} - 1 - shown))
                    if ((remaining > 0)); then
                        echo "   … +${remaining} more long titles not shown"
                    fi
                    break
                fi
            done
        fi
    fi

    if ((obfuscation_pick == 0)); then
        echo "Found ${#sorted[@]} long title(s):"
        local entry
        for entry in "${sorted[@]}"; do
            printf '  Title %s → %s\n' "${entry%% *}" "$(fmt_duration "${entry##* }")"
        done
        echo ""
        chosen="${sorted[-1]%% *}"
        chosen_seconds="${sorted[-1]##* }"
        if ((${#sorted[@]} == 1)); then
            echo "Only one main feature → title $chosen"
        else
            # Theatrical-leaning: among long titles within 60m of the longest, prefer shortest.
            local -a family=()
            local entry tid tdur longest_secs gap
            longest_secs="${sorted[-1]##* }"
            for entry in "${sorted[@]}"; do
                tid=${entry%% *}
                tdur=${entry##* }
                gap=$((longest_secs - tdur))
                if ((gap >= 0 && gap <= CUT_FAMILY_WINDOW_SECONDS)); then
                    family+=("$entry")
                fi
            done
            if ((${#family[@]} >= 2)); then
                chosen="${family[0]%% *}"
                chosen_seconds="${family[0]##* }"
                echo "Several long titles in a cut family (within $((CUT_FAMILY_WINDOW_SECONDS / 60))m of longest) → preferring shortest / theatrical-leaning (title $chosen)"
                echo "⚠ Other cuts on this disc:"
                local other
                for other in "${family[@]}"; do
                    tid=${other%% *}
                    tdur=${other##* }
                    if [[ "$tid" != "$chosen" ]]; then
                        printf '   Title %s → %s\n' "$tid" "$(fmt_duration "$tdur")"
                    fi
                done
            else
                echo "Several long titles → taking the longest (title $chosen)"
                gap=$((chosen_seconds - ${sorted[-2]##* }))
                if ((gap <= RUNTIME_THRESHOLD_SECONDS)); then
                    echo "⚠ The next title is only ${gap}s shorter. This disc may have two cuts. Still taking the longest."
                fi
            fi
        fi
    fi
    if ((chosen_seconds > LONG_TITLE_WARN_SECONDS)); then
        echo "⚠ Title $chosen is over 4 hours. That is sometimes a play-all, not the movie."
    fi
    echo ""

    cleaned=$(clean_title "$raw_name")
    [[ -n "$cleaned" ]] || cleaned="Unknown Disc $(date +%Y%m%d_%H%M)"
    final_file="$COMPLETED_DIR/${cleaned}.mp4"
    if [[ -e "$final_file" || -e "$NAS_TARGET/${cleaned}.mp4" ]]; then
        if [[ "${RIPWRIGHT_OVERWRITE:-0}" == "1" ]]; then
            rm -f "$final_file" "$NAS_TARGET/${cleaned}.mp4"
            echo "Overwrite: removed existing ${cleaned}.mp4 from Completed and/or Movies"
        else
            echo "❌ File already exists — not overwriting."
            echo "COLLISION_TITLE:${cleaned}.mp4"
            if [[ -e "$final_file" ]]; then
                echo "COLLISION_PATH:Completed:$final_file"
            fi
            if [[ -e "$NAS_TARGET/${cleaned}.mp4" ]]; then
                echo "COLLISION_PATH:Movies:$NAS_TARGET/${cleaned}.mp4"
            fi
            echo "A file named '${cleaned}.mp4' already exists in your Movies folder and/or Completed. Choose Overwrite in the app to replace it, or Cancel to keep it."
            exit 2
        fi
    fi

    echo "Ripping title $chosen..."
    raw_file=$(rip_one_title "$run_dir" "$chosen" "$TEMP_DIR/${cleaned}.mkv") || die "Rip failed. Files kept in $run_dir"
    echo "✅ Rip completed: $raw_file"
    if ! verify_rip_matches_expected "$raw_file" "$chosen_seconds"; then
        die "Rip did not match selected title length. Raw kept at: $raw_file (see log). Re-scan or update MakeMKV minlength alignment."
    fi
    echo ""

    local mkv_name="" from_mkv
    if command -v mediainfo >/dev/null 2>&1; then
        mkv_name=$(mediainfo --Inform='General;%Movie%' "$raw_file" 2>/dev/null || true)
        if [[ -z "$mkv_name" ]]; then
            mkv_name=$(mediainfo --Inform='General;%Title%' "$raw_file" 2>/dev/null || true)
        fi
    fi
    if [[ -n "$mkv_name" ]] && ! is_junk_title "$mkv_name"; then
        from_mkv=$(clean_title "$mkv_name")
        if [[ -n "$from_mkv" && "$from_mkv" != "$cleaned" ]]; then
            if [[ -e "$COMPLETED_DIR/${from_mkv}.mp4" || -e "$NAS_TARGET/${from_mkv}.mp4" || -e "$TEMP_DIR/${from_mkv}.mkv" ]]; then
                echo "⚠ MKV title '${from_mkv}' collides with an existing file. Keeping '${cleaned}'."
            else
                mv "$raw_file" "$TEMP_DIR/${from_mkv}.mkv"
                raw_file="$TEMP_DIR/${from_mkv}.mkv"
                cleaned=$from_mkv
                final_file="$COMPLETED_DIR/${cleaned}.mp4"
                echo "Using title from the ripped file: $cleaned"
            fi
        fi
    fi

    local chosen_preset channels audio_track audio_codec
    mapfile -t _preset_info < <(preset_for_source "$raw_file")
    chosen_preset=${_preset_info[0]}
    channels=${_preset_info[1]:-0}
    audio_track=${_preset_info[2]:-1}
    audio_codec=${_preset_info[3]:-unknown}
    echo "Audio: track ${audio_track} · ${channels}ch · ${audio_codec} → preset '${chosen_preset}'"
    encode_file "$raw_file" "$final_file" "$chosen_preset" "$audio_track" >/dev/null || die "Encoding failed. Raw file kept at: $raw_file"
    echo "✅ Encoding successful: $final_file"
    rm -f "$raw_file"
    finish_logs "$run_dir"
    if [[ -d "$NAS_TARGET" ]]; then
        copy_and_remove "$final_file" "$NAS_TARGET" || exit 1
    else
        echo "⚠ Movies folder not available at $NAS_TARGET. Local copy kept in Completed."
    fi
    eject_disc
    echo "=== All done! ==="
    notify "Finished ${cleaned}"
}

# Background encode+copy worker for show discs.
# Reads tab-separated jobs from a FIFO: raw_mkv <TAB> out_mp4 <TAB> display_name
# Closes when the writer closes the FIFO (EOF). Writes 0/1 to status_file.
show_encode_worker() {
    local fifo=$1 dest_root=$2 status_file=$3 log_dir=$4
    local rc=0 raw out name chosen_preset channels audio_track audio_codec job_log
    # Isolate from the parent's set -e so one failed encode does not kill the
    # worker before it drains the rest of the queue.
    set +e
    # Read jobs on FD 4 — never stdin. HandBrake/flatpak inherit stdin and
    # would otherwise eat the next FIFO line as input (dropped episodes).
    exec 4<"$fifo"
    while IFS=$'\t' read -r raw out name <&4; do
        [[ -n "$raw" ]] || continue
        job_log="$log_dir/encode-$(basename "${name%.mp4}").log"
        echo "▶ Encode worker: starting $name"
        mapfile -t _preset_info < <(preset_for_source "$raw" </dev/null)
        chosen_preset=${_preset_info[0]}
        channels=${_preset_info[1]:-0}
        audio_track=${_preset_info[2]:-1}
        audio_codec=${_preset_info[3]:-unknown}
        echo "Audio: track ${audio_track} · ${channels}ch · ${audio_codec} → preset '${chosen_preset}' (log: $job_log)"
        # Keep a sidecar log, but do NOT redirect stderr away — encode_file
        # prints Encoding… N% on stderr for the GUI (same as movie path).
        if ! encode_file "$raw" "$out" "$chosen_preset" "$audio_track" \
            > >(tee -a "$job_log" >/dev/null) \
            2> >(tee -a "$job_log" >&2) </dev/null; then
            echo "❌ Encode failed for $name. Raw kept at $raw (see $job_log)"
            rc=1
            continue
        fi
        echo "✅ Encode done: $out"
        rm -f "$raw"
        if ! copy_and_remove "$out" "$dest_root" </dev/null; then
            echo "❌ Movies/TV copy failed for $name. Encoded file kept if present."
            rc=1
            continue
        fi
    done
    exec 4<&-
    printf '%s\n' "$rc" > "$status_file"
}

# How many of these raw mkv paths still exist (waiting on or in encode).
count_existing_files() {
    local -n _paths=$1
    local f n=0
    for f in "${_paths[@]}"; do
        [[ -f "$f" ]] && n=$((n + 1))
    done
    printf '%s' "$n"
}

rip_show() {
    local scan_log=$1 run_dir=$2 plan=$3 raw_name=$4
    prompt_show_identity
    local show season_dir ep_num
    ep_num=$START_EPISODE
    show=$(clean_title "$SHOW_NAME")
    [[ -n "$show" ]] || die "Show name was empty after cleaning."
    season_dir=$(printf 'Season %02d' "$SEASON")
    local dest_root="$TV_TARGET/$show/$season_dir"
    echo "Show: $show"
    echo "Folder: $dest_root"
    echo "Pipeline: rip (drive) ∥ encode+copy (CPU) — max ${MAX_PENDING_MKVS} raw mkvs pending"
    local unpadded="Season $((10#$SEASON))"
    if [[ -d "$TV_TARGET/$show/$unpadded" && "$unpadded" != "$season_dir" ]]; then
        echo "Note: $show/$unpadded already exists. New files go to $season_dir, so those older files are left alone."
    fi
    echo ""
    echo "Episodes, in disc order:"
    local line id dur flag name dest
    local -a queue_id=() queue_dur=() queue_flag=() queue_name=()
    while read -r _kind id dur flag; do
        [[ "$_kind" == "episode" ]] || continue
        name=$(episode_filename "$show" "$SEASON" "$ep_num")
        dest="$dest_root/$name"
        if [[ "$flag" == "double" ]]; then
            printf '  E%02d  title %s  %s  (about twice as long — may be a double episode)  %s\n' \
                "$ep_num" "$id" "$(fmt_duration "$dur")" "$name"
        else
            printf '  E%02d  title %s  %s  %s\n' "$ep_num" "$id" "$(fmt_duration "$dur")" "$name"
        fi
        if [[ -e "$dest" ]]; then
            echo "       already in the TV folder — will skip"
        fi
        queue_id+=("$id")
        queue_dur+=("$dur")
        queue_flag+=("${flag:-}")
        queue_name+=("$name")
        ep_num=$((ep_num + 1))
    done <<< "$plan"

    echo ""
    echo "Skipped:"
    local skipped=0
    while read -r _kind id dur reason; do
        [[ "$_kind" == "skip" ]] || continue
        printf '  title %s  %s  (%s)\n' "$id" "$(fmt_duration "$dur")" "$reason"
        skipped=1
    done <<< "$plan"
    if ((skipped == 0)); then
        echo "  (none)"
    fi
    echo ""

    if ((${#queue_id[@]} == 0)); then
        die "Show disc, but no episode titles were selected."
    fi
    [[ -d "$TV_TARGET" ]] || die "TV folder is not available at $TV_TARGET."
    confirm_show
    mkdir -p "$dest_root"

    local fifo status_file worker_pid
    fifo="$run_dir/encode.fifo"
    status_file="$run_dir/encode.status"
    mkfifo "$fifo"
    # Start the reader first, then open the write end (avoids FIFO open deadlock).
    show_encode_worker "$fifo" "$dest_root" "$status_file" "$run_dir" &
    worker_pid=$!
    exec 3>"$fifo"

    local i raw out rip_rc=0
    local -a pending_raws=()
    local -a failed_titles=()
    for i in "${!queue_id[@]}"; do
        name=${queue_name[$i]}
        dest="$dest_root/$name"
        if [[ -e "$dest" ]]; then
            echo "Skipping existing $dest"
            continue
        fi

        # Bound disk use: wait if too many raw mkvs are still waiting on encode.
        while true; do
            local pending
            pending=$(count_existing_files pending_raws)
            if ((pending < MAX_PENDING_MKVS)); then
                break
            fi
            if ! kill -0 "$worker_pid" 2>/dev/null; then
                echo "❌ Encode worker exited early while ${pending} raw file(s) still pending."
                rip_rc=1
                break 2
            fi
            echo "… ${pending} raw mkv(s) pending encode (max ${MAX_PENDING_MKVS}); waiting before next rip"
            sleep 15
        done

        echo "Ripping ${name} (title ${queue_id[$i]})..."
        local ep_dir="$run_dir/ep-${queue_id[$i]}"
        mkdir -p "$ep_dir"
        raw="$TEMP_DIR/${name%.mp4}.mkv"
        if ! raw=$(rip_one_title "$ep_dir" "${queue_id[$i]}" "$raw"); then
            echo "❌ Rip failed for title ${queue_id[$i]} ($name). Skipping; continuing with next episode."
            failed_titles+=("title ${queue_id[$i]} · ${name} · rip")
            rip_rc=1
            continue
        fi
        echo "✅ Rip completed: $raw"
        if ! verify_rip_matches_expected "$raw" "${queue_dur[$i]}"; then
            echo "❌ Rip duration mismatch for title ${queue_id[$i]} ($name). Raw kept at $raw. Skipping; continuing with next episode."
            failed_titles+=("title ${queue_id[$i]} · ${name} · verify")
            rip_rc=1
            continue
        fi
        out="$COMPLETED_DIR/$name"
        pending_raws+=("$raw")
        # Hand off to encode worker; next loop iteration can rip while this encodes.
        printf '%s\t%s\t%s\n' "$raw" "$out" "$name" >&3
        echo "→ Queued for encode: $name"
    done

    # Close writer so the worker sees EOF and exits after draining.
    exec 3>&-
    echo "All rips finished (or stopped). Waiting for encode worker..."
    wait "$worker_pid" || true

    local worker_rc=0
    if [[ -f "$status_file" ]]; then
        worker_rc=$(tr -d '[:space:]' < "$status_file" || echo 1)
    else
        worker_rc=1
        echo "❌ Encode worker left no status file."
    fi

    # Safety net: a stolen FIFO line leaves raw mkvs behind with rc=0.
    local leftover
    leftover=$(count_existing_files pending_raws)
    if ((leftover > 0)); then
        echo "❌ Encode queue drained but ${leftover} raw mkv(s) still on disk — a job was likely dropped."
        local f
        for f in "${pending_raws[@]}"; do
            [[ -f "$f" ]] && echo "   still present: $f"
        done
        worker_rc=1
    fi

    if ((${#failed_titles[@]} > 0)); then
        echo "Failed titles this disc:"
        local ft
        for ft in "${failed_titles[@]}"; do
            echo "  · $ft"
        done
    fi

    if ((rip_rc != 0 || worker_rc != 0)); then
        echo "❌ Show disc finished with errors (rip_rc=${rip_rc} encode_rc=${worker_rc}). Disc left in the drive."
        finish_logs "$run_dir"
        exit 1
    fi

    finish_logs "$run_dir"
    eject_disc
    echo "=== All done! ==="
    notify "Finished ${show} ${season_dir}"
}

rip_one_title() {
    local dir=$1 title_id=$2 dest=$3
    local log="$dir/makemkv.log"
    local rc=0

    # MakeMKV progress used to die in makemkv.log only — GUI never saw %.
    # Robot + --progress=-stdout → PRGV on real stdout (NOT a file named
    # "stdout" — the leading dash is required per makemkvcon). Translate to
    # "Ripping… N%" on stderr (job tee / GUI). Function stdout stays the dest
    # path for $(…). Same Flatpak path on Mint/Ubuntu and Fedora/Nobara.
    set +e
    flatpak run --command=makemkvcon com.makemkv.MakeMKV \
        -r --progress=-stdout --cache=1024 --minlength="${MAKE_MKV_MINLENGTH}" \
        mkv "disc:${DISC_ID}" "$title_id" "$dir" \
        2>>"$log" | tee -a "$log" | {
        local line cur tot max pct last_pct=-1
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                PRGV:*)
                    # PRGV:current,total,max — overall bar uses total/max
                    cur=${line#PRGV:}
                    max=${cur##*,}
                    tot=${cur#*,}
                    tot=${tot%%,*}
                    cur=${cur%%,*}
                    if [[ "$max" =~ ^[0-9]+$ && "$tot" =~ ^[0-9]+$ && "$max" -gt 0 ]]; then
                        pct=$((tot * 100 / max))
                        ((pct > 100)) && pct=100
                        if ((pct != last_pct)); then
                            printf 'Ripping… %d%%\n' "$pct" >&2
                            last_pct=$pct
                        fi
                    fi
                    ;;
            esac
        done
    }
    rc=${PIPESTATUS[0]}
    set -e

    if ((rc != 0)); then
        echo "❌ MakeMKV exited with an error. Last lines:" >&2
        tail -n 15 "$log" >&2 || true
        return 1
    fi
    if rip_failed_in_log "$log"; then
        echo "❌ MakeMKV could not read this title. Last lines:" >&2
        tail -n 15 "$log" >&2 || true
        return 1
    fi
    local -a ripped=()
    mapfile -d '' ripped < <(find "$dir" -type f -name '*.mkv' -print0)
    if ((${#ripped[@]} != 1)); then
        echo "❌ Expected one mkv in $dir, found ${#ripped[@]}." >&2
        tail -n 15 "$log" >&2 || true
        return 1
    fi
    if [[ -e "$dest" ]]; then
        echo "❌ Refusing to overwrite existing raw file: $dest" >&2
        return 1
    fi
    mv "${ripped[0]}" "$dest"
    printf '%s' "$dest"
}

finish_logs() {
    local run_dir=$1
    local f base
    mv "$run_dir/scan.log" "$LOG_DIR/scan-$(date +%Y%m%d_%H%M%S).log" 2>/dev/null || true
    for f in "$run_dir"/encode-*.log; do
        [[ -e "$f" ]] || continue
        base=$(basename "$f")
        mv "$f" "$LOG_DIR/${base%.log}-$(date +%Y%m%d_%H%M%S).log" 2>/dev/null || true
    done
    rm -f "$run_dir/encode.fifo" "$run_dir/encode.status" 2>/dev/null || true
    # ep-* dirs may still hold makemkv logs; leave the run dir if not empty
    rmdir "$run_dir" 2>/dev/null || true
}

eject_disc() {
    if ((EJECT_WHEN_DONE)); then
        if eject "/dev/sr${DISC_ID}" >/dev/null 2>&1; then
            echo "Ejected /dev/sr${DISC_ID}"
        else
            echo "⚠ Could not eject /dev/sr${DISC_ID}. Eject it yourself."
        fi
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    parse_args "$@"
    main
fi
